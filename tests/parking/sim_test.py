import copy
import os
import time
import unittest
from datetime import timedelta
from unittest import mock

from tests.parking.builders import KMS, T0
from tests.parking.fakeaws import FakeWorld, lock_item
from tests.parking.retention_test import put_snapshot
from tests.parking.sfn_sim import Sim
import awsio
import parking_core as core

PARK = {"action": "park", "trigger": "ec2-stopped", "mode": "park", "event_id": "e-1", "event_time": "2026-12-26T10:00:00Z"}
RESTORE = {"action": "restore", "requested_by": "cli"}


class SimCase(unittest.TestCase):
    def setUp(self):
        self.world = self.make_world()
        self.sim = Sim(self.world)

    def make_world(self, **kw):
        world = FakeWorld(**kw).install(self)
        world.run_instance()  # data written: the newest version must survive every path
        return world

    def fresh(self, parked=False, **kw):
        """Replaces the world (used by sweeps); handlers keep pointing at the newest one."""
        self.world = FakeWorld(**kw).install(self)
        self.world.run_instance()
        if parked:
            self.world.park_manually()
        self.sim = Sim(self.world)
        return self.world

    def data_state(self):
        tags = {t["Key"]: t["Value"] for t in self.world.instance["Tags"]}
        return core.parse_data_state(tags.get("DataState", ""))

    def assert_clean(self):
        self.assertEqual(self.sim.violations(), [])

    def verified(self):
        return [s for s in self.world.snapshots.values() if core.TAG_VERIFIED in core.tags_of(s)]

    def go(self, request, name="e1"):
        execution = self.sim.start(name, request)
        self.sim.run([execution])
        return execution


