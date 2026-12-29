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

    def test_missing_auth_and_malformed_cursor_fail_before_query(self):
        self.assertEqual(mod.export_handler({"requestContext": {}}, None)["statusCode"], 401)
        self.event["queryStringParameters"] = {"cursor": "bad"}
        self.assertEqual(mod.export_handler(self.event, None)["statusCode"], 400)
        self.table.query.assert_not_called()
