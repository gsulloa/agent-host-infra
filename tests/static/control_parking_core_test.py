"""Unit tests of lambda/control/parking.py, the pure helpers of the volume parking UX.

No AWS SDK, no network. Run directly with python3 or through
tests/static/control-parking.bats.
"""

import sys
import unittest
from decimal import Decimal
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "lambda" / "control"))

import parking  # noqa: E402

NOW = 1766743200  # 2025-12-26T10:00:00Z
CYCLE = "r-20261226T100000Z-1a2b3c"


def tag(phase, progress=0, since="2026-12-26T10:00:00Z", updated="2026-12-26T10:00:00Z",
        cycle=CYCLE, at=None, err=None):
    value = "v=1 phase=%s progress=%s since=%s updated=%s cycle=%s" % (phase, progress, since, updated, cycle)
    if at:
        value += " at=" + at
    if err:
        value += " err=" + err
    return value


class ParseDataStateTest(unittest.TestCase):
    def test_example_of_the_parking_contract(self):
        ds = parking.parse_data_state(tag("park:snapshotting", 42, at="park:detaching", err="aws_error"))
        self.assertEqual(ds["phase"], "park:snapshotting")
        self.assertEqual(ds["progress"], 42)
        self.assertEqual(ds["cycle"], CYCLE)
        self.assertEqual(ds["at"], "park:detaching")
        self.assertEqual(ds["err"], "aws_error")
        self.assertEqual(ds["since"], parking.iso_to_epoch("2026-12-26T10:00:00Z"))
        self.assertIsInstance(ds["updated"], int)

    def test_rejections(self):
        hostile = [
            None, 5, "", "v=2 phase=parked progress=0",
            "v=1 phase=nope progress=0",
            "v=1 phase=parked progress=0 cycle=$(touch x)",
            "v=1 phase=parked; progress=0",
            'v=1 phase="parked"',
            "v=1 phase=parked\nprogress=0",
            "v=1 phase=parked " + "a" * 300,
            "phase=parked",
        ]
        for value in hostile:
            with self.subTest(value=value):
                self.assertIsNone(parking.parse_data_state(value))

    def test_progress_cycle_and_error_tolerance(self):
        for raw in ("101", "-1", "abc", "1000"):
            with self.subTest(progress=raw):
                self.assertIsNone(parking.parse_data_state(tag("parked", raw))["progress"])
        self.assertEqual(parking.parse_data_state(tag("parked", 0, err="zzz"))["err"], "unknown")
        self.assertIsNone(parking.parse_data_state(tag("parked", 0))["err"])
        self.assertIsNone(parking.parse_data_state(tag("parked", 0, cycle="r-1"))["cycle"])
        self.assertIsNone(parking.parse_data_state(tag("parked", 0, at="bogus"))["at"])

    def test_phases_and_errors_match_the_parking_contract(self):
        core_source = (ROOT / "lambda" / "parking" / "parking_core.py").read_text()
        namespace = {}
        exec(compile(core_source.split("# --- DynamoDB conditional")[0], "parking_core", "exec"), namespace)  # noqa: S102
        self.assertEqual(set(namespace["PHASES"]), parking.PHASES)
        self.assertEqual(set(namespace["ERROR_CODES"]), parking.ERROR_CODES)
        self.assertEqual(set(namespace["TERMINAL_PHASES"]), parking.TERMINAL_PHASES)

    def test_phase_and_progress_match_the_start_path_parser(self):
        # Fixed expectations of ops.data_state (#61) for the same tags.
        cases = [
            (tag("restore:waiting", 0), "restore:waiting", 0),
            (tag("park:snapshotting", 42), "park:snapshotting", 42),
            (tag("parked", 100), "parked", 100),
            (tag("failed", 0, err="aws_error"), "failed", 0),
            (tag("reconcile:inspecting", 7), "reconcile:inspecting", 7),
            (tag("started", 100), "started", 100),
        ]
        for value, phase, progress in cases:
            with self.subTest(value=value):
                ds = parking.parse_data_state(value)
                self.assertEqual((ds["phase"], ds["progress"]), (phase, progress))


