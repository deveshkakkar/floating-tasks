"""Scoped integration credentials and read-only agent task access."""
import base64
import hashlib
import json
import os
import secrets
import uuid
from datetime import datetime, timedelta, timezone

try:
    import boto3
    from boto3.dynamodb.conditions import Key
except ModuleNotFoundError:
    boto3 = None
    Key = None

TABLE = boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"]) if boto3 else None
MAX_NAME = 100
SCOPES = {"tasks:read", "suggestions:write"}


def _json(value):
    return json.dumps(value, separators=(",", ":"), default=str)


def response(status, body):
    return {"statusCode": status, "headers": {"content-type": "application/json"}, "body": _json(body)}


def _user(event):
    return event.get("requestContext", {}).get("authorizer", {}).get("jwt", {}).get("claims", {}).get("sub")


def _body(event):
    raw = event.get("body") or "{}"
    if event.get("isBase64Encoded"):
        raw = base64.b64decode(raw).decode("utf-8")
    value = json.loads(raw)
    if not isinstance(value, dict):
        raise ValueError("object required")
    return value


def _now():
    return datetime.now(timezone.utc)


def _iso(value):
    return value.isoformat().replace("+00:00", "Z")


def _digest(token):
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _safe(item):
    value = {k: v for k, v in item.items() if k not in {"tokenDigest", "secret", "PK", "SK", "expiresAt"}}
    if "expiresAtIso" in item:
        value["expiresAt"] = item["expiresAtIso"]
    return value


def integration_handler(event, _context):
    owner = _user(event)
    if not owner:
        return response(401, {"error": "unauthorized"})
    method = event.get("requestContext", {}).get("http", {}).get("method") or event.get("httpMethod")
    path = event.get("rawPath", "")
    try:
        if method == "GET":
            if Key:
                result = TABLE.query(KeyConditionExpression=Key("PK").eq(f"USER#{owner}") & Key("SK").begins_with("INTEGRATION#"))
            else:
                result = TABLE.query()
            now = int(_now().timestamp())
            items = []
            for x in result.get("Items", []):
                if x.get("expiresAt", 0) <= now and x.get("status") == "ACTIVE":
                    x = dict(x); x["status"] = "EXPIRED"
                items.append(_safe(x))
            return response(200, {"items": items})
        body = _body(event)
        ident = path.rsplit("/", 1)[-1] if path.endswith("/revoke") else None
        if method == "POST" and ident == "revoke":
            integration_id = body.get("id")
            if not isinstance(integration_id, str) or not integration_id:
                return response(400, {"error": "invalid_id"})
            key = {"PK": f"USER#{owner}", "SK": f"INTEGRATION#{integration_id}"}
            found = TABLE.get_item(Key=key).get("Item")
            if not found:
                return response(404, {"error": "integration_not_found"})
            TABLE.update_item(Key=key, UpdateExpression="SET #status = :status, revokedAt = :at",
                              ExpressionAttributeNames={"#status": "status"},
                              ExpressionAttributeValues={":status": "REVOKED", ":at": _iso(_now())})
            TABLE.update_item(Key={"PK": f"INTEGRATION#{integration_id}", "SK": "META"},
                              UpdateExpression="SET #status = :status, revokedAt = :at",
                              ExpressionAttributeNames={"#status": "status"},
                              ExpressionAttributeValues={":status": "REVOKED", ":at": _iso(_now())})
            return response(200, {"revoked": True, "id": integration_id})
        if method != "POST":
            return response(405, {"error": "method_not_allowed"})
        name = body.get("name")
        scopes = body.get("scopes", ["tasks:read"])
        days = body.get("expiresInDays", 365)
        if not isinstance(name, str) or not name.strip() or len(name) > MAX_NAME:
            return response(400, {"error": "invalid_name"})
        if not isinstance(scopes, list) or not scopes or not set(scopes).issubset(SCOPES):
            return response(400, {"error": "invalid_scopes"})
        if type(days) is not int or not 1 <= days <= 3650:
            return response(400, {"error": "invalid_expiry"})
        integration_id = uuid.uuid4().hex
        token = f"fb_{integration_id}_{secrets.token_urlsafe(32)}"
        now = _now(); expires = now + timedelta(days=days)
        item = {"PK": f"USER#{owner}", "SK": f"INTEGRATION#{integration_id}", "entityType": "INTEGRATION",
                "id": integration_id, "name": name.strip(), "scopes": scopes, "status": "ACTIVE",
                "tokenDigest": _digest(token), "createdAt": _iso(now), "expiresAt": int(expires.timestamp()), "expiresAtIso": _iso(expires)}
        TABLE.put_item(Item=item, ConditionExpression="attribute_not_exists(PK)")
        TABLE.put_item(Item={"PK": f"INTEGRATION#{integration_id}", "SK": "META", "entityType": "INTEGRATION_INDEX",
                             "id": integration_id, "owner": owner, "scopes": scopes, "status": "ACTIVE",
                             "tokenDigest": item["tokenDigest"], "expiresAt": item["expiresAt"]},
                       ConditionExpression="attribute_not_exists(PK)")
        return response(201, {"id": integration_id, "name": name.strip(), "scopes": scopes, "expiresAt": _iso(expires), "token": token})
    except (ValueError, json.JSONDecodeError):
        return response(400, {"error": "invalid_request"})


