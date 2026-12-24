#!/usr/bin/env python3
"""Rerun jobs that no runner ever acquired (the xcode-27 pool leaves them
queued for 15 minutes, then GitHub cancels them).

A job counts as unacquired only when all three hold: conclusion is
"cancelled", runner_name is empty or null, the steps list is empty, and it waited at least
MIN_WAIT_S (the pool's 15-minute acquire cancel, not a newer run's cancel).
A job that started (has steps or a runner) is never returned, so a person's
cancel or a timeout of a running job stays cancelled. `--failed` is used only when every
non-success job is unacquired (see plan).

Usage: rerun_unacquired.py <repo> <run_id> <workflow_id> <branch>
Needs GH_TOKEN in the environment (gh reads it). Python 3 stdlib only.
"""
import json
import subprocess
import sys
from datetime import datetime

# The pool's acquire cancel lands 15:01 after queueing (12-22: three jobs, 900-901 s). A newer push
# or dispatch cancels queued jobs earlier (run 50634808471: 627 s), and rerunning one of those would
# cancel the newer run in turn (concurrency cancel-in-progress, test.yml and mutants.yml).
MIN_WAIT_S = 870


def waited(job):
    """Seconds between a job's started_at and completed_at, or 0 when either is missing."""
    try:
        start = datetime.fromisoformat(job["started_at"].replace("Z", "+00:00"))
        end = datetime.fromisoformat(job["completed_at"].replace("Z", "+00:00"))
    except (KeyError, AttributeError, TypeError, ValueError):
        return 0
    return (end - start).total_seconds()


def with_first_starts(jobs, every):
    """`jobs` with the real start of each job that a rerun of another job carried over.

    GitHub gives such a copy the time of the rerun as its start and keeps the old end, so it would seem to have waited
    less than nothing (run 51466404380, attempt 2). `every` is the listing of all attempts; the original ended at the same second."""
    for j in jobs:
        if waited(j) < 0:
            same = [e["started_at"] for e in every if e.get("name") == j.get("name") and e.get("completed_at") == j["completed_at"]
                    and waited(e) >= 0]
            j["started_at"] = min(same, default=j["started_at"])
    return jobs


def unacquired(jobs_json):
    """Return the ids of jobs that were cancelled before any runner took them."""
    ids = []
    for job in (jobs_json or {}).get("jobs") or []:
        if job.get("conclusion") != "cancelled":
            continue
        if job.get("runner_name"):
            continue
        if job.get("steps"):
            continue
        if waited(job) < MIN_WAIT_S:
            continue
        ids.append(job["id"])
    return ids


def plan(jobs_json):
    """The gh rerun calls for one listing, as argv lists.

    GitHub refuses a rerun while the run already has one going, so this makes at most one call.
    - Every non-success job is unacquired: `gh run rerun <run> --failed` (it reruns exactly those).
    - Otherwise (a real failure, e.g. a mutants shard that found a survivor): rerun only the first
      unacquired job. The next one is picked up when that attempt completes and fires this workflow again.
    """
    ids = unacquired(jobs_json)
    if not ids:
        return []
    jobs = (jobs_json or {}).get("jobs") or []
    bad = [j for j in jobs if j.get("conclusion") not in ("success", "skipped", None)]
    if len(bad) == len(ids):
        return [["run", "rerun", "{run}", "--failed"]]
    return [["run", "rerun", "--job", str(ids[0])]]


def newer_run_exists(runs_json, run_id):
    """True when the listing (same workflow, same branch) holds a run created after run_id."""
    return any(int(run.get("id", 0)) > int(run_id) for run in (runs_json or {}).get("workflow_runs") or [])


def load_pages(text):
    """Parse `gh api --paginate` output: one JSON document per page, joined."""
    decoder = json.JSONDecoder()
    jobs, pos, text = [], 0, text.strip()
    while pos < len(text):
        page, end = decoder.raw_decode(text, pos)
        jobs.extend(page.get("jobs") or [])
        pos = end
        while pos < len(text) and text[pos].isspace():
            pos += 1
    return {"jobs": jobs}


def main(argv):
    if len(argv) != 5:
        print(__doc__, file=sys.stderr)
        return 2
    repo, run_id, workflow_id, branch = argv[1:5]
    # check=True: any gh failure (404 for a deleted run, auth, network)
    # raises and exits non-zero before anything else is rerun.
    try:
        runs = subprocess.run(
            ["gh", "api", "-X", "GET", f"repos/{repo}/actions/workflows/{workflow_id}/runs",
             "-f", f"branch={branch}", "-f", "per_page=5"],
            check=True, capture_output=True, text=True)
        if newer_run_exists(json.loads(runs.stdout), run_id):
            print("a newer run of this workflow exists on this branch: nothing rerun")
            return 0
        listing = subprocess.run(
            # filter=latest: each job's newest execution, so jobs carried over from an
            # earlier attempt are judged by their current state.
            ["gh", "api", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100",
             "--paginate"],
            check=True, capture_output=True, text=True)
        latest = load_pages(listing.stdout)
        if any(waited(j) < 0 for j in latest["jobs"]):
            every = subprocess.run(
                ["gh", "api", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=all&per_page=100", "--paginate"],
                check=True, capture_output=True, text=True)
            with_first_starts(latest["jobs"], load_pages(every.stdout)["jobs"])
        calls = plan(latest)
        if not calls:
            print("no unacquired jobs")
            return 0
        for call in calls:
            argv = ["gh"] + [run_id if a == "{run}" else a for a in call] + ["-R", repo]
            print("rerunning: " + " ".join(argv[1:]))
            subprocess.run(argv, check=True)
    except subprocess.CalledProcessError as err:
        print(f"gh failed ({err.returncode}): {err.stderr or err.cmd}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