class ValueHelpersTest(unittest.TestCase):
    def test_iso_to_epoch(self):
        self.assertEqual(parking.iso_to_epoch("2026-12-26T10:00:00Z"), parking.iso_to_epoch("2026-12-26T10:00:00.123Z"))
        self.assertEqual(parking.iso_to_epoch("1970-01-01T00:01:00Z"), 60)
        self.assertEqual(parking.iso_to_epoch(120), 120)
        self.assertEqual(parking.iso_to_epoch(Decimal("120.5")), 120)
        for value in (True, "yesterday", "2026-12-26 10:00:00", -1, float("nan"), None, [], "2026-13-45T99:99:99Z"):
            with self.subTest(value=value):
                self.assertIsNone(parking.iso_to_epoch(value))

    def test_ddb_value(self):
        item = {"M": {
            "s": {"S": "x"}, "i": {"N": "5"}, "f": {"N": "1.5"}, "b": {"BOOL": True}, "n": {"NULL": True},
            "l": {"L": [{"S": "a"}, {"N": "2"}]}, "ss": {"SS": ["a", "b"]}, "ns": {"NS": ["1", "2.5"]},
            "m": {"M": {"deep": {"S": "y"}}}, "bin": {"B": "AAA="},
        }}
        value = parking.ddb_value(item)
        self.assertEqual(value["s"], "x")
        self.assertEqual(value["i"], 5)
        self.assertEqual(value["f"], 1.5)
        self.assertIs(value["b"], True)
        self.assertIsNone(value["n"])
        self.assertEqual(value["l"], ["a", 2])
        self.assertEqual(value["ss"], ["a", "b"])
        self.assertEqual(value["ns"], [1, 2.5])
        self.assertEqual(value["m"], {"deep": "y"})
        self.assertIsNone(value["bin"])
        self.assertIsNone(parking.ddb_value({"N": "abc"}))
        self.assertIsNone(parking.ddb_value("nope"))

    def test_snapshot_progress(self):
        snaps = [{"Progress": "30%", "VolumeSize": 30}, {"Progress": "60%", "VolumeSize": 100}]
        self.assertEqual(parking.snapshot_progress(snaps), 53)
        self.assertEqual(parking.snapshot_progress(snaps + [{"Progress": "x", "VolumeSize": 5}, "junk"]), 53)
        self.assertIsNone(parking.snapshot_progress([]))
        self.assertIsNone(parking.snapshot_progress([{"Progress": "10%"}]))


def history(outcome="started", **durations):
    return {"outcome": outcome, "phase_durations_s": durations}


