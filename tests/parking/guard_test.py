import unittest
from datetime import timedelta

from tests.parking.fakeaws import FakeWorld, lock_item
from tests.parking.builders import INSTANCE, OTHER_KMS, T0
import guard
import ops
import parking_core as core

EXEC = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:g1"


class GuardCase(unittest.TestCase):
    def setUp(self):
        self.world = FakeWorld().install(self)
        self.cycle_id = None

    def prepare(self, request=None, *, detach=True, wait=True):
        """Runs a park up to the guard stage through the real ops."""
        request = request or {"action": "park", "trigger": "ec2-stopped"}
        res = ops.handler({"op": "acquire", "request": request, "execution_id": EXEC, "execution_name": "g1",
                           "execution_start": core.iso(self.world.clock), "attempt": 0})
        self.cycle_id = res["cycle_id"]
        plan = ops.handler({"op": "inspect", "cycle_id": self.cycle_id, "execution_id": EXEC})
        self.world.advance(1)  # a snapshot always starts after the stop reference
        if detach:
            for role in ("root", "data"):
                self.world.ec2_detach_volume(VolumeId=plan[role]["volume_id"])
            self.world.advance(10)
        snaps = [self.world.ec2_create_snapshot(**r["request"]) for r in plan["snapshot_requests"]]
        ops.handler({"op": "record_snapshots", "cycle_id": self.cycle_id, "execution_id": EXEC, "snapshots": [
            {"snapshot_id": s["SnapshotId"], "volume_id": s["VolumeId"]} for s in snaps]})
        if wait:
            self.world.advance(200)
            self.assertTrue(ops.handler({"op": "poll_snapshots", "cycle_id": self.cycle_id, "execution_id": EXEC,
                                         "attempt": 0})["done"])
        return plan

    def run_guard(self, role="data", op="verify_and_delete", **over):
        event = {"op": op, "cycle_id": self.cycle_id, "role": role, "execution_id": EXEC}
        event.update(over)
        return guard.handler(event)

    def rejected(self, **kw):
        with self.assertRaises(core.GuardRejected) as ctx:
            self.run_guard(**kw)
        return ctx.exception.reasons

    def cycle(self):
        return self.world.table.items[(f"cycle#{self.cycle_id}", "meta")]


