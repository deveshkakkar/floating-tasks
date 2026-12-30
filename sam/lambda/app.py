import base64
import hashlib
import hmac
import json
import os
import random
import re
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from functools import cache
from urllib.parse import quote
from zoneinfo import ZoneInfo

try:
    import boto3
    from boto3.dynamodb.types import TypeSerializer
    from botocore.config import Config
    from botocore.exceptions import ConnectTimeoutError, ReadTimeoutError
    from boto3.dynamodb.conditions import Attr, Key
except ModuleNotFoundError:  # Local pure-function tests do not require the AWS SDK.
    boto3 = None
    Attr = Key = None
    SYNC_SOCKET_TIMEOUTS = ()
else:
    SYNC_SOCKET_TIMEOUTS = (ConnectTimeoutError, ReadTimeoutError)


SYNC_WORKERS = 8
MIN_PARALLEL_WRITES = 16
SYNC_CLEANUP_RESERVE_MS = 1000
MAX_ITEMS = 500
MAX_CAPTURE_ITEMS = 50
MAX_ACTIVE_PAGE_SIZE = 50
MAX_COMPLETED_PAGE_SIZE = 50
COMPLETED_QUERY_LIMIT = 500
MAX_TITLE_LENGTH = 500
MAX_IDENTIFIER_BYTES = 900
MAX_BODY_BYTES = 512 * 1024
ACTIVE_TTL_SECONDS = 30 * 24 * 60 * 60
DELETED_TTL_SECONDS = 24 * 60 * 60
DAILY_SELECTION_TTL_SECONDS = 2 * 24 * 60 * 60
PHOTON_TIMESTAMP_TOLERANCE_SECONDS = 5 * 60
DEFAULT_SELECTION_TIME_ZONE = "America/Los_Angeles"
TABLE = boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"]) if boto3 else None
S3 = boto3.client("s3") if boto3 else None
HISTORY_BUCKET_NAME = os.environ.get("HISTORY_BUCKET_NAME")


def response(status_code, body):
    return {
        "statusCode": status_code,
        "headers": {"content-type": "application/json"},
        "body": json.dumps(body, default=json_default),
    }


def json_default(value):
    if isinstance(value, Decimal):
        return int(value) if value == value.to_integral_value() else float(value)
    raise TypeError(f"Object of type {type(value).__name__} is not JSON serializable")


def now_iso():
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def epoch_seconds(instant):
    return int(datetime.fromisoformat(instant.replace("Z", "+00:00")).timestamp())


def user_id_from_event(event):
    claims = event.get("requestContext", {}).get("authorizer", {}).get("jwt", {}).get("claims", {})
    return claims.get("sub")


def request_body_bytes(event):
    raw_body = event.get("body")
    if raw_body is None:
        raw_body = ""
    if not isinstance(raw_body, str):
        raise ValueError("request body must be a string")
    if event.get("isBase64Encoded"):
        if len(raw_body) > 4 * ((MAX_BODY_BYTES + 2) // 3):
            raise ValueError("request body is too large")
        body = base64.b64decode(raw_body, validate=True)
    else:
        body = raw_body.encode("utf-8")
    if len(body) > MAX_BODY_BYTES:
        raise ValueError("request body is too large")
    return body


def parse_json_object(event):
    def reject_constant(_value):
        raise ValueError("non-finite JSON number")

    try:
        payload = json.loads(request_body_bytes(event).decode("utf-8"), parse_constant=reject_constant)
    except RecursionError as error:
        raise ValueError("request body is too deeply nested") from error
    if not isinstance(payload, dict):
        raise ValueError("request body must be an object")
    return payload


def validate_identifier(value):
    # Reserve space for the longest reminder-key prefix within DynamoDB's key limit.
    if not isinstance(value, str) or not value.strip() or len(value.encode("utf-8")) > MAX_IDENTIFIER_BYTES:
        raise ValueError("invalid identifier")


def validate_timestamp(value, required=False):
    if value is None and not required:
        return
    if not isinstance(value, str) or not re.fullmatch(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})", value
    ):
        raise ValueError("invalid timestamp")
    datetime.fromisoformat(value.replace("Z", "+00:00"))


def validate_reminder_fields(item):
    if not isinstance(item, dict):
        raise ValueError("invalid reminder")
    validate_identifier(item.get("externalId"))
    text = item.get("text")
    if not isinstance(text, str) or not text.strip() or len(text) > MAX_TITLE_LENGTH:
        raise ValueError("invalid reminder text")
    text.encode("utf-8")
    if not isinstance(item.get("completed"), bool):
        raise ValueError("invalid completion state")
    priority = item.get("priority", 0)
    if type(priority) is not int or not 0 <= priority <= 9:
        raise ValueError("invalid priority")
    for field in ("createdAt", "modifiedAt", "dueAt"):
        validate_timestamp(item.get(field))


def active_reminder_items(records):
    items = []
    for record in records:
        if not (
            record.get("status") == "ACTIVE"
            and isinstance(record.get("text"), str)
            and record["text"].strip()
        ):
            continue
        item = {
            "externalId": record["SK"].removeprefix("REMINDER#"),
            "text": record["text"],
            "completed": False,
            "createdAt": record.get("createdAt"),
            "modifiedAt": record.get("modifiedAt"),
            "dueAt": record.get("dueAt"),
            "priority": int(record.get("priority", 0)),
        }
        if record.get("recurrence"):
            item["recurrence"] = record["recurrence"]
            item["pinned"] = bool(record["recurrence"].get("alwaysInclude"))
            if record.get("dueAt"):
                try:
                    item["eligibleToday"] = selection_date(datetime.fromisoformat(record["dueAt"].replace("Z", "+00:00"))) <= selection_date()
                except (TypeError, ValueError, AttributeError):
                    item["eligibleToday"] = True
        if record.get("snoozedUntil") is not None:
            item["snoozedUntil"] = record["snoozedUntil"]
        if record.get("source") is not None:
            item["source"] = record["source"]
        items.append(item)
    return items


def deleted_reminder_items(records):
    return [
        {
            "externalId": record["SK"].removeprefix("REMINDER#"),
            "text": record["text"],
            "completed": False,
            "createdAt": record.get("createdAt"),
            "modifiedAt": record.get("modifiedAt"),
            "dueAt": record.get("dueAt"),
            "priority": int(record.get("priority", 0)),
            "source": record.get("source"),
        }
        for record in records
        if record.get("status") == "DELETED"
        and isinstance(record.get("text"), str)
        and record["text"].strip()
    ]


MANAGED_CLOUD_SOURCES = {"SHARE_EXTENSION", "PHOTON", "AI"}
FREQUENCIES = {"daily", "weekly", "custom"}


def validate_rule(value):
    if value is None:
        return None
    if not isinstance(value, dict):
        raise ValueError("invalid rule")
    frequency = value.get("frequency")
    interval = value.get("interval", 1)
    if frequency not in FREQUENCIES or type(interval) is not int or not 1 <= interval <= 365:
        raise ValueError("invalid frequency or interval")
    rule = {"frequency": frequency, "interval": interval}
    if frequency == "custom":
        if value.get("unit") not in {"days", "weeks"}:
            raise ValueError("invalid unit")
        rule["unit"] = value["unit"]
    if type(value.get("alwaysInclude", False)) is not bool:
        raise ValueError("invalid pin")
    if (frequency != "daily" or interval != 1) and value.get("alwaysInclude"):
        raise ValueError("alwaysInclude requires a daily recurrence")
    if frequency == "daily":
        rule["alwaysInclude"] = bool(value.get("alwaysInclude", False))
    return rule


