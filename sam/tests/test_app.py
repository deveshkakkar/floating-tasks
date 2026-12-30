import importlib.util
import base64
import hashlib
import hmac
import json
import os
import pathlib
import time
import unittest
from unittest.mock import patch


MODULE_PATH = pathlib.Path(__file__).parents[1] / "lambda" / "app.py"
SPEC = importlib.util.spec_from_file_location("floating_brain_lambda", MODULE_PATH)
APP = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(APP)


class MissingRecordTests(unittest.TestCase):
    def test_first_two_omissions_remain_active(self):
        existing = [{
            "PK": "USER#u",
            "SK": "REMINDER#r1",
            "status": "ACTIVE",
            "source": "APPLE_REMINDERS",
            "missingSyncCount": 1,
        }]

        update = APP.missing_record_updates(existing, set(), "2026-08-01T00:00:00Z")[0]

        self.assertEqual(update["status"], "ACTIVE")
        self.assertEqual(update["missingSyncCount"], 2)

    def test_third_omission_soft_deletes(self):
        existing = [{
            "PK": "USER#u",
            "SK": "REMINDER#r1",
            "status": "ACTIVE",
            "source": "APPLE_REMINDERS",
            "missingSince": "2026-07-30T00:00:00Z",
            "missingSyncCount": 2,
        }]

        update = APP.missing_record_updates(existing, set(), "2026-08-01T00:00:00Z")[0]

        self.assertEqual(update["status"], "DELETED")
        self.assertEqual(update["missingSyncCount"], 3)
        self.assertEqual(update["deletedAt"], "2026-08-01T00:00:00Z")
        self.assertEqual(update["expiresAt"], 1785628800)

    def test_deleted_reminder_can_be_archived_to_s3(self):
        class S3Client:
            def put_object(self, **kwargs):
                self.kwargs = kwargs

        client = S3Client()
        record = {
            "PK": "USER#u",
            "SK": "REMINDER#task/1",
            "status": "DELETED",
            "text": "A deleted task",
            "deletedAt": "2026-08-01T00:00:00Z",
        }

        APP.archive_deleted_reminder("u", record, client, "history-bucket")

        self.assertEqual(
            client.kwargs["Key"],
            "users/u/events/2026-08-01/REMINDER_DELETED/2026-08-01T00%3A00%3A00Z-task%2F1.json",
        )
        self.assertEqual(client.kwargs["ServerSideEncryption"], "AES256")
        self.assertEqual(json.loads(client.kwargs["Body"])["eventType"], "REMINDER_DELETED")

    def test_present_and_deleted_records_are_not_updated(self):
        existing = [
            {"PK": "USER#u", "SK": "REMINDER#present", "status": "ACTIVE"},
            {"PK": "USER#u", "SK": "REMINDER#deleted", "status": "DELETED"},
            {"PK": "USER#u", "SK": "REMINDER#captured", "status": "ACTIVE", "source": "SHARE_EXTENSION"},
        ]

        updates = APP.missing_record_updates(existing, {"present"}, "2026-08-01T00:00:00Z")

        self.assertEqual(updates, [])


