import random
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

from tests.parking.builders import INSTANCE, KMS, OTHER_KMS, T0, tagset
import parking_core as core
import retention_core as rc

NOW = T0 + timedelta(days=60)
PARAMS = dict(instance_id=INSTANCE, project="agent-host", kms_key_arn=KMS, keep_last=3, keep_daily_days=7,
              protected_ids=(), protected_cycles=(), max_deletes=100)


def snap(sid, role, start, *, state="completed", verified=True, held=False, parking=True, managed=True,
         instance=INSTANCE, project="agent-host", kms=KMS, cycle="p-x", size=30, extra=None):
    tags = {"Project": project, "AgentHostInstance": instance, "AgentHostRole": role, "AgentHostCycle": cycle}
    if managed:
        tags["ManagedBy"] = "agent-host-parking"
    if parking:
        tags["AgentHostParking"] = "cycle"
    if verified:
        tags["AgentHostVerified"] = cycle
    if held:
        tags["AgentHostRetain"] = "hold"
    tags.update(extra or {})
    return {"SnapshotId": sid, "State": state, "StartTime": start, "VolumeSize": size, "Encrypted": True,
            "KmsKeyId": kms, "Tags": tagset(**tags)}


def plan(snaps, **over):
    return rc.plan_retention(snaps, now=over.pop("now", NOW), **{**PARAMS, **over})


def series(role, count, *, hours=24, prefix=None, **kw):
    prefix = prefix or role
    return [snap(f"snap-{prefix}{i:03d}", role, T0 + timedelta(hours=hours * i), cycle=f"p-{i}", **kw)
            for i in range(count)]


def deleted(result):
    return {sid for _, sid in result["deletes"]}


class NeverDeletesTest(unittest.TestCase):
    def test_never_deletes_the_latest_verified(self):
        for count in (1, 2, 5, 30):
            with self.subTest(count=count):
                snaps = series("data", count)
                result = plan(snaps, keep_last=1, keep_daily_days=0)
                newest = f"snap-data{count - 1:03d}"
                self.assertIn(newest, result["roles"]["data"]["keep"])
                self.assertIn("latest_verified", result["roles"]["data"]["keep"][newest])
                self.assertNotIn(newest, deleted(result))
                self.assertEqual(len(result["roles"]["data"]["delete"]), count - 1)

    def test_never_deletes_the_restore_source(self):
        old = series("data", 4)
        foreign_kms = snap("snap-data-new", "data", T0 + timedelta(days=10), kms=OTHER_KMS, cycle="p-new")
        result = plan(old + [foreign_kms], keep_last=1, keep_daily_days=0)
        keep = result["roles"]["data"]["keep"]
        self.assertIn("restore_source", keep["snap-data003"])
        self.assertIn("latest_verified", keep["snap-data-new"])
        self.assertNotIn("snap-data003", deleted(result))
        self.assertNotIn("snap-data-new", deleted(result))

    def test_unverified_pending_error_and_held_are_never_deleted(self):
        newest = snap("snap-new", "data", T0 + timedelta(days=30), cycle="p-new")
        odd = {
            "pending": snap("snap-a", "data", T0, state="pending"),
            "error": snap("snap-b", "data", T0, state="error"),
            "unverified": snap("snap-c", "data", T0, verified=False),
            "held": snap("snap-d", "data", T0, held=True),
        }
        for name, bad in odd.items():
            with self.subTest(name):
                result = plan([bad, newest], keep_last=1, keep_daily_days=0)
                self.assertNotIn(bad["SnapshotId"], deleted(result))
                self.assertIn(bad["SnapshotId"], result["roles"]["data"]["skip"])
        self.assertEqual(plan(list(odd.values()) + [newest], keep_last=1, keep_daily_days=0)["deletes"], [])

    def test_protected_ids_and_cycles_are_kept(self):
        snaps = series("data", 6)
        result = plan(snaps, keep_last=1, keep_daily_days=0, protected_ids={"snap-data001"},
                      protected_cycles={"p-2"})
        self.assertEqual(deleted(result), {"snap-data000", "snap-data003", "snap-data004"})
        keep = result["roles"]["data"]["keep"]
        self.assertIn("protected_id", keep["snap-data001"])
        self.assertIn("protected_cycle", keep["snap-data002"])

    def test_freezes_role_on_newer_unverified(self):
        snaps = series("data", 6) + [snap("snap-data-unv", "data", T0 + timedelta(days=20), verified=False)]
        snaps += series("root", 6)
        result = plan(snaps, keep_last=1, keep_daily_days=0)
        data = result["roles"]["data"]
        self.assertEqual(data["frozen"], "newer_unverified_snapshot")
        self.assertEqual(data["delete"], [])
        self.assertEqual(len(result["roles"]["root"]["delete"]), 5)
        self.assertIsNone(result["roles"]["root"]["frozen"])
        self.assertEqual({role for role, _ in result["deletes"]}, {"root"})

    def test_no_verified_means_no_deletes(self):
        snaps = series("data", 5, verified=False)
        result = plan(snaps)
        self.assertEqual(result["deletes"], [])
        self.assertEqual(set(result["roles"]["data"]["skip"].values()), {"unverified"})

    def test_foreign_snapshots_are_ignored(self):
        newest = snap("snap-new", "data", T0 + timedelta(days=30), cycle="p-new")
        dlm_tags = {"aws:dlm:lifecycle-policy-id": "policy-0123", "Snapshot": "daily"}
        foreign = [
            snap("snap-f1", "data", T0, parking=False),
            snap("snap-f2", "data", T0, managed=False),
            snap("snap-f3", "data", T0, instance="i-other"),
            snap("snap-f4", "data", T0, project="other"),
            snap("snap-f5", "volume", T0),
            snap("snap-f6", "data", T0, parking=False, managed=False, extra=dlm_tags),
        ]
        result = plan(foreign + [newest], keep_last=1, keep_daily_days=0)
        seen = {sid for role in result["roles"].values() for sid in list(role["keep"]) + list(role["skip"])
                + role["delete"]}
        self.assertEqual(seen, {"snap-new"})
        self.assertEqual(result["deletes"], [])

    def test_ties_are_kept(self):
        snaps = series("data", 4)
        top = snaps[-1]["StartTime"]
        snaps += [snap("snap-tie-a", "data", top, cycle="p-a"), snap("snap-tie-b", "data", top, cycle="p-b")]
        result = plan(snaps, keep_last=1, keep_daily_days=0)
        keep = result["roles"]["data"]["keep"]
        for sid in ("snap-tie-a", "snap-tie-b", "snap-data003"):
            self.assertIn(sid, keep)
            self.assertNotIn(sid, deleted(result))
        self.assertTrue(any("tie" in reasons or "latest_verified" in reasons for reasons in keep.values()))
        self.assertEqual(deleted(result), {"snap-data000", "snap-data001", "snap-data002"})

    def test_too_recent_is_kept(self):
        newest = snap("snap-new", "data", NOW, cycle="p-new")
        recent = snap("snap-recent", "data", NOW - timedelta(minutes=30), cycle="p-r")
        old = snap("snap-old", "data", NOW - timedelta(hours=3), cycle="p-o")
        result = plan([newest, recent, old], keep_last=1, keep_daily_days=0)
        self.assertEqual(deleted(result), {"snap-old"})
        self.assertIn("too_recent", result["roles"]["data"]["keep"]["snap-recent"])

    def test_invariant_error_on_corrupted_plan(self):
        snaps = series("data", 4)
        with mock.patch.object(rc, "_select_deletes", lambda verified, *a: [s["SnapshotId"] for s in verified]):
            with self.assertRaises(rc.RetentionInvariantError):
                plan(snaps, keep_last=1, keep_daily_days=0)
        with mock.patch.object(rc, "_select_deletes", lambda verified, *a: [verified[0]["SnapshotId"]]):
            with self.assertRaises(rc.RetentionInvariantError):
                plan(snaps, keep_last=1, keep_daily_days=0)


