import copy
import unittest
from datetime import timedelta

from tests.parking.builders import (CONFIG, DEVICES, INSTANCE, KMS, OTHER_KMS, T0, classified, instance,
                                    role_tags, snapshot, tagset, volume)
import parking_core as core

STOP_REF = core.iso(T0)
CYCLE = "p-20261226T100000Z-abcdef"
SIZES = {"root": 30, "data": 100}


class DataStateTest(unittest.TestCase):
    FIELDS = dict(phase="park:snapshotting", progress=42, since="2026-12-26T10:00:05Z",
                  updated="2026-12-26T10:12:00Z", cycle="p-20261226T100000Z-1a2b3c")

    def test_data_state_roundtrip(self):
        value = core.format_data_state(**self.FIELDS)
        self.assertEqual(value, "v=1 phase=park:snapshotting progress=42 since=2026-12-26T10:00:05Z "
                                "updated=2026-12-26T10:12:00Z cycle=p-20261226T100000Z-1a2b3c")
        parsed = core.parse_data_state(value)
        self.assertEqual(parsed["phase"], "park:snapshotting")
        self.assertEqual(parsed["progress"], 42)
        self.assertEqual(parsed["cycle"], "p-20261226T100000Z-1a2b3c")

    def test_failed_carries_phase_and_error(self):
        value = core.format_data_state(**{**self.FIELDS, "phase": "failed"}, at="park:verifying", err="guard_rejected")
        parsed = core.parse_data_state(value)
        self.assertEqual((parsed["at"], parsed["err"]), ("park:verifying", "guard_rejected"))

    def test_rejects_bad_values(self):
        for name, bad in {"phase": "park:flying", "progress": 101, "cycle": "a b", "since": "yesterday"}.items():
            with self.subTest(name), self.assertRaises(ValueError):
                core.format_data_state(**{**self.FIELDS, name: bad})
        with self.assertRaises(ValueError):
            core.format_data_state(**{**self.FIELDS, "phase": "failed"}, err="nope")
        with self.assertRaises(ValueError):
            core.format_data_state(**{**self.FIELDS, "cycle": "x" * 300})

    def test_parse_tolerates_other_versions_and_garbage(self):
        for value in ("", None, "v=2 phase=parked", "phase=parked", "garbage", "v=1 progress=x"):
            with self.subTest(value):
                self.assertEqual(core.parse_data_state(value), {})

    def test_every_phase_and_error_formats(self):
        for phase in core.PHASES:
            core.format_data_state(**{**self.FIELDS, "phase": phase})
        for err in core.ERROR_CODES:
            core.format_data_state(**{**self.FIELDS, "phase": "failed"}, err=err)


class CycleIdTest(unittest.TestCase):
    def test_prefix_length_and_determinism(self):
        for action, prefix in {"park": "p", "restore": "r", "reconcile": "c", "seed": "s"}.items():
            cid = core.make_cycle_id(action, "arn:exec:1", "2026-12-26T10:00:00.123Z")
            self.assertTrue(cid.startswith(prefix + "-20261226T100000Z-"), cid)
            self.assertLessEqual(len(cid), 32)
            self.assertEqual(cid, core.make_cycle_id(action, "arn:exec:1", "2026-12-26T10:00:00.123Z"))
        self.assertNotEqual(core.make_cycle_id("park", "a", STOP_REF), core.make_cycle_id("park", "b", STOP_REF))


