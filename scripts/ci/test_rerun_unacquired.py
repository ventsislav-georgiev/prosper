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


with open(os.path.join(HERE, "fixtures", "jobs-main-superseded.json")) as f:
    SUPERSEDED = json.load(f)

NO_NEWER = json.dumps({"workflow_runs": [{"id": 9}]})


def job(i, conclusion="cancelled", runner="", steps=(), waited=901):
    return {"id": i, "name": f"j{i}", "conclusion": conclusion, "runner_name": runner,
            "steps": list(steps), "started_at": "2026-12-22T10:39:00Z",
            "completed_at": "2026-12-22T10:%02d:%02dZ" % (39 + waited // 60, waited % 60)}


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
                self.assertEqual(r.main(["x", "o/r", "1", "7", "main"]), 1)
        self.assertEqual(run.call_count, 1)  # the first listing; no rerun call

    def test_deleted_run_404_exits_nonzero(self):
        # Same path as above: gh api 404 raises CalledProcessError -> exit 1.
        import subprocess
        err = subprocess.CalledProcessError(1, ["gh", "api"], stderr="HTTP 404")
        with mock.patch.object(r.subprocess, "run", side_effect=err):
            with mock.patch("sys.stderr"):
                self.assertEqual(r.main(["x", "o/r", "1", "7", "main"]), 1)

    def test_main_with_a_real_failure_reruns_only_the_first_unacquired_job(self):
        # The 12-22 nightly: shard 1 failed on survivors, so --failed would rerun it for hours.
        outs = [mock.Mock(stdout=NO_NEWER), mock.Mock(stdout=json.dumps(SAMPLE)), mock.Mock(stdout="")]
        with mock.patch.object(r.subprocess, "run", side_effect=outs) as run:
            with mock.patch("builtins.print"):
                self.assertEqual(r.main(["x", "o/r", "9", "7", "main"]), 0)
        cmds = [c.args[0] for c in run.call_args_list]
        self.assertIn("repos/o/r/actions/workflows/7/runs", cmds[0])
        self.assertIn("branch=main", cmds[0])
        self.assertIn("repos/o/r/actions/runs/9/jobs?filter=latest&per_page=100", cmds[1])
        self.assertEqual(cmds[2], ["gh", "run", "rerun", "--job", "157572825510", "-R", "o/r"])
        self.assertEqual(len(cmds), 3, "one rerun call: GitHub refuses a second while one runs")
        self.assertNotIn("--failed", sum(cmds, []))

    def test_all_non_success_unacquired_uses_one_failed_rerun(self):
        listing = {"jobs": [job(1, "success", "r", [1]), job(2), job(3)]}
        self.assertEqual(r.plan(listing), [["run", "rerun", "{run}", "--failed"]])
        outs = [mock.Mock(stdout=NO_NEWER), mock.Mock(stdout=json.dumps(listing)), mock.Mock(stdout="")]
        with mock.patch.object(r.subprocess, "run", side_effect=outs) as run:
            with mock.patch("builtins.print"):
                self.assertEqual(r.main(["x", "o/r", "9", "7", "main"]), 0)
        self.assertEqual(run.call_args_list[2].args[0], ["gh", "run", "rerun", "9", "--failed", "-R", "o/r"])

    def test_a_release_whose_mac_job_got_no_runner(self):
        # Run 51317662572 (v2.208.0): Windows built, windows-publish was skipped, nothing was published.
        rest = [job(2, "success", "win", [{}]), job(3, "skipped")]
        self.assertEqual(r.plan({"jobs": [job(1)] + rest}), [["run", "rerun", "{run}", "--failed"]])
        # A Mac job that started may have published half of it: a person looks first.
        for ended in ("failure", "cancelled"):
            self.assertEqual(r.plan({"jobs": [job(1, ended, "mac", [{}])] + rest}), [])

    def test_the_watched_names_are_the_workflows_names(self):
        root = os.path.join(HERE, "..", "..", ".github", "workflows")
        with open(os.path.join(root, "rerun-unacquired.yml")) as f:
            watched = json.loads(next(line for line in f if "workflows: [" in line).split(":", 1)[1])
        names = set()
        for file in os.listdir(root):
            with open(os.path.join(root, file)) as f:
                names.update(line[5:].strip().strip("\"'") for line in f if line.startswith("name:"))
        self.assertIn("Build & Release", watched)
        self.assertEqual([w for w in watched if w not in names], [])

    def test_a_started_cancel_blocks_the_failed_rerun(self):
        listing = {"jobs": [job(1, "cancelled", "r", [1]), job(2)]}
        self.assertEqual(r.plan(listing), [["run", "rerun", "--job", "2"]])
        outs = [mock.Mock(stdout=NO_NEWER), mock.Mock(stdout=json.dumps({"jobs": [job(1, "success", "r", [1])]}))]
        with mock.patch.object(r.subprocess, "run", side_effect=outs) as run:
            with mock.patch("builtins.print") as pr:
                self.assertEqual(r.main(["x", "o/r", "9", "7", "main"]), 0)
        self.assertEqual(run.call_count, 2)
        pr.assert_called_with("no unacquired jobs")

    def test_superseded_main_run_reruns_nothing(self):
        # QA q1913: run 50634808471 was superseded by a newer push; shards 3-5 were cancelled
        # queued (no runner, no steps) after 627 s. Rerunning one would cancel the newer run.
        self.assertEqual(r.unacquired(SUPERSEDED), [])
        self.assertEqual(r.plan(SUPERSEDED), [])

    def test_a_cancel_before_the_pool_timeout_is_not_unacquired(self):
        self.assertEqual(r.unacquired({"jobs": [job(1, waited=869)]}), [])
        self.assertEqual(r.unacquired({"jobs": [job(1, waited=870)]}), [1])
        self.assertEqual(r.unacquired({"jobs": [{"id": 1, "conclusion": "cancelled", "runner_name": "", "steps": []}]}), [])

    def test_a_newer_run_on_the_branch_skips_everything(self):
        newer = json.dumps({"workflow_runs": [{"id": 10}, {"id": 9}]})
        with mock.patch.object(r.subprocess, "run", return_value=mock.Mock(stdout=newer)) as run:
            with mock.patch("builtins.print") as pr:
                self.assertEqual(r.main(["x", "o/r", "9", "7", "main"]), 0)
        self.assertEqual(run.call_count, 1, "no job listing and no rerun")
        self.assertIn("newer run", pr.call_args.args[0])
        self.assertFalse(r.newer_run_exists({"workflow_runs": [{"id": 9}, {"id": 8}]}, 9))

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
