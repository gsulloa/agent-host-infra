import os
import unittest
from datetime import timedelta
from unittest import mock

from tests.parking.builders import INSTANCE, KMS, T0, tagset
from tests.parking.fakeaws import FakeWorld, RETENTION_IAM_TAGS
import awsio
import parking_core as core
import retention

EXEC = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:reconcile-1"
CYCLE = "c-20261226T100000Z-abcdef"
EVENT = {"op": "retain", "cycle_id": CYCLE, "execution_id": EXEC}


def put_snapshot(world, sid, role, age_days, *, verified=True, held=False, state="completed", cycle="p-old"):
    tags = {"Project": "agent-host", "ManagedBy": "agent-host-parking", "AgentHostParking": "cycle",
            "AgentHostInstance": INSTANCE, "AgentHostRole": role, "AgentHostCycle": cycle,
            "AgentHostSourceVolume": "vol-%s000000000001" % role}
    if verified:
        tags["AgentHostVerified"] = cycle
    if held:
        tags["AgentHostRetain"] = "hold"
    world.snapshots[sid] = {
        "SnapshotId": sid, "VolumeId": "vol-%s000000000001" % role, "State": state, "Progress": "100%",
        "StartTime": T0 - timedelta(days=age_days), "VolumeSize": 30 if role == "root" else 100, "Encrypted": True,
        "KmsKeyId": KMS, "OwnerId": "123456789012", "duration": 0 if state == "completed" else 10 ** 9, "fails": False, "version": 1,
        "Tags": tagset(**tags)}


class RetentionCase(unittest.TestCase):
    def setUp(self):
        self.world = FakeWorld(with_volumes=False).install(self)
        self.world.table.items[("lock", "lock")] = {
            "pk": "lock", "sk": "lock", "owner": EXEC, "action": "reconcile", "mode": "park", "cycle_id": CYCLE,
            "phase": "reconcile:inspecting", "preempt_requested": False}
        patch = mock.patch.dict(os.environ, {"KEEP_LAST": "1", "KEEP_DAILY_DAYS": "0"})
        patch.start()
        self.addCleanup(patch.stop)

    def series(self, role="data", count=5, prefix=None):
        """count verified snapshots, the highest index being the newest (one per day)."""
        prefix = prefix or role
        for i in range(count):
            put_snapshot(self.world, f"snap-{prefix}{i}", role, count - i, cycle=f"p-{i}")
        return [f"snap-{prefix}{i}" for i in range(count)]

    def run_retain(self, **over):
        return retention.handler({**EVENT, **over})

    def deleted_ids(self):
        return [c["args"]["SnapshotId"] for c in self.world.calls("delete_snapshot")]

    def last_retention(self):
        return awsio.plain(self.world.table.items[("state", "current")]["last_retention"])


class ValidationTest(RetentionCase):
    def test_rejects_unknown_keys_and_ops(self):
        bad = [{**EVENT, "extra": 1}, {"op": "retain", "cycle_id": CYCLE}, {**EVENT, "op": "delete"},
               {**EVENT, "cycle_id": "../x"}, {**EVENT, "cycle_id": 7}, {**EVENT, "execution_id": "exec-1"},
               {**EVENT, "execution_id": None}, "retain", None]
        for event in bad:
            with self.subTest(event=event), self.assertRaises(retention.RetentionRejected) as ctx:
                retention.handler(event)
            self.assertEqual(str(ctx.exception), "invalid_input")
        self.assertEqual(self.world.journal, [])

    def test_requires_the_reconcile_lock(self):
        self.series()
        lock = self.world.table.items[("lock", "lock")]
        for name, change in {"other owner": {"owner": EXEC + "-x"}, "other cycle": {"cycle_id": "c-other"},
                             "park lock": {"action": "park"}}.items():
            with self.subTest(name):
                self.world.table.items[("lock", "lock")] = {**lock, **change}
                with self.assertRaises(retention.RetentionRejected) as ctx:
                    self.run_retain()
                self.assertEqual(str(ctx.exception), "lock_not_owned")
        self.world.table.items.pop(("lock", "lock"))
        with self.assertRaises(retention.RetentionRejected):
            self.run_retain()
        self.assertEqual(self.world.calls("delete_snapshot") + self.world.calls("describe_snapshots"), [])
        self.assertEqual([c for c in self.world.journal if c["service"] == "ec2"], [])

    def test_invalid_config_rejects_before_calls(self):
        for name, value in {"KEEP_LAST": "0", "KEEP_DAILY_DAYS": "x", "MAX_DELETES": "101",
                            "RETENTION_DRY_RUN": "yes", "KEEP_LAST": "21"}.items():
            with self.subTest(name=name, value=value), mock.patch.dict(os.environ, {name: value}):
                with self.assertRaises(retention.RetentionRejected) as ctx:
                    self.run_retain()
                self.assertIn("invalid_config", str(ctx.exception))
        self.assertEqual(self.world.journal, [])

    def test_messages_are_short_and_secret_free(self):
        self.series(count=3)
        self.series("root", 3)
        for sid in ("snap-data0", "snap-data1", "snap-root0", "snap-root1"):
            self.world.inject("delete_snapshot", 0, "InvalidSnapshot.InUse")
        with self.assertRaises(retention.RetentionIncomplete) as ctx:
            self.run_retain()
        text = str(ctx.exception)
        self.assertLessEqual(len(text), 300)
        self.assertNotIn(KMS, text)
        for message in ("invalid_input", "lock_not_owned"):
            self.assertLessEqual(len(message), 300)


