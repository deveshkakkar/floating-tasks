import importlib.util
import json
import pathlib
import sys
import unittest
from unittest.mock import MagicMock, patch

path = pathlib.Path(__file__).parents[1] / "lambda" / "account_export.py"
spec = importlib.util.spec_from_file_location("account_export", path)
mod = importlib.util.module_from_spec(spec)
with patch.object(sys, "path", [str(path.parent)] + sys.path):
    spec.loader.exec_module(mod)


class ExportTests(unittest.TestCase):
    def setUp(self):
        self.table = MagicMock()
        mod.TABLE = self.table
        key = patch.object(mod.app, "Key", MagicMock())
        key.start()
        self.addCleanup(key.stop)
        self.event = {
            "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "owner"}}}},
            "queryStringParameters": {},
        }

    def test_owner_export_allowlists_records_and_excludes_secrets(self):
        self.table.query.return_value = {"Items": [
            {"PK": "USER#owner", "SK": "REMINDER#one", "status": "ACTIVE", "text": "Task",
             "source": "AI", "tokenDigest": "secret", "expiresAt": 123},
            {"PK": "USER#owner", "SK": "REMINDER#gone", "status": "REMOVED", "text": "Gone"},
            {"PK": "USER#owner", "SK": "DAILY#2026-12-27", "selectionDate": "2026-12-27",
             "generatedAt": "2026-12-27T10:00:00Z", "items": [{"slot": 1, "externalId": "one", "text": "Task"}]},
            {"PK": "USER#owner", "SK": "INTEGRATION#abc", "entityType": "INTEGRATION", "id": "abc",
             "name": "Desk", "scopes": ["tasks:read"], "tokenDigest": "secret"},
            {"PK": "USER#owner", "SK": "SYNC#STATE", "lastSyncAt": "secret"},
        ]}
        result = mod.export_handler(self.event, None)
        body = json.loads(result["body"])
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual([item["type"] for item in body["items"]], ["task", "dailySelection", "integration"])
        self.assertIn("no-store", result["headers"]["cache-control"])
        serialized = json.dumps(body)
        self.assertNotIn("secret", serialized)
        self.assertNotIn("USER#owner", serialized)
        self.assertNotIn("SYNC#STATE", serialized)

    def test_agent_activity_excludes_task_and_request_digests(self):
        row = {"SK": "AGENT_CHANGE#secret", "integrationId": "desk", "action": "edit",
               "createdAt": "now", "taskDigest": "secret", "digest": "secret"}
        self.assertEqual(mod._safe_record(row), {"type": "agentChange", "integrationId": "desk",
                                                "action": "edit", "createdAt": "now"})

    def test_cursor_is_owner_bound_and_paginates(self):
        key = {"PK": "USER#owner", "SK": "REMINDER#one"}
        self.table.query.side_effect = [
            {"Items": [{"PK": "USER#owner", "SK": "REMINDER#one", "status": "COMPLETED", "text": "One"}],
             "LastEvaluatedKey": key},
            {"Items": [{"PK": "USER#owner", "SK": "REMINDER#two", "status": "ACTIVE", "text": "Two"}]},
        ]
        first = json.loads(mod.export_handler(self.event, None)["body"])
        self.assertTrue(first["nextCursor"])
        self.event["queryStringParameters"] = {"cursor": first["nextCursor"]}
        second = json.loads(mod.export_handler(self.event, None)["body"])
        self.assertEqual(second["items"][0]["id"], "two")
        self.assertEqual(self.table.query.call_args.kwargs["ExclusiveStartKey"], key)

    def test_large_export_retries_empty_page_and_preserves_order(self):
        hidden = {"PK": "USER#owner", "SK": "REMINDER#hidden", "status": "REMOVED"}
        rows = [{"PK": "USER#owner", "SK": f"SUGGESTION#{i:04}", "id": str(i),
                 "status": "PENDING", "tokenDigest": "secret"} for i in range(501)]
        hidden_key = {"PK": hidden["PK"], "SK": hidden["SK"]}
        key = {k: rows[499][k] for k in ("PK", "SK")}
        self.table.query.side_effect = [
            {"Items": [hidden, dict(rows[0], PK="USER#other")], "LastEvaluatedKey": hidden_key},
            TimeoutError(),
            {"Items": rows[:500], "LastEvaluatedKey": key},
            {"Items": rows[500:]},
        ]
        empty = json.loads(mod.export_handler(self.event, None)["body"])
        self.assertEqual(empty, {"items": [], "nextCursor": mod.app.encode_cursor(hidden_key)})
        self.event["queryStringParameters"] = {"cursor": empty["nextCursor"]}
        with self.assertRaises(TimeoutError):
            mod.export_handler(self.event, None)
        first = json.loads(mod.export_handler(self.event, None)["body"])
        self.event["queryStringParameters"] = {"cursor": first["nextCursor"]}
        last = json.loads(mod.export_handler(self.event, None)["body"])
        self.assertIsNone(last["nextCursor"])
        self.assertEqual([r["id"] for r in first["items"] + last["items"]], list(map(str, range(501))))
        self.assertNotIn("secret", json.dumps([first, last]))
        calls = self.table.query.call_args_list
        self.assertEqual([c.kwargs.get("ExclusiveStartKey") for c in calls], [None, hidden_key, hidden_key, key])
        for call in calls:
            self.assertEqual(call.kwargs["Limit"], 500)
            self.assertIs(call.kwargs["ConsistentRead"], True)

    def test_escaped_nested_records_resume_by_source_key_even_on_final_query(self):
        rows = [{"PK": "USER#owner", "SK": "SUGGESTION#" + "🔥" * 240 + str(i),
                 "id": str(i), "status": "ACCEPTED",
                 "picks": [{"text": "🔥" * 60000, "digest": "secret"}]} for i in range(4)]
        self.table.query.side_effect = [
            {"Items": [rows[0], dict(rows[0], SK=rows[0]["SK"] + "a", status="hidden"), *rows[1:]]},
            {"Items": rows[2:]},
        ]
        found = []
        for _ in range(2):
            result = mod.export_handler(self.event, None)
            self.assertEqual(result["statusCode"], 200)
            self.assertLessEqual(len(result["body"].encode()), 2 * 1024 * 1024)
            self.assertNotIn("secret", result["body"])
            page = json.loads(result["body"])
            found.extend(page["items"])
            self.event["queryStringParameters"] = {"cursor": page["nextCursor"]}
        self.assertIsNone(page["nextCursor"])
        self.assertEqual(found, [mod._safe_record(row) for row in rows])
        self.assertEqual(self.table.query.call_args.kwargs["ExclusiveStartKey"],
                         {"PK": "USER#owner", "SK": rows[1]["SK"]})

    def test_single_oversized_record_fails_without_leaking_or_skipping_it(self):
        row = {"PK": "USER#owner", "SK": "DAILY#one",
               "items": [{"externalId": "private", "text": "\x00" * 360000}]}
        self.table.query.return_value = {"Items": [row]}
        result = mod.export_handler(self.event, None)
        self.assertEqual(result["statusCode"], 502)
        self.assertEqual(json.loads(result["body"]), {"error": "export_item_too_large"})

    def test_other_owner_cursor_fails_before_query(self):
        self.event["queryStringParameters"] = {
            "cursor": mod.app.encode_cursor({"PK": "USER#other", "SK": "REMINDER#one"})}
        self.assertEqual(mod.export_handler(self.event, None)["statusCode"], 400)
        self.table.query.assert_not_called()

    def test_missing_auth_and_malformed_cursor_fail_before_query(self):
        self.assertEqual(mod.export_handler({"requestContext": {}}, None)["statusCode"], 401)
        self.event["queryStringParameters"] = {"cursor": "bad"}
        self.assertEqual(mod.export_handler(self.event, None)["statusCode"], 400)
        self.table.query.assert_not_called()