def next_due(previous, rule, completed_at):
    zone = ZoneInfo(os.environ.get("SELECTION_TIME_ZONE", DEFAULT_SELECTION_TIME_ZONE))
    completed = datetime.fromisoformat(completed_at.replace("Z", "+00:00")).astimezone(zone)
    anchor = datetime.fromisoformat((previous or completed_at).replace("Z", "+00:00")).astimezone(zone)
    weeks = rule["frequency"] == "weekly" or rule.get("unit") == "weeks"
    days = int(rule["interval"]) * (7 if weeks else 1)
    # Skip missed occurrences and preserve local wall time across DST.
    periods = max(1, (completed.date() - anchor.date()).days // days + 1)
    return (anchor + timedelta(days=days * periods)).astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _is_managed_cloud_record(record):
    return record.get("source") in MANAGED_CLOUD_SOURCES


def _is_snoozed(record, at=None):
    until = record.get("snoozedUntil")
    if not until:
        return False
    try:
        return _when(until) > (at or datetime.now(timezone.utc))
    except (TypeError, ValueError):
        return False


def _save_cloud_change(existing, updated, extra_writes=None):
    values = {":state": existing["status"], ":source": existing["source"]}
    guard = "attribute_not_exists(modifiedAt)"
    if "modifiedAt" in existing:
        guard = "modifiedAt = :previous"
        values[":previous"] = existing["modifiedAt"]
    put = dict(Item=updated, ConditionExpression="#status = :state AND #source = :source AND " + guard,
               ExpressionAttributeNames={"#status": "status", "#source": "source"},
               ExpressionAttributeValues=values)
    if extra_writes:
        TABLE.meta.client.transact_write_items(TransactItems=[
            {"Put": {"TableName": TABLE.name, **put}}, *extra_writes])
    else:
        TABLE.put_item(**put)


def _pinned(row):
    return bool((row.get("recurrence") or {}).get("alwaysInclude"))


def _day_write(current, updated):
    return {"Put": {"TableName": TABLE.name, "Item": updated,
                    "ConditionExpression": "generatedAt = :previous",
                    "ExpressionAttributeValues": {":previous": current["generatedAt"]}}}


def _tomorrow():
    return (datetime.fromisoformat(selection_date()).date() + timedelta(days=1)).isoformat()


def _reservation_writes(pk, *, changed=None, target=None):
    """Include existing reservations in the same transaction as a pin/target change."""
    writes = []
    rows = _query_all_reminders(TABLE, pk, consistent=True)
    if changed:
        rows = [row for row in rows if row["SK"] != changed["SK"]] + [changed]
        if sum(row.get("status") == "ACTIVE" and _pinned(row) for row in rows) > 10:
            raise ValueError("pin limit")
    for date in ([selection_date(), _tomorrow()] if changed else [_tomorrow()]):
        current = TABLE.get_item(Key={"PK": pk, "SK": "DAILY#" + date}, ConsistentRead=True).get("Item")
        if not current:
            continue
        count = int(target or current.get("targetCount", 3))
        choices = daily_selection_items(pk[5:], date, rows, _query_recent_daily_selections(TABLE, pk, date), count)
        if changed and date == selection_date():
            # Preserve explicit choices and checked rows when adding a pin today.
            identifier = changed["SK"].removeprefix("REMINDER#")
            pins = [row for row in choices if row.get("pinned")]
            pin_ids = {row["externalId"] for row in pins}
            keep = []
            for slot in _current_daily_items(current, TABLE, pk):
                if slot["externalId"] in pin_ids:
                    continue
                if slot["externalId"] == identifier:
                    slot.pop("pinned", None)
                keep.append(slot)
            ordered = pins + [s for s in keep if s.get("pinned")] + [s for s in keep if not s.get("pinned")]
            required = sum(bool(slot.get("pinned")) for slot in ordered)
            if required > 10:
                raise ValueError("pin limit")
            choices = ordered[:max(count, required, len(current["items"]))]
            for index, slot in enumerate(choices, 1):
                slot["slot"] = index
        writes.append(_day_write(current, dict(current, items=choices, targetCount=count, generatedAt=now_iso())))
    return writes



def manage_handler(event, _context):
    """Edit, archive, restore, or explicitly delete a cloud-managed task."""
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})
    try:
        payload = parse_json_object(event)
        external_id = payload.get("externalId")
        action = payload.get("action")
        validate_identifier(external_id)
        if action not in {"edit", "archive", "restore", "delete", "recurrence", "snooze", "resume", "undo"}:
            raise ValueError("invalid action")
        if action == "delete" and payload.get("confirm") != "DELETE":
            return response(400, {"error": "delete_confirmation_required"})
        if action == "recurrence":
            recurrence = validate_rule(payload.get("recurrence"))
            if recurrence is None and payload.get("stop") is not True:
                raise ValueError("recurrence or stop required")
        if action == "snooze":
            validate_timestamp(payload.get("snoozedUntil"), required=True)
            if _when(payload["snoozedUntil"]) <= datetime.now(timezone.utc):
                raise ValueError("snooze must be in the future")
        if action == "edit":
            validate_timestamp(payload.get("dueAt"))
            if "priority" in payload and (type(payload["priority"]) is not int or not 0 <= payload["priority"] <= 9):
                raise ValueError("invalid priority")
            if not isinstance(payload.get("text"), str) or not payload["text"].strip():
                raise ValueError("invalid text")
            if len(payload["text"]) > MAX_TITLE_LENGTH:
                raise ValueError("text too long")
            payload["text"].encode("utf-8")
    except (ValueError, TypeError, json.JSONDecodeError, UnicodeDecodeError):
        return response(400, {"error": "invalid_request"})

    key = {"PK": f"USER#{user_id}", "SK": f"REMINDER#{external_id}"}
    existing = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
    if not existing:
        return response(404, {"error": "reminder_not_found"})
    if not _is_managed_cloud_record(existing):
        return response(409, {"error": "apple_reminder_requires_reminders"})

    if action == "undo":
        if (existing.get("status") != "COMPLETED" or existing.get("recurrence") or existing.get("nextOccurrence")
                or not existing.get("modifiedAt") or payload.get("revision") != existing["modifiedAt"]):
            return response(409, {"error": "undo_unavailable"})
    elif action in {"snooze", "resume"}:
        if existing.get("status") != "ACTIVE":
            return response(409, {"error": "task_unavailable"})
    elif existing.get("status") not in {"ACTIVE", "DELETED"}:
        return response(409, {"error": "task_unavailable"})
    if action not in {"delete", "snooze", "resume", "undo"} and (action == "restore") != (existing["status"] == "DELETED"):
        return response(409, {"error": "reminder_changed"})

    updated = dict(existing, modifiedAt=now_iso())
    updated.pop("expiresAt", None)
    if action == "snooze":
        updated["snoozedUntil"] = payload["snoozedUntil"]
    elif action == "resume":
        updated.pop("snoozedUntil", None)
    elif action == "undo":
        updated["status"] = "ACTIVE"
        updated.pop("completedAt", None)
    elif action == "recurrence":
        if payload.get("stop") is True:
            updated.pop("recurrence", None)
        else:
            updated["recurrence"] = recurrence
            updated["dueAt"] = existing.get("dueAt") or updated["modifiedAt"]
    elif action == "delete":
        # Keep only the key and deletion marker so replaying a capture cannot bring it back.
        updated = dict(key, status="REMOVED", modifiedAt=updated["modifiedAt"])
    elif action == "edit":
        updated["text"] = payload["text"].strip()
        for field in ("dueAt", "priority"):
            if field in payload:
                updated[field] = payload[field]
    elif action == "archive":
        updated["status"] = "DELETED"
        updated["archivedAt"] = updated["modifiedAt"]
    else:
        updated["status"] = "ACTIVE"
        updated.pop("archivedAt", None)
    try:
        refresh = action != "snooze" and (_pinned(existing) or _pinned(updated))
        writes = _reservation_writes(key["PK"], changed=updated) if refresh else []
        _save_cloud_change(existing, updated, writes)
    except ValueError:
        return response(409, {"error": "pin_limit"})
    except Exception as error:
        if _is_conditional_write_conflict(error) or getattr(error, "response", {}).get("Error", {}).get("Code") == "TransactionCanceledException":
            return response(409, {"error": "reminder_changed"})
        raise
    return response(200, {"ok": True, "action": action, "externalId": external_id, "status": updated["status"]})


def selection_date(now=None, time_zone=None):
    current = now or datetime.now(timezone.utc)
    zone = ZoneInfo(time_zone or os.environ.get("SELECTION_TIME_ZONE", DEFAULT_SELECTION_TIME_ZONE))
    return current.astimezone(zone).date().isoformat()


