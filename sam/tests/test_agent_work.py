import importlib.util
import json
import pathlib
import sys
import time
import unittest
from unittest.mock import patch

path = pathlib.Path(__file__).parents[1] / "lambda" / "agent_work.py"
spec = importlib.util.spec_from_file_location("agent_work", path)
mod = importlib.util.module_from_spec(spec)
with patch.object(sys, "path", [str(path.parent)] + sys.path):
    spec.loader.exec_module(mod)


class Conditional(Exception):
    response = {"Error": {"Code": "TransactionCanceledException"}}


class Client:
    def __init__(self, table): self.table = table
    def transact_write_items(self, TransactItems):
        self.table.transactions.append(TransactItems)
        for action in TransactItems:
            if "Put" in action:
                item = action["Put"]["Item"]
                self.table.rows[(item["PK"], item["SK"])] = dict(item)


class Table:
    name = "tasks"
    def __init__(self):
        self.rows = {("USER#owner", "INTEGRATION#agent"): {
            "status": "ACTIVE", "expiresAt": time.time() + 3600, "scopes": ["work:research"]}}
        self.transactions = []
        self.meta = type("Meta", (), {})()
        self.meta.client = Client(self)
    def get_item(self, Key, ConsistentRead=True):
        row = self.rows.get((Key["PK"], Key["SK"]))
        return {"Item": dict(row)} if row else {}
    def query(self, **kwargs):
        owner = kwargs["ExpressionAttributeValues"][":pk"]
        return {"Items": [dict(v) for (pk, _), v in self.rows.items() if pk == owner and v.get("entityType") == "WORK"]}
    def put_item(self, Item, **kwargs):
        key = (Item["PK"], Item["SK"])
        prior = self.rows.get(key)
        if prior and kwargs.get("ConditionExpression") == "#s = :approved" and prior.get("status") != "APPROVED":
            raise Conditional()
        self.rows[key] = dict(Item)


def event(method, body=None, owner="owner", integration="agent", scopes="work:research"):
    return {"requestContext": {"http": {"method": method}, "authorizer": {
        "jwt": {"claims": {"sub": owner}}, "lambda": {"owner": owner, "integrationId": integration, "scopes": scopes}}},
        "body": json.dumps(body or {})}


