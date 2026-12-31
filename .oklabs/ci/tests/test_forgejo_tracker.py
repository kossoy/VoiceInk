"""Run forgejo-tracker.py open-resolver-pr against a local mock of the Forgejo API."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

TRACKER = Path(__file__).resolve().parents[1] / "forgejo-tracker.py"
REPO = "Example/App"


class OpenResolverPRTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)
        self.git("init", "-q", "-b", "main")
        self.commit("base")
        self.git("checkout", "-q", "-b", "upstream")
        self.commit("upstream change")
        self.upstream = self.git("rev-parse", "HEAD")
        self.branch = f"oklabs/auto-resolve/{self.upstream[:10]}"
        self.git("checkout", "-q", "main")
        self.commit("fork change")
        self.git("merge", "-q", "--no-ff", "-m", "Merge upstream", "upstream")

        self.pulls, self.posts = [], []
        test = self

        class Handler(BaseHTTPRequestHandler):
            def reply(self, payload):
                data = json.dumps(payload).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                path = self.path.split("?")[0]
                if path.endswith("/pulls"):
                    self.reply(test.pulls)
                elif path.endswith("/issues"):
                    self.reply([{"number": 7}])
                else:
                    self.send_error(404)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                test.posts.append((self.path.split(f"/{REPO}/")[1], body))
                self.reply({"number": 8, "html_url": "http://example.invalid/pulls/8"})

            def log_message(self, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.url = f"http://127.0.0.1:{server.server_port}"

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
            cwd=self.work, text=True).strip()

    def commit(self, message):
        self.git("commit", "-q", "--allow-empty", "-m", message)

    def open_pr(self, branch=None):
        environment = dict(os.environ, FORGEJO_SERVER_URL=self.url, FORGEJO_REPOSITORY=REPO,
                           FORGEJO_TOKEN="test", HEAD_REF=branch or self.branch, no_proxy="127.0.0.1")
        return subprocess.run([sys.executable, str(TRACKER), "open-resolver-pr"], cwd=self.work,
                              env=environment, text=True, capture_output=True, timeout=30)

    def test_merge_commit_opens_and_reports_a_pr(self):
        result = self.open_pr()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([path for path, _ in self.posts], ["pulls", "issues/7/comments"])
        self.assertEqual(self.posts[0][1]["head"], self.branch)
        self.assertIn(self.upstream, self.posts[1][1]["body"])

    def test_follow_up_commit_on_an_open_pr_is_a_no_op(self):
        self.pulls.append({"head": {"ref": self.branch, "repo": {"full_name": REPO}}})
        self.commit("follow-up fix")
        result = self.open_pr()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.posts, [])

    def test_no_pr_is_opened_without_a_merge_commit(self):
        self.commit("not a merge")
        self.assertNotEqual(self.open_pr().returncode, 0)
        self.assertEqual(self.posts, [])

    def test_no_pr_is_opened_for_another_upstream_commit(self):
        self.assertNotEqual(self.open_pr("oklabs/auto-resolve/0000000000").returncode, 0)
        self.assertEqual(self.posts, [])


if __name__ == "__main__":
    unittest.main()