def daily_selection_items(user_id, date_key, reminders, recent_selections=(), target_count=3, *, delivery=None):
    candidates = [item for item in active_reminder_items(reminders) if not _is_snoozed(item, delivery)]
    candidates.sort(key=lambda item: item["externalId"])
    current_date = datetime.strptime(date_key, "%Y-%m-%d").date()
    last_seen = {}
    deferred = {}
    for selection in recent_selections:
        age = (current_date - datetime.strptime(selection["selectionDate"], "%Y-%m-%d").date()).days
        if not 1 <= age <= 7:
            continue
        for slot in selection.get("items", []):
            key = slot["externalId"]
            last_seen[key] = min(age, last_seen.get(key, age))
        for key in set(selection.get("deferredIds", [])):
            deferred[key] = deferred.get(key, 0) + 1

    # Keep the existing two-day cooldown when possible. A deadline overrides it.
    rng = random.Random(f"{user_id}:{date_key}:daily-selection-v2")
    recurring = {row["SK"].removeprefix("REMINDER#") for row in reminders if row.get("recurrence")}
    ranked = []
    pinned = []
    for task in candidates:
        key = task["externalId"]
        due = None
        if task.get("dueAt"):
            try:
                due = selection_date(datetime.fromisoformat(task["dueAt"].replace("Z", "+00:00")))
            except (ValueError, TypeError, AttributeError):
                pass
        if key in recurring and due and due > date_key:
            continue
        urgent = bool(due and due <= date_key)
        cooldown = 0 if urgent else max(0, 3 - last_seen.get(key, 3))
        weight = 1
        reason = "Daily rotation"
        if deferred.get(key):
            weight += min(6, 2 * deferred[key])
            reason = "Previously set aside"
        if 1 <= task["priority"] <= 4:
            weight += 4
            reason = "High priority"
        if urgent:
            weight += 12 if due < date_key else 8
            reason = "Overdue" if due < date_key else "Due today"
        task["reason"] = reason
        entry = (cooldown, rng.expovariate(weight), task)
        if task.get("pinned"):
            pinned.append(entry)
        else:
            ranked.append(entry)
    pinned.sort(key=lambda row: row[:2])
    ranked.sort(key=lambda row: row[:2])
    # Pinned daily tasks take slots first. If there are more pins than requested,
    # expand the day up to the supported maximum so none are silently dropped.
    target_count = min(max(int(target_count), 1), 10)
    candidates = [row[2] for row in pinned + ranked]
    target_count = min(10, max(target_count, len(pinned)))
    return [
        {
            "slot": index,
            "reason": item["reason"],
            "externalId": item["externalId"],
            "text": item["text"],
            "priority": item["priority"],
            **({"pinned": True} if item.get("pinned") else {}),
            **({"source": item["source"]} if item.get("source") is not None else {}),
        }
        for index, item in enumerate(candidates[:target_count], start=1)
    ]


def daily_selection_item(user_id, date_key, generated_at, reminders, recent_selections=(), target_count=3, *, delivery=None):
    return {
        "PK": f"USER#{user_id}",
        "SK": f"DAILY#{date_key}",
        "entityType": "DAILY_SELECTION",
        "schemaVersion": 1,
        "selectionDate": date_key,
        "generatedAt": generated_at,
        "timeZone": os.environ.get("SELECTION_TIME_ZONE", DEFAULT_SELECTION_TIME_ZONE),
        "targetCount": min(max(int(target_count), 1), 10),
        "items": daily_selection_items(user_id, date_key, reminders, recent_selections, target_count, delivery=delivery),
        "expiresAt": epoch_seconds(generated_at) + DAILY_SELECTION_TTL_SECONDS,
    }


def _query_all_reminders(table, partition_key, *, consistent=False):
    items = []
    query = {"KeyConditionExpression": Key("PK").eq(partition_key) & Key("SK").begins_with("REMINDER#")}
    if consistent:
        query["ConsistentRead"] = True
    while True:
        result = table.query(**query)
        items.extend(result.get("Items", []))
        last_key = result.get("LastEvaluatedKey")
        if not last_key:
            return items
        query["ExclusiveStartKey"] = last_key


def _query_recent_daily_selections(table, partition_key, date_key):
    cutoff = (datetime.strptime(date_key, "%Y-%m-%d").date() - timedelta(days=7)).isoformat()
    items = []
    query = {"KeyConditionExpression": Key("PK").eq(partition_key) & Key("SK").begins_with("DAILY#")}
    while True:
        result = table.query(**query)
        items.extend(
            item for item in result.get("Items", [])
            if cutoff <= item.get("selectionDate", "") < date_key
        )
        last_key = result.get("LastEvaluatedKey")
        if not last_key:
            return items
        query["ExclusiveStartKey"] = last_key


def _is_conditional_write_conflict(error):
    return getattr(error, "response", {}).get("Error", {}).get("Code") == "ConditionalCheckFailedException"


def ensure_daily_selection(user_id, date_key=None, generated_at=None, table=None, *, delivery=None):
    table = table or TABLE
    date_key = date_key or selection_date()
    generated_at = generated_at or now_iso()
    key = {"PK": f"USER#{user_id}", "SK": f"DAILY#{date_key}"}
    existing = table.get_item(Key=key, ConsistentRead=True).get("Item")
    if existing:
        return existing

    recent = _query_recent_daily_selections(table, key["PK"], date_key)
    preference = table.get_item(Key={"PK": key["PK"], "SK": "PREFERENCES#DAILY"}, ConsistentRead=True).get("Item") or {}
    target_count = int(preference.get("targetCount", 3))
    item = daily_selection_item(
        user_id,
        date_key,
        generated_at,
        _query_all_reminders(table, key["PK"], consistent=delivery is not None),
        recent,
        target_count,
        delivery=delivery,
    )
    if delivery is not None:
        # Do not reserve an empty morning before the owner has captured any tasks.
        if not item["items"]:
            return item
        item["expiresAt"] = int(delivery.timestamp()) + DAILY_SELECTION_TTL_SECONDS
    try:
        table.put_item(Item=item, ConditionExpression="attribute_not_exists(PK)")
        archive_history_event(
            user_id,
            "DAILY_SELECTION_CREATED",
            generated_at,
            {"selection": item},
            date_key,
        )
        return item
    except Exception as error:
        if not _is_conditional_write_conflict(error):
            raise
        return table.get_item(Key=key, ConsistentRead=True)["Item"]


def edit_daily_handler(event, _context):
    owner = user_id_from_event(event)
    if not owner:
        return response(401, {"error": "unauthorized"})
    try:
        body = parse_json_object(event)
        ids = body["ids"]
        target_count = body.get("targetCount", 3)
        if type(target_count) is not int or not 1 <= target_count <= 10:
            raise ValueError()
        if not isinstance(ids, list) or len(ids) > target_count or (not ids and "targetCount" not in body):
            raise ValueError()
        for identifier in ids:
            validate_identifier(identifier)
        if len(set(ids)) != len(ids) or not isinstance(body["previousIds"], list):
            raise ValueError()
    except (ValueError, TypeError, KeyError):
        return response(400, {"error": "invalid_selection"})

    date = selection_date()
    if body.get("date") != date:
        return response(409, {"error": "day_changed"})
    pk = f"USER#{owner}"
    key = {"PK": pk, "SK": f"DAILY#{date}"}
    current = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
    if not current:
        return response(409, {"error": "selection_missing"})
    if "targetCount" not in body:
        target_count = int(current.get("targetCount", 3))
        if len(ids) > target_count:
            return response(409, {"error": "selection_changed"})
    visible = _current_daily_items(current, TABLE, pk)
    previous = [slot["externalId"] for slot in visible]
    if not ids and (previous or target_count == current.get("targetCount", 3)):
        return response(400, {"error": "invalid_selection"})
    if any(slot.get("pinned") and slot["externalId"] not in ids for slot in visible):
        return response(409, {"error": "pinned_task_required"})
    if previous != body["previousIds"]:
        if previous == ids:
            return _daily_response(current, pk)
        return response(409, {"error": "selection_changed"})

    slots = []
    for index, identifier in enumerate(ids, 1):
        task = TABLE.get_item(Key={"PK": pk, "SK": f"REMINDER#{identifier}"}, ConsistentRead=True).get("Item")
        if not task or _is_snoozed(task) or not (task.get("status") == "ACTIVE" or
                            (identifier in previous and task.get("status") == "COMPLETED")):
            return response(409, {"error": "task_unavailable"})
        slot = {"slot": index, "externalId": identifier, "text": task["text"], "priority": task.get("priority", 0)}
        if _pinned(task):
            slot["pinned"] = True
        if task.get("source"):
            slot["source"] = task["source"]
        slots.append(slot)
    deferred = (set(current.get("deferredIds", [])) | set(previous)) - set(ids)
    updated = dict(current, items=slots, targetCount=target_count, generatedAt=now_iso(), deferredIds=sorted(deferred))
    try:
        if target_count == current.get("targetCount", 3):
            TABLE.put_item(Item=updated, ConditionExpression="generatedAt = :previous",
                           ExpressionAttributeValues={":previous": current["generatedAt"]})
        else:
            preferences = {"PK": pk, "SK": "PREFERENCES#DAILY", "targetCount": target_count}
            TABLE.meta.client.transact_write_items(TransactItems=[
                _day_write(current, updated), {"Put": {"TableName": TABLE.name, "Item": preferences}},
                *_reservation_writes(pk, target=target_count)])
    except Exception as error:
        if _is_conditional_write_conflict(error) or getattr(error, "response", {}).get("Error", {}).get("Code") == "TransactionCanceledException":
            return response(409, {"error": "selection_changed"})
        raise
    return _daily_response(updated, pk)