class HistoryAndEtaTest(unittest.TestCase):
    def test_medians_odd_even_and_filters(self):
        items = [history(**{"restore:creating": 10}), history(**{"restore:creating": 90}),
                 history(**{"restore:creating": 20}), history("failed", **{"restore:creating": 9999}),
                 {"outcome": "started"}, "junk"]
        self.assertEqual(parking.history_medians(items, "restore")["restore:creating"], (20, 3))
        items.append(history(**{"restore:creating": 200}))
        self.assertEqual(parking.history_medians(items, "restore")["restore:creating"], (55, 4))

    def test_medians_limit_and_bad_values(self):
        items = [history(**{"restore:creating": 10}) for _ in range(10)]
        items += [history(**{"restore:creating": 1000}) for _ in range(5)]
        self.assertEqual(parking.history_medians(items, "restore")["restore:creating"], (10, 10))
        bad = [history(**{"restore:creating": -1, "restore:attaching": 86401, "restore:starting": True,
                          "restore:waiting": "x", "host:waiting": 5})]
        self.assertEqual(parking.history_medians(bad, "restore"), {"host:waiting": (5, 1)})
        self.assertEqual(parking.history_medians([history("parked", **{"park:detaching": 7})], "park"),
                         {"park:detaching": (7, 1)})
        self.assertEqual(parking.history_medians([history("started")], "park"), {})

    def test_eta_without_history_uses_defaults(self):
        result = parking.eta(parking.START_SEQUENCE, "restore:creating", 0, None, {})
        self.assertEqual(result["eta_basis"], "default")
        self.assertEqual(result["eta_s"], 30 + 20 + 45 + 120)
        self.assertFalse(result["overdue"])

    def test_eta_with_history(self):
        medians = {"restore:creating": (60, 4)}
        result = parking.eta(parking.START_SEQUENCE, "restore:creating", 10, None, medians)
        self.assertEqual(result["eta_basis"], "history")
        self.assertEqual(result["eta_samples"], 4)
        self.assertEqual(result["eta_s"], 50 + 20 + 45 + 120)

    def test_eta_snapshot_progress_extrapolation(self):
        result = parking.eta(parking.STOP_SEQUENCE, "park:snapshotting", 600, 50, {})
        self.assertEqual(result["eta_basis"], "progress")
        self.assertEqual(result["eta_s"], 600 + 20)
        low = parking.eta(parking.STOP_SEQUENCE, "park:snapshotting", 600, 5, {})
        self.assertNotEqual(low["eta_basis"], "progress")
        early = parking.eta(parking.STOP_SEQUENCE, "park:snapshotting", 30, 50, {})
        self.assertNotEqual(early["eta_basis"], "progress")

    def test_eta_overdue(self):
        result = parking.eta(parking.START_SEQUENCE, "restore:creating", 500, None, {})
        self.assertTrue(result["overdue"])
        self.assertEqual(result["eta_s"], 10 + 20 + 45 + 120)

    def test_eta_unknown_phase_and_restore_waiting(self):
        self.assertEqual(parking.eta(parking.START_SEQUENCE, "park:detaching", 0, None, {})["eta_basis"], "none")
        self.assertIsNone(parking.eta(parking.START_SEQUENCE, "park:detaching", 0, None, {})["eta_s"])
        later = parking.eta(parking.START_SEQUENCE, "restore:attaching", 0, None, {"restore:waiting": (500, 3)})
        self.assertEqual(later["eta_s"], 20 + 45 + 120)
        current = parking.eta(parking.START_SEQUENCE, "restore:waiting", 0, None, {"restore:waiting": (500, 3)})
        self.assertEqual(current["eta_s"], 500 + 30 + 20 + 45 + 120)