class SelectSnapshotTest(unittest.TestCase):
    def select(self, snaps, role="data", max_size=100):
        return core.select_snapshot(snaps, role=role, instance_id=INSTANCE, project="agent-host",
                                    kms_key_arn=KMS, max_size_gb=max_size)

    def test_picks_newest_verified(self):
        old = snapshot("data", "snap-1", verified="c1", start=T0)
        new = snapshot("data", "snap-2", verified="c2", start=T0 + timedelta(hours=1))
        self.assertEqual(self.select([old, new])["SnapshotId"], "snap-2")

    def test_tie_breaks_by_snapshot_id(self):
        a = snapshot("data", "snap-a", verified="c", start=T0)
        b = snapshot("data", "snap-b", verified="c", start=T0)
        self.assertEqual(self.select([a, b])["SnapshotId"], "snap-b")

    def test_ignores_unusable_snapshots(self):
        good = snapshot("data", "snap-good", verified="c", start=T0)
        later = T0 + timedelta(hours=1)
        noise = {
            "pending": snapshot("data", "s1", verified="c", start=later, state="pending"),
            "error": snapshot("data", "s2", verified="c", start=later, state="error"),
            "other instance": snapshot("data", "s3", verified="c", start=later,
                                       tags=tagset(Project="agent-host", AgentHostInstance="i-other", AgentHostRole="data",
                                                   AgentHostVerified="c")),
            "other role": snapshot("root", "s4", verified="c", start=later),
            "other kms": snapshot("data", "s5", verified="c", start=later, kms=OTHER_KMS),
            "unencrypted": snapshot("data", "s6", verified="c", start=later, encrypted=False),
            "other project": snapshot("data", "s7", verified="c", start=later,
                                      tags=tagset(Project="x", AgentHostInstance=INSTANCE, AgentHostRole="data",
                                                  AgentHostVerified="c")),
        }
        for name, snap in noise.items():
            with self.subTest(name):
                self.assertEqual(self.select([good, snap])["SnapshotId"], "snap-good")

    def test_errors(self):
        verified = snapshot("data", "snap-v", verified="c", start=T0)
        with self.assertRaises(core.ParkingError) as ctx:
            self.select([verified], max_size=50)
        self.assertEqual(ctx.exception.code, "size_too_small")
        newer = snapshot("data", "snap-n", start=T0 + timedelta(hours=1))
        with self.assertRaises(core.ParkingError) as ctx:
            self.select([verified, newer])
        self.assertEqual(ctx.exception.code, "newer_unverified_snapshot")
        older = snapshot("data", "snap-o", start=T0 - timedelta(hours=1))
        self.assertEqual(self.select([verified, older])["SnapshotId"], "snap-v")
        for snaps in ([], [newer]):
            with self.subTest(len(snaps)), self.assertRaises(core.ParkingError) as ctx:
                self.select(snaps)
            self.assertEqual(ctx.exception.code, "no_source_snapshot")

    def test_select_snapshot_ignores_snapshots_outside_the_cycle(self):
        verified = snapshot("data", "snap-v", verified="c", start=T0)
        copied = snapshot("data", "snap-dlm", start=T0 + timedelta(hours=1),
                          tags=tagset(Project="agent-host", AgentHostInstance=INSTANCE, AgentHostRole="data"))
        self.assertEqual(self.select([verified, copied])["SnapshotId"], "snap-v")
        other_manager = snapshot("data", "snap-m", start=T0 + timedelta(hours=1),
                                 tags=tagset(Project="agent-host", ManagedBy="dlm", AgentHostParking="cycle",
                                             AgentHostInstance=INSTANCE, AgentHostRole="data"))
        self.assertEqual(self.select([verified, other_manager])["SnapshotId"], "snap-v")
        # DLM copy_tags: every cycle tag but AgentHostParking, newer and never verified
        dlm_copy = snapshot("data", "snap-copy", start=T0 + timedelta(hours=1),
                            tags=tagset(Project="agent-host", ManagedBy="agent-host-parking",
                                        AgentHostInstance=INSTANCE, AgentHostRole="data", AgentHostCycle="p-test"))
        self.assertEqual(self.select([verified, dlm_copy])["SnapshotId"], "snap-v")
        ours = snapshot("data", "snap-new", start=T0 + timedelta(hours=1))
        with self.assertRaises(core.ParkingError) as ctx:
            self.select([verified, ours])
        self.assertEqual(ctx.exception.code, "newer_unverified_snapshot")