class HappyPathTest(SimCase):
    def test_1_park_leaves_two_verified_snapshots_and_no_volumes(self):
        ex = self.go(PARK)
        self.assertEqual(ex.status, "SUCCEEDED")
        self.assertEqual(ex.output["outcome"], "parked")
        self.assertEqual(self.world.volumes, {})
        self.assertEqual(len(self.verified()), 2)
        self.assertEqual(self.data_state()["phase"], "parked")
        self.assertIsNone(lock_item(self.world))
        history = [v for (pk, sk), v in self.world.table.items.items() if pk == "history#park"]
        self.assertEqual(len(history), 1)
        durations = history[0]["phase_durations_s"]
        self.assertGreater(durations["park:snapshotting"], 100)
        self.assertEqual({d["role"] for d in self.world.deleted}, {"root", "data"})
        self.assertEqual(self.sim.violations(), [])
        self.assertEqual(self.world.sns, [])

    def test_2_restore_recreates_both_volumes_and_starts(self):
        self.fresh(parked=True)
        ex = self.go(RESTORE)
        self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "started"))
        creates = {c["args"]["TagSpecifications"][0]["Tags"][4]["Value"]: c["args"] for c in self.world.calls("create_volume")}
        self.assertEqual((creates["root"]["Size"], creates["data"]["Size"]), (30, 100))
        self.assertEqual({c["KmsKeyId"] for c in creates.values()}, {KMS})
        self.assertTrue(self.world.instance["mappings"]["/dev/sda1"].startswith("vol-"))
        self.assertIn("/dev/sdg", self.world.instance["mappings"])
        self.assertEqual(self.world.instance["State"]["Name"], "running")
        self.assertEqual(self.data_state()["phase"], "started")
        self.assertIsNone(lock_item(self.world))
        self.assert_clean()
        self.assertEqual(set(ex.output["volumes"]), {"root", "data"})

    def test_3_restore_passes_the_initialization_rate(self):
        self.fresh(parked=True)
        ex = self.go({**RESTORE, "volume_initialization_rate_mibps": 200})
        self.assertEqual(ex.output["outcome"], "started")
        self.assertEqual({c["args"]["VolumeInitializationRate"] for c in self.world.calls("create_volume")}, {200})
        self.assertEqual(ex.output["volume_initialization_rate_mibps"], 200)

    def test_restore_without_start_only_attaches(self):
        self.fresh(parked=True)
        ex = self.go({**RESTORE, "start": False})
        self.assertEqual(ex.output["outcome"], "attached")
        self.assertEqual(self.world.instance["State"]["Name"], "stopped")
        self.assertEqual(self.world.calls("start_instances"), [])
        self.assertEqual(self.data_state()["phase"], "attached")

    def test_park_then_restore_roundtrip_keeps_the_newest_data(self):
        self.go(PARK, "p1")
        ex = self.go(RESTORE, "r1")
        self.assertEqual(ex.output["outcome"], "started")
        self.world.run_instance()
        self.world.stop_instance()
        self.world.advance(15)
        self.assertEqual(self.go(PARK, "p2").output["outcome"], "parked")
        self.assertEqual(self.go(RESTORE, "r2").output["outcome"], "started")
        self.assert_clean()

    def test_park_is_a_noop_when_the_instance_is_running(self):
        self.world.force_instance_state("running", launch=self.world.clock)
        ex = self.go(PARK)
        self.assertEqual(ex.output["outcome"], "noop")
        self.assertEqual(self.world.mutations(), [])

    def test_restore_when_already_running_is_a_noop(self):
        self.world.force_instance_state("running")
        ex = self.go(RESTORE)
        self.assertEqual(ex.output["outcome"], "already_running")
        self.assertEqual(self.world.mutations(), [])

    def test_restore_waits_for_a_stopping_instance(self):
        self.fresh(parked=True)
        self.world.stop_instance()
        ex = self.go(RESTORE)
        self.assertEqual(ex.output["outcome"], "started")

    def test_13_seed_verifies_without_detaching_or_deleting(self):
        ex = self.go({"action": "park", "mode": "seed", "trigger": "manual"})
        self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "seeded"))
        self.assertEqual(len(self.verified()), 2)
        self.assertEqual(len(self.world.volumes), 2)
        self.assertEqual(self.world.calls("detach_volume") + self.world.calls("delete_volume"), [])
        self.assertEqual(self.data_state()["phase"], "seeded")
        self.assertEqual(len(self.world.sns), 1)
        self.assert_clean()

    def test_14_kill_switch_stops_park_and_reconcile_but_not_restore(self):
        self.world.ssm["/agent-host/config/volume_parking"] = "off"
        for request in (PARK, {"action": "reconcile", "trigger": "schedule"}):
            ex = self.go(request, "k" + request["action"])
            self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "disabled"))
        self.assertEqual(self.world.mutations(), [])
        self.fresh(parked=True)
        self.world.ssm["/agent-host/config/volume_parking"] = "off"
        self.assertEqual(self.go(RESTORE).output["outcome"], "started")