class ViewTest(unittest.TestCase):
    def view(self, ec2, phase, progress=0, since_ago=60, live=None, state_since=None, uptime=None,
             updated_ago=None, err=None, at=None, medians=None):
        ds = parking.parse_data_state(tag(
            phase, progress, since=_iso(NOW - since_ago),
            updated=_iso(NOW - (since_ago if updated_ago is None else updated_ago)), err=err, at=at))
        return parking.view(ec2_state=ec2, state_since=state_since, data_state=ds, ssm_ping="Online", now=NOW,
                            medians=medians or {}, live_progress=live, uptime_s=uptime)

    def test_table_rows(self):
        rows = [
            # ec2, phase, step, flow, poll
            ("stopped", "restore:waiting", "restoring", "start", 5),
            ("stopping", "restore:creating", "restoring", "start", 5),
            ("stopped", "aborted", "restoring", "start", 5),
            ("stopped", "restore:attaching", "attaching", "start", 5),
            ("stopped", "restore:starting", "booting", "start", 5),
            ("pending", "restore:starting", "booting", "start", 5),
            ("running", "restore:starting", "booting", "start", 5),
            ("pending", "started", "booting", "start", 5),
            ("running", "started", "waiting_host", "start", 5),
            ("running", "attached", "waiting_host", "start", 5),
            ("stopping", "started", "stopping", "stop", 5),
            ("shutting-down", "attached", "stopping", "stop", 5),
            ("stopped", "started", "stopping", "stop", 5),
            ("stopped", "attached", "stopping", "stop", 5),
            ("stopped", "seeded", "stopping", "stop", 5),
            ("stopped", "park:detaching", "stopping", "stop", 5),
            ("stopped", "park:snapshotting", "backing_up", "stop", 15),
            ("stopped", "park:verifying", "backing_up", "stop", 15),
            ("stopped", "seed:snapshotting", "backing_up", "stop", 15),
            ("stopped", "reconcile:inspecting", "reconciling", "idle", 5),
            ("stopped", "parked", "parked", "idle", 30),
            ("stopped", "failed", "failed", "failed", 30),
            ("running", "failed", "failed", "failed", 30),
        ]
        for ec2, phase, step, flow, poll in rows:
            with self.subTest(ec2=ec2, phase=phase):
                out = self.view(ec2, phase, state_since=NOW - 30, uptime=30)
                self.assertEqual((out["step"], out["flow"], out["poll_after_s"]), (step, flow, poll))
                self.assertEqual(out["phase"], phase)

    def test_legacy_without_a_valid_tag(self):
        for ec2, can_start in (("stopped", True), ("running", False), ("stopping", True)):
            with self.subTest(ec2=ec2):
                out = parking.view(ec2_state=ec2, state_since=None, data_state=None, ssm_ping="Online", now=NOW,
                                   medians={}, live_progress=None)
                self.assertEqual((out["step"], out["flow"], out["poll_after_s"]), ("legacy", "legacy", 5))
                self.assertEqual(out["can_start"], can_start)
                self.assertIsNone(out["error"])
                self.assertEqual(out["eta_basis"], "none")

    def test_start_eta_only_when_the_host_can_start(self):
        total = sum(parking.DEFAULT_DURATIONS_S[phase] for phase in parking.START_SEQUENCE)
        for ec2, phase in (("stopped", "parked"), ("stopping", "park:snapshotting"), ("stopped", "failed")):
            with self.subTest(ec2=ec2, phase=phase):
                out = self.view(ec2, phase, err="aws_error" if phase == "failed" else None)
                if out["can_start"]:
                    self.assertEqual(out["start_eta"], {"eta_s": total, "eta_basis": "default", "eta_samples": 0})
        parked = self.view("stopped", "parked")
        self.assertEqual(parked["start_eta"]["eta_s"], total)
        self.assertEqual(parked["start_eta"]["eta_basis"], "default")
        for ec2, phase in (("stopped", "restore:creating"), ("stopped", "restore:attaching"),
                           ("pending", "restore:starting"), ("running", "started")):
            with self.subTest(ec2=ec2, phase=phase):
                out = self.view(ec2, phase, state_since=NOW - 30, uptime=30)
                self.assertFalse(out["can_start"])
                self.assertIsNone(out["start_eta"])

    def test_start_eta_uses_the_restore_history(self):
        ds = parking.parse_data_state(tag("parked", 100, since=_iso(NOW - 60), updated=_iso(NOW - 60)))
        medians = {"restore:waiting": (10, 4), "restore:creating": (6, 4)}
        out = parking.view(ec2_state="stopped", state_since=None, data_state=ds, ssm_ping="Online", now=NOW,
                           medians={}, live_progress=None, start_medians=medians)
        rest = sum(parking.DEFAULT_DURATIONS_S[p] for p in parking.START_SEQUENCE[2:])
        self.assertEqual(out["start_eta"], {"eta_s": 10 + 6 + rest, "eta_basis": "history", "eta_samples": 4})

    def test_start_eta_without_data_state_and_while_running(self):
        stopped = parking.view(ec2_state="stopped", state_since=None, data_state=None, ssm_ping="Online", now=NOW,
                               medians={}, live_progress=None)
        self.assertEqual(stopped["start_eta"]["eta_basis"], "default")
        running = parking.view(ec2_state="running", state_since=None, data_state=None, ssm_ping="Online", now=NOW,
                               medians={}, live_progress=None)
        self.assertIsNone(running["start_eta"])

    def test_eta_by_flow(self):
        start = self.view("stopped", "restore:creating", since_ago=10)
        self.assertEqual(start["eta_basis"], "default")
        self.assertEqual(start["eta_s"], 20 + 20 + 45 + 120)
        waiting = self.view("running", "started", uptime=100)
        self.assertEqual(waiting["eta_s"], 20)
        stopping = self.view("stopping", "started", state_since=NOW - 10)
        self.assertEqual(stopping["eta_s"], 50 + 30 + 40 + 900 + 20)
        self.assertIsNone(self.view("stopped", "parked")["eta_s"])
        self.assertIsNone(self.view("stopped", "failed", err="aws_error")["eta_s"])

    def test_progress_is_the_max_of_live_and_tag_and_verifying_is_full(self):
        self.assertEqual(self.view("stopped", "park:snapshotting", 30, live=53)["progress"], 53)
        self.assertEqual(self.view("stopped", "park:snapshotting", 60, live=40)["progress"], 60)
        self.assertEqual(self.view("stopped", "park:snapshotting", 10, live=None)["progress"], 10)
        self.assertEqual(self.view("stopped", "park:verifying", 0)["progress"], 100)

    def test_stale_by_phase(self):
        cases = [
            ("stopped", "park:snapshotting", 601, True), ("stopped", "park:snapshotting", 599, False),
            ("stopped", "restore:waiting", 1501, True), ("stopped", "restore:waiting", 1400, False),
            ("stopped", "park:detaching", 901, True), ("stopped", "park:detaching", 100, False),
            ("stopped", "reconcile:inspecting", 901, True),
        ]
        for ec2, phase, age, stale in cases:
            with self.subTest(phase=phase, age=age):
                out = self.view(ec2, phase, since_ago=age)
                self.assertEqual(out["stale"], stale)
                self.assertEqual(out["error"] is not None, stale)
                if stale:
                    self.assertEqual(out["error"]["code"], "stale")
        pending = self.view("stopped", "started", state_since=NOW - 601)
        self.assertTrue(pending["stale"])
        self.assertFalse(self.view("stopped", "started", state_since=NOW - 100)["stale"])
        self.assertFalse(self.view("stopped", "parked", since_ago=99999)["stale"])

    def test_can_start_and_preempt_flags(self):
        cases = [
            ("stopped", "parked", True, False), ("stopped", "park:snapshotting", True, True),
            ("stopped", "park:detaching", True, True), ("stopping", "started", True, True),
            ("stopped", "restore:creating", False, False), ("stopped", "restore:attaching", False, False),
            ("pending", "restore:starting", False, False), ("running", "started", False, False),
            ("stopped", "failed", True, False), ("stopped", "reconcile:inspecting", True, False),
        ]
        for ec2, phase, can_start, preempts in cases:
            with self.subTest(ec2=ec2, phase=phase):
                out = self.view(ec2, phase, state_since=NOW - 5)
                self.assertEqual(out["can_start"], can_start)
                self.assertEqual(out["start_preempts_park"], preempts)

    def test_failed_error_uses_fixed_text(self):
        out = self.view("stopped", "failed", err="snapshot_error", at="park:snapshotting")
        self.assertEqual(out["error"]["code"], "snapshot_error")
        self.assertEqual(out["error"]["actions"], ["reconcile"])
        self.assertIn("intacto", out["error"]["title"])
        unknown = self.view("stopped", "failed")
        self.assertEqual(unknown["error"]["code"], "unknown")
        weird = self.view("stopped", "failed", err="zzz")
        self.assertEqual(weird["error"]["code"], "unknown")