class DeleteTest(RetentionCase):
    def test_keeps_the_newest_and_deletes_the_rest_oldest_first(self):
        ids = self.series()
        result = self.run_retain()
        self.assertEqual(self.deleted_ids(), ids[:4])
        self.assertEqual([d["snapshot_id"] for d in result["deleted"]], ids[:4])
        self.assertEqual(result["kept"], {"root": 0, "data": 1})
        self.assertIn(ids[4], self.world.snapshots)
        self.assertEqual(self.last_retention()["deleted"], ids[:4])
        self.assertEqual(len(self.world.recycle_bin), 4)
        self.assertEqual(self.world.violations, [])

    def test_paginated_listings_are_followed(self):
        ids = self.series(count=6)
        self.world.page_size = 2
        self.run_retain()
        self.assertEqual(self.deleted_ids(), ids[:5])

    def test_deletes_only_the_planned_intersection(self):
        ids = self.series(count=6)

        def hold(world):
            world.ec2_create_tags(Resources=[ids[1]], Tags=[{"Key": "AgentHostRetain", "Value": "hold"}])
        self.world.on_call("describe_snapshots", 1, hold)
        self.run_retain()
        self.assertEqual(self.deleted_ids(), [ids[0], ids[2], ids[3], ids[4]])
        self.assertIn(ids[1], self.world.snapshots)

    def test_a_snapshot_that_becomes_deletable_waits_for_the_next_run(self):
        ids = self.series(count=3)

        def newer(world):
            put_snapshot(world, "snap-data-newest", "data", 0.01, cycle="p-new")
        self.world.on_call("describe_snapshots", 1, newer)
        self.run_retain()
        self.assertEqual(self.deleted_ids(), ids[:2])
        self.assertIn(ids[2], self.world.snapshots)

    def test_dry_run_deletes_nothing_and_records(self):
        ids = self.series()
        with mock.patch.dict(os.environ, {"RETENTION_DRY_RUN": "1"}):
            result = self.run_retain()
        self.assertEqual(self.deleted_ids(), [])
        self.assertTrue(result["dry_run"])
        self.assertEqual([d["snapshot_id"] for d in result["would_delete"]], ids[:4])
        record = self.last_retention()
        self.assertTrue(record["dry_run"])
        self.assertEqual(record["would_delete"], ids[:4])
        self.assertEqual(record["deleted"], [])
        self.assertEqual(len(self.world.snapshots), 5)

    def test_max_deletes_defers_the_rest(self):
        ids = self.series(count=6)
        with mock.patch.dict(os.environ, {"MAX_DELETES": "2"}):
            result = self.run_retain()
        self.assertEqual(self.deleted_ids(), ids[:2])
        self.assertEqual(result["deferred"], 3)


