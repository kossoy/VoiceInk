#!/usr/bin/env python3
"""Notify the Forgejo upstream-sync issue and manage resolver pull requests."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import quote, urlencode
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

server = (os.environ.get("FORGEJO_SERVER_URL") or os.environ["GITHUB_SERVER_URL"]).rstrip("/")
repo = os.environ.get("FORGEJO_REPOSITORY") or os.environ["GITHUB_REPOSITORY"]
token = os.environ["FORGEJO_TOKEN"]


def api(path, method="GET", payload=None):
    request = Request(
        f"{server}/api/v1/repos/{repo}/{path}",
        data=json.dumps(payload).encode() if payload is not None else None,
        method=method,
        headers={"Authorization": f"token {token}", "Content-Type": "application/json"},
    )
    with urlopen(request, timeout=20) as response:
        data = response.read()
        return json.loads(data) if data else None


def pages(path, **query):
    for page in range(1, 1000):
        batch = api(path + "?" + urlencode(dict(query, page=page, limit=50)))
        yield from batch
        if len(batch) < 50:
            return
    raise RuntimeError(f"Pagination limit exceeded: {path}")


def issues():
    return pages("issues", state="open", type="issues", labels="oklabs-sync")


def label():
    return next(item["id"] for item in pages("labels") if item["name"] == "oklabs-sync")


def notify(body):
    issue = next(issues(), None)
    if issue:
        api(f"issues/{issue['number']}/comments", "POST", {"body": body})
    else:
        api("issues", "POST", {"title": "Upstream sync needs attention", "body": body, "labels": [label()]})


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def sync_failure():
    if os.environ.get("DRY_RUN") == "true":
        return
    result = Path(os.environ["SYNC_RESULT"])
    details = result.read_text()[:4000] if result.is_file() else "Candidate preparation, validation or promotion failed."
    run_url = f"{server}/{repo}/actions/runs/{os.environ['GITHUB_RUN_NUMBER']}"
    notify(f"Upstream sync failed. [Forgejo run]({run_url})\n\n```text\n{details.replace('```', '')}\n```")


def macos_candidate(pr):
    head = pr["head"]
    sha = head["sha"]
    if (pr["state"] != "open" or pr["base"]["ref"] != "main" or not head["repo"]
            or head["repo"]["full_name"].casefold() != repo.casefold()
            or not re.fullmatch(r"[0-9a-f]{40}", sha)):
        return None
    return sha, f"ci/pr-{pr['number']}-{sha[:12]}"


def macos_pr():
    number = os.environ["PR_NUMBER"]
    if not re.fullmatch(r"[1-9][0-9]*", number):
        sys.exit("Invalid PR number")
    candidate = macos_candidate(api(f"pulls/{number}"))
    if not candidate:
        sys.exit("Expected an open same-repository PR to main")
    sha, branch = candidate
    if os.environ.get("EVENT_HEAD") not in (None, "", sha):
        sys.exit("PR head moved since the triggering event")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"number={number}\nsha={sha}\nbranch={branch}", file=output)


def set_status(sha, state, url=""):
    api(f"statuses/{sha}", "POST", {"state": state, "context": "ci/macos", "target_url": url})


def github_run(sha, branch):
    query = urlencode(dict(head_sha=sha, branch=branch, event="push", per_page=1))
    request = Request(
        "https://api.github.com/repos/kossoy/VoiceInk/actions/workflows/oklabs-test.yml/runs?" + query,
        headers={"Authorization": f"Bearer {os.environ['GITHUB_READ_TOKEN']}",
                 "Accept": "application/vnd.github+json"},
    )
    with urlopen(request, timeout=20) as response:
        runs = json.load(response)["workflow_runs"]
    return next((run for run in runs if run["head_sha"] == sha and run["head_branch"] == branch), None)


def reconcile_macos():
    errors = False
    for pr in pages("pulls", state="open"):
        candidate = macos_candidate(pr)
        if not candidate:
            continue
        sha, branch = candidate
        try:
            statuses = api(f"commits/{sha}/status")["statuses"]
            current = next((item for item in statuses if item["context"] == "ci/macos"), None)
            # The publisher owns failures without a run URL. A known GitHub run may be retried.
            if not current or (current["status"] != "pending" and not current["target_url"]):
                continue
            run = github_run(sha, branch)
            if not run:
                continue
            state = "pending"
            if run["status"] == "completed":
                state = "success" if run["conclusion"] == "success" else "failure"
            url = run["html_url"]
            if (state, url) != (current["status"], current["target_url"]):
                set_status(sha, state, url)
                print(f"PR #{pr['number']} at {sha[:12]}: {state} ({url})")
        except URLError as error:
            print(f"PR #{pr['number']}: status lookup failed: {error}", file=sys.stderr)
            errors = True
    if errors:
        sys.exit(1)


action = sys.argv[1]
if action == "sync-failed":
    sync_failure()
elif action == "close-sync":
    for issue in list(issues()):
        api(f"issues/{issue['number']}", "PATCH", {"state": "closed"})
elif action == "resolver-failed":
    details = "\n".join(f"{key.title()}: {os.environ.get(key, '')[:500]}" for key in ("UPSTREAM", "SUBJECT", "FILES", "REASON", "RESOLVER_RUN"))
    notify(f"Auto-resolver failed.\n\n```text\n{details.replace('```', '')}\n```")
elif action == "open-resolver-pr":
    branch = os.environ["HEAD_REF"]
    if not re.fullmatch(r"oklabs/auto-resolve/[0-9a-f]{10}", branch):
        sys.exit("Invalid resolver branch")
    existing = next((pr for pr in pages("pulls", state="open", base="main")
                     if pr["head"]["ref"] == branch and pr["head"]["repo"]["full_name"] == repo), None)
    # A follow-up fix pushed to an open resolver PR is not a merge commit and needs nothing here.
    if not existing:
        upstream = git("rev-parse", "HEAD^2")
        if not upstream.startswith(branch.rsplit("/", 1)[1]):
            sys.exit("Resolver branch does not match the merge's upstream parent")
        pr = api("pulls", "POST", {"base": "main", "head": branch, "title": git("log", "-1", "--format=%s"),
                                   "body": git("log", "-1", "--format=%b") + "\n\nMerge with a merge commit to retain upstream ancestry."})
        notify(f"Auto-resolver opened [PR #{pr['number']}]({pr['html_url']}) for `{upstream}`.")
elif action == "delete-resolver-branch":
    branch = os.environ["HEAD_REF"]
    if not re.fullmatch(r"oklabs/auto-resolve/[0-9a-f]{10}", branch):
        sys.exit("Invalid resolver branch")
    try:
        api(f"branches/{quote(branch, safe='')}", "DELETE")
    except HTTPError as error:
        # A merge that already deleted the branch leaves nothing to do.
        if error.code != 404:
            raise
elif action == "macos-pr":
    macos_pr()
elif action == "reconcile-macos":
    reconcile_macos()
elif action == "status":
    sha, state = sys.argv[2:4]
    if not re.fullmatch(r"[0-9a-f]{40}", sha) or state not in {"pending", "success", "failure"}:
        sys.exit("Invalid macOS status")
    set_status(sha, state, os.environ.get("CHECK_URL", ""))
else:
    sys.exit(f"Unknown tracker action: {action}")
