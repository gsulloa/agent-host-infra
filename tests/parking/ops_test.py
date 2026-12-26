import json
import unittest
from datetime import timedelta

from tests.parking.fakeaws import FakeWorld, lock_item
from tests.parking.builders import INSTANCE, KMS, T0, role_tags
import ops
import parking_core as core

ARN = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:"


def ex(name):
    return ARN + name


class OpsCase(unittest.TestCase):
    def setUp(self):
        self.world = FakeWorld().install(self)

    def run_op(self, op, **event):
        return ops.handler({"op": op, **event})

    def acquire(self, request, name="e1", attempt=0):
        return self.run_op("acquire", request=request, execution_id=ex(name), execution_name=name,
                           execution_start=core.iso(self.world.clock), attempt=attempt)

    def start(self, request, name="e1"):
        res = self.acquire(request, name)
        self.assertTrue(res["acquired"], res)
        return res["cycle_id"], ex(name)

    def data_state(self):
        tags = {t["Key"]: t["Value"] for t in self.world.instance["Tags"]}
        return core.parse_data_state(tags.get("DataState", ""))

    def cycle(self, cycle_id):
        return self.world.table.items[(f"cycle#{cycle_id}", "meta")]

    def assert_code(self, code, fn, *a, **kw):
        with self.assertRaises(core.ParkingError) as ctx:
            fn(*a, **kw)
        self.assertEqual(ctx.exception.code, code)


class AcquireTest(OpsCase):
    def test_free_lock_is_acquired_and_cycle_created(self):
        res = self.acquire({"action": "park", "trigger": "ec2-stopped"})
        self.assertTrue(res["acquired"] and not res["wait"])
        lock = lock_item(self.world)
        self.assertEqual((lock["owner"], lock["action"], lock["preempt_requested"]), (ex("e1"), "park", False))
        cycle = self.cycle(res["cycle_id"])
        self.assertEqual((cycle["action"], cycle["mode"]), ("park", "park"))
        self.assertEqual(cycle["deleting"], {})

    def test_retry_by_the_same_owner_is_idempotent(self):
        first = self.acquire({"action": "park"})
        again = self.acquire({"action": "park"})
        self.assertTrue(first["acquired"] and again["acquired"])
        self.assertEqual(first["cycle_id"], again["cycle_id"])

    def test_invalid_input_is_rejected_before_any_state(self):
        self.assert_code("invalid_input", self.acquire, {"action": "restore", "bogus": 1})
        self.assertEqual(self.world.table.items, {})

    def test_request_is_the_execution_input_only(self):
        res = self.run_op("acquire", request={"action": "reconcile", "trigger": "manual"}, execution_id=ex("e1"),
                          execution_name="e1", execution_start=core.iso(T0), attempt=0, state={"action": "restore"})
        self.assertEqual(res["action"], "reconcile")

    def test_restore_preempts_a_running_park(self):
        self.acquire({"action": "park"}, "park1")
        self.world.executions[ex("park1")] = "RUNNING"
        res = self.acquire({"action": "restore"}, "rest1")
        self.assertEqual((res["acquired"], res["wait"], res["attempt"]), (False, True, 1))
        self.assertTrue(lock_item(self.world)["preempt_requested"])
        self.assertEqual(self.data_state()["phase"], "restore:waiting")

    def test_restore_waits_without_preempting_once_verifying(self):
        self.acquire({"action": "park"}, "park1")
        self.world.executions[ex("park1")] = "RUNNING"
        ops._touch(ex("park1"), "park:verifying")
        res = self.acquire({"action": "restore"}, "rest1")
        self.assertTrue(res["wait"])
        self.assertFalse(lock_item(self.world)["preempt_requested"])

    def test_second_restore_reports_the_owner(self):
        self.acquire({"action": "restore"}, "r1")
        self.world.executions[ex("r1")] = "RUNNING"
        res = self.acquire({"action": "restore"}, "r2")
        self.assertEqual((res["acquired"], res["wait"]), (False, False))
        self.assertEqual(res["result"]["outcome"], "already_in_progress")
        self.assertEqual(res["result"]["owner_execution"], ex("r1"))

    def test_park_is_busy_when_anything_runs(self):
        self.acquire({"action": "restore"}, "r1")
        self.world.executions[ex("r1")] = "RUNNING"
        self.assertEqual(self.acquire({"action": "park"}, "p2")["result"]["outcome"], "busy")
        self.assertEqual(self.acquire({"action": "reconcile"}, "c2")["result"]["outcome"], "busy")

    def test_stale_lock_is_taken_over(self):
        old = self.acquire({"action": "park"}, "old")["cycle_id"]
        for status in ("TIMED_OUT", "FAILED", "SUCCEEDED", None):
            with self.subTest(status):
                if status:
                    self.world.executions[ex("old")] = status
                else:
                    self.world.executions.pop(ex("old"), None)
                res = self.acquire({"action": "reconcile"}, "c1")
                self.assertTrue(res["acquired"])
                self.assertEqual(lock_item(self.world)["owner"], ex("c1"))
                self.assertTrue(self.cycle(res["cycle_id"])["taken_over"])
                # put the stale owner back for the next status
                self.world.table.items[("lock", "lock")]["owner"] = ex("old")
        self.assertTrue(old)

    def test_kill_switch_blocks_park_and_reconcile_but_not_restore(self):
        self.world.ssm["/agent-host/config/volume_parking"] = "disabled"
        for request in ({"action": "park"}, {"action": "reconcile"}, {"action": "park", "mode": "seed"}):
            with self.subTest(request):
                res = self.acquire(request, "x")
                self.assertEqual((res["acquired"], res["result"]["outcome"]), (False, "disabled"))
        self.assertIsNone(lock_item(self.world))
        self.assertTrue(self.acquire({"action": "restore"}, "r")["acquired"])

    def test_lock_wait_gives_up_after_twenty_minutes(self):
        self.acquire({"action": "park"}, "p1")
        self.world.executions[ex("p1")] = "RUNNING"
        self.assertTrue(self.acquire({"action": "restore"}, "r1", attempt=78)["wait"])
        self.assert_code("lock_timeout", self.acquire, {"action": "restore"}, "r1", attempt=79)