class ProtectionTest(RetentionCase):
    def test_source_snapshots_of_existing_volumes_are_protected(self):
        ids = self.series()
        self.world._add_volume("vol-restored00000001", "data", 100, attach=False, snapshot_id=ids[1])
        self.run_retain()
        self.assertNotIn(ids[1], self.deleted_ids())
        self.assertIn(ids[1], self.world.snapshots)
        self.assertEqual(self.world.violations, [])

    def test_last_verified_from_state_is_protected(self):
        ids = self.series()
        for value in (ids[2], {"snapshot_id": ids[2]}):
            self.world.snapshots.update({})
            self.world.table.items[("state", "current")] = {"pk": "state", "sk": "current", "phase": "parked",
                                                            "last_verified_snapshots": {"data": value}}
            self.run_retain()
            self.assertNotIn(ids[2], self.deleted_ids())
            self.assertIn(ids[2], self.world.snapshots)
            self.series()  # restore the deleted ones for the next variant
            self.world.journal.clear()

    def test_the_cycle_in_progress_is_protected(self):
        self.series()
        put_snapshot(self.world, "snap-data-running", "data", 3, cycle="p-running")
        self.world.table.items[("state", "current")] = {"pk": "state", "sk": "current", "phase": "park:snapshotting",
                                                        "cycle_id": "p-running"}
        self.run_retain()
        self.assertIn("snap-data-running", self.world.snapshots)
        self.assertNotIn("snap-data-running", self.deleted_ids())

    def test_unverified_pending_and_held_snapshots_survive(self):
        self.series()
        put_snapshot(self.world, "snap-held", "data", 20, held=True, cycle="p-h")
        put_snapshot(self.world, "snap-pending", "root", 20, state="pending", cycle="p-p")
        put_snapshot(self.world, "snap-unverified", "root", 20, verified=False, cycle="p-u")
        self.run_retain()
        for sid in ("snap-held", "snap-pending", "snap-unverified"):
            self.assertIn(sid, self.world.snapshots)

    def test_foreign_snapshots_are_never_listed_for_deletion(self):
        self.series()
        put_snapshot(self.world, "snap-dlm", "data", 30)
        self.world.snapshots["snap-dlm"]["Tags"] = tagset(Project="agent-host", AgentHostInstance=INSTANCE,
                                                          AgentHostRole="data", Snapshot="daily")
        self.run_retain()
        self.assertIn("snap-dlm", self.world.snapshots)

    def test_frozen_role_raises_incomplete_without_deleting_that_role(self):
        self.series("data")
        root = self.series("root")
        put_snapshot(self.world, "snap-data-unverified", "data", 0.5, verified=False, cycle="p-u")
        with self.assertRaises(retention.RetentionIncomplete) as ctx:
            self.run_retain()
        self.assertIn("frozen:newer_unverified_snapshot", str(ctx.exception))
        self.assertEqual(self.deleted_ids(), root[:4])
        self.assertEqual(self.last_retention()["frozen"], {"data": "newer_unverified_snapshot"})
        self.assertEqual(len(self.world.snapshots), 7)


