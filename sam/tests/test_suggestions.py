import json
import pathlib
import sys
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(pathlib.Path(__file__).parents[1] / "lambda")] + sys.path):
    import suggestions


class Table:
    def __init__(self):
        self.items = {}

    def put_item(self, Item, ConditionExpression):
        key = Item["PK"], Item["SK"]
        if key in self.items and ConditionExpression == "attribute_not_exists(PK)":
            conflict = Exception()
            conflict.response = {"Error": {"Code": "ConditionalCheckFailedException"}}
            raise conflict
        self.items[key] = dict(Item)

    def get_item(self, Key, ConsistentRead):
        return {"Item": self.items[(Key["PK"], Key["SK"])]} if (Key["PK"], Key["SK"]) in self.items else {}


class SuggestionTests(unittest.TestCase):
    def setUp(self):
        self.table = Table()
        db = patch.object(suggestions, "TABLE", self.table)
        db.start()
        self.addCleanup(db.stop)
        self.auth = {"owner": "owner", "integrationId": "writer", "agentName": "Helper", "scopes": "suggestions:write"}
        self.event = {"headers": {"Idempotency-Key": "sample-1"}, "body": json.dumps({"title": "Pick up print"}),
                      "requestContext": {"authorizer": {"lambda": self.auth}}}

    def test_replay_never_reopens_or_overwrites_a_decision(self):
        first = suggestions.submit(self.event, None)
        self.assertEqual(first["statusCode"], 201)
        item = next(iter(self.table.items.values()))
        self.assertEqual(item["agent"], "Helper")
        self.assertTrue(item["SK"].startswith("SUGGESTION#"))
        self.assertEqual(item["status"], "PENDING")
        item["status"] = "DISMISSED"
        self.assertEqual(first, suggestions.submit(self.event, None))
        self.event["body"] = json.dumps({"title": "Something else"})
        self.assertEqual(suggestions.submit(self.event, None)["statusCode"], 409)
        self.assertEqual(item["status"], "DISMISSED")
        self.assertEqual(len(self.table.items), 1)

    def test_scope_and_validation(self):
        self.auth["scopes"] = "tasks:read"
        self.assertEqual(suggestions.submit(self.event, None)["statusCode"], 403)
        self.auth["scopes"] = "suggestions:write"
        for body in [{"title": " "}, {"title": "a", "owner": "other"}, {"title": "a"*501}]:
            self.event["body"] = json.dumps(body)
            self.assertEqual(suggestions.submit(self.event, None)["statusCode"], 400)
        self.assertFalse(self.table.items)