class RulesTest(unittest.TestCase):
    def test_keeps_last_n_and_one_per_day(self):
        snaps = []
        for day in range(10):
            for hour in (6, 18):
                snaps.append(snap(f"snap-d{day}h{hour:02d}", "data", T0.replace(hour=0) + timedelta(days=day, hours=hour),
                                  cycle=f"p-{day}-{hour}"))
        now = T0.replace(hour=0) + timedelta(days=9, hours=20)
        result = plan(snaps, now=now, keep_last=3, keep_daily_days=7)
        by_start = sorted(snaps, key=lambda s: s["StartTime"], reverse=True)
        expected = {s["SnapshotId"] for s in by_start[:3]}
        for back in range(7):
            day = (now - timedelta(days=back)).date()
            expected.add(next(s["SnapshotId"] for s in by_start if s["StartTime"].date() == day))
        keep = result["roles"]["data"]["keep"]
        self.assertEqual(set(keep), expected)
        self.assertEqual(deleted(result), {s["SnapshotId"] for s in snaps} - expected)
        self.assertTrue(all("last_n" in keep[s["SnapshotId"]] for s in by_start[:3]))
        self.assertIn("daily", keep["snap-d4h18"])

    def test_daily_window_uses_utc_days(self):
        late = snap("snap-late", "data", datetime(2026, 12, 20, 23, 59, 59, tzinfo=timezone.utc), cycle="p-1")
        early = snap("snap-early", "data", datetime(2026, 12, 21, 0, 0, 0, tzinfo=timezone.utc), cycle="p-2")
        newest = snap("snap-newest", "data", datetime(2026, 12, 22, 12, 0, 0, tzinfo=timezone.utc), cycle="p-3")
        now = datetime(2026, 12, 22, 13, 0, 0, tzinfo=timezone.utc)
        result = plan([late, early, newest], now=now, keep_last=1, keep_daily_days=3)
        keep = result["roles"]["data"]["keep"]
        self.assertEqual(set(keep), {"snap-late", "snap-early", "snap-newest"})
        self.assertIn("daily", keep["snap-late"])
        self.assertIn("daily", keep["snap-early"])
        narrow = plan([late, early, newest], now=now, keep_last=1, keep_daily_days=2)
        self.assertEqual(deleted(narrow), {"snap-late"})

    def test_roles_are_independent(self):
        snaps = series("root", 5) + series("data", 2)
        result = plan(snaps, keep_last=2, keep_daily_days=0)
        self.assertEqual(len(result["roles"]["root"]["delete"]), 3)
        self.assertEqual(result["roles"]["data"]["delete"], [])
        self.assertEqual({role for role, _ in result["deletes"]}, {"root"})

    def test_max_deletes_caps_and_orders_oldest_first(self):
        snaps = series("data", 8) + series("root", 8)
        result = plan(snaps, keep_last=1, keep_daily_days=0, max_deletes=5)
        self.assertEqual(len(result["deletes"]), 5)
        self.assertEqual(result["deferred"], 9)
        starts = [next(s["StartTime"] for s in snaps if s["SnapshotId"] == sid) for _, sid in result["deletes"]]
        self.assertEqual(starts, sorted(starts))
        self.assertEqual({sid[-3:] for _, sid in result["deletes"]}, {"000", "001", "002"})

    def test_start_time_accepts_datetime_and_iso_text(self):
        newest = snap("snap-new", "data", T0 + timedelta(days=30), cycle="p-n")
        text = snap("snap-text", "data", core.iso(T0), cycle="p-t")
        bad = snap("snap-bad", "data", "not-a-date", cycle="p-b")
        result = plan([newest, text, bad], keep_last=1, keep_daily_days=0)
        self.assertEqual(deleted(result), {"snap-text"})
        self.assertEqual(result["roles"]["data"]["skip"]["snap-bad"], "bad_start_time")