class ErrorTextTest(unittest.TestCase):
    def test_every_code_has_a_text(self):
        for code in parking.ERROR_CODES | {"unknown", "stale"}:
            with self.subTest(code=code):
                self.assertIn(code, parking.ERROR_TEXT)
        self.assertEqual(set(parking.ERROR_TEXT), parking.ERROR_CODES | {"unknown", "stale"})

    def test_texts_have_no_markup_or_links(self):
        for code, (title, detail, actions) in parking.ERROR_TEXT.items():
            for text in (title, detail):
                with self.subTest(code=code):
                    for bad in ("{", "<", "http", "$("):
                        self.assertNotIn(bad, text)
            self.assertTrue(set(actions) <= {"retry_start", "reconcile"})

    def test_actions_are_filtered_by_instance_state(self):
        both = parking.error_view("lock_timeout", None, "stopped")
        self.assertEqual(both["actions"], ["retry_start", "reconcile"])
        running = parking.error_view("lock_timeout", None, "running")
        self.assertEqual(running["actions"], ["reconcile"])
        pending = parking.error_view("lock_timeout", None, "pending")
        self.assertEqual(pending["actions"], [])

    def test_park_titles_say_the_disks_are_intact(self):
        for code in parking.ERROR_TEXT:
            with self.subTest(code=code):
                self.assertIn("intacto", parking.error_view(code, "park:snapshotting", "stopped")["title"])
        self.assertNotIn("intactos", parking.error_view("start_failed", "restore:starting", "stopped")["title"])

    def test_unknown_code_falls_back(self):
        self.assertEqual(parking.error_view("zzz", None, "stopped")["code"], "unknown")