class InspectTest(OpsCase):
    def test_park_plan_is_stored_with_stop_ref(self):
        cycle_id, execution = self.start({"action": "park"})
        plan = self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual((plan["next"], plan["stop_ref"]), ("park", core.iso(T0)))
        stored = self.cycle(cycle_id)
        self.assertEqual(stored["stop_ref"], core.iso(T0))
        self.assertEqual(stored["plan"]["next"], "park")

    def test_inspect_without_the_lock_fails(self):
        cycle_id, _ = self.start({"action": "park"})
        with self.assertRaises(core.LockLost):
            self.run_op("inspect", cycle_id=cycle_id, execution_id=ex("intruder"))

    def test_stop_ref_survives_a_second_inspect(self):
        cycle_id, execution = self.start({"action": "park"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.world.advance(30)
        plan = self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(plan["stop_ref"], core.iso(T0))

    def test_restore_reads_sizes_from_ssm_and_snapshots(self):
        self.world.park_manually()
        cycle_id, execution = self.start({"action": "restore"})
        plan = self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual((plan["next"], plan["root"]["size_gb"], plan["data"]["size_gb"]), ("restore", 30, 100))

    def test_restore_lists_only_cycle_snapshots_and_ignores_copied_tags(self):
        self.world.park_manually()
        verified = {s["SnapshotId"] for s in self.world.snapshots.values()}
        for role in core.ROLES:  # DLM copy_tags: every cycle tag but AgentHostParking, newer, never verified
            self.world.snapshots[f"snap-copy-{role}"] = {
                **self.world.snapshots[sorted(verified)[0]], "SnapshotId": f"snap-copy-{role}",
                "StartTime": T0, "VolumeSize": 30 if role == "root" else 100,
                "Tags": role_tags(role, ManagedBy="agent-host-parking", AgentHostCycle="p-copy")}
        cycle_id, execution = self.start({"action": "restore"})
        plan = self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(plan["next"], "restore")
        flt = [c["args"]["Filters"] for c in self.world.calls("describe_snapshots")][-1]
        self.assertIn({"Name": "tag:AgentHostParking", "Values": ["cycle"]}, flt)

    def test_waits_for_a_stopping_instance_then_gives_up(self):
        self.world.force_instance_state("stopping")
        cycle_id, execution = self.start({"action": "restore"})
        for _ in range(59):
            self.assertEqual(self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)["next"], "wait_stopped")
        self.assert_code("instance_not_stopped", self.run_op, "inspect", cycle_id=cycle_id, execution_id=execution)

    def test_reconcile_with_nothing_to_do_is_a_noop(self):
        self.world.park_manually()
        cycle_id, execution = self.start({"action": "reconcile"})
        plan = self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(plan["next"], "noop")

    def test_reconcile_parks_a_stopped_instance_with_volumes(self):
        cycle_id, execution = self.start({"action": "reconcile"})
        self.assertEqual(self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)["next"], "park")