def daily_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})

    item = ensure_daily_selection(user_id)
    return _daily_response(item, f"USER#{user_id}")


def _daily_response(item, pk, *, delivery=None):
    response_items = _current_daily_items(item, TABLE, pk, delivery=delivery)
    return response(200, {
        "date": item["selectionDate"],
        "generatedAt": item["generatedAt"],
        "source": "server",
        "items": response_items,
        "targetCount": max(item.get("targetCount", 3), sum(bool(s.get("pinned")) for s in response_items)),
    })


def _current_daily_items(selection, table, partition_key, *, for_agent=False, delivery=None):
    """Overlay current reminder state onto a stable daily selection.

    Daily membership and slot order come from the persisted selection. A later
    Apple sync can complete one of those reminders, so the response reflects
    that state without replacing the day's task.
    """
    result = []
    for item in selection.get("items", [])[:10]:
        merged = dict(item)
        result.append(merged)
        external_id = item.get("externalId")
        if not isinstance(external_id, str):
            continue
        current = table.get_item(
            Key={"PK": partition_key, "SK": f"REMINDER#{external_id}"},
            ConsistentRead=True,
        ).get("Item")
        if not current:
            if item.get("source") in MANAGED_CLOUD_SOURCES:
                result.pop()
            continue
        if current.get("status") == "REMOVED" or (
                current.get("status") == "DELETED" and _is_managed_cloud_record(current)):
            # Archived or deleted cloud tasks must not remain in Today.
            result.pop()
            continue
        if _is_snoozed(current, delivery):
            result.pop()
            continue
        if _pinned(current):
            merged["pinned"] = True
        else:
            merged.pop("pinned", None)
        if for_agent:
            for field in ("modifiedAt", "dueAt", "status"):
                if field in current:
                    merged[field] = current[field]
        merged["text"] = current.get("text", item.get("text"))
        merged["completed"] = current.get("status") == "COMPLETED"
        if current.get("source") is not None:
            merged["source"] = current["source"]
    for slot, task in enumerate(result, 1):
        task["slot"] = slot
    return result


def scheduled_daily_handler(_event, _context):
    user_id = os.environ.get("DAILY_SELECTION_USER_ID")
    if not user_id:
        return response(200, {"source": "scheduled-server-generation", "skipped": True})

    item = ensure_daily_selection(user_id)
    return response(200, {
        "date": item["selectionDate"],
        "items": len(item.get("items", [])),
        "source": "scheduled-server-generation",
    })


def active_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})

    return active_page(user_id, event.get("queryStringParameters") or {}, TABLE)


MAX_ALL_TASKS_PAGE_SIZE = 500
MAX_ALL_TASKS_BODY_BYTES = 2 * 1024 * 1024


def active_page(user_id, query_parameters, table, *, for_agent=False):
    partition_key = f"USER#{user_id}"
    all_tasks = not for_agent and query_parameters.get("view") == "allTasks"
    maximum = MAX_ALL_TASKS_PAGE_SIZE if all_tasks else MAX_ACTIVE_PAGE_SIZE
    try:
        limit = min(max(int(query_parameters.get("limit", 25)), 1), maximum)
    except (TypeError, ValueError):
        return response(400, {"error": "invalid_limit"})

    raw_cursor = query_parameters.get("cursor")
    cursor = decode_cursor(raw_cursor)
    if raw_cursor is not None and (cursor is None or cursor.get("PK") != partition_key):
        return response(400, {"error": "invalid_cursor"})
    query = {
        "KeyConditionExpression": Key("PK").eq(partition_key) & Key("SK").begins_with("REMINDER#"),
        "Limit": limit,
        "ConsistentRead": True,
    }
    if cursor:
        query["ExclusiveStartKey"] = cursor

    state_key = {"PK": partition_key, "SK": "SYNC#STATE"}
    state = table.get_item(Key=state_key, ConsistentRead=True).get("Item", {})
    if state.get("syncLeaseUntil") or state.get("pendingUpload") or state.get("deletePending"):
        return response(503, {"error": "sync_in_progress"})
    # This is the last accepted full snapshot, not the time of the page read.
    last_sync = state.get("lastSyncAt")
    try:
        validate_timestamp(last_sync)
    except ValueError:
        last_sync = None
    result = table.query(**query)
    if table.get_item(Key=state_key, ConsistentRead=True).get("Item", {}) != state:
        return response(503, {"error": "sync_in_progress"})
    next_key = result.get("LastEvaluatedKey")
    items = active_reminder_items(result.get("Items", []))
    if for_agent:
        items = [item for item in items if not _is_snoozed(item)]
        for item in items:
            item["status"] = "ACTIVE"
    while True:
        page = response(200, {
            **({"view": "active"} if for_agent else {}),
            "items": items,
            "nextCursor": encode_cursor(next_key, ensure_ascii=not all_tasks),
            "lastSyncAt": last_sync,
        })
        # JSON escaping can expand a DynamoDB page. Leave room for the Lambda envelope.
        if not all_tasks or len(page["body"].encode("utf-8")) <= MAX_ALL_TASKS_BODY_BYTES:
            return page
        if len(items) <= 1:
            return response(502, {"error": "active_item_too_large"})
        # Resume after the last emitted reminder, including when the query had no successor.
        items = items[:len(items) // 2]
        next_key = {"PK": partition_key, "SK": "REMINDER#" + items[-1]["externalId"]}


def archived_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})

    records = _query_all_reminders(TABLE, f"USER#{user_id}")
    return response(200, {"items": deleted_reminder_items(records)})


def restore_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})
    try:
        payload = parse_json_object(event)
        external_id = payload.get("externalId")
        validate_identifier(external_id)
    except (ValueError, json.JSONDecodeError, TypeError):
        return response(400, {"error": "invalid_request"})

    key = {"PK": f"USER#{user_id}", "SK": f"REMINDER#{external_id}"}
    existing = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
    if not existing or existing.get("status") != "DELETED":
        return response(404, {"error": "archived_reminder_not_found"})
    if existing.get("source") != "APPLE_REMINDERS":
        return response(409, {"error": "unsupported_reminder_source"})

    restored = dict(existing)
    restored["status"] = "ACTIVE"
    restored["missingSyncCount"] = 0
    for field in ("missingSince", "missingSyncId", "deletedAt"):
        restored.pop(field, None)
    restored["expiresAt"] = int(datetime.now(timezone.utc).timestamp()) + ACTIVE_TTL_SECONDS
    restored["modifiedAt"] = now_iso()
    try:
        _put_reminder(restored, existing)
    except Exception as error:
        if _is_conditional_write_conflict(error):
            return response(409, {"error": "reminder_changed"})
        raise
    return response(200, {"restored": True, "externalId": external_id})