class ScheduleTest(unittest.TestCase):
    NOW = 1766743200  # a whole minute

    def ok(self, **overrides):
        body = {"at": self.NOW + 3600 + 17, "tz": "America/Santiago"}
        body.update(overrides)
        return parking.validate_schedule(body, self.NOW, 7)

    def reason(self, body, now=None):
        with self.assertRaises(parking.ScheduleError) as ctx:
            parking.validate_schedule(body, now or self.NOW, 7)
        return ctx.exception.reason

    def test_valid_rounds_down_and_builds_the_utc_expression(self):
        spec = parking.validate_schedule({"at": 1766835000 + 41, "tz": "UTC", "fast": True}, 1766743200, 7)
        self.assertEqual(spec["at"], 1766835000)
        self.assertEqual(spec["expression"], "at(2025-12-27T11:30:00)")
        self.assertTrue(spec["fast"])
        self.assertFalse(self.ok()["fast"])

    def test_at_validation(self):
        for value in (True, 1.5, "1766743200", None, [1]):
            with self.subTest(value=value):
                self.assertEqual(self.reason({"at": value, "tz": "UTC"}), "at_type")
        self.assertEqual(self.reason({"at": self.NOW + 119, "tz": "UTC"}), "at_past")
        self.assertEqual(self.reason({"at": self.NOW - 1000, "tz": "UTC"}), "at_past")
        self.assertEqual(self.reason({"at": self.NOW + 7 * 86400 + 60, "tz": "UTC"}), "at_too_far")
        self.assertEqual(self.ok(at=self.NOW + 120)["at"], self.NOW + 120)
        self.assertEqual(self.ok(at=self.NOW + 7 * 86400)["at"], self.NOW + 7 * 86400)

    def test_keys_tz_and_fast(self):
        self.assertEqual(self.reason({"at": self.NOW + 600, "tz": "UTC", "x": 1}), "keys")
        self.assertEqual(self.reason({"at": self.NOW + 600}), "keys")
        self.assertEqual(self.reason({"tz": "UTC"}), "keys")
        self.assertEqual(self.reason([]), "keys")
        for tz in ("../etc", "/UTC", "a b", "x" * 65, "$(x)", "UTC;rm", 5, ""):
            with self.subTest(tz=tz):
                self.assertEqual(self.reason({"at": self.NOW + 600, "tz": tz}), "tz")
        for tz in ("America/Argentina/Buenos_Aires", "Etc/GMT+3", "UTC"):
            with self.subTest(tz=tz):
                self.assertEqual(self.ok(tz=tz)["tz"], tz)
        self.assertEqual(self.reason({"at": self.NOW + 600, "tz": "UTC", "fast": "yes"}), "fast")

    def test_description_round_trip(self):
        group, arn = "agent-host-parking", "arn:aws:states:us-east-1:123456789012:stateMachine:m"
        resp = {"GroupName": group, "ScheduleExpressionTimezone": "UTC",
                "ScheduleExpression": "at(2025-12-27T11:30:00)", "Target": {"Arn": arn},
                "Description": parking.schedule_description("America/Santiago", True)}
        self.assertEqual(parking.parse_schedule(resp, group, arn),
                         {"at": 1766835000, "tz": "America/Santiago", "fast": True})
        for patch in ({"GroupName": "other"}, {"ScheduleExpressionTimezone": "America/Santiago"},
                      {"ScheduleExpression": "rate(5 minutes)"}, {"ScheduleExpression": "cron(0 1 * * ? *)"},
                      {"Target": {"Arn": "arn:aws:states:us-east-1:123456789012:stateMachine:other"}}):
            with self.subTest(patch=patch):
                self.assertIsNone(parking.parse_schedule({**resp, **patch}, group, arn))
        hostile = parking.parse_schedule({**resp, "Description": "agent-host one-shot start; tz=$(x); fast=0"}, group, arn)
        self.assertEqual(hostile["tz"], "UTC")
        self.assertIsNone(parking.parse_schedule("junk", group, arn))


