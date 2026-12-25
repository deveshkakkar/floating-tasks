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
