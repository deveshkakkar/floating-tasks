import json
import pathlib
import sys
import unittest
from unittest.mock import MagicMock, patch

with patch.object(sys, "path", [str(pathlib.Path(__file__).parents[1] / "lambda")] + sys.path):
    import account_deletion as mod
    import access_guard

OWNER = "00000000-0000-4000-8000-000000000001"
OTHER = "00000000-0000-4000-8000-000000000002"


class DeletionTests(unittest.TestCase):
    def setUp(self):
        self.table = MagicMock()
        self.jobs = {}
        self.table.get_item.side_effect = lambda Key, **kw: {"Item": self.jobs.get(Key["SK"], {})}
        self.table.put_item.side_effect = lambda Item, **kw: self.jobs.update({Item["SK"]: Item})
        for mock in (patch.object(mod, "TABLE", self.table), patch.object(mod, "ENABLED", True),
                     patch.object(mod.time, "time", return_value=1800000000)):
            mock.start()
            self.addCleanup(mock.stop)

    def request(self, body, owner=OWNER, auth=1800000001):
        event = {"requestContext": {"authorizer": {"jwt": {"claims": {
            "sub": owner, "token_use": "access", "auth_time": auth}}}}, "body": json.dumps(body)}
        return mod.handler(event, None)

    def test_disabled_stale_cross_owner_and_replay(self):
        with patch.object(mod, "ENABLED", False):
            self.assertEqual(self.request({"action": "prepare"})["statusCode"], 503)
        self.assertFalse(self.table.put_item.called)
        token = json.loads(self.request({"action": "prepare"})["body"])["challenge"]
        self.assertNotIn(token, str(self.jobs))
        confirm = dict(action="confirm", confirm="DELETE", challenge=token)
        self.assertEqual(self.jobs[OWNER]["status"], "PREPARED")
        mod.time.time.return_value += 2
        self.assertEqual(self.request(confirm, OTHER)["statusCode"], 403)
        self.assertEqual(self.request(confirm, auth=1799999999)["statusCode"], 403)
        self.assertEqual(self.request(dict(confirm, confirm="no"))["statusCode"], 400)
        self.assertEqual(self.request(confirm)["statusCode"], 202)
        self.assertEqual(self.request(confirm)["statusCode"], 200)
        self.assertEqual(self.table.put_item.call_count, 2)
        self.assertNotIn("expiresAt", self.jobs[OWNER])

    def test_worker_restarts_after_partial_archive_cleanup(self):
        self.jobs[OWNER] = {"status":"QUEUED", "after":0}
        s3, auth = MagicMock(), MagicMock()
        auth.exceptions.UserNotFoundException = LookupError
        row = {"PK": "USER#" + OWNER, "SK": "INTEGRATION#abc"}
        self.table.query.side_effect = [{"Items": [row]}] + [{"Items": []}]*3
        item = {"Key": f"users/{OWNER}/events/x", "VersionId": "1"}
        s3.list_object_versions.side_effect = [{"Versions": [item]}, {"DeleteMarkers": [item]}, {}]
        s3.delete_objects.side_effect = [{"Errors": [{"Code": "Denied"}]}, {}]
        step = lambda: mod._erase_page(OWNER, s3, auth, "bucket", "pool")
        self.assertFalse(step())
        self.assertIn("ConditionExpression", self.table.delete_item.call_args_list[0].kwargs)
        self.assertEqual(self.table.delete_item.call_args.kwargs["Key"], row)
        with self.assertRaises(RuntimeError):
            step()
        self.assertFalse(step())
        auth.admin_delete_user.assert_not_called()
        self.assertTrue(step())
        auth.admin_delete_user.assert_called_once_with(UserPoolId="pool", Username=OWNER)
        self.assertEqual(self.jobs[OWNER]["status"], "COMPLETE")

    def test_wrong_archive_prefix_and_partition_fail_closed(self):
        self.jobs[OWNER] = {"status":"QUEUED", "after":0}
        s3, auth = MagicMock(), MagicMock()
        self.table.query.side_effect = [{"Items": [{"PK":"USER#other","SK":"X"}]}, {"Items":[]}]
        s3.list_object_versions.return_value = {"Versions":[{"Key":"users/other/events/x","VersionId":"1"}]}
        for _ in range(2):
            with self.assertRaises(ValueError):
                mod._erase_page(OWNER, s3, auth, "bucket", "pool")
        self.table.delete_item.assert_not_called()
        s3.delete_objects.assert_not_called()
        auth.admin_delete_user.assert_not_called()

    def test_page_refuses_missing_inactive_or_undrained_fence(self):
        for marker in [{}, {"status":"COMPLETE"}, {"status":"QUEUED","after":1900000000}]:
            self.jobs[OWNER] = marker
            with self.assertRaises(RuntimeError):
                mod._erase_page(OWNER, MagicMock(), MagicMock(), "bucket", "pool")
        self.table.query.assert_not_called()
        self.table.delete_item.assert_not_called()

    def test_guard_fences_owner_agents_webhook_and_scheduler(self):
        with patch.object(mod.app, "TABLE", self.table), patch.dict(mod.os.environ, {
            "GUARDED_HANDLER":"app.handler","DAILY_SELECTION_USER_ID":OWNER,"PHOTON_USER_ID":OWNER}):
            self.jobs[OWNER] = {"status":"QUEUED"}
            for e in ({"source":"aws.scheduler"}, {"routeKey":"POST /photon/webhook"},
                      {"requestContext":{"authorizer":{"lambda":{"owner":OWNER}}}},
                      {"requestContext":{"authorizer":{"jwt":{"claims":{"sub":OWNER}}}}}):
                self.assertEqual(access_guard.handler(e,None)["statusCode"],410)
