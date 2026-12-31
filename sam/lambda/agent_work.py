"""Explicit, revocable, single-result work orders. No outbound execution."""
import re
import time
import uuid

import app
from integrations import response

TABLE = app.TABLE
WORK_SCOPES = {"research": "work:research", "outcome": "work:outcome"}


def _key(owner, kind, ident):
    return {"PK": f"USER#{owner}", "SK": f"{kind}#{ident}"}


def _read(key):
    return TABLE.get_item(Key=key, ConsistentRead=True).get("Item")


def _active(owner, integration, scope):
    row = _read(_key(owner, "INTEGRATION", integration))
    return (row and row.get("status") == "ACTIVE" and row.get("expiresAt", 0) > time.time()
            and row.get("scopes") == [scope])


def _list(event, owner, agent=None, scope=None):
    query = {"KeyConditionExpression": "PK = :pk AND begins_with(SK, :prefix)",
             "ExpressionAttributeValues": {":pk": f"USER#{owner}", ":prefix": "WORK#"},
             "ConsistentRead": True, "Limit": 25}
    cursor = (event.get("queryStringParameters") or {}).get("cursor")
    if cursor:
        query["ExclusiveStartKey"] = _key(owner, "WORK", str(uuid.UUID(cursor)))
    page = TABLE.query(**query)
    items = []
    for row in page.get("Items", []):
        if row.get("PK") != f"USER#{owner}" or row.get("entityType") != "WORK":
            continue
        if agent and (row["integrationId"] != agent or row["status"] != "APPROVED"
                      or WORK_SCOPES[row["kind"]] != scope or row["validUntil"] <= time.time()):
            continue
        items.append({k: v for k, v in row.items() if k not in ("PK", "SK", "entityType", "sourceRevision")})
    last = page.get("LastEvaluatedKey")
    return response(200, {"items": items, "nextCursor": last["SK"][5:] if last else None})


def _task(owner, row):
    record = _read(_key(owner, "REMINDER", row["externalId"]))
    if (record and record.get("status") == "ACTIVE" and record.get("source") in app.MANAGED_CLOUD_SOURCES
            and not record.get("recurrence") and record.get("modifiedAt") == row["modifiedAt"]):
        return record


