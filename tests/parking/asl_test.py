import copy
import json
import pathlib
import unittest

from tests.parking import asl_lint

ASL = pathlib.Path(__file__).resolve().parents[2] / "modules" / "parking" / "state_machine.asl.json"


def load():
    return json.loads(ASL.read_text())


def lint_doc(doc):
    return asl_lint.lint(json.dumps(doc))


class AslLintTest(unittest.TestCase):
    def test_the_real_state_machine_is_clean(self):
        self.assertEqual(asl_lint.lint(ASL.read_text()), [])

    def test_template_placeholders_are_whole_string_values(self):
        text = ASL.read_text()
        for name in ("ops_function_arn", "guard_function_arn", "retention_function_arn", "alerts_topic_arn",
                     "instance_id"):
            self.assertIn("${" + name + "}", text)
        json.loads(text)  # valid JSON even before rendering

    def assert_rule(self, rule, doc):
        errors = lint_doc(doc)
        self.assertTrue(any(e.startswith(f"rule {rule}:") for e in errors), (rule, errors))

    def test_each_rule_catches_its_mutation(self):
        def mutated(fn):
            doc = load()
            fn(doc["States"])
            return doc

        def rule5(s):
            s["Orphan"] = {"Type": "Task", "Resource": "arn:aws:states:::aws-sdk:ec2:deleteVolume",
                           "TimeoutSeconds": 5, "End": True}

        def rule4(s):
            s["Orphan"] = {"Type": "Task", "Resource": "arn:aws:states:::aws-sdk:ec2:terminateInstances",
                           "TimeoutSeconds": 5, "End": True}

        def rule3(s):
            s["Orphan"] = {"Type": "Pass", "End": True}

        def rule2(s):
            s["Init"]["Next"] = "Nowhere"

        def rule6(s):
            s["Inspect"]["Parameters"]["x.$"] = "States.Format('a')"

        def rule6b(s):
            s["Orphan"] = {"Type": "Parallel", "Branches": [], "End": True}

        def rule7a(s):
            del s["Inspect"]["Catch"]

        def rule7b(s):
            del s["ParkPollRoot"]["TimeoutSeconds"]

        def rule7c(s):
            s["ParkGuard"]["Catch"][0]["Next"] = "Done"

        def rule8(s):
            s["ParkGuard"]["ItemProcessor"]["States"]["GuardOne"]["Retry"][0]["ErrorEquals"].append("States.TaskFailed")

        def rule9(s):
            s["ParkWaitSnap"]["Next"] = "ParkGuard"

        def rule9b(s):
            s["ParkSnapReady"]["Choices"][1]["BooleanEquals"] = False

        def rule10(s):
            s["ParkRecordSnapshots"]["Resource"] = s["ParkGuard"]["ItemProcessor"]["States"]["GuardOne"]["Resource"]

        def rule11(s):
            s["ParkPollSnap"]["Parameters"]["op"] = "finish"

        def rule12(s):
            s["ParkAbort"]["Next"] = "Failed"

        def rule13a(s):
            s["RetainChoice"]["Default"] = "Retain"

        def rule13b(s):
            s["RetainTwice"] = {"Type": "Task", "Resource": s["Retain"]["Resource"], "TimeoutSeconds": 5,
                                "Next": "Finish", "Catch": s["Retain"]["Catch"]}
            s["RetainChoice"]["Choices"].append({"Variable": "$.lock.action", "StringEquals": "park",
                                                 "Next": "RetainTwice"})

        def rule13c(s):
            s["Retain"]["Catch"][0]["Next"] = "Failure"

        def rule13d(s):
            s["RetainChoice"]["Choices"][0]["StringEquals"] = "park"

        def rule14(s):
            s["ParkGuard"]["Next"] = "Finish"

        def rule15(s):
            s["Retain"]["Retry"][0]["ErrorEquals"].append("States.ALL")

        def rule5b(s):
            s["Orphan"] = {"Type": "Task", "Resource": "arn:aws:states:::aws-sdk:ec2:deleteSnapshot",
                           "TimeoutSeconds": 5, "End": True}

        cases = {"13a": rule13a, "13b": rule13b, "13c": rule13c, "13d": rule13d, 14: rule14, 15: rule15,
                 "5b": rule5b, 1: None, 2: rule2, 3: rule3, 4: rule4, 5: rule5, 6: rule6, "6b": rule6b, "7a": rule7a,
                 "7b": rule7b, "7c": rule7c, 8: rule8, 9: rule9, "9b": rule9b, 10: rule10, 11: rule11, 12: rule12}
        for key, fn in cases.items():
            if fn is None:
                continue
            with self.subTest(str(key)):
                self.assert_rule(int(str(key).rstrip("abcd")), mutated(fn))

    def test_rule_1_unknown_placeholder_and_bad_json(self):
        text = ASL.read_text().replace("${instance_id}", "${instance_idd}", 1)
        self.assertTrue(any(e.startswith("rule 1:") for e in asl_lint.lint(text)))
        self.assertTrue(any(e.startswith("rule 1:") for e in asl_lint.lint("{")))

    def test_deletevolume_in_any_case_is_rejected_as_text(self):
        self.assertTrue(any(e.startswith("rule 5:") for e in asl_lint.lint(ASL.read_text() + " DELETEVOLUME")))

    def test_the_sdk_catches_hand_control_to_the_pollers(self):
        states = load()["States"]
        self.assertEqual(states["ParkDetachRoot"]["Catch"][0]["Next"], "ParkInitRootLoop")
        self.assertEqual(states["ParkDetachData"]["Catch"][0]["Next"], "ParkInitDataLoop")

    def test_no_dynamic_input_reaches_the_guard(self):
        guard = load()["States"]["ParkGuard"]["ItemProcessor"]["States"]["GuardOne"]
        self.assertEqual(set(guard["Parameters"]), {"op.$", "cycle_id.$", "role.$", "execution_id.$"})
        self.assertEqual(guard["Parameters"]["execution_id.$"], "$$.Execution.Id")

    def test_the_retention_receives_only_the_cycle_and_the_execution(self):
        retain = load()["States"]["Retain"]
        self.assertEqual(set(retain["Parameters"]), {"op", "cycle_id.$", "execution_id.$"})
        self.assertEqual(retain["Parameters"]["execution_id.$"], "$$.Execution.Id")
        self.assertEqual(retain["Parameters"]["cycle_id.$"], "$.lock.cycle_id")
        self.assertEqual(retain["Catch"][0]["Next"], "RetainAlert")
        self.assertEqual(load()["States"]["RetainAlert"]["Catch"][0]["Next"], "Finish")

    def test_only_acquire_reads_the_execution_input(self):
        text = json.dumps(load())
        self.assertEqual(text.count("$$.Execution.Input"), 1)
        self.assertIn("$$.Execution.Input", json.dumps(load()["States"]["Acquire"]))

    def test_every_poller_bounds_its_loop_in_python(self):
        ops = {s["Parameters"]["op"] for s in load()["States"].values() if s.get("Type") == "Task"
               and s.get("Resource") == "${ops_function_arn}"}
        self.assertTrue({"poll_detached", "poll_snapshots", "poll_available", "poll_attached", "poll_running"} <= ops)


if __name__ == "__main__":
    unittest.main()
