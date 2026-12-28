import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location("recurrence", pathlib.Path(__file__).parents[1] / "lambda" / "app.py")
recurrence = importlib.util.module_from_spec(spec)
spec.loader.exec_module(recurrence)
next_due = lambda base, rule: recurrence.next_due(base, rule, base)
validate_rule = recurrence.validate_rule

class RecurrenceTests(unittest.TestCase):
    def test_daily_weekly_and_custom_rules(self):
        base = "2026-12-27T09:00:00Z"
        self.assertEqual(next_due(base, {"frequency": "daily", "interval": 1}), "2026-12-28T09:00:00Z")
        self.assertEqual(next_due(base, {"frequency": "weekly", "interval": 2}), "2027-01-10T09:00:00Z")
        self.assertEqual(next_due(base, {"frequency": "custom", "interval": 3, "unit": "days"}), "2026-12-30T09:00:00Z")

    def test_rule_validation_is_strict(self):
        self.assertIsNone(validate_rule(None))
        with self.assertRaises(ValueError):
            validate_rule({"frequency": "monthly", "interval": 1})
        with self.assertRaises(ValueError):
            validate_rule({"frequency": "custom", "interval": 1})


    def test_completion_advances_once_and_preserves_the_original(self):
        from unittest.mock import patch
        import json
        row = {"PK":"USER#u", "SK":"REMINDER#test", "text":"Weekly", "source":"AI",
               "status":"ACTIVE", "modifiedAt":"initial", "dueAt":"2026-03-07T17:00:00Z",
               "recurrence":{"frequency":"daily","interval":1}}
        event = {"requestContext":{"authorizer":{"jwt":{"claims":{"sub":"u"}}}},
                 "body": json.dumps({"externalId":"test"})}
        with patch.object(recurrence, "TABLE") as table, patch.object(recurrence, "archive_history_event"), \
             patch.object(recurrence, "now_iso", return_value="2026-03-07T18:00:00Z"), \
             patch.dict(recurrence.os.environ, {"SELECTION_TIME_ZONE":"America/Los_Angeles"}):
            table.get_item.return_value = {"Item":row}
            first = recurrence.complete_handler(event,None)
            transaction = table.meta.client.transact_write_items
            old, new = transaction.call_args.kwargs["TransactItems"]
            self.assertEqual(old["Put"]["Item"]["status"], "COMPLETED")
            self.assertEqual(new["Put"]["Item"]["dueAt"], "2026-03-08T16:00:00Z")
            self.assertEqual(new["Put"]["Item"]["status"], "ACTIVE")
            table.get_item.return_value = {"Item":old["Put"]["Item"]}
            self.assertEqual(first, recurrence.complete_handler(event,None))
            transaction.assert_called_once()

    def test_completed_pin_advances_tomorrows_reservation_in_the_same_transaction(self):
        from unittest.mock import patch
        import json
        row = {"PK": "USER#me", "SK": "REMINDER#one", "text": "Walk", "source": "AI",
               "status": "ACTIVE", "modifiedAt": "old",
               "recurrence": {"frequency": "daily", "interval": 1, "alwaysInclude": True}}
        reserved = {"PK": "USER#me", "SK": "DAILY#" + recurrence._tomorrow(), "generatedAt": "original",
                    "items": [{"externalId": "one", "pinned": True, "slot": 1}]}
        event = {"requestContext": {"authorizer": {"jwt": {"claims": {"sub": "me"}}}},
                 "body": json.dumps({"externalId": "one"})}
        with patch.object(recurrence, "TABLE") as table, patch.object(recurrence, "archive_history_event"):
            table.get_item.side_effect = [{"Item": row}, {"Item": reserved}]
            response = recurrence.complete_handler(event, None)
            self.assertEqual(response["statusCode"], 200)
            future, done, following = table.meta.client.transact_write_items.call_args.kwargs["TransactItems"]
            next_id = json.loads(response["body"])["nextOccurrence"]
            self.assertEqual(future["Put"]["Item"]["items"][0]["externalId"], next_id)
            self.assertTrue(following["Put"]["Item"]["recurrence"]["alwaysInclude"])
            self.assertEqual(done["Put"]["Item"]["status"], "COMPLETED")
