"""Opt-in cloud task changes. A committed receipt is also the retry record."""
import hashlib
import json
import re

import app
from integrations import response

TABLE = app.TABLE
SCOPES = {"edit": "tasks:edit", "complete": "tasks:complete"}
EDIT_FIELDS = {"text", "dueAt", "priority"}


def _digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def _receipt(key, digest):
    row = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
    if not row:
        return None
    if row.get("digest") != digest:
        return response(409, {"error": "idempotency_key_reused"})
    return response(200, {"ok": True, "modifiedAt": row["createdAt"]})


def handler(event, _context):
    auth = event.get("requestContext", {}).get("authorizer", {}).get("lambda", {})
    owner, agent = auth.get("owner"), auth.get("integrationId")
    if not owner or not agent:
        return response(403, {"error": "insufficient_scope"})
    try:
        body = app.parse_json_object(event)
        scope = SCOPES.get(body.get("action"))
        if not scope or scope not in auth.get("scopes", "").split(","):
            return response(403, {"error": "insufficient_scope"})
        key = app._header(event, "idempotency-key")
        if not isinstance(key, str) or not re.fullmatch(r"[!-~]{1,128}", key):
            return response(400, {"error": "invalid_idempotency_key"})
        identifier = body["externalId"]
        app.validate_identifier(identifier)
        app.validate_timestamp(body["modifiedAt"], required=True)
        fields = set(body) - {"externalId", "modifiedAt", "action"}
        if fields - EDIT_FIELDS or bool(fields) != (body["action"] == "edit"):
            raise ValueError()
        if "text" in fields:
            if not isinstance(body["text"], str) or not body["text"].strip() or len(body["text"]) > app.MAX_TITLE_LENGTH:
                raise ValueError()
            body["text"] = body["text"].strip()
        if "priority" in fields and (type(body["priority"]) is not int or not 0 <= body["priority"] <= 9):
            raise ValueError()
        app.validate_timestamp(body.get("dueAt"))
        digest = _digest(json.dumps(body, sort_keys=True, ensure_ascii=False))
    except (KeyError, ValueError, TypeError, UnicodeError):
        return response(400, {"error": "invalid_request"})

    pk = "USER#" + owner
    receipt = {"PK": pk, "SK": "AGENT_CHANGE#" + _digest(agent + ":" + key)}
    previous = _receipt(receipt, digest)
    if previous:
        return previous
    task_key = {"PK": pk, "SK": "REMINDER#" + identifier}
    task = TABLE.get_item(Key=task_key, ConsistentRead=True).get("Item") or {}
    if (task.get("status") != "ACTIVE" or not app._is_managed_cloud_record(task)
            or task.get("recurrence") or task.get("modifiedAt") != body["modifiedAt"]):
        return _receipt(receipt, digest) or response(409, {"error": "task_unavailable"})

    now = app.now_iso()
    updated = dict(task, modifiedAt=now)
    updated.pop("expiresAt", None)
    if body["action"] == "complete":
        updated.update(status="COMPLETED", completedAt=now)
        updated.pop("snoozedUntil", None)
    else:
        updated.update({field: body[field] for field in fields})
    audit = dict(receipt, entityType="AGENT_CHANGE", action=body["action"], integrationId=agent,
                 taskDigest=_digest(identifier), digest=digest, createdAt=now)
    try:
        TABLE.meta.client.transact_write_items(TransactItems=[
            {"ConditionCheck": {
                "TableName": TABLE.name, "Key": {"PK": pk, "SK": "INTEGRATION#" + agent},
                "ConditionExpression": "#state = :active AND expiresAt > :now AND contains(#scopes, :scope)",
                "ExpressionAttributeNames": {"#state": "status", "#scopes": "scopes"},
                "ExpressionAttributeValues": {":active": "ACTIVE", ":now": app.epoch_seconds(now), ":scope": scope},
            }},
            {"Put": {
                "TableName": TABLE.name, "Item": updated,
                "ConditionExpression": "#state = :active AND #src = :source AND modifiedAt = :old AND attribute_not_exists(recurrence)",
                "ExpressionAttributeNames": {"#state": "status", "#src": "source"},
                "ExpressionAttributeValues": {":active": "ACTIVE", ":source": task["source"], ":old": body["modifiedAt"]},
            }},
            {"Put": {"TableName": TABLE.name, "Item": audit, "ConditionExpression": "attribute_not_exists(PK)"}},
        ])
    except Exception as error:
        if getattr(error, "response", {}).get("Error", {}).get("Code") != "TransactionCanceledException":
            raise
        return _receipt(receipt, digest) or response(409, {"error": "change_rejected"})
    return response(200, {"ok": True, "modifiedAt": now})