def guard_world(**over):
    """A park cycle that satisfies every guard condition for the data role."""
    vol = volume("data", attached=False)
    snap = snapshot("data", cycle=CYCLE)
    cycle = {"stop_ref": STOP_REF, "plan": {"data": {"volume_id": vol["VolumeId"], "device": "/dev/sdg"}},
             "snapshots": [{"role": "data", "volume_id": vol["VolumeId"], "snapshot_id": snap["SnapshotId"]}]}
    world = dict(role="data", cycle_id=CYCLE, volume=vol, snapshot=snap, instance=instance(), cycle=cycle,
                 lock={"owner": "exec-1", "cycle_id": CYCLE}, execution_id="exec-1",
                 now=T0 + timedelta(minutes=10), op="verify_and_delete", config=CONFIG)
    world.update(over)
    return world


class EvaluateGuardTest(unittest.TestCase):
    def reasons(self, **over):
        return core.evaluate_guard(**guard_world(**over))

    def test_ok(self):
        self.assertEqual(self.reasons(), [])

    def test_each_condition_fails_alone(self):
        base = guard_world()
        sn, vo, ins = base["snapshot"], base["volume"], base["instance"]

        def snap(**kw):
            return {"snapshot": {**sn, **kw}}

        later = T0 + timedelta(minutes=5)
        cases = {
            "snapshot_not_completed": snap(State="pending"),
            "snapshot_progress": snap(Progress="99%"),
            "volume_mismatch": snap(VolumeId="vol-other"),
            "snapshot_mismatch": snap(SnapshotId="snap-other"),
            "snapshot_not_after_stop_ref": snap(StartTime=T0),
            "snapshot_not_encrypted": snap(Encrypted=False),
            "snapshot_wrong_kms": snap(KmsKeyId=OTHER_KMS),
            "snapshot_tags": snap(Tags=role_tags("data", AgentHostCycle="p-other")),
            "volume_tags": {"volume": {**vo, "Tags": role_tags("root")}},
            "size_mismatch": snap(VolumeSize=101),
            "instance_not_stopped": {"instance": instance("running")},
            "instance_started_after_stop_ref": {"instance": instance(launch=T0 + timedelta(seconds=1))},
            "volume_not_available": {"volume": {**vo, "State": "in-use"}},
            "volume_attached": {"volume": {**vo, "Attachments": [{"InstanceId": INSTANCE, "Device": "/dev/sdg"}]}},
            "volume_in_block_mappings": {"instance": instance(mappings=[{"Ebs": {"VolumeId": vo["VolumeId"]}}])},
            "lock_owner": {"lock": {"owner": "exec-2", "cycle_id": CYCLE}},
            "lock_cycle": {"lock": {"owner": "exec-1", "cycle_id": "p-other"}},
            "stop_ref_in_future": {"now": T0 - timedelta(seconds=1)},
            "stop_ref_missing": {"cycle": {**base["cycle"], "stop_ref": None}},
        }
        for state in ("pending", "stopping"):
            cases[f"instance_not_stopped/{state}"] = {"instance": instance(state)}
        cases["snapshot_not_completed/error"] = snap(State="error")
        cases["snapshot_not_after_stop_ref/older"] = snap(StartTime=T0 - timedelta(seconds=1))
        cases["volume_mismatch/plan"] = {"cycle": {**base["cycle"], "plan": {"data": {"volume_id": "vol-x", "device": "/dev/sdg"}}}}
        cases["volume_mismatch/cycle"] = {"cycle": {**base["cycle"], "snapshots": [
            {"role": "data", "volume_id": "vol-x", "snapshot_id": sn["SnapshotId"]}]}}
        cases["snapshot_tags/volume tag missing"] = snap(Tags=tagset(Project="agent-host"))
        cases["volume_tags/instance"] = {"volume": {**vo, "Tags": tagset(Project="agent-host", AgentHostInstance="i-x",
                                                                         AgentHostRole="data")}}
        self.assertTrue(later > T0)
        for name, over in cases.items():
            expected = name.split("/")[0]
            with self.subTest(name):
                self.assertIn(expected, self.reasons(**over))
                self.assertNotEqual(self.reasons(**over), [])

    def test_every_failure_is_reported(self):
        got = self.reasons(instance=instance("running"), lock={"owner": "x", "cycle_id": "y"},
                           snapshot={**guard_world()["snapshot"], "State": "pending", "Encrypted": False})
        for reason in ("instance_not_stopped", "lock_owner", "lock_cycle", "snapshot_not_completed",
                       "snapshot_not_encrypted"):
            self.assertIn(reason, got)

    def test_verify_only_needs_attached_volume_at_plan_device(self):
        attached = volume("data", attached=True)
        self.assertEqual(self.reasons(op="verify_only", volume=attached), [])
        moved = {**attached, "Attachments": [{"InstanceId": INSTANCE, "Device": "/dev/sdf"}]}
        self.assertIn("volume_not_attached_at_plan_device", self.reasons(op="verify_only", volume=moved))
        self.assertIn("volume_not_attached_at_plan_device", self.reasons(op="verify_only"))

    def test_unknown_op_is_rejected(self):
        self.assertIn("invalid_op", self.reasons(op="delete_everything"))