def _write(owner, scope, row, previous, task=None):
    # The integration may have been revoked after the authorizer ran.
    actions = [{"ConditionCheck": {
        "TableName": TABLE.name, "Key": _key(owner, "INTEGRATION", row["integrationId"]),
        "ConditionExpression": "#s = :active AND expiresAt > :now AND #scopes = :expected",
        "ExpressionAttributeNames": {"#s": "status", "#scopes": "scopes"},
        "ExpressionAttributeValues": {":active": "ACTIVE", ":now": int(time.time()), ":expected": [scope]}
    }}]
    put = {"TableName": TABLE.name, "Item": row, "ConditionExpression": "attribute_not_exists(PK)"}
    if previous:
        put.update(ConditionExpression="#s = :approved AND validUntil > :now",
                   ExpressionAttributeNames={"#s": "status"},
                   ExpressionAttributeValues={":approved": "APPROVED", ":now": int(time.time())})
    actions.append({"Put": put})
    if not previous and row["kind"] == "research":
        # Admission and creation must be atomic even if two devices approve at once.
        now = int(time.time())
        actions.append({"Update": {
            "TableName": TABLE.name,
            "Key": _key(owner, "RESEARCH_DAY", now // 86400),
            "ConditionExpression": "attribute_not_exists(#used) OR #used < :limit",
            "UpdateExpression": "SET expiresAt = :ttl ADD #used :one",
            "ExpressionAttributeNames": {"#used": "used"},
            "ExpressionAttributeValues": {":one": 1, ":limit": row["dailyLimit"], ":ttl": now + 172800}
        }})
    if task:
        check = {"TableName": TABLE.name,
                 "ConditionExpression": "#s = :active AND modifiedAt = :rev AND #src = :src AND attribute_not_exists(recurrence)",
                 "ExpressionAttributeNames": {"#s": "status", "#src": "source"},
                 "ExpressionAttributeValues": {":active": "ACTIVE", ":rev": row["modifiedAt"], ":src": task["source"]}}
        if row["status"] == "COMPLETED":
            done = dict(task, status="COMPLETED", completedAt=row["reportedAt"], modifiedAt=row["reportedAt"])
            done.pop("snoozedUntil", None)
            done.pop("expiresAt", None)
            actions.append({"Put": dict(check, Item=done)})
        else:
            actions.append({"ConditionCheck": dict(check, Key=_key(owner, "REMINDER", row["externalId"]))})
    TABLE.meta.client.transact_write_items(TransactItems=actions)
    return response(200, {"ok": True})


def _change(event, owner, agent=None, scope=None):
    body = app.parse_json_object(event)
    ident = str(uuid.UUID(body["id"]))
    key = _key(owner, "WORK", ident)
    prior = _read(key)
    if agent:
        if not prior or prior["integrationId"] != agent or WORK_SCOPES[prior["kind"]] != scope:
            return response(404, {"error": "work_not_found"})
        if body.get("action") != "report" or set(body) - {"id", "action", "source", "result", "full"}:
            raise ValueError()
        full = body.get("full", False)
        if type(full) is not bool:
            raise ValueError()
        for field, limit in (("source", 500), ("result", 4000)):
            value = body[field]
            if not isinstance(value, str) or not value.strip() or len(value) > limit:
                raise ValueError()
        report = dict(full=full, source=body["source"], result=body["result"])
        if prior["status"] in ("REPORTED", "COMPLETED", "REVIEW"):
            if all(prior.get(k) == v for k, v in report.items()):
                return response(200, {"ok": True})
            return response(409, {"error": "report_changed"})
        if prior["status"] != "APPROVED" or prior["validUntil"] <= time.time():
            return response(409, {"error": "work_unavailable"})
        task = None
        status = "REPORTED"
        if prior["kind"] == "outcome":
            task = _task(owner, prior)
            if not task:
                return response(409, {"error": "stale_task"})
            status = "COMPLETED" if full and prior["autoComplete"] else "REVIEW"
        return _write(owner, scope, dict(prior, **report, status=status, reportedAt=app.now_iso()), prior, task)

    if body.get("action") == "cancel" and set(body) == {"id", "action"}:
        if not prior or prior["status"] != "APPROVED":
            return response(409, {"error":"work_unavailable"})
        TABLE.put_item(Item=dict(prior, status="CANCELLED"), ConditionExpression="#s = :approved",
                       ExpressionAttributeNames={"#s": "status"}, ExpressionAttributeValues={":approved": "APPROVED"})
        return response(200, {"ok": True})
    if body.get("action") != "approve" or set(body) - {"action","id","kind","title","integrationId","externalId","modifiedAt","autoComplete","dailyLimit","sourceRevision"}:
        raise ValueError()
    kind, agent_id, title = body["kind"], body["integrationId"], body["title"]
    scope = WORK_SCOPES[kind]
    if not isinstance(title, str) or not title.strip() or len(title) > 500 or not isinstance(agent_id, str) or not agent_id:
        raise ValueError()
    if re.search(r"(?i)(?:\bfb_[a-f0-9]{32}_|\bbearer\s+|\b(?:password|api[_-]?key|secret|access_token)\s*[:=]|https?://[^\s]*[?@])", title):
        return response(400, {"error": "remove_sensitive_content"})
    if not _active(owner, agent_id, scope):
        return response(403, {"error":"insufficient_scope"})
    auto = body.get("autoComplete", False)
    if type(auto) is not bool or (kind == "research" and (auto or "externalId" in body or "modifiedAt" in body)):
        raise ValueError()
    fields = dict(kind=kind, integrationId=agent_id, title=title.strip(), autoComplete=auto)
    if "sourceRevision" in body:
        if kind != "research" or not re.fullmatch("[a-f0-9]{64}", body["sourceRevision"]):
            raise ValueError()
        fields["sourceRevision"] = body["sourceRevision"]
    if kind == "research":
        limit = body.get("dailyLimit", 1)
        if type(limit) is not int or not 1 <= limit <= 10:
            raise ValueError()
        fields["dailyLimit"] = limit
    if kind == "outcome":
        app.validate_identifier(body["externalId"])
        app.validate_timestamp(body["modifiedAt"], required=True)
        fields.update(externalId=body["externalId"], modifiedAt=body["modifiedAt"])
    if prior:
        if (prior["status"] != "CANCELLED" and prior.get("sourceRevision") == fields.get("sourceRevision")
                and all(prior.get(k) == v for k, v in fields.items())):
            return response(200, {"ok":True})
        return response(409, {"error":"work_changed"})
    row = dict(key, **fields, entityType="WORK", id=ident, status="APPROVED",
               createdAt=app.now_iso(), validUntil=int(time.time())+86400)
    task = _task(owner, row) if kind == "outcome" else None
    if kind == "outcome" and not task:
        return response(409, {"error":"stale_task"})
    return _write(owner, scope, row, None, task)


def _route(event, owner, agent=None, scope=None):
    try:
        method = event.get("requestContext", {}).get("http", {}).get("method")
        if method == "GET":
            return _list(event, owner, agent, scope)
        if method == "POST":
            return _change(event, owner, agent, scope)
        return response(405, {"error":"invalid_method"})
    except (ValueError, KeyError, TypeError, AttributeError):
        return response(400, {"error":"invalid_request"})
    except Exception as exc:
        if getattr(exc, "response", {}).get("Error", {}).get("Code") in ("TransactionCanceledException", "ConditionalCheckFailedException"):
            return response(409, {"error":"work_changed"})
        raise


def owner_handler(event, context):
    owner = app.user_id_from_event(event)
    if not owner:
        return response(401, {"error":"unauthorized"})
    return _route(event, owner)


def agent_handler(event, context):
    auth = event.get("requestContext", {}).get("authorizer", {}).get("lambda", {})
    owner, agent, scope = auth.get("owner"), auth.get("integrationId"), auth.get("scopes")
    if not owner or not agent or scope not in WORK_SCOPES.values() or not _active(owner, agent, scope):
        return response(403, {"error":"insufficient_scope"})
    return _route(event, owner, agent, scope)
