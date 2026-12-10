#!/bin/bash
set -euo pipefail

repo=kossoy/VoiceInk
url="https://github.com/$repo.git"
destination=refs/heads/main
: "${SOURCE_SHA:?source commit required}"
: "${APP_CLIENT_ID:?GitHub App client ID required}"
: "${APP_KEY_B64:?GitHub App key required}"
[[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ && "$(git rev-parse HEAD)" == "$SOURCE_SHA" ]] || {
    echo 'Mirror checkout does not match the triggering commit' >&2
    exit 1
}

# The showcase is public. Inspect its current tip before minting a write token.
git fetch --no-tags "$url" "$destination"
git merge-base --is-ancestor FETCH_HEAD "$SOURCE_SHA" || {
    echo 'GitHub main has diverged; refusing to update it' >&2
    exit 1
}

MIRROR_TOKEN=$(python3 "$(dirname "$0")/../baldr/gh-app-token" \
    "$APP_CLIENT_ID" <(printf '%s' "$APP_KEY_B64" | base64 --decode) "$repo" --installation-permissions)
export MIRROR_TOKEN
unset APP_KEY_B64

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cat > "$T/askpass" <<'SH'
#!/bin/sh
case "$1" in
    *Username*) printf '%s\n' x-access-token ;;
    *) printf '%s\n' "$MIRROR_TOKEN" ;;
esac
SH
chmod 700 "$T/askpass"
GIT_ASKPASS="$T/askpass" GIT_TERMINAL_PROMPT=0 \
    git -c credential.helper= -c push.followTags=false push --dry-run "$url" "$SOURCE_SHA:$destination"
