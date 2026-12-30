"""Offline full-snapshot reconciliation against a partitioned, paginated fake table."""
from copy import deepcopy
import importlib.util
import json
import pathlib
import sys
from threading import Event
import unittest
from unittest.mock import Mock, patch


SPEC = importlib.util.spec_from_file_location("sync_app", pathlib.Path(__file__).parents[1] / "lambda/app.py")
APP = importlib.util.module_from_spec(SPEC)
with patch.dict(sys.modules, {"boto3": None}):
    SPEC.loader.exec_module(APP)

NOW = "2026-10-08T01:00:00Z"
EARLY = "2026-10-07T23:00:00Z"
LATE = "2026-10-08T00:16:00Z"
STATE = ("USER#u", "SYNC#STATE")


def reminder(ident, done=False, modified=EARLY):
    return {"externalId": ident, "text": "Fixture " + ident, "completed": done, "modifiedAt": modified}


def key(ident):
    return ("USER#u", "REMINDER#" + ident)


class Key:
    def __init__(self, name):
        self.name = name

    def eq(self, value):
        self.partition = value
        return self

    def begins_with(self, value):
        self.prefix = value
        return self

    def __and__(self, right):
        return self.partition, right.prefix


class Conflict(Exception):
    response = {"Error": {"Code": "ConditionalCheckFailedException"}}


