import json
import pathlib
import sys
import unittest
from unittest.mock import MagicMock, patch

with patch.object(sys, "path", [str(pathlib.Path(__file__).parents[1] / "lambda")] + sys.path):
    import agent_mutations as mod


class AgentChanges(unittest.TestCase):
    def setUp(self):
        self.auth = {"owner": "one", "integrationId": "agent", "scopes": "tasks:edit"}
        self.event = {"requestContext": {"authorizer": {"lambda": self.auth}},
                      "headers": {"Idempotency-Key": "unique-request"}}
        self.task = {"PK": "USER#one", "SK": "REMINDER#task", "source": "AI", "text": "Old",
                     "status": "ACTIVE", "modifiedAt": "2026-01-01T00:00:00Z"}
        self.body = {"action": "edit", "externalId": "task", "modifiedAt": self.task["modifiedAt"], "text": "Private title"}
        self.rows = {self.task["SK"]: self.task}
        self.table = MagicMock()
        self.table.name = "tasks"
        self.table.get_item.side_effect = self.read
        self.write = self.table.meta.client.transact_write_items
        patcher = patch.object(mod, "TABLE", self.table)
        patcher.start()
        self.addCleanup(patcher.stop)

    def read(self, Key, ConsistentRead):
        self.assertEqual(Key["PK"], "USER#one")
        self.assertTrue(ConsistentRead)
        return {"Item": self.rows[Key["SK"]]} if Key["SK"] in self.rows else {}

    def send(self, **changes):
        self.event["body"] = json.dumps(dict(self.body, **changes))
        return mod.handler(self.event, None)

    def test_read_suggestion_and_complete_do_not_authorize_edit(self):
        for scope in ("tasks:read,suggestions:write", "tasks:complete", ""):
            self.auth["scopes"] = scope
            self.assertEqual(self.send()["statusCode"], 403)
        self.auth["scopes"] = "tasks:edit"
        self.assertEqual(self.send(action="complete")["statusCode"], 403)
        self.assertEqual(self.send(action="delete")["statusCode"], 403)
        self.table.get_item.assert_not_called()
        self.write.assert_not_called()

    def test_atomic_edit_redacted_receipt_and_replay(self):
        first = self.send(priority=1, dueAt=None)
        self.assertEqual(first["statusCode"], 200)
        check, update, receipt = self.write.call_args.kwargs["TransactItems"]
        guard = check["ConditionCheck"]
        self.assertEqual(guard["Key"], {"PK": "USER#one", "SK": "INTEGRATION#agent"})
        self.assertIn("expiresAt > :now", guard["ConditionExpression"])
        self.assertEqual(guard["ExpressionAttributeValues"][":scope"], "tasks:edit")
        self.assertEqual(update["Put"]["Item"]["text"], "Private title")
        self.assertEqual(update["Put"]["ExpressionAttributeValues"][":old"], self.body["modifiedAt"])
        audit = receipt["Put"]["Item"]
        for secret in ("Private title", "unique-request", "REMINDER#task"):
            self.assertNotIn(secret, json.dumps(audit))
        self.rows[audit["SK"]] = audit
        self.assertEqual(self.send(dueAt=None, priority=1), first)
        self.assertEqual(self.send(text="Different")["statusCode"], 409)
        self.write.assert_called_once()

    def test_complete_clears_snooze_and_rejects_payload_edits(self):
        self.auth["scopes"] = "tasks:complete"
        self.task["snoozedUntil"] = "2099-01-01T00:00:00Z"
        self.assertEqual(self.send(action="complete")["statusCode"], 400)
        del self.body["text"]
        self.assertEqual(self.send(action="complete")["statusCode"], 200)
        row = self.write.call_args.kwargs["TransactItems"][1]["Put"]["Item"]
        self.assertEqual(row["status"], "COMPLETED")
        self.assertEqual(row["completedAt"], row["modifiedAt"])
        self.assertNotIn("snoozedUntil", row)

    def test_unavailable_tasks_and_cross_owner_input_never_write(self):
        for change in ({"owner": "other"}, {"priority": True}, {"text": " "}, {"dueAt": "later"}, {"status": "ACTIVE"}):
            self.assertEqual(self.send(**change)["statusCode"], 400)
        for change in ({"status": "COMPLETED"}, {"source": "APPLE_REMINDERS"}, {"recurrence": {"frequency": "daily"}},
                       {"modifiedAt": "newer"}):
            self.rows[self.task["SK"]] = dict(self.task, **change)
            self.assertEqual(self.send()["statusCode"], 409)
        self.assertEqual(self.send(externalId="missing")["statusCode"], 409)
        self.event["headers"] = {}
        self.assertEqual(self.send()["statusCode"], 400)
        self.write.assert_not_called()

    def test_revocation_or_revision_conflict_has_no_success_receipt(self):
        error = Exception()
        error.response = {"Error": {"Code": "TransactionCanceledException"}}
        self.write.side_effect = error
        self.assertEqual(self.send()["statusCode"], 409)
        self.assertEqual(self.table.get_item.call_count, 3)