class PhotonWebhookTests(unittest.TestCase):
    secret = "test-secret"

    def setUp(self):
        self.original = {key: APP.os.environ.get(key) for key in (
            "PHOTON_WEBHOOK_SIGNING_SECRET", "PHOTON_USER_ID", "PHOTON_ALLOWED_SENDER"
        )}
        APP.os.environ.update({
            "PHOTON_WEBHOOK_SIGNING_SECRET": self.secret,
            "PHOTON_USER_ID": "u",
            "PHOTON_ALLOWED_SENDER": "+15551234567",
        })

    def tearDown(self):
        for key, value in self.original.items():
            if value is None:
                APP.os.environ.pop(key, None)
            else:
                APP.os.environ[key] = value

    def event(self, payload, signature_secret=None, timestamp=None):
        body = json.dumps(payload, separators=(",", ":"))
        timestamp = str(timestamp or int(time.time()))
        signature_secret = signature_secret or self.secret
        signature = "v0=" + hmac.new(
            signature_secret.encode(), f"v0:{timestamp}:{body}".encode(), hashlib.sha256
        ).hexdigest()
        return {
            "routeKey": "POST /photon/webhook",
            "body": body,
            "headers": {
                "x-spectrum-timestamp": timestamp,
                "x-spectrum-signature": signature,
            },
        }

    def payload(self, message_id="m1", text="Remember this"):
        return {
            "event": "messages",
            "message": {
                "id": message_id,
                "timestamp": "2026-08-20T12:00:00Z",
                "sender": {"id": "+15551234567"},
                "content": {"type": "text", "text": text},
            },
        }

    def test_verifies_signature_and_captures_text(self):
        class Table:
            def __init__(self):
                self.items = {}
            def get_item(self, Key):
                return {"Item": self.items.get((Key["PK"], Key["SK"]))} if (Key["PK"], Key["SK"]) in self.items else {}
            def put_item(self, Item):
                self.items[(Item["PK"], Item["SK"])] = Item

        table = Table()
        original_table = APP.TABLE
        APP.TABLE = table
        try:
            result = APP.handler(self.event(self.payload()), None)
        finally:
            APP.TABLE = original_table

        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"captured": 1}')
        item = next(iter(table.items.values()))
        self.assertEqual(item["source"], "PHOTON")
        self.assertNotIn("expiresAt", item)
        self.assertEqual(item["text"], "Remember this")

    def test_create_command_stores_only_task_text(self):
        class Table:
            def __init__(self):
                self.items = {}
            def get_item(self, Key):
                key = (Key["PK"], Key["SK"])
                return {"Item": self.items[key]} if key in self.items else {}
            def put_item(self, Item):
                self.items[(Item["PK"], Item["SK"])] = Item

        table = Table()
        original_table = APP.TABLE
        APP.TABLE = table
        try:
            result = APP.handler(self.event(self.payload(text="Create a task to buy milk")), None)
        finally:
            APP.TABLE = original_table

        self.assertEqual(result["statusCode"], 200)
        item = next(iter(table.items.values()))
        self.assertEqual(item["text"], "buy milk")

    def test_query_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="query active tasks")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_fetch_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="fetch active tasks")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_help_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="help")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_archived_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="show archived tasks")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_restore_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="restore old task")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_complete_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="complete old task")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_daily_command_is_not_captured_as_a_task(self):
        result = APP.handler(self.event(self.payload(text="today")), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(result["body"], '{"ignored": true}')

    def test_rejects_bad_signature_and_deduplicates_message(self):
        class Table:
            def __init__(self): self.calls = 0
            def get_item(self, Key): return {}
            def put_item(self, Item): self.calls += 1
        table = Table()
        original_table = APP.TABLE
        APP.TABLE = table
        try:
            bad = self.event(self.payload(), signature_secret="wrong")
            self.assertEqual(APP.handler(bad, None)["statusCode"], 401)
            first = APP.handler(self.event(self.payload()), None)
            table.get_item = lambda Key: {"Item": {"PK": Key["PK"], "SK": Key["SK"]}}
            second = APP.handler(self.event(self.payload()), None)
        finally:
            APP.TABLE = original_table
        self.assertEqual(first["statusCode"], 200)
        self.assertEqual(second["body"], '{"captured": 0, "idempotent": true}')
        self.assertEqual(table.calls, 1)

    def test_rejects_malformed_signature_without_crashing(self):
        for signature in ("é" * 67, "v0=" + "z" * 64, "v0=short", None, []):
            with self.subTest(signature=signature):
                event = self.event(self.payload())
                event["headers"]["x-spectrum-signature"] = signature
                self.assertEqual(APP.handler(event, None)["statusCode"], 401)

    def test_rejects_expired_or_malformed_signature_timestamp(self):
        for timestamp in (str(int(time.time()) - 600), "١٢٣", "1e10", [], None):
            with self.subTest(timestamp=timestamp):
                event = self.event(self.payload())
                event["headers"]["x-spectrum-timestamp"] = timestamp
                self.assertEqual(APP.handler(event, None)["statusCode"], 401)

    def test_rejects_invalid_message_fields_before_storage(self):
        for field, value in (("timestamp", {}), ("timestamp", "not-a-date"), ("id", "x" * 1024)):
            with self.subTest(field=field, value=value), patch.object(APP, "TABLE", NoStorageAccess()):
                payload = self.payload()
                payload["message"][field] = value
                self.assertEqual(APP.handler(self.event(payload), None)["statusCode"], 400)

    def test_missing_allowed_sender_fails_closed(self):
        APP.os.environ["PHOTON_ALLOWED_SENDER"] = ""
        payload = self.payload()
        payload["message"]["sender"]["id"] = ""
        self.assertEqual(APP.handler(self.event(payload), None)["statusCode"], 403)

    def test_signed_deeply_nested_json_is_rejected(self):
        event = self.event(self.payload())
        event["body"] = "[" * 2000 + "0" + "]" * 2000
        timestamp = event["headers"]["x-spectrum-timestamp"]
        event["headers"]["x-spectrum-signature"] = "v0=" + hmac.new(
            self.secret.encode(), f"v0:{timestamp}:{event['body']}".encode(), hashlib.sha256
        ).hexdigest()
        with patch.object(APP, "TABLE", NoStorageAccess()):
            self.assertEqual(APP.handler(event, None)["statusCode"], 400)


class RequestParsingTests(unittest.TestCase):
    def test_inline_completions_are_separated_from_active_items_and_kept_for_history(self):
        payload = APP.parse_request({
            "body": '{"syncId":"s1","listName":"Floating Brain","items":['
            '{"externalId":"active","text":"Keep","completed":false},'
            '{"externalId":"done","text":"Done","completed":true}]}'
        })

        self.assertEqual([item["externalId"] for item in payload["items"]], ["active"])
        self.assertEqual([item["externalId"] for item in payload["completedItems"]], ["done"])


class CloudManagementTests(unittest.TestCase):
    def setUp(self):
        self.original = APP.TABLE
        self.item = {
            "PK": "USER#u", "SK": "REMINDER#capture:one", "text": "Old",
            "status": "ACTIVE", "source": "SHARE_EXTENSION", "modifiedAt": "old",
        }

        class Table:
            def __init__(self, item): self.item = item; self.puts = []
            def get_item(self, Key, ConsistentRead=False):
                return {"Item": self.item} if Key["SK"] == self.item["SK"] else {}
            def put_item(self, Item, **kwargs): self.puts.append((Item, kwargs)); self.item = Item

        APP.TABLE = Table(self.item)
        self.addCleanup(lambda: setattr(APP, "TABLE", self.original))

    @staticmethod
    def event(body):
        return {"routeKey": "POST /reminders/manage", "body": json.dumps(body),
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}}}

    def test_edit_archive_restore_and_confirmed_delete(self):
        self.assertEqual(APP.handler(self.event({"externalId": "capture:one", "action": "edit", "text": "New"}), None)["statusCode"], 200)
        self.assertEqual(APP.TABLE.item["text"], "New")
        self.assertEqual(APP.handler(self.event({"externalId": "capture:one", "action": "archive"}), None)["statusCode"], 200)
        self.assertEqual(APP.TABLE.item["status"], "DELETED")
        self.assertEqual(APP.handler(self.event({"externalId": "capture:one", "action": "restore"}), None)["statusCode"], 200)
        self.assertEqual(APP.TABLE.item["status"], "ACTIVE")
        self.assertEqual(APP.handler(self.event({"externalId": "capture:one", "action": "delete"}), None)["statusCode"], 400)
        self.assertEqual(APP.handler(self.event({"externalId": "capture:one", "action": "delete", "confirm": "DELETE"}), None)["statusCode"], 200)

        self.assertEqual(APP.TABLE.item["status"], "REMOVED")
        self.assertNotIn("text", APP.TABLE.item)
        self.assertEqual(APP._current_daily_items({"items": [{"externalId": "capture:one"}]}, APP.TABLE, "USER#u"), [])

    def test_archive_and_restore_drop_legacy_expiry(self):
        APP.TABLE.item["expiresAt"] = 42
        for action in ["archive", "restore"]:
            result = APP.manage_handler(self.event({"externalId": "capture:one", "action": action}), None)
            self.assertEqual(result["statusCode"], 200)
            self.assertNotIn("expiresAt", APP.TABLE.item)

    def test_snooze_and_resume_keep_cloud_task_active(self):
        result = APP.manage_handler(self.event({
            "externalId": "capture:one", "action": "snooze",
            "snoozedUntil": "2099-01-02T09:00:00Z",
        }), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(APP.TABLE.item["snoozedUntil"], "2099-01-02T09:00:00Z")
        self.assertEqual(APP.TABLE.item["status"], "ACTIVE")
        self.assertEqual(APP.manage_handler(self.event({
            "externalId": "capture:one", "action": "resume",
        }), None)["statusCode"], 200)
        self.assertNotIn("snoozedUntil", APP.TABLE.item)

    def test_undo_cannot_reopen_a_repeat_or_an_apple_task(self):
        for record in ({"source": "APPLE_REMINDERS"}, {"recurrence": {"frequency": "daily"}}):
            APP.TABLE.item = dict(self.item, status="COMPLETED", **record)
            result = APP.manage_handler(self.event({"externalId": "capture:one", "action": "undo", "revision": "old"}), None)
            self.assertEqual(result["statusCode"], 409)
            self.assertEqual(APP.TABLE.item["status"], "COMPLETED")

    def test_history_rejects_foreign_cursor_before_query(self):
        event = self.event({})
        event["queryStringParameters"] = {"cursor": APP.encode_cursor({"PK": "USER#other", "SK": "REMINDER#one"})}
        self.assertEqual(APP.completed_handler(event, None)["statusCode"], 400)

    def test_undo_restores_completed_cloud_task(self):
        APP.TABLE.item = {**APP.TABLE.item, "status": "COMPLETED", "completedAt": "2026-12-28T12:00:00Z"}
        payload = {"externalId": "capture:one", "action": "undo", "revision": "stale"}
        self.assertEqual(APP.manage_handler(self.event(payload), None)["statusCode"], 409)
        payload["revision"] = APP.TABLE.item["modifiedAt"]
        result = APP.manage_handler(self.event(payload), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(APP.TABLE.item["status"], "ACTIVE")
        self.assertNotIn("completedAt", APP.TABLE.item)

    def test_completed_history_is_owner_scoped_and_marks_undo_eligibility(self):
        class Table:
            def query(self, **kwargs):
                self.kwargs = kwargs
                return {"Items": [
                    {"PK": "USER#u", "SK": "REMINDER#done", "text": "Done",
                     "source": "PHOTON", "status": "COMPLETED", "modifiedAt": "rev", "completedAt": "2026-12-28T12:00:00Z"},
                    {"PK": "USER#u", "SK": "REMINDER#apple", "text": "Apple",
                     "source": "APPLE_REMINDERS", "status": "COMPLETED"},
                ], "LastEvaluatedKey": {"PK": "USER#u", "SK": "REMINDER#next"}}

        table = Table()
        original = APP.TABLE
        original_key = APP.Key
        class Condition:
            def __and__(self, other):
                return self
        class FakeKey:
            def __init__(self, name): self.name = name
            def eq(self, value): return Condition()
            def begins_with(self, value): return Condition()
        class FakeAttr:
            def __init__(self, name): self.name = name
            def eq(self, value): return Condition()
        APP.TABLE = table
        APP.Key = FakeKey
        original_attr = APP.Attr
        APP.Attr = FakeAttr
        try:
            result = APP.handler({
                "routeKey": "GET /reminders/completed",
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}},
            }, None)
        finally:
            APP.TABLE = original
            APP.Key = original_key
            APP.Attr = original_attr
        self.assertEqual(result["statusCode"], 200)
        body = json.loads(result["body"])
        self.assertEqual(body["items"][0]["completedAt"], "2026-12-28T12:00:00Z")
        self.assertTrue(body["items"][0]["canUndo"])
        self.assertFalse(body["items"][1]["canUndo"])
        self.assertEqual(table.kwargs["Limit"], 500)
        self.assertTrue(table.kwargs["ConsistentRead"])
        self.assertEqual(APP.decode_cursor(body["nextCursor"]), {"PK": "USER#u", "SK": "REMINDER#next"})

    def test_history_resumes_dense_final_query_without_dropping_matches(self):
        rows = [{"PK": "USER#u", "SK": f"REMINDER#{i:03}"} for i in range(123)]
        event = self.event({})
        with patch.object(APP, "Key"), patch.object(APP, "Attr"), patch.object(APP, "TABLE") as table:
            table.query.side_effect = [
                {"Items": rows},
                {"Items": rows[50:100], "LastEvaluatedKey": rows[99]},
                {"Items": rows[100:]},
            ]
            ids = []
            for start in (0, 50, 100):
                page = json.loads(APP.completed_handler(event, None)["body"])
                request = table.query.call_args.kwargs
                self.assertEqual(request["Limit"], 50 if start else 500)
                if start:
                    self.assertEqual(request["ExclusiveStartKey"], rows[start - 1])
                self.assertLessEqual(len(page["items"]), 50)
                ids.extend(item["externalId"] for item in page["items"])
                event["queryStringParameters"] = {"cursor": page["nextCursor"]}
            self.assertIsNone(page["nextCursor"])
            self.assertEqual(ids, [f"{i:03}" for i in range(123)])

    def test_history_stays_dense_across_empty_blocks_and_retries(self):
        event = self.event({})
        ids = []
        evaluated = 0

        def query(Limit, ExclusiveStartKey=None, **kwargs):
            nonlocal evaluated
            start = int(ExclusiveStartKey["SK"].split("#")[1]) + 1 if ExclusiveStartKey else 0
            end = min(start + Limit, 1000)
            evaluated += end - start
            keys = [{"PK": "USER#u", "SK": f"REMINDER#{i:04}"} for i in range(start, end)]
            return {"Items": [key for i, key in enumerate(keys, start) if i % 100 < 50],
                    "LastEvaluatedKey": keys[-1] if end < 1000 else None}

        with patch.object(APP, "Key"), patch.object(APP, "Attr"), patch.object(APP, "TABLE") as table:
            table.query.side_effect = query
            for attempt in range(21):
                page = json.loads(APP.completed_handler(event, None)["body"])
                if attempt == 1:  # Lose the response and retry the same cursor.
                    continue
                ids.extend(int(item["externalId"]) for item in page["items"])
                if not page["nextCursor"]:
                    break
                event["queryStringParameters"] = {"cursor": page["nextCursor"]}
            self.assertIsNone(page["nextCursor"])
            self.assertEqual(ids, [i for i in range(1000) if i % 100 < 50])
            self.assertLessEqual(evaluated, 1000 + 450 + 50)  # One read-ahead and one retry.

    def test_history_follows_empty_storage_page_and_validates_hinted_cursor(self):
        key = {"PK": "USER#u", "SK": "REMINDER#large"}
        event = self.event({})
        with patch.object(APP, "Key"), patch.object(APP, "Attr"), patch.object(APP, "TABLE") as table:
            table.query.return_value = {"Items": [], "LastEvaluatedKey": key}
            page = json.loads(APP.completed_handler(event, None)["body"])
            self.assertEqual(APP.decode_cursor(page["nextCursor"]), key)
            event["queryStringParameters"] = {"cursor": page["nextCursor"]}
            APP.completed_handler(event, None)
            self.assertEqual(table.query.call_args.kwargs["ExclusiveStartKey"], key)
            for token in ("dense.", "dense." + APP.encode_cursor(dict(key, PK="USER#other"))):
                event["queryStringParameters"] = {"cursor": token}
                self.assertEqual(APP.completed_handler(event, None)["statusCode"], 400)
            self.assertEqual(table.query.call_count, 2)

    def test_cloud_priority_and_deadline_can_be_set_and_cleared(self):
        edit = {"externalId": "capture:one", "action": "edit", "text": "Test", "priority": 1,
                "dueAt": "2026-12-30T12:00:00Z"}
        self.assertEqual(APP.manage_handler(self.event(edit), None)["statusCode"], 200)
        self.assertEqual(APP.TABLE.item["dueAt"], edit["dueAt"])
        self.assertEqual(APP.TABLE.item["priority"], 1)
        for invalid in ({"priority": True}, {"priority": 10}, {"dueAt": "invalid"}):
            self.assertEqual(APP.manage_handler(self.event({**edit, **invalid}), None)["statusCode"], 400)
        self.assertEqual(APP.manage_handler(self.event(dict(edit, dueAt=None, priority=0)), None)["statusCode"], 200)
        self.assertIsNone(APP.TABLE.item["dueAt"])

    def test_apple_tasks_cannot_be_managed(self):
        APP.TABLE.item = {**APP.TABLE.item, "source": "APPLE_REMINDERS"}
        result = APP.handler(self.event({"externalId": "capture:one", "action": "archive"}), None)
        self.assertEqual(result["statusCode"], 409)

    def test_completed_items_are_accepted_for_history(self):
        payload = APP.parse_request({
            "body": '{"syncId":"s1","listName":"Floating Brain","items":[],'
            '"completedItems":[{"externalId":"done","text":"Done","completed":true}]}'
        })

        self.assertEqual([item["externalId"] for item in payload["completedItems"]], ["done"])


