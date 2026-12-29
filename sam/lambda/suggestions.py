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


def _daily_proposal(owner, body):
    if set(body) != {"picks", "date"} or body["date"] != app.selection_date():
        raise ValueError("invalid day")
    picks = body["picks"]
    if not isinstance(picks, list) or not 1 <= len(picks) <= 10:
        raise ValueError("invalid selection size")
    pk = f"USER#{owner}"
    seen = set()
    slots = []
    for index, pick in enumerate(picks, 1):
        if not isinstance(pick, dict) or set(pick) != {"externalId", "reason"}:
            raise ValueError("invalid pick")
        identifier = pick["externalId"]
        app.validate_identifier(identifier)
        if identifier in seen:
            raise ValueError("duplicate pick")
        seen.add(identifier)
        reason = _title(pick["reason"])
        row = TABLE.get_item(Key={"PK": pk, "SK": "REMINDER#" + identifier}, ConsistentRead=True).get("Item")
        if not row or row.get("status") != "ACTIVE" or app._is_snoozed(row):
            raise ValueError("invalid reference")
        slots.append({"slot": index, "externalId": identifier, "text": row["text"],
                      "priority": row.get("priority", 0), "source": row.get("source"), "reason": reason})
    return slots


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
        if "picks" in body:
            if "tasks:read" not in auth["scopes"].split(","):
                return response(403, {"error": "insufficient_scope"})
            return _submit_daily(auth, key, body)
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


def _submit_daily(auth, key, body):
    owner = auth["owner"]
    identifier = hashlib.sha256(f"{auth['integrationId']}:{key}".encode()).hexdigest()
    digest = hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()
    db_key = {"PK": f"USER#{owner}", "SK": f"SUGGESTION#{identifier}"}
    existing = TABLE.get_item(Key=db_key, ConsistentRead=True).get("Item")
    if not existing:
        picks = _daily_proposal(owner, body)
        proposal = dict(db_key, id=identifier, agent=auth["agentName"], integrationId=auth["integrationId"],
                        status="PENDING", title="Proposed Today", rationale="", digest=digest,
                        createdAt=app.now_iso(), picks=picks, date=body["date"])
        try:
            TABLE.put_item(Item=proposal, ConditionExpression="attribute_not_exists(PK)")
        except Exception as error:
            if not app._is_conditional_write_conflict(error):
                raise
            existing = TABLE.get_item(Key=db_key, ConsistentRead=True).get("Item")
    if existing and existing["digest"] != digest:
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
            if "picks" in item and item["date"] != app.selection_date():
                continue
            items.append({key: item[key] for key in ("id", "title", "agent", "rationale", "createdAt", "picks", "date") if key in item})
        if not page.get("LastEvaluatedKey"):
            break
        query["ExclusiveStartKey"] = page["LastEvaluatedKey"]
    return sorted(items, key=lambda row: row["createdAt"])


def _decide(item, action, title, previous_ids=None):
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
    if action == "ACCEPTED" and "picks" in item:
        if item["date"] != app.selection_date():
            raise ValueError("expired proposal")
        key = {"PK": item["PK"], "SK": "DAILY#" + item["date"]}
        current = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
        visible = app._current_daily_items(current, TABLE, item["PK"]) if current else []
        if not current or [s["externalId"] for s in visible] != previous_ids:
            raise ValueError("today changed")
        proposed = {pick["externalId"] for pick in item["picks"]}
        pinned = {s["externalId"] for s in visible if s.get("pinned")}
        if len(proposed) > max(current.get("targetCount", 3), len(pinned)) or not pinned.issubset(proposed):
            raise ValueError("proposal conflicts with daily preferences")
        for pick in item["picks"]:
            key = {"PK": item["PK"], "SK": "REMINDER#" + pick["externalId"]}
            row = TABLE.get_item(Key=key, ConsistentRead=True).get("Item") or {}
            if app._is_snoozed(row):
                raise ValueError("task snoozed")
            snooze_guard = "snoozedUntil = :until" if "snoozedUntil" in row else "attribute_not_exists(snoozedUntil)"
            values = {":active": "ACTIVE", ":text": pick["text"]}
            if "snoozedUntil" in row:
                values[":until"] = row["snoozedUntil"]
            writes.append({"ConditionCheck": {
                "TableName": TABLE.name, "Key": key,
                "ConditionExpression": "#s = :active AND #t = :text AND " + snooze_guard,
                "ExpressionAttributeNames": {"#s": "status", "#t": "text"},
                "ExpressionAttributeValues": values,
            }})
        writes.append({"Put": {"TableName": TABLE.name, "Item": dict(current, items=item["picks"], generatedAt=now),
                               "ConditionExpression": "generatedAt = :before",
                               "ExpressionAttributeValues": {":before": current["generatedAt"]}}})
    elif action == "ACCEPTED":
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
            _decide(item, action, title, body.get("previousIds"))
        except ValueError:
            return response(409, {"error": "proposal_stale"})
        except Exception as error:
            if getattr(error, "response", {}).get("Error", {}).get("Code") != "TransactionCanceledException":
                raise
            item = TABLE.get_item(Key=key, ConsistentRead=True).get("Item", {})
            if item.get("status") == "PENDING":
                if "picks" in item:
                    return response(409, {"error": "proposal_stale"})
                return response(503, {"error": "retry_decision"})
        else:
            return response(200, {"status": action})
    if item.get("status") == action and item.get("decisionTitle") == title:
        return response(200, {"status": action})
    return response(409, {"error": "already_decided"})
