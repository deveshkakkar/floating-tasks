import importlib.util
import json
import pathlib
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("editor", pathlib.Path(__file__).parents[1] / "lambda/app.py")
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)


class EditTodayTests(unittest.TestCase):
    def setUp(self):
        self.date = app.selection_date()
        self.daily = {"PK": "USER#me", "SK": "DAILY#" + self.date, "items": [],
                      "generatedAt": "initial", "selectionDate": self.date, "expiresAt": 1234}
        self.rows = {self.daily["SK"]: self.daily, "REMINDER#a": {"text": "A", "status": "ACTIVE"},
                     "REMINDER#b": {"text": "B", "status": "ACTIVE", "source": "PHOTON"},
                     "REMINDER#c": {"text": "C", "status": "COMPLETED"}}
        table = patch.object(app, "TABLE")
        self.db = table.start()
        self.addCleanup(table.stop)
        self.db.get_item.side_effect = self.get

    def get(self, Key, ConsistentRead):
        self.assertEqual(Key["PK"], "USER#me")
        self.assertTrue(ConsistentRead)
        return {"Item": self.rows.get(Key["SK"])}

    def post(self, ids, previous=None, date=None, target_count=3):
        return app.handler({"routeKey": "POST /reminders/daily",
                            "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "me"}}}},
                            "body": json.dumps({"ids": ids, "previousIds": previous or [], "date": date or self.date, "targetCount": target_count})}, None)

    def test_fill_empty_day_and_retry(self):
        result = self.post(["b", "a"])
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual([x["text"] for x in json.loads(result["body"])["items"]], ["B", "A"])
        write = self.db.put_item.call_args.kwargs
        self.assertEqual(write["ExpressionAttributeValues"], {":previous": "initial"})
        self.assertEqual(write["Item"]["expiresAt"], 1234)
        self.rows[self.daily["SK"]] = write["Item"]
        self.assertEqual(self.post(["b", "a"])["statusCode"], 200)
        self.db.put_item.assert_called_once()

    def test_invalid_or_stale_edits_do_not_write(self):
        self.assertEqual(app.handler({"routeKey": "POST /reminders/daily"}, None)["statusCode"], 401)
        for ids in [[], ["a", "a"], ["a", "b", "c", "d"], [{}]]:
            self.assertEqual(self.post(ids)["statusCode"], 400)
        for ids in [["foreign"], ["c"]]:
            self.assertEqual(self.post(ids)["statusCode"], 409)
        self.assertEqual(self.post(["a"], date="1999-01-01")["statusCode"], 409)
        self.assertEqual(self.post(["a"], previous=["b"])["statusCode"], 409)
        self.db.put_item.assert_not_called()

    def test_archiving_a_selected_task_leaves_a_fillable_slot(self):
        self.daily["items"] = [{"slot": 1, "externalId": "a"}, {"slot": 2, "externalId": "b"}]
        self.rows["REMINDER#a"].update(status="DELETED", source="SHARE_EXTENSION")
        self.rows["REMINDER#d"] = {"text": "D", "status": "ACTIVE", "source": "PHOTON"}
        result = self.post(["b", "d"], previous=["b"])
        self.assertEqual(result["statusCode"], 200)
        items = json.loads(result["body"])["items"]
        self.assertEqual([(row["slot"], row["externalId"]) for row in items], [(1, "b"), (2, "d")])

    def test_keep_checked_slot(self):
        self.daily["items"] = [{"externalId": "c"}]
        result = self.post(["c", "b"], previous=["c"])
        self.assertTrue(json.loads(result["body"])["items"][0]["completed"])

    def test_target_count_can_be_changed_up_to_ten(self):
        self.rows.update({f"REMINDER#{i}": {"text": str(i), "status": "ACTIVE"} for i in range(10)})
        with patch.object(app, "_query_all_reminders", return_value=[]):
            result = self.post([str(i) for i in range(5)], previous=[], date=self.date, target_count=5)
        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(json.loads(result["body"])["targetCount"], 5)
        writes = self.db.meta.client.transact_write_items.call_args.kwargs["TransactItems"]
        self.assertEqual(writes[1]["Put"]["Item"], {"PK":"USER#me", "SK":"PREFERENCES#DAILY", "targetCount":5})
        self.assertEqual(len(json.loads(result["body"])["items"]), 5)

    def test_target_survives_expiry_of_old_daily_records(self):
        self.rows["PREFERENCES#DAILY"] = {"targetCount": 6}
        self.rows.pop(self.daily["SK"])
        tasks = [{"SK": f"REMINDER#{i}", "text": "Pick", "status": "ACTIVE"} for i in range(8)]
        with patch.object(app, "_query_all_reminders", return_value=tasks), patch.object(
                app, "_query_recent_daily_selections", return_value=[]), patch.object(app, "archive_history_event"):
            result = app.ensure_daily_selection("me", table=self.db)
        self.assertEqual(len(result["items"]), 6)

    def test_pin_updates_current_and_reserved_day_and_cannot_be_removed_by_shuffle(self):
        row = dict(self.rows["REMINDER#a"], PK="USER#me", SK="REMINDER#a", source="AI", modifiedAt="old")
        self.rows[row["SK"]] = row
        next_day = app._tomorrow()
        tomorrow_key = "DAILY#" + next_day
        self.rows[tomorrow_key] = dict(self.daily, SK=tomorrow_key, selectionDate=next_day)
        payload = {"externalId": "a", "action": "recurrence", "recurrence": {"frequency": "daily", "alwaysInclude": True}}
        with patch.object(app, "_query_all_reminders", return_value=[row]), patch.object(
                app, "_query_recent_daily_selections", return_value=[]):
            result = app.manage_handler({"requestContext": {"authorizer": {"jwt": {"claims": {"sub": "me"}}}},
                                         "body": json.dumps(payload)}, None)
        self.assertEqual(result["statusCode"], 200)
        writes = self.db.meta.client.transact_write_items.call_args.kwargs["TransactItems"]
        self.assertEqual(len(writes), 3)
        for write in writes:
            record = write["Put"]["Item"]
            self.rows[record["SK"]] = record
        self.assertTrue(self.rows[tomorrow_key]["items"][0]["pinned"])
        self.assertTrue(self.rows[self.daily["SK"]]["items"][0]["pinned"])
        self.assertEqual(self.post(["b"], previous=["a"])["statusCode"], 409)

    def test_target_count_rejects_more_than_ten(self):
        result = self.post(["a"], previous=[], date=self.date)
        payload = {"ids": ["a"], "previousIds": [], "date": self.date, "targetCount": 11}
        event = {"routeKey": "POST /reminders/daily",
                 "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "me"}}}},
                 "body": json.dumps(payload)}
        self.assertEqual(app.handler(event, None)["statusCode"], 400)

    def test_always_include_pins_are_first_and_can_expand_target(self):
        records = [
            {"SK": "REMINDER#pin", "text": "Pin", "status": "ACTIVE", "recurrence": {"frequency": "daily", "interval": 1, "alwaysInclude": True}},
            {"SK": "REMINDER#other", "text": "Other", "status": "ACTIVE"},
        ]
        selected = app.daily_selection_items("me", self.date, records, target_count=1)
        self.assertEqual([row["externalId"] for row in selected], ["pin"])
        self.assertTrue(selected[0].get("pinned"))