class NoStorageAccess:
    def __getattr__(self, name):
        raise AssertionError(f"invalid request must not access storage: {name}")


class RequestValidationTests(unittest.TestCase):
    routes = ("POST /reminders/sync", "POST /reminders/restore", "POST /reminders/complete", "POST /items/capture")

    def event(self, route, body, encoded=False):
        return {
            "routeKey": route,
            "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}},
            "body": body,
            "isBase64Encoded": encoded,
        }

    def assert_rejected_without_storage(self, event):
        with patch.object(APP, "TABLE", NoStorageAccess()), patch.object(APP, "S3", NoStorageAccess()):
            self.assertEqual(APP.handler(event, None)["statusCode"], 400)

    def test_json_body_must_be_an_object_for_every_mutation_route(self):
        for route in self.routes:
            for payload in ([], [1], None, "text", 7, True):
                with self.subTest(route=route, payload=payload):
                    self.assert_rejected_without_storage(self.event(route, json.dumps(payload)))

    def test_malformed_oversized_and_non_string_bodies_are_rejected(self):
        for route in self.routes:
            for body in ("{", "x" * (APP.MAX_BODY_BYTES + 1), {}, [], "\ud800", "[" * 2000 + "0" + "]" * 2000):
                with self.subTest(route=route, body_type=type(body).__name__, size=len(body)):
                    self.assert_rejected_without_storage(self.event(route, body))

    def test_base64_bodies_are_strictly_decoded_and_bounded(self):
        for route in self.routes:
            for body in ("not base64!!", base64.b64encode(b"\xff").decode(), "A" * (4 * ((APP.MAX_BODY_BYTES + 2) // 3) + 4)):
                with self.subTest(route=route, size=len(body)):
                    self.assert_rejected_without_storage(self.event(route, body, encoded=True))

    def test_sync_validates_every_item_before_any_storage_access(self):
        valid = {"externalId": "r1", "text": "Keep", "completed": False, "priority": 1}
        invalid_fields = [
            ("priority", value) for value in (True, False, "1", None, -1, 10, 1.5, float("nan"), float("inf"))
        ] + [
            (field, value)
            for field in ("createdAt", "modifiedAt", "dueAt")
            for value in (5, {}, [], "", "not-a-date", "2026-08-01", "2026-02-30T00:00:00Z")
        ] + [("externalId", "x" * 1024), ("externalId", "é" * 500), ("text", "\ud800")]
        for field, value in invalid_fields:
            invalid = {**valid, "externalId": "r2", field: value}
            payload = {"syncId": "s1", "listName": "Floating Brain", "items": [valid, invalid]}
            with self.subTest(field=field, value=value):
                self.assert_rejected_without_storage(self.event(self.routes[0], json.dumps(payload)))

    def test_completed_items_are_validated_before_archiving(self):
        payload = {
            "syncId": "s1", "listName": "Floating Brain", "items": [],
            "completedItems": [{"externalId": "done", "text": "Done", "completed": True, "modifiedAt": {}}],
        }
        self.assert_rejected_without_storage(self.event(self.routes[0], json.dumps(payload)))

    def test_sync_accepts_optional_dates_and_integer_priority_range(self):
        for priority in range(10):
            item = {
                "externalId": "r1", "text": "Keep", "completed": False, "priority": priority,
                "createdAt": "2026-08-01T00:00:00Z", "modifiedAt": "2026-08-01T01:30:00.123456+01:30", "dueAt": None,
            }
            payload = {"syncId": "s1", "listName": "Floating Brain", "items": [item]}
            with self.subTest(priority=priority):
                parsed = APP.parse_request(self.event(self.routes[0], json.dumps(payload)))
                self.assertEqual(parsed["items"], [item])

    def test_capture_validates_all_timestamps_before_writing(self):
        valid = {"id": "a-b", "text": "Capture", "capturedAt": "2026-08-01T00:00:00Z"}
        for value in (None, 1, {}, [], "", "not-a-date", "2026-02-30T00:00:00Z"):
            with self.subTest(value=value):
                payload = {"items": [valid, {**valid, "id": "c-d", "capturedAt": value}]}
                self.assert_rejected_without_storage(self.event(self.routes[3], json.dumps(payload)))

    def test_capture_metadata_validates_the_entire_batch_and_saves_atomically(self):
        task = {"id": "a-b", "text": "Call", "capturedAt": "2026-08-01T00:00:00Z",
                "dueAt": "2026-08-02T22:00:00Z", "priority": 1, "repeatFrequency": "weekly"}
        for bad in ({"repeatFrequency": "monthly"}, {"priority": True}, {"priority": -1}, {"dueAt": "03/04"}):
            batch = {"items": [task, {**task, "id": "other", **bad}]}
            self.assert_rejected_without_storage(self.event(self.routes[3], json.dumps(batch)))
        with patch.object(APP, "TABLE") as table:
            result = APP.handler(self.event(self.routes[3], json.dumps({"items": [task]})), None)
            self.assertEqual(result["statusCode"], 200)
            item = table.put_item.call_args.kwargs["Item"]
            self.assertEqual(item["dueAt"], task["dueAt"])
            self.assertEqual(item["priority"], 1)
            self.assertEqual(item["recurrence"], {"frequency": "weekly", "interval": 1})
            table.put_item.assert_called_once()

    def test_valid_base64_capture_is_accepted(self):
        class Table:
            def put_item(self, Item, ConditionExpression):
                self.item = Item

        payload = {"items": [{"id": "a-b", "text": "Capture", "capturedAt": "2026-08-01T00:00:00Z"}]}
        encoded = base64.b64encode(json.dumps(payload).encode()).decode()
        table = Table()
        with patch.object(APP, "TABLE", table):
            result = APP.handler(self.event(self.routes[3], encoded, encoded=True), None)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(table.item["SK"], "REMINDER#capture:ab")
        self.assertNotIn("expiresAt", table.item)

    def test_capture_retry_keeps_completed_record_and_reports_idempotence(self):
        class Table:
            def __init__(self):
                self.items = {
                    ("USER#u", "REMINDER#capture:ab"): {
                        "PK": "USER#u", "SK": "REMINDER#capture:ab",
                        "status": "COMPLETED", "text": "Original",
                        "source": "SHARE_EXTENSION",
                    }
                }
                self.writes = 0

            def put_item(self, Item, ConditionExpression):
                key = (Item["PK"], Item["SK"])
                if key in self.items and ConditionExpression == "attribute_not_exists(PK)":
                    error = Exception()
                    error.response = {"Error": {"Code": "ConditionalCheckFailedException"}}
                    raise error
                self.writes += 1
                self.items[key] = Item

        table = Table()
        payload = {"items": [{
            "id": "a-b", "text": "Changed after timeout",
            "capturedAt": "2026-08-01T00:00:00Z",
        }]}
        with patch.object(APP, "TABLE", table):
            result = APP.capture_handler(self.event(self.routes[3], json.dumps(payload)), None)

        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(json.loads(result["body"]), {"captured": 0, "idempotent": True})
        self.assertEqual(table.writes, 0)
        self.assertEqual(table.items[("USER#u", "REMINDER#capture:ab")]["text"], "Original")

    def test_capture_batch_writes_new_items_and_skips_retries(self):
        class Table:
            def __init__(self):
                self.items = {("USER#u", "REMINDER#capture:old"): {"status": "ACTIVE"}}
                self.writes = 0

            def put_item(self, Item, ConditionExpression):
                key = (Item["PK"], Item["SK"])
                if key in self.items and ConditionExpression == "attribute_not_exists(PK)":
                    error = Exception()
                    error.response = {"Error": {"Code": "ConditionalCheckFailedException"}}
                    raise error
                self.writes += 1
                self.items[key] = Item

        table = Table()
        payload = {"items": [
            {"id": "old", "text": "Retry", "capturedAt": "2026-08-01T00:00:00Z"},
            {"id": "new", "text": "New", "capturedAt": "2026-08-01T00:00:00Z"},
        ]}
        with patch.object(APP, "TABLE", table):
            result = APP.capture_handler(self.event(self.routes[3], json.dumps(payload)), None)

        self.assertEqual(json.loads(result["body"]), {"captured": 1, "idempotent": True})
        self.assertEqual(table.writes, 1)

    def test_restore_and_complete_reject_oversized_identifiers(self):
        for route in self.routes[1:3]:
            with self.subTest(route=route):
                self.assert_rejected_without_storage(self.event(route, json.dumps({"externalId": "x" * 1024})))

    def test_active_cursor_cannot_change_user_or_entity_partition(self):
        for key in (
            {"PK": "USER#another", "SK": "REMINDER#r1"},
            {"PK": "USER#u", "SK": "SYNC#STATE"},
            {"PK": "USER#u", "SK": "DAILY#2026-08-01"},
            {"PK": "USER#u", "SK": "REMINDER#r1", "extra": "value"},
            {"PK": "USER#u", "SK": "REMINDER#" + "x" * 1024},
        ):
            event = self.event("GET /reminders/active", None)
            event["queryStringParameters"] = {"cursor": APP.encode_cursor(key)}
            with self.subTest(key=key):
                self.assert_rejected_without_storage(event)

    def test_active_cursor_rejects_malformed_encoding(self):
        for cursor in ("", "é", "x" * 4097, [], 7, "%%%"):
            event = self.event("GET /reminders/active", None)
            event["queryStringParameters"] = {"cursor": cursor}
            with self.subTest(cursor=cursor):
                self.assert_rejected_without_storage(event)

    def test_active_cursor_rejects_deeply_nested_json_before_storage(self):
        raw_cursor = "[" * 1500 + "]" * 1500
        cursor = base64.urlsafe_b64encode(raw_cursor.encode()).decode().rstrip("=")
        self.assertLessEqual(len(cursor), 4096)
        event = self.event("GET /reminders/active", None)
        event["queryStringParameters"] = {"cursor": cursor}
        self.assert_rejected_without_storage(event)


class ActiveReminderTests(unittest.TestCase):
    def test_active_reminder_items_exclude_deleted_and_empty_records(self):
        items = APP.active_reminder_items([
            {"SK": "REMINDER#active", "status": "ACTIVE", "text": "Keep", "priority": 1},
            {"SK": "REMINDER#deleted", "status": "DELETED", "text": "Gone"},
            {"SK": "REMINDER#empty", "status": "ACTIVE", "text": "  "},
        ])

        self.assertEqual(items, [{
            "externalId": "active",
            "text": "Keep",
            "completed": False,
            "createdAt": None,
            "modifiedAt": None,
            "dueAt": None,
            "priority": 1,
        }])

    def test_cursor_round_trips_dynamodb_key(self):
        key = {"PK": "USER#u", "SK": "REMINDER#task-1"}
        self.assertEqual(APP.decode_cursor(APP.encode_cursor(key)), key)

    def test_active_items_expose_source_when_present(self):
        items = APP.active_reminder_items([
            {"SK": "REMINDER#cloud", "status": "ACTIVE", "text": "Cloud", "source": "PHOTON"},
            {"SK": "REMINDER#apple", "status": "ACTIVE", "text": "Apple", "source": "APPLE_REMINDERS"},
        ])

        self.assertEqual([item["source"] for item in items], ["PHOTON", "APPLE_REMINDERS"])

    def test_invalid_cursor_is_rejected(self):
        self.assertIsNone(APP.decode_cursor("not-a-cursor"))

    def test_deleted_items_are_exposed_for_archive_view(self):
        items = APP.deleted_reminder_items([
            {"SK": "REMINDER#old", "status": "DELETED", "text": "Old", "source": "APPLE_REMINDERS"},
            {"SK": "REMINDER#active", "status": "ACTIVE", "text": "Keep"},
        ])
        self.assertEqual(items[0]["externalId"], "old")
        self.assertEqual(items[0]["source"], "APPLE_REMINDERS")

    def test_restore_rejects_non_apple_sources(self):
        class Table:
            def get_item(self, **kwargs):
                return {"Item": {"SK": "REMINDER#capture", "status": "DELETED", "source": "SHARE_EXTENSION"}}

        original = APP.TABLE
        table = Table()
        APP.TABLE = table
        try:
            result = APP.restore_handler({
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}},
                "body": '{"externalId":"capture"}',
            }, None)
        finally:
            APP.TABLE = original
        self.assertEqual(result["statusCode"], 409)

    def test_complete_marks_cloud_task_completed(self):
        class Table:
            def __init__(self):
                self.item = {"PK": "USER#u", "SK": "REMINDER#capture", "status": "ACTIVE", "source": "PHOTON"}
            def get_item(self, **kwargs):
                return {"Item": self.item}
            def put_item(self, Item, **kwargs):
                self.item = Item

        original = APP.TABLE
        table = Table()
        APP.TABLE = table
        try:
            result = APP.complete_handler({
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}},
                "body": '{"externalId":"capture"}',
            }, None)
        finally:
            APP.TABLE = original
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(table.item["status"], "COMPLETED")
        self.assertIn("completedAt", table.item)

    def test_complete_rejects_apple_task(self):
        class Table:
            def get_item(self, **kwargs):
                return {"Item": {"status": "ACTIVE", "source": "APPLE_REMINDERS"}}

        original = APP.TABLE
        APP.TABLE = Table()
        try:
            result = APP.complete_handler({
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}},
                "body": '{"externalId":"apple"}',
            }, None)
        finally:
            APP.TABLE = original
        self.assertEqual(result["statusCode"], 409)