def encode_cursor(key, *, ensure_ascii=True):
    if not key:
        return None
    raw = json.dumps(key, ensure_ascii=ensure_ascii, separators=(",", ":")).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def decode_cursor(cursor):
    if not isinstance(cursor, str) or not cursor or len(cursor) > 4096:
        return None
    try:
        padded = cursor + "=" * (-len(cursor) % 4)
        value = json.loads(base64.b64decode(padded, altchars=b"-_", validate=True).decode("utf-8"))
        if not isinstance(value, dict) or set(value) != {"PK", "SK"}:
            return None
        if not isinstance(value["PK"], str) or not isinstance(value["SK"], str):
            return None
        if not value["PK"].startswith("USER#") or not value["SK"].startswith("REMINDER#"):
            return None
        if len(value["PK"].encode("utf-8")) > 2048 or len(value["SK"].encode("utf-8")) > 1024:
            return None
        return {"PK": value["PK"], "SK": value["SK"]}
    except (ValueError, TypeError, UnicodeDecodeError, RecursionError):
        return None


def capture_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})

    try:
        payload = parse_json_object(event)
        items = payload.get("items")
        if not isinstance(items, list) or not items or len(items) > MAX_CAPTURE_ITEMS:
            raise ValueError("invalid capture count")
        for item in items:
            if not isinstance(item, dict):
                raise ValueError("invalid capture")
            validate_identifier(item.get("id"))
            validate_identifier(item["id"].replace("-", ""))
            if not isinstance(item.get("text"), str) or not item["text"].strip():
                raise ValueError("invalid capture text")
            if len(item["text"]) > MAX_TITLE_LENGTH:
                raise ValueError("capture text is too long")
            item["text"].encode("utf-8")
            validate_timestamp(item.get("capturedAt"), required=True)
            validate_timestamp(item.get("dueAt"))
            priority = item.get("priority", 0)
            if type(priority) is not int or not 0 <= priority <= 9:
                raise ValueError("invalid priority")
            if item.get("repeatFrequency") not in (None, "daily", "weekly"):
                raise ValueError("invalid repeat frequency")
    except (ValueError, json.JSONDecodeError, UnicodeDecodeError):
        return response(400, {"error": "invalid_request"})

    partition_key = f"USER#{user_id}"
    captured = 0
    idempotent = 0
    for item in items:
        capture_id = item["id"].replace("-", "")
        # A retry after a lost response must never reopen a completed task.
        record = {
            "PK": partition_key,
            "SK": f"REMINDER#capture:{capture_id}",
            "entityType": "REMINDER",
            "text": item["text"].strip(),
            "status": "ACTIVE",
            "createdAt": item["capturedAt"],
            "modifiedAt": item["capturedAt"],
            "dueAt": item.get("dueAt"),
            "priority": Decimal(item.get("priority", 0)),
            "source": "SHARE_EXTENSION",
            "schemaVersion": 1,
        }
        if item.get("repeatFrequency"):
            record["recurrence"] = validate_rule({"frequency": item["repeatFrequency"]})
            record["dueAt"] = record["dueAt"] or item["capturedAt"]
        try:
            TABLE.put_item(Item=record, ConditionExpression="attribute_not_exists(PK)")
        except Exception as error:
            if not _is_conditional_write_conflict(error):
                raise
            idempotent += 1
            continue
        captured += 1

    result = {"captured": captured}
    if idempotent:
        result["idempotent"] = True
    return response(200, result)


def _header(event, name):
    headers = event.get("headers") or {}
    wanted = name.lower()
    return next((value for key, value in headers.items() if key.lower() == wanted), None)


def normalize_photon_create_text(text):
    """Strip the first explicit create command before storing the task."""
    import re

    match = re.match(r"^(?:create|add)\s+", text, flags=re.IGNORECASE)
    if not match:
        return text.strip()

    task_text = text[match.end():]
    task_text = re.sub(r"^(?:a|an|the)\s+", "", task_text, flags=re.IGNORECASE)
    task_text = re.sub(r"^(?:task|reminder|item)\s+", "", task_text, flags=re.IGNORECASE)
    task_text = re.sub(r"^(?:to|for)\s+", "", task_text, flags=re.IGNORECASE)
    return task_text.strip() or text.strip()


def is_photon_query(text):
    import re

    return bool(re.match(r"^(?:query|fetch|show|list)\b", text.strip(), flags=re.IGNORECASE))


def is_photon_help(text):
    import re

    return bool(re.match(r"^(?:help|commands|what can you do)\b", text.strip(), flags=re.IGNORECASE))


def is_photon_archived(text):
    import re

    return bool(re.match(r"^(?:archived|archive|history)\b", text.strip(), flags=re.IGNORECASE))


def is_photon_restore(text):
    import re

    return bool(re.match(r"^(?:restore|bring back)\s+", text.strip(), flags=re.IGNORECASE))


def is_photon_complete(text):
    import re

    return bool(re.match(r"^(?:complete|finish|done|mark done)\s+", text.strip(), flags=re.IGNORECASE))


def is_photon_daily(text):
    import re

    return bool(re.match(r"^(?:today|daily|what should i do)\b", text.strip(), flags=re.IGNORECASE))


def complete_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})
    try:
        payload = parse_json_object(event)
        external_id = payload.get("externalId")
        validate_identifier(external_id)
    except (ValueError, json.JSONDecodeError, TypeError):
        return response(400, {"error": "invalid_request"})

    key = {"PK": f"USER#{user_id}", "SK": f"REMINDER#{external_id}"}
    existing = TABLE.get_item(Key=key, ConsistentRead=True).get("Item")
    if existing and existing.get("status") == "COMPLETED" and existing.get("nextOccurrence"):
        return response(200, {"completed": True, "externalId": external_id, "nextOccurrence": existing["nextOccurrence"]})
    if not existing or existing.get("status") != "ACTIVE":
        return response(404, {"error": "active_reminder_not_found"})
    if existing.get("source") == "APPLE_REMINDERS":
        return response(409, {"error": "complete_in_apple_reminders"})

    completed_at = now_iso()
    completed = dict(existing, status="COMPLETED", modifiedAt=completed_at, completedAt=completed_at)
    completed.pop("snoozedUntil", None)
    try:
        if existing.get("recurrence"):
            # A new identity keeps the completed slot checked. Both writes must succeed together.
            next_id = "repeat:" + hashlib.sha256(external_id.encode()).hexdigest()
            completed["nextOccurrence"] = next_id
            following = dict(existing, SK=f"REMINDER#{next_id}", createdAt=completed_at,
                             modifiedAt=completed_at, dueAt=next_due(existing.get("dueAt"), existing["recurrence"], completed_at))
            following.pop("expiresAt", None)
            following.pop("snoozedUntil", None)
            future = []
            if _pinned(existing):
                tomorrow = _tomorrow()
                reservation = TABLE.get_item(Key={"PK": key["PK"], "SK": "DAILY#" + tomorrow}, ConsistentRead=True).get("Item")
                if reservation:
                    items = [dict(row, externalId=next_id) if row["externalId"] == external_id else row
                             for row in reservation["items"]]
                    future.append(_day_write(reservation, dict(reservation, items=items, generatedAt=now_iso())))
            TABLE.meta.client.transact_write_items(TransactItems=[
                *future,
                {"Put": {"TableName": TABLE.name, "Item": completed,
                         "ConditionExpression": "#state = :active AND modifiedAt = :previous",
                         "ExpressionAttributeNames": {"#state": "status"},
                         "ExpressionAttributeValues": {":active": "ACTIVE", ":previous": existing["modifiedAt"]}}},
                {"Put": {"TableName": TABLE.name, "Item": following,
                         "ConditionExpression": "attribute_not_exists(PK)"}},
            ])
        else:
            _save_cloud_change(existing, completed)
    except Exception as error:
        if _is_conditional_write_conflict(error) or getattr(error, "response", {}).get("Error", {}).get("Code") == "TransactionCanceledException":
            return response(409, {"error": "reminder_changed"})
        raise
    archive_history_event(
        user_id,
        "REMINDER_COMPLETED",
        completed_at,
        {"reminder": completed},
        external_id,
    )
    return response(200, {"completed": True, "externalId": external_id, **({"nextOccurrence": next_id} if existing.get("recurrence") else {})})


