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

    def test_accept_edits_atomically_and_never_recreates_task(self):
        from unittest.mock import MagicMock
        self.table.name = "tasks"
        self.table.meta = MagicMock()
        proposal = json.loads(suggestions.submit(self.event, None)["body"])
        event = {"requestContext": {"http": {"method": "POST"}, "authorizer": {"jwt": {"claims": {"sub": "other"}}}},
                 "body": json.dumps({**proposal, "action": "accept", "title": "Edited"})}
        self.assertEqual(suggestions.review(event, None)["statusCode"], 404)
        event["requestContext"]["authorizer"]["jwt"]["claims"]["sub"] = "owner"
        self.assertEqual(suggestions.review(event, None)["statusCode"], 200)
        transaction = self.table.meta.client.transact_write_items
        update, put = transaction.call_args.kwargs["TransactItems"]
        self.assertEqual(update["Update"]["ConditionExpression"], "#status = :pending")
        self.assertEqual(put["Put"]["ConditionExpression"], "attribute_not_exists(PK)")
        task = put["Put"]["Item"]
        self.assertEqual(task["text"], "Edited")
        self.assertEqual(task["source"], "AI")
        self.assertNotIn("expiresAt", task)
        self.assertEqual(task["SK"], "REMINDER#ai:" + proposal["id"])
        next(iter(self.table.items.values())).update(status="ACCEPTED", decisionTitle="Edited")
        self.assertEqual(suggestions.review(event, None)["statusCode"], 200)
        event["body"] = json.dumps({**proposal, "action": "dismiss"})
        self.assertEqual(suggestions.review(event, None)["statusCode"], 409)
        transaction.assert_called_once()

    def test_dismiss_only_updates_proposal_and_agent_cannot_review(self):
        from unittest.mock import MagicMock
        self.table.name = "tasks"
        self.table.meta = MagicMock()
        proposal = json.loads(suggestions.submit(self.event, None)["body"])
        self.assertEqual(suggestions.review(self.event, None)["statusCode"], 401)
        event = {"requestContext": {"http": {"method": "POST"}, "authorizer": {"jwt": {"claims": {"sub": "owner"}}}},
                 "body": json.dumps({**proposal, "action": "dismiss"})}
        self.assertEqual(suggestions.review(event, None)["statusCode"], 200)
        writes = self.table.meta.client.transact_write_items.call_args.kwargs["TransactItems"]
        self.assertEqual(len(writes), 1)
        self.assertEqual(writes[0]["Update"]["ExpressionAttributeValues"][":decision"], "DISMISSED")

    def test_daily_proposal_requires_both_scopes_and_owner_approval(self):
        from unittest.mock import MagicMock
        day = suggestions.app.selection_date()
        payload = {"date": day, "picks": [{"externalId": str(i), "reason": "Priority"} for i in range(3)]}
        self.event["body"] = json.dumps(payload)
        for scope in ("tasks:read", "suggestions:write"):
            self.auth["scopes"] = scope
            self.assertEqual(suggestions.submit(self.event, None)["statusCode"], 403)
        self.auth["scopes"] = "tasks:read,suggestions:write"
        for i in range(3):
            self.table.items[("USER#owner", f"REMINDER#{i}")] = {"text": f"Task {i}", "status": "ACTIVE"}
        proposal = suggestions.submit(self.event, None)
        self.assertEqual(proposal["statusCode"], 201)
        self.assertEqual(proposal, suggestions.submit(self.event, None))
        self.assertNotIn(("USER#owner", "DAILY#" + day), self.table.items)
        self.table.name = "tasks"
        self.table.meta = MagicMock()
        self.table.items[("USER#owner", "DAILY#" + day)] = {"items": [], "generatedAt": "original"}
        body = dict(json.loads(proposal["body"]), action="accept", previousIds=["changed"])
        event = {"requestContext": {"http": {"method": "POST"}, "authorizer": {"jwt": {"claims": {"sub": "owner"}}}},
                 "body": json.dumps(body)}
        self.assertEqual(suggestions.review(event, None)["statusCode"], 409)
        self.table.meta.client.transact_write_items.assert_not_called()
        event["body"] = json.dumps(dict(body, previousIds=[]))
        reminder = self.table.items[("USER#owner", "REMINDER#0")]
        reminder["snoozedUntil"] = "2099-01-01T00:00:00Z"
        self.assertEqual(suggestions.review(event, None)["statusCode"], 409)
        self.table.meta.client.transact_write_items.assert_not_called()
        del reminder["snoozedUntil"]
        self.assertEqual(suggestions.review(event, None)["statusCode"], 200)
        writes = self.table.meta.client.transact_write_items.call_args.kwargs["TransactItems"]
        self.assertEqual(len([w for w in writes if "ConditionCheck" in w]), 3)
        self.assertEqual([x["externalId"] for x in writes[-1]["Put"]["Item"]["items"]], ["0", "1", "2"])
