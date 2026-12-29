import json
import pathlib
import sys
import unittest
from datetime import datetime, timezone
from unittest.mock import patch

with patch.object(sys, "path", [str(pathlib.Path(__file__).parents[1] / "lambda")] + sys.path):
    import morning


class MorningTests(unittest.TestCase):
    def setUp(self):
        self.app = morning.app
        clock = patch.object(morning, "datetime", wraps=datetime)
        clock.start().now.return_value = datetime(2026, 12, 24, 23, tzinfo=timezone.utc)
        self.addCleanup(clock.stop)
        self.event = {"requestContext": {"authorizer": {"jwt": {"claims": {"sub": "owner"}}}},
                      "body": json.dumps({"deliveryAt": "2026-12-25T13:00:00Z"})}

    def test_next_morning_reserves_tomorrows_selection_instead_of_repeating_today(self):
        rows = [{"SK": "REMINDER#" + char, "text": char, "status": "ACTIVE"} for char in "abcdef"]
        previous = [{"selectionDate": "2026-12-24", "items": [{"externalId": char} for char in "abc"]}]
        with patch.object(self.app, "TABLE") as table, patch.object(self.app, "_query_all_reminders", return_value=rows), \
             patch.object(self.app, "_query_recent_daily_selections", return_value=previous), \
             patch.object(self.app, "archive_history_event"):
            table.get_item.return_value = {}
            payload = json.loads(morning.notification_handler(self.event, None)["body"])
            saved = table.put_item.call_args.kwargs["Item"]
            self.assertEqual(saved["SK"], "DAILY#2026-12-25")
            self.assertEqual(saved["items"], payload["items"])
            self.assertEqual({x["externalId"] for x in saved["items"]}, set("def"))

    def test_reserved_slots_use_the_delivery_instant_for_snoozes(self):
        with patch.object(self.app, "TABLE") as table:
            table.get_item.side_effect = [
                {"Item": {"selectionDate": "2026-12-25", "generatedAt": "now",
                          "items": [{"slot": 1, "externalId": "later"}, {"slot": 2, "externalId": "due"}]}},
                {"Item": {"text": "Later", "status": "ACTIVE", "snoozedUntil": "2026-12-25T13:01:00Z"}},
                {"Item": {"text": "Due", "status": "ACTIVE", "snoozedUntil": "2026-12-25T08:00:00-05:00"}},
            ]
            result = morning.notification_handler(self.event, None)
            rows = json.loads(result["body"])["items"]
            self.assertEqual([(r["slot"], r["text"]) for r in rows], [(1, "Due")])

    def test_existing_edited_order_is_preserved(self):
        with patch.object(self.app, "TABLE") as table:
            table.get_item.side_effect = [{"Item": {"selectionDate": "2026-12-25", "generatedAt": "now",
                "items": [{"slot": 1, "externalId": "b"}, {"slot": 2, "externalId": "a"}]}},
                {"Item": {"text": "B", "status": "ACTIVE"}}, {"Item": {"text": "A", "status": "ACTIVE"}}]
            result = morning.notification_handler(self.event, None)
            self.assertEqual([item["text"] for item in json.loads(result["body"])["items"]], ["B", "A"])
            table.put_item.assert_not_called()

    def test_no_active_tasks_does_not_pin_empty_tomorrow(self):
        with patch.object(self.app, "TABLE") as table, patch.object(self.app, "_query_all_reminders", return_value=[]), \
             patch.object(self.app, "_query_recent_daily_selections", return_value=[]):
            table.get_item.return_value = {}
            self.assertEqual(json.loads(morning.notification_handler(self.event, None)["body"])["items"], [])
            table.put_item.assert_not_called()

    def test_rejects_untrusted_and_distant_requests(self):
        self.assertEqual(morning.notification_handler({}, None)["statusCode"], 401)
        for value in ["invalid", "2026-12-22T13:00:00Z", "2026-12-29T13:00:00Z"]:
            self.event["body"] = json.dumps({"deliveryAt": value})
            self.assertEqual(morning.notification_handler(self.event, None)["statusCode"], 400)