class ParkPlanTest(unittest.TestCase):
    def plan(self, ins=None, vols=None, live=None, mode="park", **kw):
        ins = ins or instance()
        vols = [volume("root"), volume("data")] if vols is None else vols
        att = classified(ins, vols)
        return core.plan_park(ins, att, vols if live is None else live, mode=mode, now=T0,
                              cycle_id=CYCLE, config=CONFIG, **kw)

    def code(self, **kw):
        with self.assertRaises(core.ParkingError) as ctx:
            self.plan(**kw)
        return ctx.exception.code

    def test_attached_volumes_detach_root_first_and_guard_data_first(self):
        plan = self.plan()
        self.assertEqual(plan["next"], "park")
        self.assertTrue(plan["detach_root"] and plan["detach_data"])
        self.assertEqual([i["role"] for i in plan["guard_items"]], ["data", "root"])
        self.assertTrue(all(i["op"] == "verify_and_delete" for i in plan["guard_items"]))
        self.assertEqual(plan["stop_ref"], STOP_REF)
        self.assertEqual(plan["root"]["device"], "/dev/sda1")
        self.assertEqual(plan["data"]["device"], "/dev/sdg")

    def test_snapshot_requests_carry_exact_tags(self):
        plan = self.plan()
        req = {r["request"]["Description"].split()[-1]: r["request"] for r in plan["snapshot_requests"]}
        data = req["data"]
        self.assertEqual(data["VolumeId"], "vol-data000000000001")
        spec = data["TagSpecifications"][0]
        self.assertEqual(spec["ResourceType"], "snapshot")
        self.assertEqual({t["Key"]: t["Value"] for t in spec["Tags"]}, {
            "Name": "agent-host-data-snap", "Project": "agent-host", "ManagedBy": "agent-host-parking",
            "AgentHostInstance": INSTANCE, "AgentHostRole": "data", "AgentHostCycle": CYCLE,
            "AgentHostSourceVolume": "vol-data000000000001", "AgentHostStopRef": STOP_REF,
            "AgentHostParking": "cycle"})

    def test_noop_cases(self):
        for state in ("running", "pending", "stopping"):
            with self.subTest(state):
                plan = self.plan(ins=instance(state))
                self.assertEqual((plan["next"], plan["reason"]), ("noop", "instance_not_stopped"))
        plan = self.plan(vols=[], live=[])
        self.assertEqual((plan["next"], plan["reason"]), ("noop", "already_parked"))

    def test_partial_park_with_root_already_detached(self):
        root = volume("root", attached=False)
        data = volume("data")
        plan = self.plan(vols=[data], live=[root, data])
        self.assertFalse(plan["detach_root"])
        self.assertTrue(plan["detach_data"])
        self.assertFalse(plan["root"]["attached"])
        self.assertEqual(len(plan["snapshot_requests"]), 2)

    def test_errors(self):
        self.assertEqual(self.code(vols=[volume("root"), volume("data"),
                                         {**volume("data", "vol-old"), "Attachments": [
                                             {"InstanceId": INSTANCE, "Device": "/dev/sdf", "State": "attached"}]}]),
                         "unexpected_volumes")
        self.assertEqual(self.code(vols=[volume("root"), volume("data", tags=[])]), "missing_tags")
        self.assertEqual(self.code(vols=[volume("root"), volume("data", tags=role_tags("root"))]), "missing_tags")
        self.assertEqual(self.code(vols=[volume("root"), volume("data", kms=OTHER_KMS)]), "wrong_kms")
        self.assertEqual(self.code(vols=[volume("root"), volume("data", encrypted=False)]), "wrong_kms")
        spare = [volume("data", "vol-d1", attached=False), volume("data", "vol-d2", attached=False)]
        self.assertEqual(self.code(vols=[], live=spare), "ambiguous_volumes")

    def test_seed_snapshots_attached_volumes_without_detach(self):
        plan = self.plan(mode="seed")
        self.assertEqual(plan["next"], "seed")
        self.assertFalse(plan["detach_root"] or plan["detach_data"])
        self.assertTrue(all(i["op"] == "verify_only" for i in plan["guard_items"]))
        self.assertEqual(plan["outcome"], "seeded")

    def test_seed_refuses_detached_volumes(self):
        root, data = volume("root", attached=False), volume("data")
        self.assertEqual(self.code(mode="seed", vols=[data], live=[root, data]), "unexpected_volumes")

    def test_stop_ref_is_kept_when_given(self):
        plan = self.plan(stop_ref="2026-12-26T09:00:00Z")
        self.assertEqual(plan["stop_ref"], "2026-12-26T09:00:00Z")


