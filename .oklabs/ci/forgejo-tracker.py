#!/usr/bin/env python3
"""Notify the Forgejo upstream-sync issue and manage resolver pull requests."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import quote, urlencode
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
    upstream = git("rev-parse", "HEAD^2")
    if not upstream.startswith(branch.rsplit("/", 1)[1]):
        sys.exit("Resolver branch does not match the merge's upstream parent")
    existing = next((pr for pr in pages("pulls", state="open", base="main")
                     if pr["head"]["ref"] == branch and pr["head"]["repo"]["full_name"] == repo), None)
    if not existing:
        pr = api("pulls", "POST", {"base": "main", "head": branch, "title": git("log", "-1", "--format=%s"),
                                   "body": git("log", "-1", "--format=%b") + "\n\nMerge with a merge commit to retain upstream ancestry."})
        notify(f"Auto-resolver opened [PR #{pr['number']}]({pr['html_url']}) for `{upstream}`.")
elif action == "delete-resolver-branch":
    branch = os.environ["HEAD_REF"]
    if not re.fullmatch(r"oklabs/auto-resolve/[0-9a-f]{10}", branch):
        sys.exit("Invalid resolver branch")
    api(f"branches/{quote(branch, safe='')}", "DELETE")
elif action == "status":
    sha, state = sys.argv[2:4]
    if not re.fullmatch(r"[0-9a-f]{40}", sha) or state not in {"pending", "success", "failure"}:
        sys.exit("Invalid macOS status")
    api(f"statuses/{sha}", "POST", {"state": state, "context": "ci/macos", "target_url": os.environ.get("CHECK_URL", "")})
else:
    sys.exit(f"Unknown tracker action: {action}")
