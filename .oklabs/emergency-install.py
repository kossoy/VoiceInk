#!/usr/bin/env python3
"""Build a pinned VoiceInk source and verify the signed on-disk installation."""

import argparse
from datetime import datetime, timezone
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def run(*args, **kw):
    return subprocess.run(args, check=True, **kw)


def source_info(app, source):
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("OKLabsSourceRevision") != source or not info.get("CFBundleVersion"):
        raise ValueError(f"{app.name} does not contain the requested source")
    run("codesign", "--verify", "--deep", "--strict", str(app), stdout=sys.stderr)
    return info["CFBundleVersion"]


def ensure_stopped():
    status = subprocess.run(["pgrep", "-x", "VoiceInk"], capture_output=True).returncode
    if status != 1:
        raise ValueError("VoiceInk is running or its process state is unreadable")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True)
    parser.add_argument("--dry-run", action="store_true")
    options = parser.parse_args()
    source = options.source
    if not re.fullmatch(r"[0-9a-f]{40}", source):
        parser.error("--source must be an exact full SHA")
    run("git", "-C", str(ROOT), "cat-file", "-e", source + "^{commit}")
    if options.dry_run:
        print(f"DRY RUN: build and sign {source}, require stopped VoiceInk, install through the existing updater, verify the installed SHA")
        return 0
    if sys.platform != "darwin":
        raise ValueError("run the install on the target Mac")
    ensure_stopped()
    app = Path.home() / "Applications/VoiceInk.app"
    with tempfile.TemporaryDirectory(prefix="voiceink-emergency-") as work:
        checkout = Path(work) / "src"
        output = Path(work) / "build"
        run("git", "-C", str(ROOT), "worktree", "add", "--detach", str(checkout), source, stdout=sys.stderr)
        try:
            env = {**os.environ, "OKLABS_LOCAL_OUTPUT_DIR": str(output), "OKLABS_LOCAL_DERIVED_DATA": str(Path(work) / "derived")}
            build = ["bash", str(checkout / ".oklabs/build-local.sh")]
            # A heavy build on a shared Mac waits for the machine's build queue when it has one.
            lease = Path.home() / ".local/bin/machine-lease"
            if lease.exists():
                build = [str(lease), "build", "--machine", "m4", "--project", "voiceink",
                         "--what", "VoiceInk: срочная сборка " + source[:8], "--minutes", "30",
                         "--priority", "showstopper", "--"] + build
            run(*build, env=env, stdout=sys.stderr)
            signed = output / app.name
            source_info(signed, source)
            ensure_stopped()
            run("bash", str(ROOT / ".oklabs/autoupdate/voiceink-oklabs-update"), "--local", str(signed),
                env={**os.environ, "VOICEINK_REQUIRE_STOPPED": "1", "VOICEINK_NO_OPEN": "1"}, stdout=sys.stderr)
            build = source_info(app, source)
        finally:
            run("git", "-C", str(ROOT), "worktree", "remove", "--force", str(checkout), stdout=sys.stderr)
    print(f"INSTALLED: voiceink {source} {build} M4 {datetime.now(timezone.utc).isoformat()}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"VoiceInk emergency install: {error}")