class CreateVolumesTest(OpsCase):
    def prepare(self, request):
        self.world.park_manually()
        cycle_id, execution = self.start(request)
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        return cycle_id, execution

    def test_create_volume_parameters(self):
        cycle_id, execution = self.prepare({"action": "restore"})
        out = self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        calls = {c["args"]["TagSpecifications"][0]["Tags"][4]["Value"]: c["args"] for c in self.world.calls("create_volume")}
        self.assertEqual(set(calls), {"root", "data"})
        root, data = calls["root"], calls["data"]
        for args, size in ((root, 30), (data, 100)):
            self.assertEqual((args["KmsKeyId"], args["Encrypted"], args["AvailabilityZone"], args["VolumeType"],
                              args["Size"]), (KMS, True, "us-east-1a", "gp3", size))
            self.assertNotIn("VolumeInitializationRate", args)
        self.assertEqual(root["ClientToken"], f"{cycle_id}-root")
        self.assertEqual(data["ClientToken"], f"{cycle_id}-data")
        tags = {t["Key"]: t["Value"] for t in data["TagSpecifications"][0]["Tags"]}
        self.assertEqual(tags["Name"], "agent-host-data")
        self.assertEqual(tags["ManagedBy"], "agent-host-parking")
        self.assertEqual(tags["AgentHostCycle"], cycle_id)
        self.assertTrue(tags["AgentHostSourceSnapshot"].startswith("snap-"))
        self.assertNotIn("Snapshot", tags)
        self.assertEqual([a["role"] for a in out["attach"]], ["root", "data"])
        self.assertEqual([a["Device"] for a in out["attach"]], ["/dev/sda1", "/dev/sdg"])
        self.assertEqual(self.data_state()["phase"], "restore:creating")

    def test_initialization_rate_only_when_requested(self):
        cycle_id, execution = self.prepare({"action": "restore", "volume_initialization_rate_mibps": 200})
        self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual({c["args"]["VolumeInitializationRate"] for c in self.world.calls("create_volume")}, {200})

    def test_retry_does_not_create_twice(self):
        cycle_id, execution = self.prepare({"action": "restore"})
        first = self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        again = self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(first, again)
        self.assertEqual(len(self.world.volumes), 2)

    def test_live_volumes_are_reattached_without_creating(self):
        cycle_id, execution = self.start({"action": "restore"})
        for vid in list(self.world.volumes):
            self.world.ec2_detach_volume(VolumeId=vid)
        self.world.advance(10)
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        out = self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(self.world.calls("create_volume"), [])
        self.assertEqual(len(out["attach"]), 2)