def _bearer(event):
    sources = event.get("identitySource") or []
    value = sources[0] if sources else event.get("headers", {}).get("authorization", "")
    if isinstance(value, str) and value.lower().startswith("bearer "):
        return value[7:].strip()
    return None


def authorizer(event, _context):
    token = _bearer(event)
    if not token:
        return {"isAuthorized": False}
    parts = token.split("_", 2)
    if len(parts) != 3 or parts[0] != "fb":
        return {"isAuthorized": False}
    ident = parts[1]
    item = TABLE.get_item(Key={"PK": f"INTEGRATION#{ident}", "SK": "META"}).get("Item")
    now = int(_now().timestamp())
    if not item or item.get("status") != "ACTIVE" or item.get("expiresAt", 0) <= now or not secrets.compare_digest(item.get("tokenDigest", ""), _digest(token)):
        return {"isAuthorized": False}
    try:
        TABLE.update_item(Key={"PK": f"INTEGRATION#{ident}", "SK": "META"}, UpdateExpression="SET lastUsedAt = :at", ExpressionAttributeValues={":at": _iso(_now())})
        TABLE.update_item(Key={"PK": f"USER#{item['owner']}", "SK": f"INTEGRATION#{ident}"}, UpdateExpression="SET lastUsedAt = :at", ExpressionAttributeValues={":at": _iso(_now())})
    except Exception:
        pass
    return {"isAuthorized": True, "context": {"owner": item["owner"], "scopes": ",".join(item.get("scopes", [])), "integrationId": ident}}


def agent_handler(event, _context):
    auth = event.get("requestContext", {}).get("authorizer", {}).get("lambda", {})
    owner = auth.get("owner"); scopes = set((auth.get("scopes") or "").split(","))
    if not owner or "tasks:read" not in scopes:
        return response(403, {"error": "insufficient_scope"})
    query = event.get("queryStringParameters") or {}
    view = query.get("view", "active")
    if view not in {"active", "daily"}:
        return response(400, {"error": "invalid_view"})
    if view == "daily":
        from app import _current_daily_items, selection_date
        item = TABLE.get_item(Key={"PK": f"USER#{owner}", "SK": f"DAILY#{selection_date()}"}).get("Item")
        items = _current_daily_items(item, TABLE, f"USER#{owner}") if item else []
        return response(200, {"view": view, "date": item.get("selectionDate") if item else selection_date(), "items": items, "nextCursor": None})
    try:
        limit = min(max(int(query.get("limit", 25)), 1), 50)
    except (TypeError, ValueError):
        return response(400, {"error": "invalid_limit"})
    start = query.get("cursor")
    kwargs = {"Limit": limit}
    if Key:
        kwargs["KeyConditionExpression"] = Key("PK").eq(f"USER#{owner}") & Key("SK").begins_with("REMINDER#")
    if start:
        try:
            decoded = json.loads(base64.urlsafe_b64decode(start + "=="))
        except (ValueError, json.JSONDecodeError):
            return response(400, {"error": "invalid_cursor"})
        if decoded.get("PK") != f"USER#{owner}" or not decoded.get("SK", "").startswith("REMINDER#"):
            return response(400, {"error": "invalid_cursor"})
        kwargs["ExclusiveStartKey"] = decoded
    result = TABLE.query(**kwargs)
    items = [{"externalId": x["SK"].removeprefix("REMINDER#"), "text": x.get("text"), "status": x.get("status"), "source": x.get("source"), "dueAt": x.get("dueAt"), "modifiedAt": x.get("modifiedAt")} for x in result.get("Items", []) if x.get("status") == "ACTIVE"]
    last = result.get("LastEvaluatedKey")
    cursor = base64.urlsafe_b64encode(json.dumps(last, separators=(",", ":")).encode()).decode().rstrip("=") if last else None
    return response(200, {"view": view, "items": items, "nextCursor": cursor})


def entrypoint(event, context):
    if event.get("version") == "2.0" and "routeArn" in event and "identitySource" in event:
        return authorizer(event, context)
    route = event.get("routeKey") or event.get("rawPath", "")
    if route in {"GET /agent/tasks", "/agent/tasks"}:
        return agent_handler(event, context)
    return response(404, {"error": "not_found"})
