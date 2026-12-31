import importlib.util
import json
import pathlib
import sys
import unittest
from unittest.mock import MagicMock, patch


path = pathlib.Path(__file__).parents[1] / "lambda" / "integrations.py"
spec = importlib.util.spec_from_file_location("integrations", path)
mod = importlib.util.module_from_spec(spec)
with patch.object(sys, "path", [str(path.parent)] + sys.path):
    spec.loader.exec_module(mod)


class Table:
    def __init__(self):
        self.items = {}

    def put_item(self, Item, **kwargs):
        self.items[(Item["PK"], Item["SK"])] = dict(Item)

    def get_item(self, Key, ConsistentRead):
        assert ConsistentRead
        item = self.items.get((Key["PK"], Key["SK"]))
        return {"Item": item} if item else {}

    def update_item(self, Key, **kwargs):
        values = kwargs["ExpressionAttributeValues"]
        row = self.items[(Key["PK"], Key["SK"])]
        if ":status" in values:
            row["status"] = values[":status"]
        else:
            row["lastUsedAt"] = values[":at"]

    def query(self, **kwargs):
        return {"Items": [x for x in self.items.values() if x.get("PK") == "USER#owner"]}


def cognito_event(method="POST", path="/integrations", body=None):
    return {"requestContext": {"http": {"method": method}, "authorizer": {"jwt": {"claims": {"sub": "owner"}}}},
            "rawPath": path, "body": json.dumps(body) if body is not None else None}


