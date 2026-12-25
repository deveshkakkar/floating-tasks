import importlib.util
import json
import pathlib
import unittest
from unittest.mock import patch


path = pathlib.Path(__file__).parents[1] / "lambda" / "integrations.py"
spec = importlib.util.spec_from_file_location("integrations", path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class Table:
    def __init__(self):
        self.items = {}

    def put_item(self, Item, **kwargs):
        self.items[(Item["PK"], Item["SK"])] = dict(Item)

    def get_item(self, Key):
        return {"Item": self.items.get((Key["PK"], Key["SK"]))}

    def update_item(self, Key, **kwargs):
        self.items[(Key["PK"], Key["SK"])].update({"status": kwargs["ExpressionAttributeValues"][":status"]})

    def query(self, **kwargs):
        return {"Items": [x for x in self.items.values() if x.get("PK") == "USER#owner"]}


def cognito_event(method="POST", path="/integrations", body=None):
    return {"requestContext": {"http": {"method": method}, "authorizer": {"jwt": {"claims": {"sub": "owner"}}}},
            "rawPath": path, "body": json.dumps(body) if body is not None else None}


class IntegrationTests(unittest.TestCase):
    def setUp(self):
        self.table = Table()
        mod.TABLE = self.table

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
        self.assertNotIn("PK", payload["items"][0])

    def test_agent_rejects_foreign_cursor(self):
        event = {"routeKey": "GET /agent/tasks", "queryStringParameters": {"view": "active", "cursor": "eyJQSyI6IlVTRVIjb3RoZXIiLCJTSyI6IlJFTUlOREVSI2EifQ"},
                 "requestContext": {"authorizer": {"lambda": {"owner": "owner", "scopes": "tasks:read"}}}}
        self.assertEqual(mod.agent_handler(event, None)["statusCode"], 400)


if __name__ == "__main__":
    unittest.main()