class Table:
    def __init__(self):
        self.rows = {}
        self.writes = []
        self.fail_once = None

    def get_item(self, Key, ConsistentRead):
        assert ConsistentRead
        row = self.rows.get((Key["PK"], Key["SK"]))
        return {"Item": deepcopy(row)} if row else {}

    def query(self, KeyConditionExpression, ConsistentRead, ExclusiveStartKey=None, Limit=1):
        assert ConsistentRead
        owner, prefix = KeyConditionExpression
        after = ExclusiveStartKey["SK"] if ExclusiveStartKey else ""
        rows = [row for (pk, sk), row in sorted(self.rows.items())
                if pk == owner and sk.startswith(prefix) and sk > after]
        result = {"Items": deepcopy(rows[:Limit])}
        if len(rows) > Limit:
            result["LastEvaluatedKey"] = {"PK": owner, "SK": rows[Limit - 1]["SK"]}
        return result

    def put_item(self, Item, ConditionExpression, ExpressionAttributeValues=None, **kwargs):
        ident = (Item["PK"], Item["SK"])
        current = self.rows.get(ident, {})
        if ident == self.fail_once:
            self.fail_once = None
            raise OSError("interrupted write")
        if ConditionExpression == "attribute_not_exists(syncRevision)":
            ok = "syncRevision" not in current
        elif ConditionExpression == "syncRevision = :expected":
            ok = current.get("syncRevision") == ExpressionAttributeValues[":expected"]
        elif ConditionExpression == "attribute_not_exists(PK)":
            ok = not current
        else:
            assert ConditionExpression.startswith("#status = :status AND #source = :source AND ")
            ok = all(current.get(k) == ExpressionAttributeValues[":" + k] for k in ("status", "source"))
            if ":revision" in ExpressionAttributeValues:
                assert ConditionExpression.endswith("appleRevision = :revision")
                ok = ok and current.get("appleRevision") == ExpressionAttributeValues[":revision"]
            else:
                assert ConditionExpression.endswith("attribute_not_exists(appleRevision)")
                ok = ok and "appleRevision" not in current
        if not ok:
            raise Conflict()
        self.rows[ident] = deepcopy(Item)
        self.writes.append(ident)


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.table = Table()
        self.rows = self.table.rows
        self.archive = Mock()
        for mock in (patch.multiple(APP, TABLE=self.table, Key=Key, S3=self.archive,
                                    HISTORY_BUCKET_NAME="unit-test"),
                     patch.object(APP, "now_iso", return_value=NOW)):
            mock.start()
            self.addCleanup(mock.stop)

    def request(self, route, payload=None, query=None, owner="u", expected=200, context=None):
        event = {"routeKey": route, "requestContext": {"authorizer": {"jwt": {"claims": {"sub": owner}}}},
                 "queryStringParameters": query, "body": json.dumps(payload)}
        result = APP.handler(event, context)
        self.assertEqual(result["statusCode"], expected, result["body"])
        return json.loads(result["body"])

    def sync(self, ident, items=(), done=(), generated=None, expected=200):
        return self.request("POST /reminders/sync", {
            "syncId": ident, "listName": "Floating Brain", "generatedAt": generated,
            "items": items, "completedItems": done,
        }, expected=expected)

    def active(self, **query):
        return self.request("GET /reminders/active", query=query)

    def test_larger_active_pages_require_owner_opt_in(self):
        for i in range(501):
            pk, sk = key(f"{i:03}")
            self.rows[pk, sk] = dict(PK=pk, SK=sk, text="test", status="ACTIVE")
        bulk = {"view": "allTasks", "limit": "999"}
        self.assertEqual(len(self.active()["items"]), 25)
        self.assertEqual(len(self.active(limit="999")["items"]), 50)
        self.assertEqual(len(self.active(view="allTasks", limit="2")["items"]), 2)
        agent = APP.active_page("u", bulk, self.table, for_agent=True)
        self.assertEqual(len(json.loads(agent["body"])["items"]), 50)
        self.assertEqual(len(self.active(**bulk)["items"]), 500)
        for i in range(500):
            self.rows[key(f"{i:03}")]["status"] = "DELETED"
        first = self.active(**bulk)
        self.assertEqual(first["items"], [])
        last = self.active(**bulk, cursor=first["nextCursor"])
        self.assertEqual([item["externalId"] for item in last["items"]], ["500"])
        self.assertIsNone(last["nextCursor"])
        with patch.object(self.table, "get_item", side_effect=[{}, {"Item": {"lastSyncAt": NOW}}]):
            self.request("GET /reminders/active", query=bulk, expected=503)

    def test_all_tasks_large_escaped_page_resumes_after_last_emitted_item(self):
        ids = [f"{i:03}" + "é" * 440 for i in range(350)]
        for ident in ids:
            pk, sk = key(ident)
            self.rows[pk, sk] = dict(PK=pk, SK=sk, text="🔥" * 500, status="ACTIVE")
        query = {"view": "allTasks", "limit": "500"}
        found = []
        for _ in range(10):
            result = APP.active_page("u", query, self.table)
            self.assertLessEqual(len(result["body"].encode()), APP.MAX_ALL_TASKS_BODY_BYTES)
            page = json.loads(result["body"])
            found.extend(item["externalId"] for item in page["items"])
            if not page["nextCursor"]:
                break
            query["cursor"] = page["nextCursor"]
        self.assertIn("cursor", query)
        self.assertIsNone(page["nextCursor"])
        self.assertEqual(found, ids)

    def test_freshness_scoped_to_owner_on_every_page_including_empty(self):
        self.assertIsNone(self.active()["lastSyncAt"])
        self.request("GET /reminders/active", owner=None, expected=401)
        self.sync("s", [reminder("b")], [reminder("a", True)])
        initial = self.active(limit="1")
        self.assertEqual(initial["items"], [])
        self.assertTrue(initial["nextCursor"])
        final = self.active(limit=1, cursor=initial["nextCursor"])
        self.assertEqual([row["externalId"] for row in final["items"]], ["b"])
        for page in (initial, final):
            self.assertEqual(set(page), {"items", "nextCursor", "lastSyncAt"})
            self.assertEqual(page["lastSyncAt"], NOW)
        other = self.request("GET /reminders/active", owner="other")
        self.assertEqual(other, {"items": [], "nextCursor": None, "lastSyncAt": None})
        self.rows[STATE]["lastSyncAt"] = {"private": "untrusted"}
        self.assertIsNone(self.active()["lastSyncAt"])

    def test_explicit_completions_archive_immediately_and_keep_counts(self):
        self.sync("a", [reminder("a"), reminder("b")])
        self.sync("b", [reminder("a")])
        result = self.sync("c", [reminder("a")], [reminder("b", True, LATE), reminder("c", True)])
        self.assertEqual(result, {"syncId":"c", "received":3, "active":1, "completed":2})
        self.assertEqual(self.rows[STATE]["completedCount"], 2)
        self.assertEqual(self.rows[STATE]["activeCount"], 1)
        self.assertEqual(self.rows[key("b")]["status"], "COMPLETED")
        self.assertNotIn("missingSyncCount", self.rows[key("b")])
        self.assertEqual([row["externalId"] for row in self.active()["items"]], ["a"])
        history = [json.loads(call.kwargs["Body"]) for call in self.archive.put_object.call_args_list]
        self.assertEqual([entry["reminder"]["externalId"] for entry in history], ["b","c"])
        self.assertTrue(all(entry["eventType"] == "REMINDER_COMPLETED" for entry in history))
        self.table.writes.clear()
        self.sync("d", [reminder("a")], [reminder("b", True, LATE), reminder("c", True)])
        self.assertEqual(self.table.writes, [STATE, STATE])
        for i in range(3):
            self.sync("empty" + str(i), [reminder("a")])
        self.assertEqual(self.archive.put_object.call_count, 2)
        self.assertEqual(self.rows[key("c")]["status"], "COMPLETED")

    def test_three_distinct_omissions_across_pages_skip_other_sources_and_replays(self):
        self.sync("seed", [reminder("a"), reminder("z")])
        self.rows[key("m")] = dict(self.rows[key("a")], SK="REMINDER#m", source="PHOTON")
        self.sync("one")
        self.assertTrue(self.sync("one")["idempotent"])
        self.sync("two")
        self.assertTrue(self.sync("one")["idempotent"])
        self.assertEqual(self.rows[key("z")]["missingSyncCount"], 2)
        self.assertEqual(self.rows[key("z")]["status"], "ACTIVE")
        self.sync("three", [reminder("a")])
        self.assertEqual(self.rows[key("z")]["status"], "DELETED")
        self.assertEqual(self.rows[key("m")]["status"], "ACTIVE")
        self.assertNotIn("missingSyncCount", self.rows[key("a")])
        self.assertEqual(self.archive.put_object.call_count, 1)

    def test_stale_snapshot_and_versioned_reopen(self):
        self.sync("first", done=[reminder("a", True, LATE)], generated=LATE)
        self.sync("older", [reminder("a")], generated=EARLY, expected=409)
        self.sync("stale", [reminder("a")], generated=NOW)
        self.sync("tie", [reminder("a", modified=LATE)], generated=NOW)
        self.assertEqual(self.active()["items"], [])
        self.sync("reopen", [reminder("a", modified=NOW)], generated=NOW)
        self.assertEqual(len(self.active()["items"]), 1)
        self.sync("late", done=[reminder("a", True, LATE)], generated=NOW)
        self.assertEqual(len(self.active()["items"]), 1)
        self.assertEqual(self.archive.put_object.call_count, 1)

    def test_active_ttl_renews_and_replaying_with_different_content_is_rejected(self):
        self.sync("first", [reminder("a")])
        expected = self.rows[key("a")]["expiresAt"]
        self.rows[key("a")]["expiresAt"] -= 86400
        self.sync("second", [reminder("a")])
        self.assertEqual(self.rows[key("a")]["expiresAt"], expected)
        for ident in ("first", "second"):
            self.sync(ident, done=[reminder("a", True)], expected=409)
        self.assertEqual(self.rows[key("a")]["status"], "ACTIVE")
        self.archive.put_object.assert_not_called()

    def test_out_of_order_completion_keeps_history_and_newer_edit(self):
        self.sync("s", [reminder("a", modified=LATE)])
        self.sync("t", done=[reminder("a", True, EARLY)])
        self.sync("u", done=[reminder("a", True, EARLY)])
        self.assertEqual(self.rows[key("a")]["status"], "ACTIVE")
        self.assertEqual(self.rows[key("a")]["modifiedAt"], LATE)
        self.assertEqual(self.archive.put_object.call_count, 1)

    def test_archive_failure_can_retry_and_does_not_advance_timestamp(self):
        self.sync("s", [reminder("a")])
        self.rows[STATE]["lastSyncAt"] = EARLY
        self.archive.put_object.side_effect = OSError("archive unavailable")
        with self.assertRaises(OSError):
            self.sync("t", done=[reminder("a", True, LATE)])
        self.assertEqual(self.active()["lastSyncAt"], EARLY)
        self.assertEqual(self.rows[key("a")]["status"], "ACTIVE")
        self.archive.put_object.side_effect = None
        self.sync("t", done=[reminder("a", True, LATE)])
        self.assertEqual(self.active()["items"], [])

    def test_interruption_does_not_double_count_a_partial_omission(self):
        self.sync("s", [reminder("a"), reminder("b")])
        self.table.fail_once = key("b")
        with self.assertRaises(OSError):
            self.sync("retry")
        self.sync("retry")
        self.assertEqual(self.rows[key("a")]["missingSyncCount"], 1)
        self.assertEqual(self.rows[key("b")]["missingSyncCount"], 1)

    def test_bad_inputs_and_collisions_do_not_overwrite_existing_data(self):
        self.sync("a", [reminder("a")], [reminder("a", True)], expected=400)
        self.sync("b", [reminder("capture:share")], expected=400)
        self.sync("c", generated="bad date", expected=400)
        self.sync("d", generated="2026-11-01T00:00:00Z", expected=400)
        self.assertEqual(self.rows, {})
        self.rows[key("x")] = {"PK":"USER#u", "SK":"REMINDER#x", "source":"SHARE_EXTENSION", "status":"ACTIVE"}
        self.sync("e", done=[reminder("x", True)], expected=409)
        self.assertEqual(self.rows[key("x")]["status"], "ACTIVE")
        self.assertIsNone(self.active()["lastSyncAt"])

    def test_legacy_state_and_concurrent_claims(self):
        self.rows[STATE] = {"PK":"USER#u", "SK":"SYNC#STATE", "lastSyncId":"old", "lastSyncAt":EARLY}
        prior = self.rows[STATE]
        self.sync("new", [reminder("a", True, None)])
        with self.assertRaises(Conflict):
            APP._write_state(prior, syncLeaseUntil=1)
        self.rows[STATE]["syncLeaseUntil"] = APP.epoch_seconds(NOW) + 1
        self.sync("blocked", expected=503)
        self.assertEqual(self.rows[STATE]["lastSyncId"], "new")
        self.assertEqual(self.rows[key("a")]["status"], "COMPLETED")
        self.assertEqual(self.archive.put_object.call_count, 1)

    def test_undated_completion_blocks_older_reopen_until_a_newer_edit(self):
        self.sync("a", [reminder("x", modified=EARLY)], generated=EARLY)
        self.sync("b", done=[reminder("x", True, None)], generated=LATE)
        self.sync("late-completed", done=[reminder("x", True, EARLY)], generated=NOW)
        self.assertEqual(self.rows[key("x")]["completedThrough"], LATE)
        self.sync("c", [reminder("x", modified=EARLY)], generated=NOW)
        self.sync("d", [reminder("x", modified=None)], generated=NOW)
        self.assertEqual(self.rows[key("x")]["status"], "COMPLETED")
        self.sync("e", [reminder("x", modified=NOW)], generated=NOW)
        self.assertEqual(self.rows[key("x")]["status"], "ACTIVE")
        self.sync("undated", expected=409)

    def test_repeat_stale_completion_clears_missing_counter(self):
        self.sync("a", [reminder("x", modified=LATE)])
        self.sync("b", done=[reminder("x", True, EARLY)])
        self.sync("c")
        self.sync("d")
        self.sync("e", done=[reminder("x", True, EARLY)])
        self.assertNotIn("missingSyncCount", self.rows[key("x")])
        self.assertEqual(self.archive.put_object.call_count, 1)
        self.sync("f")
        self.sync("g")
        self.assertEqual(self.rows[key("x")]["status"], "ACTIVE")

    def test_failed_third_omission_keeps_status_and_lifetime_until_commit(self):
        self.sync("seed", [reminder("a"), reminder("b")])
        expiry = self.rows[key("a")]["expiresAt"]
        self.sync("one")
        self.sync("two")
        self.table.fail_once = key("b")
        with self.assertRaises(OSError):
            self.sync("three")
        self.assertEqual(self.rows[STATE]["lastSyncId"], "two")
        self.assertEqual(self.rows[key("a")]["status"], "ACTIVE")
        self.assertEqual(self.rows[key("a")]["expiresAt"], expiry)
        self.archive.put_object.assert_not_called()
        self.request("GET /reminders/active", expected=503)
        self.sync("three", [reminder("a")], expected=409)
        self.sync("three")
        self.assertEqual(self.rows[key("a")]["status"], "DELETED")
        self.assertEqual(self.rows[key("b")]["status"], "DELETED")

    def test_committed_deletion_cleanup_is_resumable(self):
        self.sync("seed", [reminder("a"), reminder("b")])
        self.sync("one")
        self.sync("two")
        self.archive.put_object.side_effect = [None, OSError("archive interrupted")]
        with self.assertRaises(OSError):
            self.sync("three")
        self.assertTrue(self.rows[STATE]["deletePending"])
        self.assertEqual(self.rows[key("a")]["status"], "DELETED")
        self.assertEqual(self.rows[key("b")]["status"], "ACTIVE")
        self.request("GET /reminders/active", expected=503)
        self.archive.put_object.side_effect = None
        self.assertTrue(self.sync("three")["idempotent"])
        self.assertEqual(self.archive.put_object.call_count, 3)
        self.assertEqual(self.active()["items"], [])

    def test_new_ios_uuid_on_retry_continues_at_failed_row(self):
        items = [reminder("a"), reminder("b")]
        self.table.fail_once = key("b")
        with self.assertRaises(OSError):
            self.sync("first", items, generated=LATE)
        with patch.object(APP, "now_iso", return_value="2026-10-08T01:01:00Z"):
            self.sync("retry", items[::-1], generated=NOW)
        self.assertEqual(self.table.writes.count(key("a")), 1)
        self.assertEqual(self.table.writes.count(key("b")), 1)
        self.assertEqual(len(self.active()["items"]), 2)

    def test_parallel_upload_drains_before_unlock_and_resumes_after_lost_response(self):
        self.sync("seed", [reminder("missing")], generated=EARLY)
        items = [reminder(str(i)) for i in range(500)]
        self.table.name = "fixture"
        client = Mock()
        serializer = Mock()
        serializer.serialize.side_effect = lambda value: value
        dropped = Event()
        drained = Event()
        original = self.table.put_item

        def put(TableName, **kwargs):
            self.assertEqual(TableName, "fixture")
            ident = kwargs["Item"]["SK"]
            if ident == "REMINDER#0":
                self.assertTrue(dropped.wait(5))
                self.assertGreater(self.rows[STATE]["syncLeaseUntil"], 0)
                original(**kwargs)
                drained.set()
                return
            original(**kwargs)
            if ident == "REMINDER#1" and not dropped.is_set():
                dropped.set()
                raise OSError("lost response")

        client.put_item.side_effect = put
        with patch.object(APP, "_sync_client", return_value=client), \
                patch.object(APP, "TypeSerializer", return_value=serializer, create=True):
            with self.assertRaisesRegex(OSError, "lost response"):
                self.sync("first", items, generated=LATE)
            self.assertTrue(drained.is_set())
            self.assertEqual(self.rows[STATE]["syncLeaseUntil"], 0)
            self.assertEqual(self.rows[STATE]["lastSyncId"], "seed")
            self.assertNotIn("missingSyncCount", self.rows[key("missing")])
            self.assertNotIn(key(str(APP.SYNC_WORKERS)), self.rows)
            with patch.object(APP, "now_iso", return_value="2026-10-08T01:01:00Z"):
                self.sync("retry", items[::-1], generated=NOW)
            self.assertEqual(self.rows[key("missing")]["missingSyncCount"], 1)
            for item in items:
                row = self.rows[key(item["externalId"])]
                self.assertEqual(row["appleRevision"], 1)
                self.assertEqual(row["expiresAt"], APP.epoch_seconds(NOW) + 30 * 86400)

    def test_slow_group_leaves_time_to_unlock_and_resume_before_omissions(self):
        self.sync("seed", [reminder("missing")], generated=EARLY)
        items = [reminder(str(i)) for i in range(APP.MIN_PARALLEL_WRITES)]
        self.table.name = "fixture"
        serializer = Mock()
        serializer.serialize.side_effect = lambda value: value
        client = Mock()
        client.put_item.side_effect = lambda TableName, **put: self.table.put_item(**put)
        context = Mock()
        context.get_remaining_time_in_millis.side_effect = [15000, 610]
        with patch.object(APP, "_sync_client", return_value=client), \
                patch.object(APP, "TypeSerializer", return_value=serializer, create=True):
            result = self.request("POST /reminders/sync", {
                "syncId": "first", "listName": "Floating Brain", "generatedAt": LATE,
                "items": items, "completedItems": [],
            }, expected=503, context=context)
        self.assertEqual(result["error"], "sync_in_progress")
        self.assertEqual(client.put_item.call_count, APP.SYNC_WORKERS)
        self.assertEqual(self.rows[STATE]["syncLeaseUntil"], 0)
        self.assertEqual(self.rows[STATE]["pendingUpload"]["id"], "first")
        self.assertEqual(self.rows[STATE]["lastSyncId"], "seed")
        self.assertNotIn("missingSyncCount", self.rows[key("missing")])
        with patch.object(APP, "now_iso", return_value="2026-10-08T01:01:00Z"):
            self.sync("retry", items, generated=NOW)
        self.assertEqual(self.rows[key("missing")]["missingSyncCount"], 1)
        for item in items:
            row = self.rows[key(item["externalId"])]
            self.assertEqual(row["appleRevision"], 1)
            self.assertEqual(row["expiresAt"], APP.epoch_seconds(NOW) + 30 * 86400)

    def test_mixed_upload_stops_after_last_group_before_staging_omissions(self):
        self.sync("seed", [reminder("a"), reminder("b")])
        self.sync("one", [reminder("b")])
        self.sync("two")
        items = [reminder(str(i)) for i in range(APP.MIN_PARALLEL_WRITES)]
        done = [reminder("finished", True)]
        self.table.name = "fixture"
        serializer = Mock()
        serializer.serialize.side_effect = lambda value: value
        client = Mock()
        client.put_item.side_effect = lambda TableName, **put: self.table.put_item(**put)
        context = Mock()
        context.get_remaining_time_in_millis.side_effect = lambda: (
            500 if client.put_item.call_count == len(items) else 15000)
        with patch.object(APP, "_sync_client", return_value=client), \
                patch.object(APP, "TypeSerializer", return_value=serializer, create=True):
            self.request("POST /reminders/sync", {
                "syncId": "three", "listName": "Floating Brain", "generatedAt": LATE,
                "items": items, "completedItems": done,
            }, expected=503, context=context)
        self.assertEqual(client.put_item.call_count, len(items))
        self.assertEqual(self.rows[STATE]["syncLeaseUntil"], 0)
        self.assertEqual(self.rows[STATE]["lastSyncId"], "two")
        self.assertEqual(self.rows[STATE]["pendingUpload"]["id"], "three")
        self.assertEqual(self.rows[key("a")]["missingSyncCount"], 2)
        self.assertEqual(self.rows[key("b")]["missingSyncCount"], 1)
        self.archive.put_object.assert_called_once()
        with patch.object(APP, "now_iso", return_value="2026-10-08T01:01:00Z"):
            self.sync("retry", items, done, generated=NOW)
        self.assertEqual(self.rows[key("a")]["status"], "DELETED")
        self.assertEqual(self.rows[key("b")]["status"], "ACTIVE")
        self.assertEqual(self.rows[key("b")]["missingSyncCount"], 2)
        self.assertEqual(self.rows[key("finished")]["status"], "COMPLETED")
        self.assertEqual(self.archive.put_object.call_count, 2)
        for item in items:
            self.assertEqual(self.rows[key(item["externalId"])]["appleRevision"], 1)

    def test_serial_write_stops_at_cleanup_reserve(self):
        context = Mock()
        context.get_remaining_time_in_millis.return_value = APP.SYNC_CLEANUP_RESERVE_MS
        with self.assertRaises(APP._SyncDeadline):
            APP._write_active([{}], context)
        self.assertEqual(self.table.writes, [])

    def test_parallel_socket_timeout_after_commit_releases_lease_for_replay(self):
        items = [reminder(str(i)) for i in range(APP.MIN_PARALLEL_WRITES)]
        self.table.name = "fixture"
        serializer = Mock()
        serializer.serialize.side_effect = lambda value: value
        client = Mock()

        def put(TableName, **kwargs):
            self.table.put_item(**kwargs)
            if kwargs["Item"]["SK"] == "REMINDER#0":
                raise TimeoutError("response stalled")

        client.put_item.side_effect = put
        with patch.object(APP, "_sync_client", return_value=client), \
                patch.object(APP, "TypeSerializer", return_value=serializer, create=True), \
                patch.object(APP, "SYNC_SOCKET_TIMEOUTS", (TimeoutError,)):
            result = self.sync("first", items, generated=LATE, expected=503)
        self.assertEqual(result["error"], "sync_in_progress")
        self.assertEqual(self.rows[STATE]["syncLeaseUntil"], 0)
        self.assertEqual(self.rows[STATE]["pendingUpload"]["id"], "first")
        self.assertNotIn("lastSyncId", self.rows[STATE])
        self.assertNotIn(key(str(APP.SYNC_WORKERS)), self.rows)
        with patch.object(APP, "now_iso", return_value="2026-10-08T01:01:00Z"):
            self.sync("retry", items, generated=NOW)
        for item in items:
            row = self.rows[key(item["externalId"])]
            self.assertEqual(row["appleRevision"], 1)
            self.assertEqual(row["expiresAt"], APP.epoch_seconds(NOW) + 30 * 86400)

    def test_throttled_group_replays_only_unfinished_writes(self):
        items = [reminder(str(i)) for i in range(APP.MIN_PARALLEL_WRITES)]
        self.table.name = "fixture"
        serializer = Mock()
        serializer.serialize.side_effect = lambda value: value
        client = Mock()
        succeeded = Event()

        def put(TableName, **kwargs):
            if kwargs["Item"]["SK"] == "REMINDER#1":
                self.assertTrue(succeeded.wait(5))
                raise RuntimeError("throttled after SDK retries")
            self.table.put_item(**kwargs)
            succeeded.set()

        client.put_item.side_effect = put
        with patch.object(APP, "_sync_client", return_value=client), \
                patch.object(APP, "TypeSerializer", return_value=serializer, create=True):
            with self.assertRaisesRegex(RuntimeError, "throttled"):
                self.sync("first", items, generated=LATE)
            self.assertNotIn(key("1"), self.rows)
            self.assertNotIn(key(str(APP.SYNC_WORKERS)), self.rows)
            self.assertEqual(self.rows[STATE]["syncLeaseUntil"], 0)
            self.assertNotIn("lastSyncId", self.rows[STATE])
            # The replay has fewer than 16 outstanding writes and runs serially.
            client.put_item.reset_mock()
            self.sync("retry", items, generated=NOW)
            client.put_item.assert_not_called()
            for item in items:
                self.assertEqual(self.table.writes.count(key(item["externalId"])), 1)

    def test_parallel_renewal_preserves_concurrent_edit_on_conflict(self):
        items = [reminder(str(i)) for i in range(APP.MIN_PARALLEL_WRITES)]
        self.table.name = "fixture"
        serializer = Mock()
        serializer.serialize.side_effect = lambda value: value
        client = Mock()

        def put(TableName, **kwargs):
            if kwargs["Item"]["SK"] == "REMINDER#0" and "ExpressionAttributeValues" in kwargs:
                self.rows[key("0")].update(appleRevision=2, text="Concurrent edit", modifiedAt=NOW)
            self.table.put_item(**kwargs)

        client.put_item.side_effect = put
        with patch.object(APP, "_sync_client", return_value=client), \
                patch.object(APP, "TypeSerializer", return_value=serializer, create=True):
            self.sync("seed", items, generated=EARLY)
            with patch.object(APP, "now_iso", return_value="2026-10-08T01:01:00Z"):
                result = self.sync("renew", items, generated=LATE, expected=503)
                self.assertEqual(result["error"], "sync_in_progress")
                self.assertEqual(self.rows[STATE]["lastSyncId"], "seed")
                self.assertEqual(self.rows[STATE]["syncLeaseUntil"], 0)
                client.put_item.side_effect = lambda TableName, **put: self.table.put_item(**put)
                self.sync("retry", items, generated=NOW)
            self.assertEqual(self.rows[key("0")]["text"], "Concurrent edit")
            for item in items:
                self.assertEqual(self.rows[key(item["externalId"])]["expiresAt"],
                                 APP.epoch_seconds(NOW) + 60 + 30 * 86400)

    def test_retry_after_long_absence_gets_a_fresh_lifetime(self):
        items = [reminder("a"), reminder("b")]
        self.table.fail_once = key("b")
        with self.assertRaises(OSError):
            self.sync("first", items, generated=NOW)
        later = "2026-12-08T01:00:00Z"
        with patch.object(APP, "now_iso", return_value=later):
            self.sync("later", items, generated=later)
        for ident in ("a", "b"):
            self.assertEqual(self.rows[key(ident)]["expiresAt"],
                             APP.epoch_seconds(later) + APP.ACTIVE_TTL_SECONDS)

    def test_same_generation_and_contents_with_fresh_uuid_cannot_count_twice(self):
        self.sync("seed", [reminder("x")], generated=EARLY)
        self.sync("first", generated=LATE)
        self.assertTrue(self.sync("fresh-uuid", generated=LATE)["idempotent"])
        self.assertEqual(self.rows[key("x")]["missingSyncCount"], 1)
        self.sync("second", generated=NOW)
        self.assertEqual(self.rows[key("x")]["missingSyncCount"], 2)

    def test_concurrent_sync_invalidates_page_and_stale_restore(self):
        self.sync("a", [reminder("x")])
        query = self.table.query

        def race_query(**kwargs):
            self.table.query = query
            self.sync("b")
            return query(**kwargs)

        self.table.query = race_query
        self.request("GET /reminders/active", expected=503)
        self.sync("c")
        self.sync("d")
        self.assertEqual(self.rows[key("x")]["status"], "DELETED")
        get = self.table.get_item

        def race_restore(**kwargs):
            self.table.get_item = get
            prior = get(**kwargs)
            self.sync("e", done=[reminder("x", True, LATE)])
            return prior

        self.table.get_item = race_restore
        self.request("POST /reminders/restore", {"externalId":"x"}, expected=409)
        self.assertEqual(self.rows[key("x")]["status"], "COMPLETED")
