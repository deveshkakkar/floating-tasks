"""Owner-scoped, read-only account export pages.

This endpoint is intentionally a bounded JSON feed. It does not include S3
history, sync state, credentials, hashes, or deleted tombstone records.
"""
import base64
import json

import app

TABLE = app.TABLE
PAGE_SIZE = 500
MAX_BODY_BYTES = 2 * 1024 * 1024


def response(status, body):
    result = app.response(status, body)
    result["headers"]["cache-control"] = "private, no-store"
    return result


def _decode_cursor(value, owner):
    if not isinstance(value, str) or not value or len(value) > 4096:
        return None
    try:
        padded = value + "=" * (-len(value) % 4)
        key = json.loads(base64.b64decode(padded, altchars=b"-_", validate=True))
    except (ValueError, TypeError, RecursionError):
        return None
    if not isinstance(key, dict) or set(key) != {"PK", "SK"}:
        return None
    if key.get("PK") != f"USER#{owner}" or not isinstance(key.get("SK"), str):
        return None
    try:
        return key if 0 < len(key["SK"].encode()) <= 1024 else None
    except UnicodeError:
        return None


def _task(item):
    status = item.get("status")
    if status not in {"ACTIVE", "COMPLETED", "DELETED"} or not isinstance(item.get("text"), str):
        return None
    return {
        "type": "task",
        "id": item["SK"].removeprefix("REMINDER#"),
        "title": item["text"],
        "status": "archived" if status == "DELETED" else status,
        "source": item.get("source"),
        "priority": int(item.get("priority", 0)),
        "createdAt": item.get("createdAt"),
        "modifiedAt": item.get("modifiedAt"),
        "dueAt": item.get("dueAt"),
        "snoozedUntil": item.get("snoozedUntil"),
        "completedAt": item.get("completedAt"),
        "recurrence": {k: item["recurrence"][k] for k in ("frequency", "interval", "unit", "alwaysInclude")
                       if k in item["recurrence"]} if item.get("recurrence") else None,
    }


def _daily(item):
    items = []
    for slot in item.get("items", []):
        if not isinstance(slot, dict) or not isinstance(slot.get("externalId"), str):
            continue
        items.append({
            "slot": slot.get("slot"),
            "externalId": slot["externalId"],
            "title": slot.get("text"),
            "priority": int(slot.get("priority", 0)),
            "source": slot.get("source"),
            "completed": slot.get("completed"),
            "reason": slot.get("reason"),
        })
    return {
        "type": "dailySelection",
        "id": item.get("selectionDate", item["SK"].removeprefix("DAILY#")),
        "date": item.get("selectionDate"),
        "generatedAt": item.get("generatedAt"),
        "timeZone": item.get("timeZone"),
        "items": items,
    }


def _suggestion(item):
    status = item.get("status")
    if status not in {"PENDING", "ACCEPTED", "DISMISSED"}:
        return None
    result = {
        "type": "suggestion",
        "id": item.get("id", item["SK"].removeprefix("SUGGESTION#")),
        "status": status,
        "title": item.get("title"),
        "rationale": item.get("rationale", ""),
        "agent": item.get("agent"),
        "createdAt": item.get("createdAt"),
        "decidedAt": item.get("decidedAt"),
    }
    if item.get("picks") is not None:
        result["picks"] = [
            {key: pick.get(key) for key in ("slot", "externalId", "text", "reason")}
            for pick in item["picks"] if isinstance(pick, dict)
        ]
        result["date"] = item.get("date")
    return result


def _integration(item):
    if item.get("entityType") != "INTEGRATION" or "id" not in item:
        return None
    return {
        "type": "integration",
        "id": item["id"],
        "name": item.get("name"),
        "scopes": item.get("scopes", []),
        "status": item.get("status"),
        "createdAt": item.get("createdAt"),
        "lastUsedAt": item.get("lastUsedAt"),
        "revokedAt": item.get("revokedAt"),
        "expiresAt": item.get("expiresAtIso"),
    }


def _safe_record(item):
    sk = item.get("SK", "")
    if sk == "PREFERENCES#DAILY":
        return {"type": "preferences", "id": "daily", "targetCount": item.get("targetCount", 3)}
    if sk.startswith("REMINDER#"):
        return _task(item)
    if sk.startswith("DAILY#"):
        return _daily(item)
    if sk.startswith("SUGGESTION#"):
        return _suggestion(item)
    if sk.startswith("WORK#") and item.get("entityType") == "WORK":
        return {"type": "agentWork", **{k: item[k] for k in (
            "id", "kind", "integrationId", "status", "title", "createdAt", "externalId", "modifiedAt",
            "autoComplete", "result", "source", "full", "reportedAt", "validUntil") if k in item}}
    if sk.startswith("AGENT_CHANGE#"):
        return {"type": "agentChange", "integrationId": item.get("integrationId"),
                "action": item.get("action"), "createdAt": item.get("createdAt")}
    if sk.startswith("INTEGRATION#"):
        return _integration(item)
    return None


def export_handler(event, _context):
    owner = app.user_id_from_event(event)
    if not owner:
        return response(401, {"error": "unauthorized"})
    query = event.get("queryStringParameters") or {}
    cursor = _decode_cursor(query.get("cursor"), owner) if "cursor" in query else None
    if "cursor" in query and cursor is None:
        return response(400, {"error": "invalid_cursor"})
    request = {"Limit": PAGE_SIZE, "ConsistentRead": True,
               "KeyConditionExpression": app.Key("PK").eq(f"USER#{owner}")}
    if cursor:
        request["ExclusiveStartKey"] = cursor
    page = TABLE.query(**request)
    records = []
    sort_keys = []
    for item in page.get("Items", []):
        if item.get("PK") != f"USER#{owner}":
            continue
        safe = _safe_record(item)
        if safe is not None:
            records.append(safe)
            sort_keys.append(item["SK"])

    next_key = page.get("LastEvaluatedKey")
    while True:
        result = response(200, {
            "items": records,
            "nextCursor": app.encode_cursor(next_key, ensure_ascii=False),
        })
        # Escaping and nested projections can expand a single DynamoDB page.
        if len(result["body"].encode("utf-8")) <= MAX_BODY_BYTES:
            return result
        if len(records) <= 1:
            return response(502, {"error": "export_item_too_large"})
        # Export IDs need not match sort keys. Resume after the last emitted row.
        records = records[:len(records) // 2]
        next_key = {"PK": f"USER#{owner}", "SK": sort_keys[len(records) - 1]}