class RestorePlanTest(unittest.TestCase):
    def snaps(self):
        return {"root": [snapshot("root", "snap-r", verified="c")], "data": [snapshot("data", "snap-d", verified="c")]}

    def plan(self, ins=None, vols=(), live=None, snaps=None, start=True, rate=0):
        ins = ins or instance()
        vols = list(vols)
        att = classified(ins, vols)
        return core.plan_restore(ins, att, vols if live is None else live, self.snaps() if snaps is None else snaps,
                                 sizes=SIZES, rate=rate, start=start, config=CONFIG)

    def test_everything_from_snapshots(self):
        plan = self.plan()
        self.assertEqual(plan["next"], "restore")
        self.assertEqual(plan["outcome"], "started")
        self.assertEqual((plan["root"]["source"], plan["root"]["snapshot_id"]), ("snapshot", "snap-r"))
        self.assertEqual((plan["data"]["source"], plan["data"]["size_gb"]), ("snapshot", 100))

    def test_no_start_outcome_is_attached(self):
        self.assertEqual(self.plan(start=False)["outcome"], "attached")

    def test_live_volumes_are_reattached(self):
        root, data = volume("root", attached=False), volume("data", attached=False)
        plan = self.plan(live=[root, data], snaps={})
        self.assertEqual([plan[r]["source"] for r in ("root", "data")], ["live", "live"])
        self.assertEqual(plan["data"]["volume_id"], data["VolumeId"])

    def test_mixed_sources(self):
        data = volume("data", attached=False)
        plan = self.plan(live=[data])
        self.assertEqual((plan["root"]["source"], plan["data"]["source"]), ("snapshot", "live"))
        root = volume("root")
        plan = self.plan(vols=[root], live=[root, data])
        self.assertEqual((plan["root"]["source"], plan["data"]["source"]), ("attached", "live"))

    def test_ambiguous_volumes(self):
        spare = [volume("data", "vol-d1", attached=False), volume("data", "vol-d2", attached=False)]
        with self.assertRaises(core.ParkingError) as ctx:
            self.plan(live=spare)
        self.assertEqual(ctx.exception.code, "ambiguous_volumes")

    def test_already_running(self):
        vols = [volume("root"), volume("data")]
        for state in ("running", "pending"):
            plan = self.plan(ins=instance(state), vols=vols)
            self.assertEqual((plan["next"], plan["reason"], plan["outcome"]), ("noop", "already_running", "already_running"))

    def test_attach_to_running_instance_with_live_data(self):
        root, data = volume("root"), volume("data", attached=False)
        plan = self.plan(ins=instance("running"), vols=[root], live=[root, data])
        self.assertEqual((plan["next"], plan["start"], plan["data"]["source"]), ("attach", False, "live"))

    def test_running_instance_never_restores_a_data_snapshot(self):
        with self.assertRaises(core.ParkingError) as ctx:
            self.plan(ins=instance("running"), vols=[volume("root")])
        self.assertEqual(ctx.exception.code, "unexpected_volumes")

    def test_stopping_waits(self):
        self.assertEqual(self.plan(ins=instance("stopping"))["next"], "wait_stopped")

    def test_terminated_is_an_error(self):
        with self.assertRaises(core.ParkingError):
            self.plan(ins=instance("terminated"))

    def test_snapshot_errors_propagate(self):
        newer = {**self.snaps(), "data": self.snaps()["data"] + [snapshot("data", "snap-n", start=T0 + timedelta(days=1))]}
        with self.assertRaises(core.ParkingError) as ctx:
            self.plan(snaps=newer)
        self.assertEqual(ctx.exception.code, "newer_unverified_snapshot")
        with self.assertRaises(core.ParkingError) as ctx:
            self.plan(snaps={})
        self.assertEqual(ctx.exception.code, "no_source_snapshot")

    def test_rate_validation(self):
        for good in (None, 0, 100, 200, 300, 150.0):
            with self.subTest(good):
                self.assertIn(core.validate_rate(good), (0, 100, 200, 300, 150))
        for bad in (99, 301, 150.5, "200", True, -1):
            with self.subTest(bad), self.assertRaises(core.ParkingError):
                core.validate_rate(bad)