class FailureTest(SimCase):
    def assert_failed_safely(self, ex, code):
        self.assertEqual(ex.status, "FAILED")
        self.assertEqual(ex.error["Error"], "VolumeParkingFailed")
        self.assertEqual(len([m for m in self.world.sns if m["exec"] == ex.id]), 1)
        state = self.data_state()
        self.assertEqual((state["phase"], state["err"]), ("failed", code))
        self.assertIsNone(lock_item(self.world))
        self.assert_clean()

    def test_4_snapshot_error_never_deletes_and_alerts(self):
        self.world.snapshot_fails = True
        ex = self.go(PARK)
        self.assert_failed_safely(ex, "snapshot_error")
        self.assertEqual(len(self.world.volumes), 2)
        self.assertEqual(self.world.calls("delete_volume"), [])

    def foreign_snapshot(self, **over):
        """At the guard stage, points the cycle at a snapshot that fails a check."""
        ex = self.sim.start("e1", PARK)
        self.sim.run([ex], until=lambda: ex.current == "ParkGuard")
        key = next(k for k in self.world.table.items if k[0].startswith("cycle#"))
        cycle = self.world.table.items[key]
        for entry in cycle["snapshots"]:
            snap = copy.deepcopy(self.world.snapshots[entry["snapshot_id"]])
            snap.update(SnapshotId=f"snap-ffff{entry['role']}", **over)
            self.world.snapshots[snap["SnapshotId"]] = snap
            entry["snapshot_id"] = snap["SnapshotId"]
        self.sim.run([ex])
        return ex

    def test_5_a_snapshot_of_another_volume_is_rejected(self):
        ex = self.foreign_snapshot(VolumeId="vol-someoneelse0001")
        self.assert_failed_safely(ex, "guard_rejected")
        self.assertEqual(len(self.world.volumes), 2)

    def test_5_a_snapshot_older_than_the_stop_is_rejected(self):
        ex = self.foreign_snapshot(StartTime=T0 - timedelta(days=1))
        self.assert_failed_safely(ex, "guard_rejected")
        self.assertEqual(len(self.world.volumes), 2)

    def test_6_an_instance_that_starts_while_snapshotting_blocks_the_delete(self):
        ex = self.sim.start("e1", PARK)
        self.sim.run([ex], until=lambda: ex.current == "ParkPollSnap")
        self.world.force_instance_state("running", launch=self.world.clock)
        self.sim.run([ex])
        # the guard (or poll) refuses; either way nothing was deleted
        self.assertEqual(ex.status, "FAILED")
        self.assertEqual(self.world.calls("delete_volume"), [])
        self.assertEqual(len([m for m in self.world.sns if m["exec"] == ex.id]), 1)

    def test_12_a_newer_unverified_snapshot_blocks_the_restore(self):
        self.fresh(parked=True)
        newest = copy.deepcopy(next(s for s in self.world.snapshots.values() if self.world.role_of(s) == "data"))
        newest.update(SnapshotId="snap-newerunverified", StartTime=T0 - timedelta(minutes=5),
                      Tags=[t for t in newest["Tags"] if t["Key"] != "AgentHostVerified"])
        self.world.snapshots["snap-newerunverified"] = newest
        ex = self.go(RESTORE)
        self.assert_failed_safely(ex, "newer_unverified_snapshot")
        self.assertEqual(self.world.calls("create_volume"), [])

    def test_a_restore_that_cannot_start_reports_it(self):
        self.fresh(parked=True)

        def break_start(world):
            world.instance["mappings"].pop("/dev/sda1", None)
        self.world.on_call("start_instances", 0, break_start)
        ex = self.go(RESTORE)
        self.assertEqual(ex.status, "FAILED")
        self.assertEqual(len([m for m in self.world.sns if m["exec"] == ex.id]), 1)
        self.assertEqual(self.world.calls("delete_volume"), [])

    def test_invalid_input_fails_with_one_alert_and_no_state(self):
        ex = self.go({"action": "restore", "extra": 1})
        self.assertEqual(ex.status, "FAILED")
        self.assertEqual(len([m for m in self.world.sns if m["exec"] == ex.id]), 1)
        self.assertEqual(self.world.mutations(), [])
        self.assertIsNone(lock_item(self.world))


