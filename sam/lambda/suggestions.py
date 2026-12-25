"""Agent proposals stay outside the task list until an owner accepts them."""
import hashlib
import json
import re

import app
from integrations import response

TABLE = app.TABLE


def _title(value):
    if not isinstance(value, str) or not value.strip() or len(value) > app.MAX_TITLE_LENGTH:
        raise ValueError("invalid title")
    value.encode("utf-8")
    return value.strip()


def submit(event, _context):
    auth = event.get("requestContext", {}).get("authorizer", {}).get("lambda", {})
    owner = auth.get("owner")
    agent = auth.get("integrationId")
    if not owner or not agent or "suggestions:write" not in auth.get("scopes", "").split(","):
        return response(403, {"error": "insufficient_scope"})
    headers = {key.lower(): value for key, value in (event.get("headers") or {}).items()}
    key = headers.get("idempotency-key")
    if not isinstance(key, str) or not re.fullmatch(r"[!-~]{1,128}", key):
        return response(400, {"error": "invalid_idempotency_key"})
    try:
        body = app.parse_json_object(event)
        title = _title(body.get("title"))
        rationale = body.get("rationale", "")
        if not isinstance(rationale, str) or len(rationale) > 500 or body.keys() - {"title", "rationale"}:
            raise ValueError("invalid suggestion")
        rationale.encode("utf-8")
    except (ValueError, TypeError):
        return response(400, {"error": "invalid_suggestion"})

    identifier = hashlib.sha256(f"{agent}:{key}".encode()).hexdigest()
    digest = hashlib.sha256(json.dumps([title, rationale]).encode()).hexdigest()
    db_key = {"PK": f"USER#{owner}", "SK": f"SUGGESTION#{identifier}"}
    item = dict(db_key, id=identifier, agent=auth["agentName"], integrationId=agent,
                status="PENDING", title=title, rationale=rationale, digest=digest, createdAt=app.now_iso())
    try:
        TABLE.put_item(Item=item, ConditionExpression="attribute_not_exists(PK)")
    except Exception as error:
        if not app._is_conditional_write_conflict(error):
            raise
        existing = TABLE.get_item(Key=db_key, ConsistentRead=True).get("Item", {})
        if existing.get("digest") != digest:
            return response(409, {"error": "idempotency_key_reused"})
    return response(201, {"id": identifier})


def _pending(pk):
    query = {
        "KeyConditionExpression": "PK = :pk AND begins_with(SK, :prefix)",
        "FilterExpression": "#status = :pending",
        "ExpressionAttributeNames": {"#status": "status"},
        "ExpressionAttributeValues": {":pk": pk, ":prefix": "SUGGESTION#", ":pending": "PENDING"},
        "ConsistentRead": True,
    }
    items = []
    while True:
        page = TABLE.query(**query)
        for item in page.get("Items", []):
            items.append({key: item[key] for key in ("id", "title", "agent", "rationale", "createdAt")})
        if not page.get("LastEvaluatedKey"):
            break
        query["ExclusiveStartKey"] = page["LastEvaluatedKey"]
    return sorted(items, key=lambda row: row["createdAt"])


def _decide(item, action, title):
    now = app.now_iso()
    # Use the resource client's native Python value conversion, including nested transaction items.
    update = {
        "TableName": TABLE.name,
        "Key": {"PK": item["PK"], "SK": item["SK"]},
        "ConditionExpression": "#status = :pending",
        "UpdateExpression": "SET #status = :decision, decidedAt = :now, decisionTitle = :title",
        "ExpressionAttributeNames": {"#status": "status"},
        "ExpressionAttributeValues": {":pending": "PENDING", ":decision": action, ":now": now, ":title": title},
    }
    writes = [{"Update": update}]
    if action == "ACCEPTED":
        task = {
            "PK": item["PK"], "SK": "REMINDER#ai:" + item["id"], "entityType": "REMINDER",
            "text": title, "source": "AI", "status": "ACTIVE", "createdAt": now, "modifiedAt": now,
            "priority": 0, "schemaVersion": 1, "integrationId": item["integrationId"],
        }
        writes.append({"Put": {"TableName": TABLE.name, "Item": task,
                               "ConditionExpression": "attribute_not_exists(PK)"}})
    TABLE.meta.client.transact_write_items(TransactItems=writes)


def review(event, _context):
    owner = app.user_id_from_event(event)
    if not owner:
        return response(401, {"error": "unauthorized"})
    pk = f"USER#{owner}"
    method = event.get("requestContext", {}).get("http", {}).get("method")
    if method == "GET":
        return response(200, {"items": _pending(pk)})
    if method != "POST":
        return response(405, {"error": "method_not_allowed"})
    try:
        body = app.parse_json_object(event)
        identifier = body["id"]
        if not re.fullmatch(r"[0-9a-f]{64}", identifier):
            raise ValueError("invalid id")
        action = {"accept": "ACCEPTED", "dismiss": "DISMISSED"}[body["action"]]
        key = {"PK": pk, "SK": "SUGGESTION#" + identifier}
        item = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
        if not item:
            return response(404, {"error": "not_found"})
        title = _title(body.get("title", item["title"])) if action == "ACCEPTED" else ""
    except (KeyError, ValueError, TypeError):
        return response(400, {"error": "invalid_decision"})
    if item["status"] == "PENDING":
        try:
            _decide(item, action, title)
        except Exception as error:
            if getattr(error, "response", {}).get("Error", {}).get("Code") != "TransactionCanceledException":
                raise
            item = TABLE.get_item(Key=key, ConsistentRead=True).get("Item", {})
            if item.get("status") == "PENDING":
                return response(503, {"error": "retry_decision"})
        else:
            return response(200, {"status": action})
    if item.get("status") == action and item.get("decisionTitle") == title:
        return response(200, {"status": action})
    return response(409, {"error": "already_decided"})