class FailureTest(RetentionCase):
    def test_heartbeat_loss_stops_deleting(self):
        ids = self.series()

        def steal(world):
            world.table.items[("lock", "lock")]["owner"] = EXEC + "-other"
        self.world.on_call("delete_snapshot", 0, steal)
        with self.assertRaises(core.LockLost):
            self.run_retain()
        self.assertEqual(self.deleted_ids(), [ids[0]])
        self.assertEqual(self.last_retention()["errors"], ["lock_lost"])

    def test_in_use_and_aws_errors_raise_incomplete_after_the_rest(self):
        ids = self.series(count=4)
        self.world.inject("delete_snapshot", 1, "InvalidSnapshot.InUse")
        with self.assertRaises(retention.RetentionIncomplete) as ctx:
            self.run_retain()
        self.assertIn("in_use", str(ctx.exception))
        self.assertEqual(self.deleted_ids(), [ids[0], ids[1], ids[2]])
        self.assertEqual(self.last_retention()["errors"], ["in_use"])
        self.assertIn(ids[1], self.world.snapshots)

    def test_other_aws_errors_are_reported_by_code(self):
        self.series(count=3)
        self.world.inject("delete_snapshot", 0, "OperationNotPermitted")
        with self.assertRaises(retention.RetentionIncomplete) as ctx:
            self.run_retain()
        self.assertIn("aws_error:OperationNotPermitted", str(ctx.exception))
        self.assertEqual(len(self.deleted_ids()), 2)

    def test_not_found_is_idempotent(self):
        ids = self.series(count=4)
        self.world.inject("delete_snapshot", 0, "InvalidSnapshot.NotFound")
        result = self.run_retain()
        self.assertEqual(result["errors"], [])
        self.assertEqual(len(self.deleted_ids()), 3)

        def vanish(world):
            world.snapshots.pop(ids[2], None)
        self.series(count=4)
        self.world.journal.clear()
        self.world.on_call("delete_snapshot", 0, vanish)
        self.assertEqual(self.run_retain()["errors"], [])

    def test_throttling_before_any_delete_is_transient(self):
        self.series()
        self.world.inject("delete_snapshot", 0, "Throttling")
        with self.assertRaises(core.TransientAwsError):
            self.run_retain()
        self.assertNotIn(("state", "current"), self.world.table.items)
        self.assertEqual(len(self.world.snapshots), 5)

    def test_iam_simulation_agrees(self):
        ids = self.series(count=4)
        self.assertTrue(self.world.enforce_retention_iam)
        result = self.run_retain()
        self.assertEqual(result["errors"], [])
        self.assertEqual(self.world.violations, [])
        self.assertEqual(self.world.violations, [])
        # the simulated policy refuses what retention must never delete
        newest = self.world.snapshots[ids[3]]
        self.world.snapshots["snap-held"] = {**newest, "SnapshotId": "snap-held",
                                             "Tags": newest["Tags"] + tagset(AgentHostRetain="hold")}
        self.world.snapshots["snap-unverified"] = {
            **newest, "SnapshotId": "snap-unverified",
            "Tags": [t for t in newest["Tags"] if t["Key"] != "AgentHostVerified"]}
        for sid in ("snap-held", "snap-unverified"):
            with self.subTest(sid), self.assertRaises(Exception) as ctx:
                self.world.ec2_delete_snapshot(SnapshotId=sid)
            self.assertEqual(ctx.exception.response["Error"]["Code"], "UnauthorizedOperation")
        self.assertEqual(set(RETENTION_IAM_TAGS) - {"AgentHostVerified", "AgentHostRetain"},
                         {"Project", "ManagedBy", "AgentHostParking", "AgentHostInstance", "AgentHostRole"})

    def test_the_reread_rechecks_the_cycle_tags_and_completion(self):
        for name, change in {
                "cycle tag lost": lambda snap: snap.update(Tags=[t for t in snap["Tags"]
                                                                 if t["Key"] != "AgentHostParking"]),
                "not completed": lambda snap: snap.update(State="pending", duration=10 ** 9)}.items():
            with self.subTest(name):
                self.world.snapshots.clear()
                self.world.journal.clear()
                ids = self.series()
                # calls 0 and 1 are the two plans; call 2 is the reread before the first delete
                self.world.callbacks.clear()
                self.world.on_call("describe_snapshots", 2, lambda world: change(world.snapshots[ids[0]]))
                with self.assertRaises(retention.RetentionInvariantError):
                    self.run_retain()
                self.assertEqual(self.deleted_ids(), [])
                self.assertIn(ids[0], self.world.snapshots)

    def test_the_cycle_of_the_lock_is_protected(self):
        self.series()
        put_snapshot(self.world, "snap-lock-cycle", "data", 10, cycle=CYCLE)
        self.run_retain()
        self.assertIn("snap-lock-cycle", self.world.snapshots)
        self.assertNotIn("snap-lock-cycle", self.deleted_ids())

    def test_an_abort_after_deleting_still_records_last_retention(self):
        ids = self.series()

        def hold(world):
            world.ec2_create_tags(Resources=[ids[1]], Tags=[{"Key": "AgentHostRetain", "Value": "hold"}])
        self.world.on_call("delete_snapshot", 0, hold)
        with self.assertRaises(retention.RetentionInvariantError):
            self.run_retain()
        last = self.last_retention()
        self.assertEqual(last["deleted"], [ids[0]])
        self.assertEqual(last["errors"], ["aborted:RetentionInvariantError"])

    def test_an_abort_before_deleting_keeps_the_previous_record(self):
        self.series()
        self.world.inject("delete_snapshot", 0, "Throttling")
        with self.assertRaises(core.TransientAwsError):
            self.run_retain()
        self.assertNotIn(("state", "current"), self.world.table.items)

    def test_a_waiting_restore_stops_retention(self):
        ids = self.series()

        def preempt(world):
            world.table.items[("lock", "lock")]["preempt_requested"] = True
        self.world.on_call("delete_snapshot", 0, preempt)
        result = self.run_retain()
        self.assertEqual(self.deleted_ids(), [ids[0]])
        self.assertEqual(result["errors"], [])
        self.assertEqual(result["deferred"], 3)
        self.assertEqual(self.last_retention()["deferred"], 3)

    def test_a_hold_added_after_the_plan_stops_the_delete(self):
        ids = self.series()

        def hold(world):
            world.ec2_create_tags(Resources=[ids[1]], Tags=[{"Key": "AgentHostRetain", "Value": "hold"}])
        self.world.on_call("delete_snapshot", 0, hold)
        with self.assertRaises(retention.RetentionInvariantError):
            self.run_retain()
        self.assertEqual(self.deleted_ids(), [ids[0]])
        self.assertIn(ids[1], self.world.snapshots)
        self.assertEqual(self.world.violations, [])


if __name__ == "__main__":
    unittest.main()