class PollTest(OpsCase):
    def parked_cycle(self):
        cycle_id, execution = self.start({"action": "park"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        return cycle_id, execution

    def snapshot_all(self, cycle_id, execution):
        snaps = [self.world.ec2_create_snapshot(**c["request"]) for c in self.cycle(cycle_id)["plan"]["snapshot_requests"]]
        self.run_op("record_snapshots", cycle_id=cycle_id, execution_id=execution, snapshots=[
            {"snapshot_id": s["SnapshotId"], "volume_id": s["VolumeId"]} for s in snaps])
        return snaps

    def test_poll_snapshots_reports_progress_and_completion(self):
        cycle_id, execution = self.parked_cycle()
        self.snapshot_all(cycle_id, execution)
        self.world.advance(75)
        res = self.run_op("poll_snapshots", cycle_id=cycle_id, execution_id=execution, attempt=0)
        self.assertEqual((res["done"], res["preempted"], res["progress"]), (False, False, 50))
        data_state = self.data_state()
        self.assertEqual((data_state["phase"], data_state["progress"]), ("park:snapshotting", 50))
        self.world.advance(100)
        res = self.run_op("poll_snapshots", cycle_id=cycle_id, execution_id=execution, attempt=1)
        self.assertTrue(res["done"])
        self.assertEqual(self.data_state()["phase"], "park:verifying")
        self.assertEqual(lock_item(self.world)["phase"], "park:verifying")

    def test_snapshot_error_fails(self):
        self.world.snapshot_fails = True
        cycle_id, execution = self.parked_cycle()
        self.snapshot_all(cycle_id, execution)
        self.assert_code("snapshot_error", self.run_op, "poll_snapshots", cycle_id=cycle_id, execution_id=execution,
                         attempt=0)

    def test_snapshot_timeout(self):
        cycle_id, execution = self.parked_cycle()
        self.snapshot_all(cycle_id, execution)
        self.assert_code("snapshot_timeout", self.run_op, "poll_snapshots", cycle_id=cycle_id,
                         execution_id=execution, attempt=479)

    def test_preempt_request_is_reported_and_blocks_verifying(self):
        cycle_id, execution = self.parked_cycle()
        self.snapshot_all(cycle_id, execution)
        self.world.advance(200)
        self.world.table.items[("lock", "lock")]["preempt_requested"] = True
        res = self.run_op("poll_snapshots", cycle_id=cycle_id, execution_id=execution, attempt=0)
        self.assertEqual((res["done"], res["preempted"]), (False, True))
        self.assertNotEqual(lock_item(self.world)["phase"], "park:verifying")

    def test_preempt_between_poll_and_verifying_is_atomic(self):
        cycle_id, execution = self.parked_cycle()
        self.snapshot_all(cycle_id, execution)
        self.world.advance(200)

        def sneak(world):
            world.table.items[("lock", "lock")]["preempt_requested"] = True
        self.world.on_call("update_item", 1, sneak)  # lands before the verifying write
        res = self.run_op("poll_snapshots", cycle_id=cycle_id, execution_id=execution, attempt=0)
        self.assertTrue(res["preempted"])
        self.assertFalse(res["done"])

    def test_poll_detached_requires_a_stopped_instance(self):
        cycle_id, execution = self.parked_cycle()
        self.world.force_instance_state("running")
        self.assert_code("instance_started", self.run_op, "poll_detached", cycle_id=cycle_id, execution_id=execution,
                         role="root", attempt=0)

    def test_poll_detached_waits_for_available_then_done(self):
        cycle_id, execution = self.parked_cycle()
        self.world.ec2_detach_volume(VolumeId="vol-root000000000001")
        res = self.run_op("poll_detached", cycle_id=cycle_id, execution_id=execution, role="root", attempt=0)
        self.assertEqual((res["done"], res["attempt"]), (False, 1))
        self.world.advance(10)
        self.assertTrue(self.run_op("poll_detached", cycle_id=cycle_id, execution_id=execution, role="root",
                                    attempt=1)["done"])
        self.assertEqual(self.data_state()["phase"], "park:detaching")

    def test_poll_detached_times_out(self):
        cycle_id, execution = self.parked_cycle()
        self.assert_code("detach_timeout", self.run_op, "poll_detached", cycle_id=cycle_id, execution_id=execution,
                         role="root", attempt=59)

    def test_set_phase_with_a_lost_lock_raises(self):
        cycle_id, execution = self.parked_cycle()
        self.world.table.items[("lock", "lock")]["owner"] = ex("someone-else")
        with self.assertRaises(core.LockLost):
            self.run_op("poll_detached", cycle_id=cycle_id, execution_id=execution, role="root", attempt=0)

    def test_record_snapshots_rejects_foreign_snapshots(self):
        cycle_id, execution = self.parked_cycle()
        self.assert_code("internal", self.run_op, "record_snapshots", cycle_id=cycle_id, execution_id=execution,
                         snapshots=[{"snapshot_id": "snap-x", "volume_id": "vol-other"}])

    def test_restore_pollers(self):
        self.world.park_manually()
        cycle_id, execution = self.start({"action": "restore"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        out = self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        res = self.run_op("poll_available", cycle_id=cycle_id, execution_id=execution, attempt=0)
        self.assertFalse(res["done"])
        self.world.advance(15)
        self.assertTrue(self.run_op("poll_available", cycle_id=cycle_id, execution_id=execution, attempt=1)["done"])
        self.assertEqual(self.data_state()["phase"], "restore:attaching")
        for item in out["attach"]:
            self.world.ec2_attach_volume(Device=item["Device"], InstanceId=INSTANCE, VolumeId=item["VolumeId"])
        self.assertTrue(self.run_op("poll_attached", cycle_id=cycle_id, execution_id=execution, attempt=0)["done"])
        self.assertEqual(self.data_state()["phase"], "restore:starting")
        self.world.ec2_start_instances(InstanceIds=[INSTANCE])
        self.assertFalse(self.run_op("poll_running", cycle_id=cycle_id, execution_id=execution, attempt=0)["done"])
        self.world.advance(25)
        self.assertTrue(self.run_op("poll_running", cycle_id=cycle_id, execution_id=execution, attempt=1)["done"])

    def test_poll_running_detects_a_failed_start(self):
        self.world.park_manually()
        cycle_id, execution = self.start({"action": "restore"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertFalse(self.run_op("poll_running", cycle_id=cycle_id, execution_id=execution, attempt=0)["done"])
        self.assert_code("start_failed", self.run_op, "poll_running", cycle_id=cycle_id, execution_id=execution,
                         attempt=1)

    def test_poll_available_fails_on_volume_error(self):
        self.world.park_manually()
        cycle_id, execution = self.start({"action": "restore"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        for vol in self.world.volumes.values():
            vol["State"] = "error"
        self.assert_code("create_failed", self.run_op, "poll_available", cycle_id=cycle_id, execution_id=execution,
                         attempt=0)


class FinishTest(OpsCase):
    def test_finish_noop_restore_writes_started_and_releases_the_lock(self):
        self.world.instance["State"]["Name"] = "running"
        cycle_id, execution = self.start({"action": "restore"})
        plan = self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(plan["reason"], "already_running")
        res = self.run_op("finish", cycle_id=cycle_id, execution_id=execution, state={})
        self.assertEqual(res["output"]["outcome"], "already_running")
        self.assertFalse(res["notify"])
        self.assertIsNone(lock_item(self.world))
        self.assertEqual(self.data_state()["phase"], "started")

    def test_taken_over_finish_notifies(self):
        self.acquire({"action": "park"}, "old")
        cycle_id, execution = self.start({"action": "reconcile"}, "c1")
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.world.park_manually()
        res = self.run_op("finish", cycle_id=cycle_id, execution_id=execution, state={})
        self.assertTrue(res["notify"])

    def test_abort_releases_the_lock_and_marks_the_state(self):
        cycle_id, execution = self.start({"action": "park"})
        res = self.run_op("abort", cycle_id=cycle_id, execution_id=execution)
        self.assertEqual(res["output"]["outcome"], "aborted")
        self.assertFalse(res["notify"])
        self.assertIsNone(lock_item(self.world))
        self.assertEqual(self.data_state()["phase"], "aborted")


class FailTest(OpsCase):
    def failed_state(self, cycle_id, error, cause):
        return {"lock": {"cycle_id": cycle_id, "action": "park"}, "error": {"Error": error, "Cause": cause}}

    def test_fail_writes_state_releases_the_lock_and_touches_no_volume(self):
        cycle_id, execution = self.start({"action": "park"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.run_op("poll_detached", cycle_id=cycle_id, execution_id=execution, role="root", attempt=0)
        before = len(self.world.mutations())
        cause = json.dumps({"errorMessage": "snapshot_error: snap-1"})
        res = self.run_op("fail", state=self.failed_state(cycle_id, "ParkingError", cause), execution_id=execution)
        data_state = self.data_state()
        self.assertEqual((data_state["phase"], data_state["at"], data_state["err"]),
                         ("failed", "park:detaching", "snapshot_error"))
        self.assertIsNone(lock_item(self.world))
        self.assertEqual(len(self.world.mutations()), before)
        self.assertIn("snapshot_error", res["message"])
        self.assertIn("FAILED", res["subject"])

    def test_fail_keeps_a_lock_owned_by_someone_else(self):
        cycle_id, execution = self.start({"action": "park"})
        self.world.table.items[("lock", "lock")]["owner"] = ex("other")
        self.run_op("fail", state=self.failed_state(cycle_id, "LockLost", "{}"), execution_id=execution)
        self.assertEqual(lock_item(self.world)["owner"], ex("other"))
        self.assertNotEqual(self.data_state().get("phase"), "failed")

    def test_fail_message_never_carries_a_long_cause(self):
        cycle_id, execution = self.start({"action": "park"})
        cause = json.dumps({"errorMessage": "internal: " + "x" * 5000})
        res = self.run_op("fail", state=self.failed_state(cycle_id, "ParkingError", cause), execution_id=execution)
        self.assertLessEqual(len(res["message"]), 1000)
        self.assertLess(res["message"].count("x"), 301)

    def test_fail_before_the_lock_only_alerts(self):
        res = self.run_op("fail", state={"lock": {"attempt": 0}, "error": {"Error": "ParkingError", "Cause": json.dumps(
            {"errorMessage": "invalid_input: unknown action"})}}, execution_id=ex("e9"))
        self.assertIn("invalid_input", res["message"])
        self.assertEqual(self.world.mutations(), [])


class HandlerTest(OpsCase):
    def test_unknown_op(self):
        self.assert_code("internal", ops.handler, {"op": "delete_everything"})

    def test_aws_errors_become_parking_errors_without_payloads(self):
        self.world.inject("describe_instances", 0, "UnauthorizedOperation")
        cycle_id, execution = self.start({"action": "park"})
        self.assert_code("aws_error", self.run_op, "inspect", cycle_id=cycle_id, execution_id=execution)

    def test_throttling_is_transient(self):
        self.world.inject("describe_instances", 0, "Throttling")
        cycle_id, execution = self.start({"action": "park"})
        with self.assertRaises(core.TransientAwsError):
            self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)

    def test_ops_never_delete_or_start(self):
        self.world.park_manually()
        cycle_id, execution = self.start({"action": "restore"})
        self.run_op("inspect", cycle_id=cycle_id, execution_id=execution)
        self.run_op("create_volumes", cycle_id=cycle_id, execution_id=execution)
        methods = {j["method"] for j in self.world.journal}
        self.assertFalse(methods & {"delete_volume", "start_instances", "attach_volume", "detach_volume",
                                    "create_snapshot"})


if __name__ == "__main__":
    unittest.main()