class PropertyTest(unittest.TestCase):
    def random_world(self, rng):
        snaps = []
        for role in core.ROLES:
            for i in range(rng.randint(0, 40)):
                start = T0 + timedelta(hours=rng.choice([rng.randint(0, 24 * 40), rng.randint(0, 5)]))
                snaps.append(snap(
                    f"snap-{role}{i:03d}", role, start,
                    state=rng.choice(["completed"] * 6 + ["pending", "error"]),
                    verified=rng.random() < 0.8, held=rng.random() < 0.08, parking=rng.random() < 0.9,
                    managed=rng.random() < 0.95, instance=rng.choice([INSTANCE] * 20 + ["i-other"]),
                    kms=rng.choice([KMS] * 12 + [OTHER_KMS]), cycle=f"p-{rng.randint(0, 12)}"))
        return snaps

    def test_random_sets_keep_the_invariants(self):
        for seed in range(500):
            rng = random.Random(seed)
            snaps = self.random_world(rng)
            by_id = {s["SnapshotId"]: s for s in snaps}
            params = dict(keep_last=rng.randint(1, 6), keep_daily_days=rng.randint(0, 10),
                          max_deletes=rng.randint(1, 30),
                          protected_ids={rng.choice(list(by_id)) for _ in range(3)} if by_id else set(),
                          protected_cycles={f"p-{rng.randint(0, 12)}" for _ in range(rng.randint(0, 2))})
            now = T0 + timedelta(hours=rng.randint(0, 24 * 45))
            with self.subTest(seed=seed):
                result = plan(snaps, now=now, **params)
                self.assertLessEqual(len(result["deletes"]), params["max_deletes"])
                for role in core.ROLES:
                    own = [s for s in snaps if rc.is_cycle_snapshot(s, role=role, instance_id=INSTANCE,
                                                                    project="agent-host")]
                    verified = [s for s in own if s["State"] == "completed" and rc.is_verified(s)
                                and not rc.is_held(s)]
                    entry = result["roles"][role]
                    if not verified:
                        self.assertEqual(entry["delete"], [])
                        continue
                    newest = max(verified, key=lambda s: (s["StartTime"], s["SnapshotId"]))
                    self.assertNotIn(newest["SnapshotId"], entry["delete"])
                    try:
                        chosen = core.select_snapshot(own, role=role, instance_id=INSTANCE, project="agent-host",
                                                      kms_key_arn=KMS, max_size_gb=10 ** 9)
                        self.assertNotIn(chosen["SnapshotId"], entry["delete"])
                    except core.ParkingError:
                        pass
                    kept_verified = [sid for sid in entry["keep"] if sid in {s["SnapshotId"] for s in verified}]
                    self.assertGreaterEqual(len(kept_verified), min(params["keep_last"], len(verified)))
                    for sid in entry["delete"]:
                        item = by_id[sid]
                        self.assertEqual(item["State"], "completed")
                        self.assertTrue(rc.is_verified(item))
                        self.assertFalse(rc.is_held(item))
                        self.assertLess(item["StartTime"], newest["StartTime"])
                        self.assertNotIn(sid, params["protected_ids"])
                        self.assertIn(sid, {s["SnapshotId"] for s in own})


if __name__ == "__main__":
    unittest.main()