class ConcurrencyTest(SimCase):
    def test_8_a_duplicate_park_event_is_busy(self):
        first, second = self.sim.start("p1", PARK), self.sim.start("p2", PARK)
        self.sim.run()
        outcomes = sorted(e.output["outcome"] for e in (first, second))
        self.assertEqual(outcomes, ["busy", "parked"])
        self.assert_clean()

    def test_9_two_restores_start_once(self):
        self.fresh(parked=True)
        first, second = self.sim.start("r1", RESTORE), self.sim.start("r2", RESTORE)
        self.sim.run()
        by = {e.name: e.output for e in (first, second)}
        self.assertEqual(by["r1"]["outcome"], "started")
        self.assertEqual(by["r2"]["outcome"], "already_in_progress")
        self.assertEqual(by["r2"]["owner_execution"], first.id)
        self.assertEqual(len(self.world.calls("start_instances")), 1)
        self.assert_clean()

    def run_pair(self, k):
        self.fresh()
        park = self.sim.start("p1", PARK)
        self.sim.run_alone(park, k)
        restore = self.sim.start("r1", RESTORE)
        self.sim.run()
        return park, restore

    def test_7_a_restore_at_every_position_of_the_park(self):
        probe = self.sim.start("probe", PARK)
        self.sim.run([probe])
        total = probe.steps
        self.assertGreater(total, 30)
        seen = set()
        for k in range(total + 1):
            with self.subTest(position=k):
                park, restore = self.run_pair(k)
                self.assertEqual(self.sim.violations(), [])
                self.assertEqual((park.status, restore.status), ("SUCCEEDED", "SUCCEEDED"), (park.error, restore.error))
                self.assertIn(restore.output["outcome"], ("started", "already_running"))
                self.assertEqual(self.world.instance["State"]["Name"], "running")
                self.assertEqual(set(self.world.instance["mappings"]), {"/dev/sda1", "/dev/sdg"})
                self.assertIsNone(lock_item(self.world))
                seen.add(park.output["outcome"])
        self.assertTrue({"aborted", "parked"} <= seen, seen)

    def test_16_a_stale_lock_is_taken_over_by_reconcile_and_notified(self):
        self.world.table.items[("lock", "lock")] = {
            "pk": "lock", "sk": "lock", "owner": "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:dead",
            "action": "park", "cycle_id": "p-dead", "phase": "park:detaching", "preempt_requested": False}
        self.world.executions["arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:dead"] = "TIMED_OUT"
        ex = self.go({"action": "reconcile", "trigger": "schedule"})
        self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "parked"))
        self.assertEqual(len(self.world.sns), 1)
        self.assertIn("stale lock", self.world.sns[0]["Message"])
        self.assert_clean()


class ReconcileTest(SimCase):
    def test_10_reconcile_finishes_a_half_done_park(self):
        self.world.ec2_detach_volume(VolumeId="vol-root000000000001")
        self.world.advance(10)
        ex = self.go({"action": "reconcile", "trigger": "schedule"})
        self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "parked"))
        self.assertEqual(self.world.volumes, {})
        self.assertEqual(len(self.verified()), 2)
        self.assertEqual(len(self.world.sns), 1)
        self.assert_clean()

    def test_11_reconcile_reattaches_a_loose_data_volume_to_a_running_instance(self):
        self.world.ec2_detach_volume(VolumeId="vol-data000000000001")
        self.world.advance(10)
        self.world.force_instance_state("running", launch=self.world.clock)
        ex = self.go({"action": "reconcile", "trigger": "manual"})
        self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "attached"))
        self.assertEqual(self.world.instance["mappings"]["/dev/sdg"], "vol-data000000000001")
        self.assertEqual(self.world.calls("start_instances"), [])
        self.assertEqual(len(self.world.sns), 1)
        self.assert_clean()

    def test_reconcile_with_nothing_to_do_is_silent(self):
        self.fresh(parked=True)
        ex = self.go({"action": "reconcile", "trigger": "schedule"})
        self.assertEqual(ex.output["outcome"], "noop")
        self.assertEqual((self.world.sns, self.world.mutations()), ([], []))

    def test_reconcile_never_deletes_unexpected_volumes(self):
        self.world.ec2_create_tags(Resources=["vol-data000000000001"], Tags=[])
        stray = copy.deepcopy(self.world.volumes["vol-data000000000001"])
        stray.update(VolumeId="vol-stray00000000001", State="available", Attachments=[])
        self.world.volumes["vol-stray00000000001"] = stray
        self.world.versions["vol-stray00000000001"] = 1
        ex = self.go({"action": "reconcile", "trigger": "schedule"})
        self.assertEqual(ex.status, "FAILED")
        self.assertIn("vol-stray00000000001", self.world.volumes)
        self.assertEqual(self.world.calls("delete_volume"), [])