class WorkTests(unittest.TestCase):
    def setUp(self):
        self.table = Table()
        mod.TABLE = self.table

    def approve(self, kind="research", ident="00000000-0000-4000-8000-000000000001", **extra):
        body = {"action": "approve", "id": ident, "kind": kind, "integrationId": "agent", "title": "Investigate locally"}
        body.update(extra)
        return mod.owner_handler(event("POST", body), None)

    def test_owner_agent_report_and_replay(self):
        self.assertEqual(self.approve()["statusCode"], 200)
        ident = json.loads(mod.agent_handler(event("GET"), None)["body"])["items"][0]["id"]
        report = {"action": "report", "id": ident, "source": "offline", "result": "done", "full": True}
        self.assertEqual(mod.agent_handler(event("POST", report), None)["statusCode"], 200)
        self.assertEqual(mod.agent_handler(event("POST", report), None)["statusCode"], 200)
        self.assertEqual(json.loads(mod.owner_handler(event("GET"), None)["body"])["items"][0]["status"], "REPORTED")

    def test_research_rejects_task_fields(self):
        body = {"action": "approve", "id": "00000000-0000-4000-8000-000000000002", "kind": "research", "integrationId": "agent", "title": "Research", "externalId": "task", "modifiedAt": "2026-12-30T00:00:00Z"}
        self.assertEqual(mod.owner_handler(event("POST", body), None)["statusCode"], 400)

    def test_outcome_revision_and_partial_result(self):
        self.table.rows[("USER#owner", "INTEGRATION#agent")]["scopes"] = ["work:outcome"]
        self.table.rows[("USER#owner", "REMINDER#task")] = {"status": "ACTIVE", "source": "AI", "modifiedAt": "2026-12-30T00:00:00Z"}
        ident = "00000000-0000-4000-8000-000000000003"
        self.assertEqual(self.approve("outcome", ident, externalId="task", modifiedAt="2026-12-30T00:00:00Z", autoComplete=True)["statusCode"], 200)
        report = {"action": "report", "id": ident, "source": "run", "result": "partial", "full": False}
        self.assertEqual(mod.agent_handler(event("POST", report, scopes="work:outcome"), None)["statusCode"], 200)
        self.table.rows[("USER#owner", "REMINDER#task")]["modifiedAt"] = "changed"
        self.assertEqual(mod.agent_handler(event("POST", {**report, "result": "done", "full": True}, scopes="work:outcome"), None)["statusCode"], 409)

    def test_revoked_expired_cancelled_and_isolation(self):
        self.table.rows[("USER#owner", "INTEGRATION#agent")]["status"] = "REVOKED"
        self.assertEqual(self.approve()["statusCode"], 403)
        self.table.rows[("USER#owner", "INTEGRATION#agent")].update(status="ACTIVE", expiresAt=time.time()-1)
        self.assertEqual(self.approve()["statusCode"], 403)
        self.table.rows[("USER#owner", "INTEGRATION#agent")].update(expiresAt=time.time()+3600)
        ident = "00000000-0000-4000-8000-000000000004"
        self.assertEqual(self.approve(ident=ident)["statusCode"], 200)
        self.assertEqual(mod.owner_handler(event("POST", {"action":"cancel", "id":ident}), None)["statusCode"], 200)
        self.assertEqual(self.approve(ident=ident)["statusCode"], 409)
        self.assertEqual(mod.agent_handler(event("GET", owner="other"), None)["statusCode"], 403)

    def test_completion_requires_exact_current_approval_and_is_atomic(self):
        self.table.rows[("USER#owner", "INTEGRATION#agent")]["scopes"] = ["work:outcome"]
        key = ("USER#owner", "REMINDER#task")
        revision = "2026-12-30T00:00:00.000001Z"
        row = dict(PK=key[0], SK=key[1], source="AI", status="ACTIVE", text="Deploy", modifiedAt=revision)
        ident = "00000000-0000-4000-8000-000000000008"
        params = dict(externalId="task", modifiedAt=revision, autoComplete=True)
        for invalid in (dict(source="APPLE_REMINDERS"), dict(recurrence={"frequency":"daily"}), dict(modifiedAt="changed")):
            self.table.rows[key] = {**row, **invalid}
            self.assertEqual(self.approve("outcome", ident, **params)["statusCode"], 409)
        self.table.rows[key] = row
        self.assertEqual(self.approve("outcome", ident, **params)["statusCode"], 200)
        self.assertEqual(self.approve("outcome", ident, **params)["statusCode"], 200)
        self.assertEqual(self.approve("outcome", ident, title="Different", **params)["statusCode"], 409)
        body = {"action":"report","id":ident,"source":"run-1","result":"Shipped","full":True}
        report = event("POST", body, scopes="work:outcome")
        self.table.rows[key] = dict(row, modifiedAt="changed")
        self.assertEqual(mod.agent_handler(report, None)["statusCode"], 409)
        self.table.rows[key] = row
        self.assertEqual(mod.agent_handler(report, None)["statusCode"], 200)
        self.assertEqual(mod.agent_handler(report, None)["statusCode"], 200)
        self.assertEqual(len(self.table.transactions), 2)
        guard, receipt, change = self.table.transactions[-1]
        self.assertEqual(guard["ConditionCheck"]["ExpressionAttributeValues"][":expected"], ["work:outcome"])
        self.assertEqual(change["Put"]["ExpressionAttributeValues"][":rev"], revision)
        self.assertEqual(receipt["Put"]["Item"]["reportedAt"], self.table.rows[key]["completedAt"])
        self.assertEqual(self.table.rows[key]["status"], "COMPLETED")

    def test_research_quota_is_reserved_with_job_and_sensitive_input_rejected(self):
        for body in ({"dailyLimit": 0}, {"dailyLimit": True}, {"title":"password=synthetic"},
                     {"title":"https://example.org/?token=fixture"}):
            self.assertEqual(self.approve(**body)["statusCode"], 400)
        self.assertFalse(self.table.transactions)
        self.assertEqual(self.approve(dailyLimit=2)["statusCode"], 200)
        update = self.table.transactions[0][-1]["Update"]
        self.assertEqual(update["ExpressionAttributeValues"][":limit"], 2)
        self.assertIn("#used < :limit", update["ConditionExpression"])
        self.assertEqual(self.approve(dailyLimit=2)["statusCode"], 200)
        self.assertEqual(len(self.table.transactions), 1)

    def test_source_revision_replay_cannot_change_or_remove_fingerprint(self):
        self.assertEqual(self.approve(sourceRevision="a"*64)["statusCode"], 200)
        self.assertEqual(self.approve(sourceRevision="a"*64)["statusCode"], 200)
        self.assertEqual(self.approve(sourceRevision="b"*64)["statusCode"], 409)
        self.assertEqual(self.approve()["statusCode"], 409)
        self.assertNotIn("sourceRevision", mod.agent_handler(event("GET"), None)["body"])

    def test_invalid_uuid_and_later_job(self):
        self.assertEqual(mod.owner_handler(event("POST", {"action":"approve", "id":"bad", "kind":"research", "integrationId":"agent", "title":"x"}), None)["statusCode"], 400)
        self.table.rows[("USER#owner", "WORK#00000000-0000-4000-8000-000000000005")] = {"PK":"USER#owner", "SK":"WORK#00000000-0000-4000-8000-000000000005", "entityType":"WORK", "id":"00000000-0000-4000-8000-000000000005", "status":"APPROVED", "integrationId":"agent", "kind":"research", "title":"later", "validUntil":time.time()+100}
        self.assertEqual(len(json.loads(mod.agent_handler(event("GET"), None)["body"])["items"]), 1)


if __name__ == "__main__": unittest.main()
