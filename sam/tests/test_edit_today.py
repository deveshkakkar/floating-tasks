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

    def post(self, ids, previous=None, date=None):
        return app.handler({"routeKey": "POST /reminders/daily",
                            "requestContext": {"authorizer": {"jwt": {"claims": {"sub": "me"}}}},
                            "body": json.dumps({"ids": ids, "previousIds": previous or [], "date": date or self.date})}, None)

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