class ReconcileTest(unittest.TestCase):
    def decide(self, ins, vols, live=None):
        return core.decide_reconcile(ins, classified(ins, vols), vols if live is None else live, CONFIG)

    def test_matrix(self):
        root, data = volume("root"), volume("data")
        spare = volume("data", attached=False)
        self.assertEqual(self.decide(instance(), [root, data]), "park")
        self.assertEqual(self.decide(instance(), [], [spare]), "park")
        self.assertEqual(self.decide(instance(), [], []), "noop")
        self.assertEqual(self.decide(instance("running"), [root], [root, spare]), "attach")
        self.assertEqual(self.decide(instance("running"), [root, data]), "noop")
        self.assertEqual(self.decide(instance("stopping"), [root, data]), "noop")

    def test_an_extra_volume_next_to_an_attached_one_is_ambiguous(self):
        stray = volume("data", "vol-stray", attached=False)
        for decide in (lambda: self.decide(instance(), [volume("root"), volume("data")], [volume("root"), volume("data"), stray]),):
            with self.assertRaises(core.ParkingError) as ctx:
                decide()
            self.assertEqual(ctx.exception.code, "ambiguous_volumes")

    def test_ambiguous_live_volumes_alert(self):
        spare = [volume("data", "vol-d1", attached=False), volume("data", "vol-d2", attached=False)]
        with self.assertRaises(core.ParkingError) as ctx:
            self.decide(instance(), [], spare)
        self.assertEqual(ctx.exception.code, "ambiguous_volumes")


class LockTest(unittest.TestCase):
    def test_matrix(self):
        def lock(action, phase="park:snapshotting"):
            return {"owner": "other", "action": action, "phase": phase}

        cases = [
            ("restore", lock("park"), "RUNNING", ("wait", True)),
            ("restore", lock("park", "park:verifying"), "RUNNING", ("wait", False)),
            ("restore", lock("park", "seed:snapshotting"), "RUNNING", ("wait", True)),
            ("restore", lock("restore", "restore:creating"), "RUNNING", ("skip", False)),
            ("restore", lock("reconcile", "reconcile:inspecting"), "RUNNING", ("wait", False)),
            ("park", lock("park"), "RUNNING", ("skip", False)),
            ("park", lock("restore", "restore:creating"), "RUNNING", ("skip", False)),
            ("park", lock("reconcile"), "RUNNING", ("skip", False)),
            ("reconcile", lock("park"), "RUNNING", ("skip", False)),
            ("reconcile", lock("restore"), "RUNNING", ("skip", False)),
        ]
        for status in ("SUCCEEDED", "FAILED", "TIMED_OUT", "ABORTED", None):
            for action in ("park", "restore", "reconcile"):
                cases.append((action, lock("park"), status, ("takeover", False)))
        for action, held, status, (decision, preempt) in cases:
            with self.subTest(action=action, owner=held["action"], phase=held["phase"], status=status):
                got = core.decide_lock(action, "me", held, status)
                self.assertEqual((got["decision"], got["preempt"]), (decision, preempt))

    def test_same_owner_reacquires(self):
        self.assertEqual(core.decide_lock("park", "me", {"owner": "me"}, "RUNNING")["decision"], "acquire")

    def test_skip_reasons(self):
        self.assertEqual(core.decide_lock("park", "me", {"owner": "o", "action": "park"}, "RUNNING")["reason"], "busy")
        self.assertEqual(core.decide_lock("restore", "me", {"owner": "o", "action": "restore"}, "RUNNING")["reason"],
                         "already_in_progress")