class IntegrationTests(unittest.TestCase):
    def setUp(self):
        self.table = Table()
        mod.TABLE = self.table
        key = patch.object(mod.app, "Key", MagicMock())
        key.start()
        self.addCleanup(key.stop)

    def test_issue_token_once_list_and_revoke_without_secret(self):
        created = mod.integration_handler(cognito_event(body={"name": "Dashboard", "scopes": ["tasks:read"], "expiresInDays": 2}), None)
        self.assertEqual(created["statusCode"], 201)
        body = json.loads(created["body"])
        self.assertTrue(body["token"].startswith("fb_"))
        listed = mod.integration_handler(cognito_event("GET"), None)
        self.assertNotIn(body["token"], listed["body"])
        revoked = mod.integration_handler(cognito_event(body={"id": body["id"]}, path="/integrations/revoke"), None)
        self.assertEqual(revoked["statusCode"], 200)
        token_event = {"version": "2.0", "routeArn": "arn", "identitySource": ["Bearer " + body["token"]]}
        self.assertFalse(mod.authorizer(token_event, None)["isAuthorized"])

    def test_work_credentials_are_exclusive(self):
        for scope in ("work:outcome", "work:research"):
            for additional in ("tasks:read", "tasks:edit", "tasks:complete", "suggestions:write", "work:research"):
                event = cognito_event(body={"name":"Dedicated", "scopes":[scope, additional]})
                self.assertEqual(mod.integration_handler(event, None)["statusCode"], 400)
            event = cognito_event(body={"name":"Dedicated", "scopes":[scope]})
            self.assertEqual(mod.integration_handler(event, None)["statusCode"], 201)

    def test_new_write_scopes_are_issued_independently(self):
        for scope in ("tasks:edit", "tasks:complete"):
            created = mod.integration_handler(cognito_event(body={"name": "Desk", "scopes": [scope]}), None)
            token = json.loads(created["body"])["token"]
            auth = mod.authorizer({"identitySource": ["Bearer " + token]}, None)
            self.assertEqual(auth["context"]["scopes"], scope)

    def test_authorizer_scopes_owner_and_expiry(self):
        created = mod.integration_handler(cognito_event(body={"name": "Agent", "scopes": ["tasks:read"]}), None)
        token = json.loads(created["body"])["token"]
        auth = mod.authorizer({"version": "2.0", "routeArn": "arn", "identitySource": ["Bearer " + token]}, None)
        self.assertTrue(auth["isAuthorized"])
        self.assertEqual(auth["context"]["owner"], "owner")
        self.assertEqual(auth["context"]["scopes"], "tasks:read")

    def test_agent_active_returns_owner_scoped_paged_items(self):
        self.table.items[("USER#owner", "REMINDER#a")] = {"PK": "USER#owner", "SK": "REMINDER#a", "status": "ACTIVE", "text": "Read", "source": "PHOTON"}
        event = {"routeKey": "GET /agent/tasks", "queryStringParameters": {"view": "active"},
                 "requestContext": {"authorizer": {"lambda": {"owner": "owner", "scopes": "tasks:read"}}}}
        result = mod.agent_handler(event, None)
        payload = json.loads(result["body"])
        self.assertEqual(payload["items"][0]["externalId"], "a")
        self.table.items[("USER#owner", "REMINDER#a")]["snoozedUntil"] = "2099-01-01T00:00:00Z"
        self.assertEqual(json.loads(mod.agent_handler(event, None)["body"])["items"], [])
        self.assertNotIn("PK", payload["items"][0])

    def test_wrong_scope_expiry_and_cross_owner_revocation(self):
        created = mod.integration_handler(cognito_event(body={"name": "Writer", "scopes": ["suggestions:write"]}), None)
        body = json.loads(created["body"])
        identity = {"identitySource": ["Bearer " + body["token"]]}
        auth = mod.authorizer(identity, None)
        self.assertTrue(auth["isAuthorized"])
        event = {"requestContext": {"authorizer": {"lambda": auth["context"]}}}
        self.assertEqual(mod.agent_handler(event, None)["statusCode"], 403)
        revoke = cognito_event(path="/integrations/revoke", body={"id": body["id"]})
        revoke["requestContext"]["authorizer"]["jwt"]["claims"]["sub"] = "other"
        self.assertEqual(mod.integration_handler(revoke, None)["statusCode"], 404)
        record = self.table.items[("USER#owner", "INTEGRATION#" + body["id"])]
        self.assertIn("lastUsedAt", record)
        self.assertEqual(record["status"], "ACTIVE")
        record["expiresAt"] = 1
        self.assertFalse(mod.authorizer(identity, None)["isAuthorized"])

    def test_daily_reads_never_select_tasks_and_keep_completion(self):
        event = {"queryStringParameters": {"view": "daily"},
                 "requestContext": {"authorizer": {"lambda": {"owner": "owner", "scopes": "tasks:read"}}}}
        result = json.loads(mod.agent_handler(event, None)["body"])
        self.assertEqual(result["items"], [])
        self.assertEqual(self.table.items, {})
        self.table.items[("USER#owner", "DAILY#" + result["date"])] = {
            "items": [{"externalId": "one", "slot": 1, "text": "Task"}]}
        self.table.items[("USER#owner", "REMINDER#one")] = {"source": "PHOTON", "status": "COMPLETED",
            "dueAt": "2026-12-24T11:00:00Z", "modifiedAt": "2026-12-24T10:00:00Z"}
        item = json.loads(mod.agent_handler(event, None)["body"])["items"][0]
        self.assertTrue(item["completed"])
        self.assertEqual(item["modifiedAt"], "2026-12-24T10:00:00Z")
        self.assertEqual(item["dueAt"], "2026-12-24T11:00:00Z")
        self.assertEqual(item["status"], "COMPLETED")
        event["queryStringParameters"]["cursor"] = "unexpected"
        self.assertEqual(mod.agent_handler(event, None)["statusCode"], 400)

    def test_empty_active_page_can_be_followed_without_writing(self):
        cursor = {"PK": "USER#owner", "SK": "REMINDER#a"}
        query = {"view": "active", "limit": "1"}
        event = {"queryStringParameters": query,
                 "requestContext": {"authorizer": {"lambda": {"owner": "owner", "scopes": "tasks:read"}}}}
        self.table.query = MagicMock(side_effect=[
            {"Items": [dict(cursor, status="COMPLETED")], "LastEvaluatedKey": cursor},
            {"Items": [{"SK": "REMINDER#b", "text": "Second", "status": "ACTIVE"}]},
        ])
        first = json.loads(mod.agent_handler(event, None)["body"])
        self.assertEqual(first["items"], [])
        self.assertTrue(first["nextCursor"])
        query["cursor"] = first["nextCursor"]
        second = json.loads(mod.agent_handler(event, None)["body"])
        self.assertEqual(self.table.query.call_args.kwargs["ExclusiveStartKey"], cursor)
        self.assertEqual(second["items"][0]["externalId"], "b")
        self.assertIsNone(second["nextCursor"])
        self.assertEqual(self.table.items, {})

    def test_agent_rejects_foreign_cursor(self):
        event = {"routeKey": "GET /agent/tasks", "queryStringParameters": {"view": "active", "cursor": "eyJQSyI6IlVTRVIjb3RoZXIiLCJTSyI6IlJFTUlOREVSI2EifQ"},
                 "requestContext": {"authorizer": {"lambda": {"owner": "owner", "scopes": "tasks:read"}}}}
        self.assertEqual(mod.agent_handler(event, None)["statusCode"], 400)


if __name__ == "__main__":
    unittest.main()
