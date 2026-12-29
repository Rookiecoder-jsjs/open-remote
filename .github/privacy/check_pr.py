# SPDX-License-Identifier: GPL-3.0-only
"""Post a status for the pinned PR head. Read Git objects without checking out PR code."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from urllib.request import Request, urlopen

from commit_identity import check_object

CONTEXT = "Commit identity privacy"
REPO = os.environ.get("GITHUB_REPOSITORY", "pepedd864/open-remote")


def request(path, payload=None):
    api = f"https://api.github.com/repos/{REPO}/"
    headers = {"Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
               "Accept": "application/vnd.github+json", "Content-Type": "application/json"}
    data = json.dumps(payload).encode() if payload else None
    with urlopen(Request(api + path, data=data, headers=headers), timeout=30) as response:
        return json.load(response)


def report(head, state, description):
    request(f"statuses/{head}", {"state": state, "context": CONTEXT, "description": description,
            "target_url": f"https://github.com/{REPO}/actions/runs/{os.environ['GITHUB_RUN_ID']}"})


def git(repo, *args):
    env = {k: v for k, v in os.environ.items() if k != "GITHUB_TOKEN"}
    return subprocess.check_output(["git", "--no-replace-objects", "-C", repo, *args],
                                   env=env, stderr=subprocess.DEVNULL)


def inspect(repo, base, head):
    commits = git(repo, "rev-list", "--reverse", f"{base}..{head}").splitlines()
    if not commits:
        raise ValueError("No new commits to inspect")
    for raw in commits:
        oid = raw.decode()
        try:
            check_object(b"commit", git(repo, "cat-file", "commit", oid))
        except ValueError as error:
            raise ValueError(f"{oid[:12]}: {error}") from None
    return len(commits)


def check_pr(repo, pr):
    number, base, head = pr["number"], pr["base"]["sha"], pr["head"]["sha"]
    if (type(number) is not int or number < 1 or pr["base"]["repo"]["full_name"] != REPO
            or not all(re.fullmatch("[0-9a-f]{40}", oid) for oid in (base, head))):
        raise ValueError("Invalid pull request metadata")
    report(head, "pending", "Reading commit metadata")
    try:
        # Only the public upstream is contacted. Never fetch a URL supplied by a contributor.
        ref = f"refs/pull/{number}/head"
        git(repo, "fetch", "--no-tags", "--filter=tree:0", f"https://github.com/{REPO}.git",
            base, f"+{ref}:{ref}")
        if git(repo, "rev-parse", ref).decode().strip() != head:
            raise RuntimeError("Pull request changed during inspection")
        count = inspect(repo, base, head)
    except ValueError as error:
        report(head, "failure", str(error)[:140])
        print(f"PR #{number}: {error}")
        return False
    except Exception:
        report(head, "error", "Cannot verify the exact commit range. Please rerun the check.")
        print(f"PR #{number}: could not verify commit range")
        return False
    report(head, "success", f"Verified metadata for {count} commit(s)")
    print(f"PR #{number}: verified {count} commit(s) at {head[:12]}")
    return True


def requests_to_check():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes())
    if os.environ["GITHUB_EVENT_NAME"] == "pull_request_target":
        yield event["pull_request"]
        return
    selection = event["inputs"]["number"]
    if selection == "open":
        page = 1
        while True:
            items = request(f"pulls?state=open&base=master&per_page=100&page={page}")
            yield from items
            if len(items) < 100:
                break
            page += 1
    elif re.fullmatch("[1-9][0-9]*", selection):
        pr = request(f"pulls/{selection}")
        if pr["state"] != "open" or pr["base"]["ref"] != "master":
            raise ValueError("Expected an open pull request targeting master")
        yield pr
    else:
        raise ValueError("Expected an open pull request number or 'open'")


if __name__ == "__main__":
    with TemporaryDirectory() as repo:
        git(repo, "init", "--bare", "-q")
        results = [check_pr(repo, pr) for pr in requests_to_check()]
    sys.exit(0 if results and all(results) else 1)