def completed_handler(event, _context):
    user_id = user_id_from_event(event)
    if not user_id:
        return response(401, {"error": "unauthorized"})
    query = event.get("queryStringParameters") or {}
    token = query.get("cursor")
    dense = isinstance(token, str) and token.startswith("dense.")
    cursor = decode_cursor(token.removeprefix("dense.") if dense else token)
    key = f"USER#{user_id}"
    if "cursor" in query and (not cursor or cursor["PK"] != key):
        return response(400, {"error": "invalid_cursor"})
    request = {
        "KeyConditionExpression": Key("PK").eq(key) & Key("SK").begins_with("REMINDER#"),
        "FilterExpression": Attr("status").eq("COMPLETED"),
        "Limit": MAX_COMPLETED_PAGE_SIZE if dense else COMPLETED_QUERY_LIMIT,
        "ConsistentRead": True,
    }
    if cursor:
        request["ExclusiveStartKey"] = cursor
    page = TABLE.query(**request)
    rows = page.get("Items", [])
    next_key = page.get("LastEvaluatedKey")
    if len(rows) > MAX_COMPLETED_PAGE_SIZE:
        # Resume after the last delivered match, even if DynamoDB reached the end.
        rows = rows[:MAX_COMPLETED_PAGE_SIZE]
        next_key = {"PK": key, "SK": rows[-1]["SK"]}
        dense = True
    next_cursor = encode_cursor(next_key)
    # Keep small reads after overflow, even across empty pages, so alternating
    # blocks of active and completed reminders cannot repeatedly trigger overreads.
    if next_cursor and dense:
        next_cursor = "dense." + next_cursor

    items = []
    for row in rows:
        item = {
            "externalId": row["SK"].removeprefix("REMINDER#"),
            "text": row.get("text"), "source": row.get("source"),
            "revision": row.get("modifiedAt"),
            "canUndo": bool(row.get("modifiedAt") and row.get("source") in MANAGED_CLOUD_SOURCES
                            and not row.get("recurrence") and not row.get("nextOccurrence")),
        }
        if row.get("completedAt"):
            item["completedAt"] = row["completedAt"]
        items.append(item)
    return response(200, {"items": items, "nextCursor": next_cursor})


def verify_photon_signature(raw_body, timestamp, signature, secret, now=None):
    if not isinstance(timestamp, str) or not re.fullmatch(r"[0-9]{1,12}", timestamp):
        return False
    if not isinstance(signature, str) or not re.fullmatch(r"v0=[0-9a-f]{64}", signature) or not secret:
        return False
    try:
        timestamp_value = int(timestamp)
    except (TypeError, ValueError):
        return False
    current_timestamp = int((now or datetime.now(timezone.utc)).timestamp())
    if abs(current_timestamp - timestamp_value) > PHOTON_TIMESTAMP_TOLERANCE_SECONDS:
        return False
    expected = "v0=" + hmac.new(
        secret.encode("utf-8"),
        f"v0:{timestamp}:".encode("utf-8") + raw_body,
        hashlib.sha256,
    ).hexdigest()
    return hmac.compare_digest(expected, signature)


def photon_webhook_handler(event, _context):
    try:
        raw_body = request_body_bytes(event)
    except ValueError:
        return response(400, {"error": "invalid_request"})

    if not verify_photon_signature(
        raw_body,
        _header(event, "X-Spectrum-Timestamp"),
        _header(event, "X-Spectrum-Signature"),
        os.environ.get("PHOTON_WEBHOOK_SIGNING_SECRET", ""),
    ):
        return response(401, {"error": "invalid_signature"})

    try:
        payload = json.loads(raw_body.decode("utf-8"))
        message = payload.get("message", {})
        sender = message.get("sender", {})
        content = message.get("content", {})
        message_id = message.get("id")
        sender_id = sender.get("id")
        text = content.get("text")
        if payload.get("event") != "messages":
            return response(200, {"ignored": True})
        validate_identifier(message_id)
        allowed_sender = os.environ.get("PHOTON_ALLOWED_SENDER", "")
        if not allowed_sender or sender_id != allowed_sender:
            return response(403, {"error": "sender_not_allowed"})
        if content.get("type") != "text" or not isinstance(text, str) or not text.strip():
            return response(200, {"ignored": True})
        if is_photon_query(text) or is_photon_help(text) or is_photon_archived(text) or is_photon_restore(text) or is_photon_complete(text) or is_photon_daily(text):
            return response(200, {"ignored": True})
        if len(text) > MAX_TITLE_LENGTH:
            return response(400, {"error": "text_too_long"})
        text.encode("utf-8")
        validate_timestamp(message.get("timestamp"))
        user_id = os.environ.get("PHOTON_USER_ID", "")
        if not user_id:
            return response(503, {"error": "photon_user_not_configured"})
    except (AttributeError, TypeError, ValueError, json.JSONDecodeError, UnicodeDecodeError, RecursionError):
        return response(400, {"error": "invalid_request"})

    key = {"PK": f"USER#{user_id}", "SK": f"REMINDER#capture:photon:{message_id}"}
    if TABLE.get_item(Key=key).get("Item"):
        return response(200, {"captured": 0, "idempotent": True})

    captured_at = message.get("timestamp") or now_iso()
    text = normalize_photon_create_text(text)
    TABLE.put_item(Item={
        **key,
        "entityType": "REMINDER",
        "text": text.strip(),
        "status": "ACTIVE",
        "createdAt": captured_at,
        "modifiedAt": captured_at,
        "dueAt": None,
        "priority": Decimal("0"),
        "source": "PHOTON",
        "photonMessageId": message_id,
        "schemaVersion": 1,
    })
    return response(200, {"captured": 1})


def parse_request(event):
    payload = parse_json_object(event)
    items = payload.get("items")
    validate_identifier(payload.get("syncId"))
    validate_timestamp(payload.get("generatedAt"))
    if not isinstance(payload.get("listName"), str) or payload["listName"] != "Floating Brain":
        raise ValueError("invalid listName")
    if not isinstance(items, list) or len(items) > MAX_ITEMS:
        raise ValueError("invalid item count")
    for item in items:
        validate_reminder_fields(item)
    payload["items"] = [item for item in items if not item["completed"]]
    completed_items = payload.get("completedItems", [])
    if not isinstance(completed_items, list) or len(completed_items) > MAX_ITEMS:
        raise ValueError("invalid completed item count")
    for item in completed_items:
        validate_reminder_fields(item)
        if not item["completed"]:
            raise ValueError("invalid completed reminder state")
    # Older clients can put explicit completions in the mixed items array.
    payload["completedItems"] = completed_items + [item for item in items if item["completed"]]
    if len(payload["completedItems"]) > MAX_ITEMS:
        raise ValueError("invalid completed item count")
    ids = [item["externalId"] for item in items + completed_items]
    if len(set(ids)) != len(ids) or any(ident.startswith("capture:") for ident in ids):
        raise ValueError("conflicting reminder identifier")
    return payload


def missing_record_updates(existing_records, incoming_ids, synced_at, sync_id=None, last_sync_id=None,
                           *, stage=False):
    """Return soft-deletion updates after one successful sync omission."""
    updates = []
    for record in existing_records:
        external_id = record["SK"].removeprefix("REMINDER#")
        if (
            external_id in incoming_ids
            or record.get("status") != "ACTIVE"
            or record.get("source") != "APPLE_REMINDERS"
        ):
            continue
        previous = record.get("missingSyncId")
        if sync_id and previous == sync_id:
            continue  # A retry after an interrupted write must not count twice.
        missing_count = int(record.get("missingSyncCount", 0))
        # An uncommitted attempt may have updated some, but not all, rows.
        if not previous or previous == last_sync_id:
            missing_count += 1
        updated = dict(record)
        if sync_id:
            updated["missingSyncId"] = sync_id
        updated["missingSince"] = record.get("missingSince", synced_at)
        updated["missingSyncCount"] = missing_count
        updated["syncedAt"] = synced_at
        # Full uploads stage the count only. An unaccepted snapshot must
        # never shorten a reminder's lifetime or change its status to DELETED.
        if missing_count >= 3 and not stage:
            updated["status"] = "DELETED"
            updated["deletedAt"] = synced_at
            updated["expiresAt"] = epoch_seconds(synced_at) + DELETED_TTL_SECONDS
        updates.append(updated)
    return updates


