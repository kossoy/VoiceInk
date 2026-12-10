# baldr: upstream conflict auto-resolver

The resolver runs as a systemd user service on the Linux builder. Install the reference
scripts and units from this directory and `.oklabs/ci/forgejo-tracker.py`:

```bash
install -D -m 755 .oklabs/baldr/voiceink-oklabs-autoresolve ~/.local/bin/voiceink-oklabs-autoresolve
install -D -m 644 .oklabs/ci/forgejo-tracker.py ~/.local/libexec/voiceink-forgejo-tracker.py
install -D -m 644 .oklabs/baldr/voiceink-oklabs-autoresolve.service ~/.config/systemd/user/voiceink-oklabs-autoresolve.service
install -D -m 644 .oklabs/baldr/voiceink-oklabs-autoresolve.timer ~/.config/systemd/user/voiceink-oklabs-autoresolve.timer
systemctl --user daemon-reload
systemctl --user enable --now voiceink-oklabs-autoresolve.timer
```

Set `VIAR_FORGEJO_SERVER_URL` in a user-service drop-in before enabling the timer.
The resolver needs `~/.local/bin/oklabs-agent` and `~/.local/bin/secret`. It reads the
Forgejo bot token from Infisical `services:/forgejo/OKLABS_BOT_PAT` for authenticated Git
operations and issue comments. The upstream fetch remains anonymous HTTPS. See Sync and
Auto-resolve in `.oklabs/README.md`.