class FaultSweepTest(SimCase):
    """15: one fault at every call of the happy scenarios, transient then permanent."""
    SCENARIOS = {
        "park": (False, PARK, "parked"),
        "restore": (True, RESTORE, "started"),
        "reconcile": (False, {"action": "reconcile", "trigger": "schedule"}, "parked"),
    }

    def prepare(self, name):
        parked, request, _ = self.SCENARIOS[name]
        self.fresh(parked=parked)
        if name == "reconcile":
            self.world.ec2_detach_volume(VolumeId="vol-root000000000001")
            self.world.advance(10)
        return request

    def test_15_single_faults_never_lose_data(self):
        started = time.time()
        for name, (_, _, expected) in self.SCENARIOS.items():
            request = self.prepare(name)
            ex = self.sim.start("e1", request)
            self.sim.run([ex])
            self.assertEqual(ex.output["outcome"], expected)
            calls = len(self.world.journal)
            self.assertGreater(calls, 20)
            for kind, code, sticky in (("transient", "InternalError", False), ("permanent", "UnauthorizedOperation", True)):
                for index in range(calls):
                    with self.subTest(scenario=name, kind=kind, call=index):
                        request = self.prepare(name)
                        self.world.inject_at(index, code, sticky=sticky)
                        ex = self.sim.start("e1", request)
                        self.sim.run([ex])
                        self.assertEqual(self.sim.violations(), [], ex.trace[-5:])
                        if kind == "transient":
                            self.assertEqual((ex.status, (ex.output or {}).get("outcome")), ("SUCCEEDED", expected),
                                             (ex.error, ex.trace[-5:]))
        self.assertLess(time.time() - started, 60)


RECONCILE = {"action": "reconcile", "trigger": "schedule"}
RETENTION_SUBJECT = "agent-host snapshot retention needs attention"