def archive_deleted_reminder(user_id, record, s3_client=None, bucket_name=None):
    external_id = record["SK"].removeprefix("REMINDER#")
    deleted_at = record["deletedAt"]
    archive_history_event(
        user_id,
        "REMINDER_DELETED",
        deleted_at,
        {"reminder": record},
        external_id,
        s3_client=s3_client,
        bucket_name=bucket_name,
        required=True,
    )


def archive_history_event(
    user_id,
    event_type,
    occurred_at,
    data,
    identifier,
    s3_client=None,
    bucket_name=None,
    required=False,
):
    bucket_name = bucket_name or HISTORY_BUCKET_NAME
    s3_client = s3_client or S3
    if not bucket_name or s3_client is None:
        if required:
            raise RuntimeError("History archive is not configured")
        return False

    date_key = occurred_at[:10]
    safe_identifier = quote(identifier, safe="")
    safe_occurred_at = quote(occurred_at, safe="")
    key = f"users/{user_id}/events/{date_key}/{event_type}/{safe_occurred_at}-{safe_identifier}.json"
    payload = {
        "eventType": event_type,
        "userId": user_id,
        "occurredAt": occurred_at,
        **data,
    }
    try:
        s3_client.put_object(
            Bucket=bucket_name,
            Key=key,
            Body=json.dumps(payload, default=json_default, sort_keys=True).encode("utf-8"),
            ContentType="application/json",
            ServerSideEncryption="AES256",
        )
    except Exception:
        if required:
            raise
        return False
    return True


def _when(instant):
    return datetime.fromisoformat(instant.replace("Z", "+00:00"))


def _apple_update(user_id, item, old, synced_at, expires_at, generated=None):
    """Archive an explicit completion before replacing its active row."""
    completed = item["completed"]
    status = "COMPLETED" if completed else "ACTIVE"
    modified = item.get("modifiedAt")
    previous = old.get("modifiedAt")
    # Older device edits must not undo a newer edit. Swift encodes whole
    # seconds, so prefer a completion over a reopen tied to the same instant.
    stale = previous and modified and _when(modified) < _when(previous)
    if old.get("status") == "COMPLETED":
        through = old.get("completedThrough") or previous or old.get("syncedAt")
        if not completed:
            stale = not modified or not through or _when(modified) <= _when(through)
        elif modified and through:
            stale = _when(modified) < _when(through)
    elif not completed and previous and not modified:
        stale = True

    fields = {
        "text": item["text"],
        "status": status,
        "createdAt": item.get("createdAt"),
        "modifiedAt": modified,
        "dueAt": item.get("dueAt"),
        "priority": Decimal(item.get("priority", 0)),
    }
    unchanged = all(old.get(key) == value for key, value in fields.items())
    # A late completion may describe a real event before a more recent
    # re-open. Preserve that history without rolling the live record back.
    completion = old.get("archivedCompletion")
    if completed and not unchanged:
        fingerprint = hashlib.sha256(json.dumps(fields, default=json_default, sort_keys=True).encode()).hexdigest()
        if not stale or completion != fingerprint:
            archive_history_event(
                user_id, "REMINDER_COMPLETED", modified or synced_at,
                {"reminder": item, "source": "APPLE_REMINDERS"}, item["externalId"],
                required=True,
            )
        completion = fingerprint
    if stale:
        updated = dict(old)
        if completed:
            updated["archivedCompletion"] = completion
        for key in ("missingSyncCount", "missingSince", "missingSyncId"):
            updated.pop(key, None)
        if old.get("status") == "ACTIVE":
            updated["expiresAt"] = expires_at
        return updated if updated != old else None
    # Keep the existing 30-day active TTL measured from each successful sync.
    # Unchanged completion markers only need renewal before they age out.
    if unchanged and not old.get("missingSyncCount"):
        if old.get("expiresAt") == expires_at:
            return None
        if completed and old.get("expiresAt", 0) > expires_at - ACTIVE_TTL_SECONDS // 2:
            return None
    updated = {
        **old, **fields,
        "PK": f"USER#{user_id}",
        "SK": f"REMINDER#{item['externalId']}",
        "entityType": "REMINDER",
        "expiresAt": expires_at,
        "syncedAt": synced_at,
        "source": "APPLE_REMINDERS",
        "schemaVersion": 1,
    }
    for key in ("deletedAt", "missingSyncCount", "missingSince", "missingSyncId"):
        updated.pop(key, None)
    if completed:
        # EventKit may omit lastModifiedDate. Preserve an ordering bound
        # separately, without inventing a device modification timestamp.
        through = modified or generated or synced_at
        if not modified:
            known = old.get("completedThrough") or previous
            if known and (unchanged or _when(known) > _when(through)):
                through = known
        updated["completedThrough"] = through
    else:
        updated.pop("completedThrough", None)
    if completion:
        updated["archivedCompletion"] = completion
    return updated


def _reminder_put(item, old):
    # A concurrent restore or another writer must not lose its change.
    item["appleRevision"] = old.get("appleRevision", 0) + 1
    if not old:
        return dict(Item=item, ConditionExpression="attribute_not_exists(PK)")
    values = {":status": old["status"], ":source": "APPLE_REMINDERS"}
    guard = "attribute_not_exists(appleRevision)"
    if "appleRevision" in old:
        guard = "appleRevision = :revision"
        values[":revision"] = old["appleRevision"]
    return dict(
        Item=item,
        ConditionExpression="#status = :status AND #source = :source AND " + guard,
        ExpressionAttributeNames={"#status": "status", "#source": "source"},
        ExpressionAttributeValues=values,
    )


def _put_reminder(item, old):
    TABLE.put_item(**_reminder_put(item, old))


@cache
def _sync_client():
    # Construct on the caller thread. Only the low-level client is shared.
    # Bound socket waits without cutting the four standard DynamoDB attempts.
    # Backoff and in-flight requests can still outlast the Lambda deadline.
    return boto3.client("dynamodb", config=Config(
        max_pool_connections=SYNC_WORKERS, connect_timeout=1, read_timeout=1.5,
        retries={"mode": "standard", "total_max_attempts": 4},
    ))


class _SyncDeadline(Exception):
    """Leave time to release the lease and return a retryable response."""


def _check_sync_time(context):
    if context is not None and context.get_remaining_time_in_millis() <= SYNC_CLEANUP_RESERVE_MS:
        raise _SyncDeadline


def _write_active(puts, context):
    if len(puts) < MIN_PARALLEL_WRITES:
        for put in puts:
            _check_sync_time(context)
            TABLE.put_item(**put)
        return

    client = _sync_client()
    name = TABLE.name

    def write(put):
        serializer = TypeSerializer()
        for field in ("Item", "ExpressionAttributeValues"):
            if field in put:
                put[field] = {k: serializer.serialize(v) for k, v in put[field].items()}
        try:
            client.put_item(TableName=name, **put)
        except SYNC_SOCKET_TIMEOUTS as error:
            # The server may have accepted the write before the socket timed out.
            raise _SyncDeadline from error

    # Bound partial progress on failure. Join outstanding calls before the
    # exception can release the lease or any omissions can be staged.
    with ThreadPoolExecutor(max_workers=SYNC_WORKERS) as pool:
        for start in range(0, len(puts), SYNC_WORKERS):
            _check_sync_time(context)
            list(pool.map(write, puts[start:start + SYNC_WORKERS]))


def _write_state(previous, **changes):
    # Compare-and-swap also works on the old SYNC#STATE schema, which lacks
    # syncRevision. A lease is longer than the function's 15 second timeout.
    result = {**previous, **changes, "syncRevision": previous.get("syncRevision", 0) + 1}
    if "syncRevision" in previous:
        TABLE.put_item(
            Item=result,
            ConditionExpression="syncRevision = :expected",
            ExpressionAttributeValues={":expected": previous["syncRevision"]},
        )
    else:
        TABLE.put_item(Item=result, ConditionExpression="attribute_not_exists(syncRevision)")
    return result