class EstimateTest(unittest.TestCase):
    def test_fast_start_estimate(self):
        snaps = [{"FullSnapshotSizeInBytes": 40 * 2 ** 30, "VolumeSize": 100},
                 {"FullSnapshotSizeInBytes": 5 * 2 ** 30, "VolumeSize": 30}]
        out = parking.fast_start_estimate(snaps, 0.01)
        self.assertEqual(out["snapshot_gib"], 45.0)
        self.assertFalse(out["upper_bound"])
        self.assertEqual(out["estimated_usd"], 0.45)
        self.assertIsNone(parking.fast_start_estimate(snaps, None)["estimated_usd"])
        bound = parking.fast_start_estimate([{"VolumeSize": 100}, {"VolumeSize": 30}], 0.01)
        self.assertTrue(bound["upper_bound"])
        self.assertEqual(bound["snapshot_gib"], 130.0)

    def test_snapshot_gib(self):
        self.assertEqual(parking.snapshot_gib({"FullSnapshotSizeInBytes": int(41.3 * 2 ** 30)}), 41.3)
        self.assertIsNone(parking.snapshot_gib({}))
        self.assertIsNone(parking.snapshot_gib({"FullSnapshotSizeInBytes": "x"}))

    def test_verified_snapshot_ids(self):
        good = "snap-0123456789abcdef0"
        self.assertEqual(parking.verified_snapshot_ids({"root": good, "data": {"snapshot_id": good}}),
                         [("root", good), ("data", good)])
        self.assertEqual(parking.verified_snapshot_ids({"root": "snap-zz", "data": "$(x)", "evil": good}), [])
        self.assertEqual(parking.verified_snapshot_ids(None), [])

    def test_cost_view(self):
        out = parking.cost_view(
            hourly_usd=0.1, ebs_gb=730, ebs_gb_month_usd=0.1, uptime_s=7200, last_started_at=NOW - 7200,
            last_parked_at=NOW - 20000, now=NOW, snapshot_gib_total=40, snapshot_gb_month_usd=0.05, fast_usd=0.5)
        self.assertEqual(out["session"]["compute_usd"], 0.2)
        self.assertEqual(out["session"]["volumes_usd"], 0.2)
        self.assertEqual(out["session"]["fast_start_usd"], 0.5)
        self.assertEqual(out["session"]["total_usd"], 0.9)
        self.assertEqual(out["parked_monthly_usd_estimate"], 2.0)
        self.assertIsNone(out["last_cycle"])  # parked before it started

    def test_cost_view_upper_bound_flag(self):
        args = dict(hourly_usd=0.1, ebs_gb=730, ebs_gb_month_usd=0.1, uptime_s=None, last_started_at=None,
                    last_parked_at=None, now=NOW, snapshot_gib_total=40, snapshot_gb_month_usd=0.05, fast_usd=None)
        self.assertIs(parking.cost_view(**args)["parked_monthly_upper_bound"], False)
        self.assertIs(parking.cost_view(**args, snapshot_upper_bound=True)["parked_monthly_upper_bound"], True)

    def test_cost_view_last_cycle_and_missing_values(self):
        out = parking.cost_view(
            hourly_usd=0.1, ebs_gb=730, ebs_gb_month_usd=0.1, uptime_s=None, last_started_at=NOW - 7200,
            last_parked_at=NOW, now=NOW, snapshot_gib_total=None, snapshot_gb_month_usd=0.05, fast_usd=None)
        self.assertEqual(out["last_cycle"], {"hours": 2.0, "total_usd": 0.4})
        self.assertIsNone(out["session"]["total_usd"])
        self.assertIsNone(out["session"]["compute_usd"])
        self.assertIsNone(out["parked_monthly_usd_estimate"])


def _iso(epoch):
    from datetime import datetime, timezone
    return datetime.fromtimestamp(epoch, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


if __name__ == "__main__":
    unittest.main()