class DeleteTest(GuardCase):
    def test_deletes_after_every_condition_and_tags_the_snapshot_first(self):
        self.prepare()
        out = self.run_guard("data")
        self.assertTrue(out["deleted"])
        self.assertNotIn("vol-data000000000001", self.world.volumes)
        calls = [j["method"] for j in self.world.journal if j["method"] in ("create_tags", "delete_volume")]
        self.assertLess(calls.index("create_tags"), calls.index("delete_volume"))
        snap = next(s for s in self.world.snapshots.values() if s["VolumeId"] == "vol-data000000000001")
        self.assertEqual(core.tags_of(snap)["AgentHostVerified"], self.cycle_id)
        self.assertEqual(self.cycle()["deleting"], {"data": True})
        self.run_guard("root")
        self.assertEqual(self.world.volumes, {})
        self.assertEqual(self.world.check_invariants(), [])

    def test_a_preempted_lock_blocks_the_delete(self):
        self.prepare(wait=False)
        self.world.advance(200)
        self.world.table.items[("lock", "lock")]["preempt_requested"] = True
        self.world.table.items[("lock", "lock")]["phase"] = "park:snapshotting"
        self.assertEqual(self.rejected(), ["preempted"])
        self.assertIn("vol-data000000000001", self.world.volumes)
        self.assertEqual(self.world.calls("delete_volume"), [])

    def test_a_change_after_the_first_read_blocks_the_delete(self):
        self.prepare()

        def reattach(world):
            world.volumes["vol-data000000000001"]["State"] = "in-use"
            world.volumes["vol-data000000000001"]["Attachments"] = [
                {"InstanceId": INSTANCE, "Device": "/dev/sdg", "State": "attached"}]
        # the first read is describe_volumes #0; the reread is #1
        self.world.on_call("describe_volumes", 1, reattach)
        reasons = self.rejected()
        self.assertIn("volume_not_available", reasons)
        self.assertEqual(self.world.calls("delete_volume"), [])

    def test_each_failed_condition_keeps_the_volume(self):
        cases = {
            "instance_not_stopped": lambda w: w.force_instance_state("running"),
            "instance_started_after_stop_ref": lambda w: w.force_instance_state(
                "stopped", launch=T0 + timedelta(minutes=1)),
            "lock_owner": lambda w: w.table.items[("lock", "lock")].update(owner="someone-else"),
            "lock_cycle": lambda w: w.table.items[("lock", "lock")].update(cycle_id="p-other"),
            "snapshot_not_completed": lambda w: [s.update(State="pending", Progress="50%", duration=10 ** 9) for s in w.snapshots.values()],
            "snapshot_wrong_kms": lambda w: [s.update(KmsKeyId=OTHER_KMS) for s in w.snapshots.values()],
            "snapshot_not_encrypted": lambda w: [s.update(Encrypted=False) for s in w.snapshots.values()],
            "size_mismatch": lambda w: [s.update(VolumeSize=7) for s in w.snapshots.values()],
            "snapshot_not_after_stop_ref": lambda w: [s.update(StartTime=T0 - timedelta(seconds=1))
                                                       for s in w.snapshots.values()],
            "volume_mismatch": lambda w: [s.update(VolumeId="vol-other") for s in w.snapshots.values()],
        }
        for expected, mutate in cases.items():
            with self.subTest(expected):
                self.setUp()
                self.prepare()
                mutate(self.world)
                self.assertIn(expected, self.rejected())
                self.assertIn("vol-data000000000001", self.world.volumes)
                self.assertEqual(self.world.calls("delete_volume"), [])

    def test_a_cycle_pointing_at_a_foreign_snapshot_is_rejected(self):
        self.prepare()
        self.cycle()["snapshots"][0]["snapshot_id"] = "snap-ffffffffffffffff"
        self.world.snapshots["snap-ffffffffffffffff"] = dict(
            next(iter(self.world.snapshots.values())), SnapshotId="snap-ffffffffffffffff", VolumeId="vol-other")
        reasons = self.rejected(role="root") if self.cycle()["snapshots"][0]["role"] == "root" else self.rejected(
            role="data")
        self.assertTrue(reasons)
        self.assertEqual(self.world.calls("delete_volume"), [])

    def test_the_event_cannot_name_a_volume(self):
        self.prepare()
        reasons = []
        for extra in ({"volume_id": "vol-root000000000001"}, {"snapshot_id": "snap-1"}):
            with self.assertRaises(core.GuardRejected) as ctx:
                self.run_guard(**extra)
            reasons += ctx.exception.reasons
        self.assertEqual(reasons, ["invalid_input", "invalid_input"])
        self.assertEqual(self.world.calls("delete_volume"), [])

    def test_invalid_events(self):
        self.prepare()
        for over in ({"op": "delete_all"}, {"role": "swap"}, {"cycle_id": 5}):
            with self.subTest(over), self.assertRaises(core.GuardRejected):
                self.run_guard(**over)
        with self.assertRaises(core.GuardRejected):
            guard.handler({"op": "verify_and_delete"})
        self.assertEqual(self.world.calls("delete_volume"), [])

    def test_a_retry_after_a_successful_delete_is_idempotent(self):
        self.prepare()
        self.run_guard()
        again = self.run_guard()
        self.assertEqual((again["deleted"], again.get("idempotent")), (True, True))
        self.assertEqual(len(self.world.calls("delete_volume")), 1)

    def test_missing_volume_without_a_mark_is_rejected(self):
        self.prepare()
        self.world.volumes.pop("vol-data000000000001")
        self.assertEqual(self.rejected(), ["volume_missing"])

    def test_volume_in_use_at_delete_time_is_reported(self):
        self.prepare()

        def busy(world):
            world.volumes["vol-data000000000001"]["State"] = "in-use"
        self.world.on_call("delete_volume", 0, busy)
        with self.assertRaises(core.ParkingError) as ctx:
            self.run_guard()
        self.assertEqual(ctx.exception.code, "delete_failed")
        self.assertIn("vol-data000000000001", self.world.volumes)

    def test_throttling_before_the_delete_is_transient(self):
        self.prepare()
        self.world.inject("create_tags", 0, "Throttling")
        with self.assertRaises(core.TransientAwsError):
            self.run_guard()
        self.assertEqual(self.world.calls("delete_volume"), [])
        self.assertTrue(self.run_guard()["deleted"])


class VerifyOnlyTest(GuardCase):
    def test_seed_verifies_attached_volumes_and_never_deletes(self):
        self.prepare({"action": "park", "mode": "seed"}, detach=False)
        for role in ("data", "root"):
            out = self.run_guard(role, "verify_only")
            self.assertEqual((out["deleted"], out["verified"]), (False, True))
        self.assertEqual(len(self.world.volumes), 2)
        self.assertEqual(self.world.calls("delete_volume"), [])
        self.assertEqual(self.world.calls("detach_volume"), [])
        verified = [s for s in self.world.snapshots.values() if "AgentHostVerified" in core.tags_of(s)]
        self.assertEqual(len(verified), 2)
        state = self.world.table.items[("state", "current")]
        self.assertEqual(set(state["last_verified_snapshots"]), {"root", "data"})

    def test_verify_only_rejects_a_detached_volume(self):
        self.prepare({"action": "park", "mode": "seed"}, detach=False)
        self.world.ec2_detach_volume(VolumeId="vol-data000000000001")
        self.world.advance(10)
        self.assertIn("volume_not_attached_at_plan_device", self.rejected(op="verify_only"))

    def test_the_cycle_mode_decides_the_guard_op(self):
        # a verify_and_delete guard item inside a seed cycle never reaches the guard through ops.inspect
        self.prepare({"action": "park", "mode": "seed"}, detach=False)
        self.cycle()["plan"]["guard_items"][0]["op"] = "verify_and_delete"
        # the volume is attached, so even a mismatched op cannot delete it
        self.assertIn("volume_not_available", self.rejected(op="verify_and_delete"))
        self.assertEqual(self.world.calls("delete_volume"), [])


if __name__ == "__main__":
    unittest.main()