class ProgressTest(unittest.TestCase):
    def test_phase_durations(self):
        log = [{"phase": "park:detaching", "at": "2026-12-26T10:00:00Z"},
               {"phase": "park:snapshotting", "at": "2026-12-26T10:00:20Z"},
               {"phase": "park:verifying", "at": "2026-12-26T10:10:20Z"},
               {"phase": "parked", "at": "2026-12-26T10:10:30Z"}]
        self.assertEqual(core.phase_durations(log, "2026-12-26T10:10:30Z"),
                         {"park:detaching": 20, "park:snapshotting": 600, "park:verifying": 10})
        self.assertEqual(core.phase_durations([], "2026-12-26T10:10:30Z"), {})

    def test_snapshot_progress_is_weighted_by_size(self):
        snaps = [{"Progress": "100%", "VolumeSize": 30}, {"Progress": "0%", "VolumeSize": 100}]
        self.assertEqual(core.snapshot_progress(snaps), 23)
        self.assertEqual(core.snapshot_progress([]), 0)
        self.assertEqual(core.snapshot_progress([{"Progress": "50%", "VolumeSize": 10}]), 50)
        self.assertEqual(core.snapshot_progress([{"Progress": "100%", "VolumeSize": 5}] * 2), 100)


class RequestTest(unittest.TestCase):
    def test_valid_requests(self):
        r = core.validate_request({"action": "restore", "requested_by": "cli", "start": False,
                                   "volume_initialization_rate_mibps": 200})
        self.assertEqual((r["action"], r["start"], r["rate"]), ("restore", False, 200))
        self.assertEqual(core.validate_request({"action": "restore"}, default_rate=100)["rate"], 100)
        self.assertEqual(core.validate_request({"action": "park", "mode": "seed"})["mode"], "seed")
        self.assertEqual(core.cycle_kind(core.validate_request({"action": "park", "mode": "seed"})), "seed")
        self.assertEqual(core.validate_request({"action": "reconcile", "trigger": "schedule"})["action"], "reconcile")

    def test_invalid_requests(self):
        bad = [None, [], {}, {"action": "delete"}, {"action": "restore", "extra": 1}, {"action": "park", "mode": "wipe"},
               {"action": "park", "trigger": "x"}, {"action": "restore", "start": "yes"},
               {"action": "restore", "requested_by": "bot"}, {"action": "reconcile", "mode": "park"},
               {"action": "restore", "volume_initialization_rate_mibps": 99}, {"action": "park", "event_id": 5}]
        for raw in bad:
            with self.subTest(raw), self.assertRaises(core.ParkingError) as ctx:
                core.validate_request(copy.deepcopy(raw))
            self.assertEqual(ctx.exception.code, "invalid_input")


class ErrorCodeTest(unittest.TestCase):
    def test_mapping(self):
        import json
        cause = json.dumps({"errorMessage": "snapshot_error: snap-1"})
        self.assertEqual(core.error_code_of("ParkingError", cause), ("snapshot_error", "snapshot_error: snap-1"))
        self.assertEqual(core.error_code_of("GuardRejected", "{}")[0], "guard_rejected")
        self.assertEqual(core.error_code_of("LockLost", None)[0], "lock_lost")
        self.assertEqual(core.error_code_of("ParkingError", json.dumps({"errorMessage": "weird: x"}))[0], "internal")
        self.assertEqual(core.error_code_of("States.Timeout", "not json")[0], "internal")


if __name__ == "__main__":
    unittest.main()