def _deletions(records, sync_id):
    return [row for row in records if row.get("source") == "APPLE_REMINDERS"
            and row.get("status") == "ACTIVE" and row.get("missingSyncId") == sync_id
            and row.get("missingSyncCount", 0) >= 3]


def _finish_deletions(user_id, state, rows):
    # The account marker already committed the snapshot. A retry only needs
    # to archive and retire the still-active rows of that exact upload.
    for old in rows:
        deleted = dict(old, status="DELETED", deletedAt=state["lastSyncAt"],
                       expiresAt=epoch_seconds(now_iso()) + DELETED_TTL_SECONDS)
        archive_deleted_reminder(user_id, deleted)
        _put_reminder(deleted, old)
    return _write_state(state, syncLeaseUntil=0, deletePending=False)


def _sync_apple(user_id, payload, context=None):
    partition = f"USER#{user_id}"
    key = {"PK": partition, "SK": "SYNC#STATE"}
    prior = TABLE.get_item(Key=key, ConsistentRead=True).get("Item", key)
    sync_id = payload["syncId"]
    received = now_iso()
    lease = epoch_seconds(received) + 20
    if prior.get("syncLeaseUntil", 0) > epoch_seconds(received):
        return response(503, {"error": "sync_in_progress"})
    if prior.get("deletePending"):
        locked = _write_state(prior, syncLeaseUntil=lease)
        try:
            records = _query_all_reminders(TABLE, partition, consistent=True)
            prior = _finish_deletions(user_id, locked, _deletions(records, prior["lastOmissionId"]))
        except Exception:
            _write_state(locked, syncLeaseUntil=0)
            raise
    recent = prior.get("recentSyncs", [])
    signature = hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()
    if prior.get("lastSyncId"):
        recent = [{"id": prior["lastSyncId"], "signature": prior.get("lastSyncSignature")}, *recent]
    replay = next((entry for entry in recent if entry["id"] == sync_id), None)
    if replay:
        if replay["signature"] and replay["signature"] != signature:
            return response(409, {"error": "sync_id_reused"})
        return response(200, {"syncId": sync_id, "idempotent": True})

    pending = prior.get("pendingUpload") or {}
    if pending.get("id") == sync_id and pending["signature"] != signature:
        return response(409, {"error": "sync_id_reused"})
    generated = payload.get("generatedAt")
    if generated and _when(generated) > _when(received) + timedelta(minutes=5):
        return response(400, {"error": "future_snapshot"})
    floor = pending.get("generatedAt") or prior.get("lastGeneratedAt")
    if floor and (not generated or _when(generated) < _when(floor)):
        return response(409, {"error": "stale_snapshot"})
    # iOS rebuilds the request UUID and timestamp on a transport retry.
    # Use the same write horizon for an interrupted identical list so each
    # attempt can move past rows it already refreshed.
    incoming = payload["completedItems"] + payload["items"]
    content = hashlib.sha256(json.dumps(sorted(incoming, key=lambda row: row["externalId"]),
                                        sort_keys=True).encode()).hexdigest()
    if (generated and generated == prior.get("lastGeneratedAt")
            and content == prior.get("lastContent") and not pending):
        return response(200, {"syncId": sync_id, "idempotent": True})
    # A device might return days after a failed sync. Do not write expired TTLs.
    resume = (pending.get("content") == content
              and 0 <= epoch_seconds(received) - epoch_seconds(pending["startedAt"]) < 86400)
    synced_at = pending["startedAt"] if resume else received
    omission_id = pending["omissionId"] if resume else sync_id
    attempt = {"id": sync_id, "signature": signature, "content": content, "startedAt": synced_at,
               "generatedAt": generated, "omissionId": omission_id}
    locked = _write_state(prior, syncLeaseUntil=lease, pendingUpload=attempt)
    touched = bool(pending)
    try:
        records = _query_all_reminders(TABLE, partition, consistent=True)
        existing = {row["SK"].removeprefix("REMINDER#"): row for row in records}
        ids = {item["externalId"] for item in incoming}
        if any(existing[ident].get("source") != "APPLE_REMINDERS" for ident in ids & existing.keys()):
            _write_state(locked, syncLeaseUntil=0, pendingUpload=prior.get("pendingUpload"))
            return response(409, {"error": "reminder_source_conflict"})
        expires_at = epoch_seconds(synced_at) + ACTIVE_TTL_SECONDS
        active_puts = []
        for item in incoming:
            old = existing.get(item["externalId"], {})
            update = _apple_update(user_id, item, old, synced_at, expires_at, generated)
            if update:
                touched = True
                if item["completed"]:
                    _put_reminder(update, old)
                else:
                    # Validation guarantees unique IDs across both lists.
                    active_puts.append(_reminder_put(update, old))
                existing[item["externalId"]] = update
        _write_active(active_puts, context)

        last_omission = prior.get("lastOmissionId") or prior.get("lastSyncId")
        for record in missing_record_updates(records, ids, synced_at, omission_id, last_omission, stage=True):
            _check_sync_time(context)
            ident = record["SK"].removeprefix("REMINDER#")
            touched = True
            _put_reminder(record, existing[ident])
            existing[ident] = record
        deletes = _deletions(existing.values(), omission_id)

        active = len(payload["items"])
        completed = len(payload["completedItems"])
        locked = _write_state(
            locked, entityType="SYNC_STATE", schemaVersion=1, syncLeaseUntil=lease if deletes else 0,
            lastSyncAt=now_iso(), lastSyncId=sync_id, recentSyncs=recent[:8],
            lastSyncSignature=signature, pendingUpload=None, deletePending=bool(deletes),
            lastOmissionId=omission_id, lastContent=content,
            lastGeneratedAt=generated or prior.get("lastGeneratedAt"),
            activeCount=active, completedCount=completed,
        )
        if deletes:
            _finish_deletions(user_id, locked, deletes)
    except Exception:
        # Release the current lease without rolling back an accepted snapshot.
        # A hard timeout skips this block and the bounded lease expires instead.
        _write_state(locked, syncLeaseUntil=0,
                     pendingUpload=locked.get("pendingUpload") if touched else None)
        raise
    return response(200, {
        "syncId": sync_id, "received": active + completed, "active": active, "completed": completed,
    })


def handler(event, _context):
    if event.get("source") == "aws.scheduler" and event.get("detail-type") == "DailySelection":
        return scheduled_daily_handler(event, _context)
    route = event.get("routeKey") or event.get("rawPath") or ""
    if route in {"POST /photon/webhook", "/photon/webhook"}:
        return photon_webhook_handler(event, _context)
    if route == "POST /reminders/daily":
        return edit_daily_handler(event, _context)
    if route == "POST /reminders/notification":
        from morning import notification_handler
        return notification_handler(event, _context)
    if route in {"GET /reminders/completed", "/reminders/completed"}:
        return completed_handler(event, _context)
    if route in {"GET /reminders/daily", "/reminders/daily"}:
        return daily_handler(event, _context)
    if route in {"GET /reminders/active", "/reminders/active"}:
        return active_handler(event, _context)
    if route in {"GET /reminders/archived", "/reminders/archived"}:
        return archived_handler(event, _context)
    if route in {"POST /reminders/restore", "/reminders/restore"}:
        return restore_handler(event, _context)
    if route in {"POST /reminders/complete", "/reminders/complete"}:
        return complete_handler(event, _context)
    if route in {"POST /items/capture", "/items/capture"}:
        return capture_handler(event, _context)
    if route in {"POST /reminders/manage", "/reminders/manage"}:
        return manage_handler(event, _context)

    try:
        user_id = user_id_from_event(event)
        if not user_id:
            return response(401, {"error": "unauthorized"})
        payload = parse_request(event)
    except (ValueError, json.JSONDecodeError, UnicodeDecodeError):
        return response(400, {"error": "invalid_request"})

    try:
        return _sync_apple(user_id, payload, _context)
    except _SyncDeadline:
        return response(503, {"error": "sync_in_progress"})
    except Exception as error:
        if _is_conditional_write_conflict(error):
            return response(503, {"error": "sync_in_progress"})
        raise
