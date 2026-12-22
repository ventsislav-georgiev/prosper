"""Tests for rerun_unacquired.py. gh is never called here."""
import json
import os
import sys
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import rerun_unacquired as r  # noqa: E402

with open(os.path.join(HERE, "fixtures", "jobs-nightly-unacquired.json")) as f:
    SAMPLE = json.load(f)


def job(i, conclusion="cancelled", runner="", steps=()):
    return {"id": i, "name": f"j{i}", "conclusion": conclusion,
            "runner_name": runner, "steps": list(steps)}


class UnacquiredTests(unittest.TestCase):
    def test_sample_returns_shard_0_and_2_only(self):
        # shard 1 failed with a runner, plan succeeded.
        self.assertEqual(r.unacquired(SAMPLE), [157572825510, 157572825661])

    def test_started_cancelled_job_is_not_returned(self):
        j = job(1, runner="", steps=[{"name": "Set up job"}])
        self.assertEqual(r.unacquired({"jobs": [j]}), [])

    def test_cancelled_job_with_runner_is_not_returned(self):
        self.assertEqual(r.unacquired({"jobs": [job(1, runner="GitHub Actions 1")]}), [])

    def test_empty_job_list(self):
        self.assertEqual(r.unacquired({"jobs": []}), [])

    def test_null_runner_name_counts_as_empty(self):
        j = job(1)
        j["runner_name"] = None
        self.assertEqual(r.unacquired({"jobs": [j]}), [1])

    def test_non_cancelled_unacquired_shape_is_not_returned(self):
        self.assertEqual(r.unacquired({"jobs": [job(1, conclusion="failure")]}), [])

    # Lifecycle rows.
    def test_stop_during_start_accepted_limit(self):
        # A person's cancel while jobs queue leaves jobs identical to a pool
        # timeout (no runner, no steps); the API cannot tell them apart.
        # Accepted limit: the workflow reruns only while run_attempt < 4, so at
        # most 3 reruns, then it stops. Pin the shape that makes it so.
        self.assertEqual(r.unacquired({"jobs": [job(7)]}), [7])
        with open(os.path.join(HERE, "..", "..", ".github", "workflows",
                               "rerun-unacquired.yml")) as f:
            self.assertIn("run_attempt < 4", f.read())

    def test_gh_error_exits_nonzero_and_reruns_nothing(self):
        import subprocess
        err = subprocess.CalledProcessError(1, ["gh"], stderr="boom")
        with mock.patch.object(r.subprocess, "run", side_effect=err) as run:
            with mock.patch("sys.stderr"):
                self.assertEqual(r.main(["x", "o/r", "1", "1"]), 1)
        self.assertEqual(run.call_count, 1)  # the listing; no rerun call

    def test_deleted_run_404_exits_nonzero(self):
        # Same path as above: gh api 404 raises CalledProcessError -> exit 1.
        import subprocess
        err = subprocess.CalledProcessError(1, ["gh", "api"], stderr="HTTP 404")
        with mock.patch.object(r.subprocess, "run", side_effect=err):
            with mock.patch("sys.stderr"):
                self.assertEqual(r.main(["x", "o/r", "1", "1"]), 1)

    def test_main_with_a_real_failure_reruns_only_the_first_unacquired_job(self):
        # The 12-22 nightly: shard 1 failed on survivors, so --failed would rerun it for hours.
        page = mock.Mock(stdout=json.dumps(SAMPLE))
        with mock.patch.object(r.subprocess, "run", return_value=page) as run:
            with mock.patch("builtins.print"):
                self.assertEqual(r.main(["x", "o/r", "9", "2"]), 0)
        cmds = [c.args[0] for c in run.call_args_list]
        self.assertEqual(cmds[1], ["gh", "run", "rerun", "--job", "157572825510", "-R", "o/r"])
        self.assertEqual(len(cmds), 2, "one rerun call: GitHub refuses a second while one runs")
        self.assertNotIn("--failed", sum(cmds, []))
        self.assertIn("repos/o/r/actions/runs/9/jobs?filter=latest&per_page=100", cmds[0])

    def test_all_non_success_unacquired_uses_one_failed_rerun(self):
        listing = {"jobs": [job(1, "success", "r", [1]), job(2), job(3)]}
        self.assertEqual(r.plan(listing), [["run", "rerun", "{run}", "--failed"]])
        page = mock.Mock(stdout=json.dumps(listing))
        with mock.patch.object(r.subprocess, "run", return_value=page) as run:
            with mock.patch("builtins.print"):
                self.assertEqual(r.main(["x", "o/r", "9", "1"]), 0)
        self.assertEqual(run.call_args_list[1].args[0], ["gh", "run", "rerun", "9", "--failed", "-R", "o/r"])

    def test_a_started_cancel_blocks_the_failed_rerun(self):
        listing = {"jobs": [job(1, "cancelled", "r", [1]), job(2)]}
        self.assertEqual(r.plan(listing), [["run", "rerun", "--job", "2"]])
        none = mock.Mock(stdout=json.dumps({"jobs": [job(1, "success", "r", [1])]}))
        with mock.patch.object(r.subprocess, "run", return_value=none) as run:
            with mock.patch("builtins.print") as pr:
                self.assertEqual(r.main(["x", "o/r", "9", "2"]), 0)
        self.assertEqual(run.call_count, 1)
        pr.assert_called_with("no unacquired jobs")

    def test_paginated_output_is_joined(self):
        text = json.dumps({"jobs": [job(1)]}) + "\n" + json.dumps({"jobs": [job(2)]})
        self.assertEqual(r.unacquired(r.load_pages(text)), [1, 2])

    def test_foreign_signer_fork_runs_are_refused(self):
        # workflow_run uses the base repo context; the job must refuse a fork head.
        with open(os.path.join(HERE, "..", "..", ".github", "workflows",
                               "rerun-unacquired.yml")) as f:
            text = f.read()
        self.assertIn("head_repository.full_name == github.repository", text)
        self.assertNotIn("--failed", text)

    def test_failed_rollback_has_no_state(self):
        # Nothing to roll back: the script keeps no state and writes nothing;
        # a rerun is the only side effect and gh owns it.
        self.assertFalse(hasattr(r, "STATE"))


if __name__ == "__main__":
    unittest.main()