class DailySelectionTests(unittest.TestCase):
    reminders = [
        {"SK": "REMINDER#one", "status": "ACTIVE", "text": "One", "priority": 1},
        {"SK": "REMINDER#two", "status": "ACTIVE", "text": "Two", "priority": 0},
        {"SK": "REMINDER#three", "status": "ACTIVE", "text": "Three", "priority": 2},
        {"SK": "REMINDER#done", "status": "COMPLETED", "text": "Done", "priority": 0},
    ]

    def test_snoozed_tasks_are_excluded_until_they_are_due(self):
        reminders = [
            {"SK": "REMINDER#sleep", "status": "ACTIVE", "text": "Sleep", "snoozedUntil": "2099-01-01T00:00:00Z"},
            {"SK": "REMINDER#ready", "status": "ACTIVE", "text": "Ready"},
        ]
        selected = APP.daily_selection_items("u", "2026-08-18", reminders)
        self.assertEqual([row["externalId"] for row in selected], ["ready"])
        delivery = APP._when("2098-12-31T19:00:00-05:00")
        due = APP.daily_selection_items("u", "2098-12-31", reminders, delivery=delivery)
        self.assertEqual({row["externalId"] for row in due}, {"ready", "sleep"})
        self.assertFalse(APP._is_snoozed(reminders[0], delivery))

    def test_selection_is_deterministic_and_contains_at_most_three_active_items(self):
        first = APP.daily_selection_items("u", "2026-08-18", self.reminders)
        second = APP.daily_selection_items("u", "2026-08-18", list(reversed(self.reminders)))

        self.assertEqual(first, second)
        self.assertEqual(len(first), 3)
        self.assertEqual([item["slot"] for item in first], [1, 2, 3])
        self.assertNotIn("done", {item["externalId"] for item in first})

    def test_selection_avoids_items_selected_within_the_previous_two_days(self):
        recent = [{
            "selectionDate": "2026-08-17",
            "items": [{"externalId": "one"}],
        }]

        reminders = self.reminders[:3] + [
            {"SK": "REMINDER#four", "status": "ACTIVE", "text": "Four", "priority": 0},
        ]
        selected = APP.daily_selection_items("u", "2026-08-18", reminders, recent)

        self.assertNotIn("one", {item["externalId"] for item in selected})

    def test_selection_allows_items_older_than_two_days(self):
        recent = [{
            "selectionDate": "2026-08-15",
            "items": [{"externalId": "one"}],
        }]

        selected = APP.daily_selection_items("u", "2026-08-18", self.reminders[:3], recent)

        self.assertEqual({item["externalId"] for item in selected}, {"one", "two", "three"})

    def test_same_day_item_is_not_regenerated(self):
        item = APP.daily_selection_item("u", "2026-08-18", "2026-08-18T06:00:00Z", self.reminders)

        self.assertEqual(item["PK"], "USER#u")
        self.assertEqual(item["SK"], "DAILY#2026-08-18")
        self.assertEqual(item["entityType"], "DAILY_SELECTION")
        self.assertEqual(item["selectionDate"], "2026-08-18")
        self.assertEqual(item["generatedAt"], "2026-08-18T06:00:00Z")
        self.assertEqual(item["expiresAt"], 1787205600)

    def test_daily_endpoint_returns_existing_server_selection(self):
        class ExistingSelectionTable:
            def get_item(self, **kwargs):
                return {"Item": {
                    "selectionDate": "2026-08-18",
                    "generatedAt": "2026-08-18T06:00:00Z",
                    "items": [{"slot": 1, "externalId": "one", "text": "One", "priority": APP.Decimal("1")}],
                }}

        original_table = APP.TABLE
        APP.TABLE = ExistingSelectionTable()
        try:
            result = APP.daily_handler({
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}}
            }, None)
        finally:
            APP.TABLE = original_table

        self.assertEqual(result["statusCode"], 200)
        self.assertIn('"source": "server"', result["body"])
        self.assertIn('"externalId": "one"', result["body"])
        self.assertIn('"priority": 1', result["body"])

    def test_cloud_completion_keeps_slots_and_account_partition(self):
        reads = []

        class CloudTable:
            def get_item(self, Key, ConsistentRead):
                reads.append((Key["PK"], Key["SK"], ConsistentRead))
                if Key["SK"] == "REMINDER#capture:1":
                    return {"Item": {"source": "SHARE_EXTENSION", "status": "COMPLETED"}}
                return {}

        selection = {"items": [
            {"slot": 1, "externalId": "capture:1", "text": "First"},
            {"slot": 2, "externalId": "missing", "text": "Second"},
        ]}
        items = APP._current_daily_items(selection, CloudTable(), "USER#test")
        self.assertEqual(reads, [("USER#test", "REMINDER#capture:1", True),
                                 ("USER#test", "REMINDER#missing", True)])
        self.assertEqual(items[0], dict(selection["items"][0], completed=True, source="SHARE_EXTENSION"))
        self.assertEqual(items[1], selection["items"][1])
        self.assertNotIn("completed", selection["items"][0])

    def test_daily_endpoint_overlays_current_completion_and_source(self):
        class ExistingSelectionTable:
            def get_item(self, **kwargs):
                if kwargs.get("Key", {}).get("SK") == "REMINDER#one":
                    return {"Item": {
                        "SK": "REMINDER#one",
                        "status": "COMPLETED",
                        "text": "Renamed",
                        "source": "APPLE_REMINDERS",
                        "priority": 1,
                    }}
                return {"Item": {
                    "selectionDate": "2026-08-18",
                    "generatedAt": "2026-08-18T06:00:00Z",
                    "items": [{"slot": 1, "externalId": "one", "text": "Old", "priority": 1}],
                }}

        original_table = APP.TABLE
        APP.TABLE = ExistingSelectionTable()
        try:
            result = APP.daily_handler({
                "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "u"}}}}
            }, None)
        finally:
            APP.TABLE = original_table

        payload = json.loads(result["body"])
        self.assertEqual(payload["items"], [{
            "slot": 1,
            "externalId": "one",
            "text": "Renamed",
            "priority": 1,
            "completed": True,
            "source": "APPLE_REMINDERS",
        }])

    def test_timezone_controls_the_selection_date(self):
        from datetime import datetime, timezone

        instant = datetime(2026, 8, 19, 2, 30, tzinfo=timezone.utc)

        self.assertEqual(APP.selection_date(instant, "America/Los_Angeles"), "2026-08-18")

    def test_existing_selection_is_returned_without_query_or_write(self):
        class ExistingSelectionTable:
            def get_item(self, **kwargs):
                return {"Item": {"selectionDate": "2026-08-18", "items": []}}

            def query(self, **kwargs):
                raise AssertionError("existing selections must not query reminders")

            def put_item(self, **kwargs):
                raise AssertionError("existing selections must not be written")

        result = APP.ensure_daily_selection(
            "u", date_key="2026-08-18", generated_at="ignored", table=ExistingSelectionTable()
        )

        self.assertEqual(result["selectionDate"], "2026-08-18")

    def test_scheduled_handler_materializes_for_configured_user(self):
        class ExistingSelectionTable:
            def get_item(self, **kwargs):
                return {"Item": {
                    "selectionDate": "2026-08-18",
                    "generatedAt": "2026-08-18T06:00:00Z",
                    "items": [],
                }}

        original_table = APP.TABLE
        original_user_id = APP.os.environ.get("DAILY_SELECTION_USER_ID")
        APP.TABLE = ExistingSelectionTable()
        APP.os.environ["DAILY_SELECTION_USER_ID"] = "u"
        try:
            result = APP.handler({
                "source": "aws.scheduler",
                "detail-type": "DailySelection",
            }, None)
        finally:
            APP.TABLE = original_table
            if original_user_id is None:
                APP.os.environ.pop("DAILY_SELECTION_USER_ID", None)
            else:
                APP.os.environ["DAILY_SELECTION_USER_ID"] = original_user_id

        self.assertEqual(result["statusCode"], 200)
        self.assertIn('"source": "scheduled-server-generation"', result["body"])

    def test_scheduled_handler_skips_before_user_is_configured(self):
        original_user_id = APP.os.environ.pop("DAILY_SELECTION_USER_ID", None)
        try:
            result = APP.handler({
                "source": "aws.scheduler",
                "detail-type": "DailySelection",
            }, None)
        finally:
            if original_user_id is not None:
                APP.os.environ["DAILY_SELECTION_USER_ID"] = original_user_id

        self.assertEqual(result["statusCode"], 200)
        self.assertIn('"skipped": true', result["body"])


if __name__ == "__main__":
    unittest.main()