class RetentionSimTest(SimCase):
    """R1-R8: snapshot retention inside the reconcile, with I6-I10 checked after every step."""

    def setUp(self):
        super().setUp()
        self.window(1, 0)

    def fresh(self, *args, **kw):
        world = super().fresh(*args, **kw)
        self.window(*self.keep)  # a new world reinstalls the default environment
        return world

    def window(self, keep_last, keep_daily_days):
        self.keep = (keep_last, keep_daily_days)
        patch = mock.patch.dict(os.environ, {"KEEP_LAST": str(keep_last), "KEEP_DAILY_DAYS": str(keep_daily_days)})
        patch.start()
        self.addCleanup(patch.stop)

    def retention_calls(self):
        return [j for j in self.world.journal if j["lambda"] == "retention"]

    def verified_by_role(self, role):
        return sorted((s for s in self.world.snapshots.values() if self.world.role_of(s) == role
                       and core.TAG_VERIFIED in core.tags_of(s)), key=lambda s: (s["StartTime"], s["SnapshotId"]))

    def use_for_days(self, days, *, extra_cycles=(), reconcile=True):
        """One restore, work, park cycle per day (plus extras) and the daily reconcile."""
        start, runs = self.world.clock, []
        for day in range(days):
            for n in range(2 if day in extra_cycles else 1):
                tag = f"{day}{n}"
                runs.append(self.go(RESTORE, f"r{tag}"))
                self.world.run_instance()
                self.world.stop_instance()
                self.world.advance(15)
                runs.append(self.go(PARK, f"p{tag}"))
                self.world.advance(2 * 3600)
            if reconcile:
                runs.append(self.go(RECONCILE, f"c{day}"))
            self.world.advance((start + timedelta(days=day + 1) - self.world.clock).total_seconds())
        for run in runs:
            self.assertEqual(run.status, "SUCCEEDED", (run.name, run.error))
        return runs

    def last_retention(self):
        return awsio.plain(self.world.table.items[("state", "current")]["last_retention"])

    def test_r1_ten_days_of_use_keep_the_window_and_the_newest(self):
        self.window(3, 7)
        self.fresh(parked=True)
        self.use_for_days(10, extra_cycles=(3, 7))
        for role in core.ROLES:
            kept = self.verified_by_role(role)
            self.assertLessEqual(len(kept), 3 + 7, role)
            self.assertGreaterEqual(len(kept), 3, role)
        self.assertTrue(self.world.deleted_snapshots)
        self.assertEqual(len(self.world.recycle_bin), len(self.world.deleted_snapshots))
        newest = {role: self.verified_by_role(role)[-1]["SnapshotId"] for role in core.ROLES}
        ex = self.go(RESTORE, "final")
        self.assertEqual(ex.output["outcome"], "started")
        self.assertEqual({self.world.role_of(v): v["SnapshotId"] for v in self.world.volumes.values()}, newest)
        self.assert_clean()

    def test_r2_a_park_never_runs_retention(self):
        self.fresh(parked=True)
        for n in range(4):
            put_snapshot(self.world, f"snap-data-old{n}", "data", 3 + n, cycle=f"p-{n}")
        self.go(RESTORE, "r1")
        self.world.run_instance()
        self.world.stop_instance()
        self.world.advance(15)
        ex = self.go(PARK, "p1")
        self.assertEqual(ex.output["outcome"], "parked")
        self.assertNotIn("Retain", ex.trace)
        self.assertEqual(self.retention_calls(), [])
        self.assertEqual(self.world.calls("delete_snapshot"), [])
        self.assert_clean()

    def test_r3_a_retention_failure_alerts_and_the_run_still_succeeds(self):
        self.fresh(parked=True)
        for n in range(4):
            put_snapshot(self.world, f"snap-data-old{n}", "data", 3 + n, cycle=f"p-{n}")
        self.world.always["delete_snapshot"] = "UnauthorizedOperation"
        ex = self.go(RECONCILE, "c1")
        self.assertEqual(ex.status, "SUCCEEDED")
        self.assertIn("RetainAlert", ex.trace)
        alerts = [m for m in self.world.sns if m["exec"] == ex.id]
        self.assertEqual([m["Subject"] for m in alerts], [RETENTION_SUBJECT])
        self.assertIn("UnauthorizedOperation", alerts[0]["Message"])
        self.assertNotEqual(self.data_state().get("phase"), "failed")
        self.assertIsNone(lock_item(self.world))
        self.assertEqual(self.world.deleted_snapshots, [])
        self.assert_clean()

    def test_r4_a_restore_during_the_retention_waits_and_uses_the_newest(self):
        self.fresh(parked=True)
        for n in range(4):
            put_snapshot(self.world, f"snap-data-old{n}", "data", 3 + n, cycle=f"p-{n}")
            put_snapshot(self.world, f"snap-root-old{n}", "root", 3 + n, cycle=f"p-{n}")
        newest = {role: self.verified_by_role(role)[-1]["SnapshotId"] for role in core.ROLES}
        reconcile = self.sim.start("c1", RECONCILE)
        self.sim.run([reconcile], until=lambda: reconcile.current == "Retain")
        restore = self.sim.start("r1", RESTORE)
        self.sim.run()
        self.assertEqual((reconcile.status, restore.status), ("SUCCEEDED", "SUCCEEDED"))
        self.assertEqual(restore.output["outcome"], "started")
        self.assertEqual({self.world.role_of(v): v["SnapshotId"] for v in self.world.volumes.values()}, newest)
        self.assertEqual(len(self.world.deleted_snapshots), 8)
        self.assert_clean()

    def test_r5_a_stale_takeover_never_deletes_what_is_not_verified(self):
        dead = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:dead"
        self.world.table.items[("lock", "lock")] = {
            "pk": "lock", "sk": "lock", "owner": dead, "action": "park", "cycle_id": "p-dead",
            "phase": "park:snapshotting", "preempt_requested": False}
        self.world.table.items[("state", "current")] = {
            "pk": "state", "sk": "current", "phase": "park:snapshotting", "cycle_id": "p-dead"}
        self.world.executions[dead] = "TIMED_OUT"
        put_snapshot(self.world, "snap-dead-unverified", "data", 0.02, verified=False, cycle="p-dead")
        put_snapshot(self.world, "snap-dead-pending", "root", 0.02, state="pending", cycle="p-dead")
        put_snapshot(self.world, "snap-old-verified", "data", 5, cycle="p-old")
        put_snapshot(self.world, "snap-older-verified", "data", 6, cycle="p-older")
        ex = self.go(RECONCILE, "c1")
        self.assertEqual((ex.status, ex.output["outcome"]), ("SUCCEEDED", "parked"))
        for sid in ("snap-dead-unverified", "snap-dead-pending"):
            self.assertIn(sid, self.world.snapshots)
        self.assertEqual({d["snapshot_id"] for d in self.world.deleted_snapshots},
                         {"snap-old-verified", "snap-older-verified"})
        self.assert_clean()

    def test_r6_single_faults_converge_or_alert_without_losing_data(self):
        def prepare():
            self.fresh(parked=True)
            for n in range(5):
                put_snapshot(self.world, f"snap-data-old{n}", "data", 3 + n, cycle=f"p-{n}")
                put_snapshot(self.world, f"snap-root-old{n}", "root", 3 + n, cycle=f"p-{n}")
        prepare()
        ex = self.sim.start("e1", RECONCILE)
        self.sim.run([ex])
        baseline = set(self.world.snapshots)
        calls = len(self.world.journal)
        self.assertEqual(len(baseline), 2)
        self.assertGreater(calls, 30)
        for kind, code, sticky in (("transient", "InternalError", False), ("permanent", "UnauthorizedOperation", True)):
            for index in range(calls):
                with self.subTest(kind=kind, call=index):
                    prepare()
                    self.world.inject_at(index, code, sticky=sticky)
                    ex = self.sim.start("e1", RECONCILE)
                    self.sim.run([ex])
                    self.assertEqual(self.sim.violations(), [], ex.trace[-5:])
                    for role in core.ROLES:
                        self.assertTrue(self.verified_by_role(role))
                    if kind == "transient":
                        self.assertEqual(ex.status, "SUCCEEDED", (ex.error, ex.trace[-5:]))
                        self.assertEqual(set(self.world.snapshots), baseline)

    def test_r7_dry_run_deletes_nothing_in_ten_days(self):
        self.window(3, 7)
        self.fresh(parked=True)
        with mock.patch.dict(os.environ, {"RETENTION_DRY_RUN": "1"}):
            self.use_for_days(10, extra_cycles=(3, 7))
        self.assertEqual(self.world.deleted_snapshots, [])
        record = self.last_retention()
        self.assertTrue(record["dry_run"])
        self.assertTrue(record["would_delete"])
        self.assertGreater(len(self.verified_by_role("data")), 10)
        self.assert_clean()

    def test_r8_a_held_seed_survives_ten_days(self):
        self.window(3, 7)
        ex = self.go({"action": "park", "mode": "seed", "trigger": "manual"}, "seed")
        self.assertEqual(ex.output["outcome"], "seeded")
        seeds = [s["SnapshotId"] for s in self.verified()]
        self.assertEqual(len(seeds), 2)
        self.world.ec2_create_tags(Resources=seeds, Tags=[{"Key": "AgentHostRetain", "Value": "hold"}])
        self.world.stop_instance()
        self.world.advance(15)
        self.use_for_days(10, extra_cycles=(3, 7))
        for sid in seeds:
            self.assertIn(sid, self.world.snapshots)
        self.assertTrue(self.world.deleted_snapshots)
        self.assert_clean()


if __name__ == "__main__":
    unittest.main()
