"""Scoped integration credentials and read-only agent task access."""
import base64
import hashlib
import json
import secrets
import uuid
from datetime import datetime, timedelta, timezone

import app

TABLE = app.TABLE
MAX_NAME = 100
WORK_SCOPES = {"work:research", "work:outcome"}
SCOPES = {"tasks:read", "suggestions:write", "tasks:edit", "tasks:complete"} | WORK_SCOPES


def response(status, body):
    result = app.response(status, body)
    result["headers"]["cache-control"] = "no-store"
    return result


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
    fields = ("id", "name", "scopes", "status", "createdAt", "lastUsedAt", "revokedAt")
    return {**{k: item[k] for k in fields if k in item}, "expiresAt": item["expiresAtIso"]}


def integration_handler(event, _context):
    owner = _user(event)
    if not owner:
        return response(401, {"error": "unauthorized"})
    method = event.get("requestContext", {}).get("http", {}).get("method") or event.get("httpMethod")
    path = event.get("rawPath", "")
    try:
        if method == "GET":
            result = TABLE.query(
                KeyConditionExpression="PK = :pk AND begins_with(SK, :prefix)",
                ExpressionAttributeValues={":pk": f"USER#{owner}", ":prefix": "INTEGRATION#"},
                ConsistentRead=True,
            )
            now = int(_now().timestamp())
            items = []
            for x in result.get("Items", []):
                if x.get("expiresAt", 0) <= now and x.get("status") == "ACTIVE":
                    x = dict(x, status="EXPIRED")
                items.append(_safe(x))
            return response(200, {"items": items})
        body = _body(event)
        if method == "POST" and path.endswith("/revoke"):
            integration_id = body.get("id")
            if not isinstance(integration_id, str) or not integration_id:
                return response(400, {"error": "invalid_id"})
            key = {"PK": f"USER#{owner}", "SK": f"INTEGRATION#{integration_id}"}
            found = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
            if not found:
                return response(404, {"error": "integration_not_found"})
            TABLE.update_item(Key=key, UpdateExpression="SET #status = :status, revokedAt = :at",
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
        if not isinstance(scopes, list) or not scopes or not all(isinstance(scope, str) and scope in SCOPES for scope in scopes):
            return response(400, {"error": "invalid_scopes"})
        if WORK_SCOPES.intersection(scopes) and len(scopes) != 1:
            return response(400, {"error": "isolated_scope_required"})
        if type(days) is not int or not 1 <= days <= 3650:
            return response(400, {"error": "invalid_expiry"})
        integration_id = uuid.uuid4().hex
        token = f"fb_{integration_id}_{secrets.token_urlsafe(32)}"
        now = _now()
        expires = now + timedelta(days=days)
        item = {"PK": f"USER#{owner}", "SK": f"INTEGRATION#{integration_id}", "entityType": "INTEGRATION",
                "id": integration_id, "name": name.strip(), "scopes": scopes, "status": "ACTIVE",
                "tokenDigest": _digest(token), "createdAt": _iso(now), "expiresAt": int(expires.timestamp()), "expiresAtIso": _iso(expires)}
        TABLE.put_item(Item=item, ConditionExpression="attribute_not_exists(PK)")
        TABLE.put_item(Item={"PK": f"INTEGRATION#{integration_id}", "SK": "META", "entityType": "INTEGRATION_INDEX",
                             "owner": owner, "expiresAt": item["expiresAt"]},
                       ConditionExpression="attribute_not_exists(PK)")
        return response(201, {"id": integration_id, "name": name.strip(), "scopes": scopes, "expiresAt": _iso(expires), "token": token})
    except (ValueError, TypeError):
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
    if len(ident) != 32 or len(token) != 79 or not token.isascii():
        return {"isAuthorized": False}
    # Only the owner's row grants access. The lookup row never carries permissions.
    lookup = TABLE.get_item(Key={"PK": f"INTEGRATION#{ident}", "SK": "META"}, ConsistentRead=True).get("Item")
    if not lookup:
        return {"isAuthorized": False}
    owner = lookup["owner"]
    key = {"PK": f"USER#{owner}", "SK": f"INTEGRATION#{ident}"}
    item = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
    now = _now()
    if (not item or item.get("status") != "ACTIVE" or item.get("expiresAt", 0) <= now.timestamp()
            or not secrets.compare_digest(item.get("tokenDigest", ""), _digest(token))):
        return {"isAuthorized": False}
    try:
        TABLE.update_item(
            Key=key, UpdateExpression="SET lastUsedAt = :at",
            ConditionExpression="#status = :active AND expiresAt > :now",
            ExpressionAttributeNames={"#status": "status"},
            ExpressionAttributeValues={":at": _iso(now), ":active": "ACTIVE", ":now": int(now.timestamp())},
        )
    except Exception as error:
        if app._is_conditional_write_conflict(error):
            return {"isAuthorized": False}
        raise
    return {"isAuthorized": True, "context": {
        "owner": owner, "scopes": ",".join(item["scopes"]), "integrationId": ident, "agentName": item["name"],
    }}


def agent_handler(event, _context):
    auth = event.get("requestContext", {}).get("authorizer", {}).get("lambda", {})
    owner = auth.get("owner")
    scopes = set((auth.get("scopes") or "").split(","))
    if not owner or "tasks:read" not in scopes:
        return response(403, {"error": "insufficient_scope"})
    query = event.get("queryStringParameters") or {}
    view = query.get("view", "active")
    if view not in {"active", "daily"}:
        return response(400, {"error": "invalid_view"})
    if view == "daily":
        if "cursor" in query:
            return response(400, {"error": "invalid_cursor"})
        date = app.selection_date()
        pk = f"USER#{owner}"
        selection = TABLE.get_item(Key={"PK": pk, "SK": f"DAILY#{date}"}, ConsistentRead=True).get("Item") or {}
        items = app._current_daily_items(selection, TABLE, pk, for_agent=True)
        for item in items:
            item.setdefault("status", "COMPLETED" if item.get("completed") else "ACTIVE")
        return response(200, {"view": view, "date": date, "targetCount": selection.get("targetCount", 3),
                              "generatedAt": selection.get("generatedAt"),
                              "items": items, "nextCursor": None})
    return app.active_page(owner, query, TABLE, for_agent=True)
