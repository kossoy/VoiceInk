#!/bin/bash
set -euo pipefail

repo=kossoy/VoiceInk
url="https://github.com/$repo.git"
destination="refs/heads/${MIRROR_BRANCH:-main}"
mode="${MIRROR_MODE:-dry-run}"
: "${SOURCE_SHA:?source commit required}"
: "${APP_CLIENT_ID:?GitHub App client ID required}"
: "${APP_KEY_B64:?GitHub App key required}"
[[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ && "$(git rev-parse HEAD)" == "$SOURCE_SHA" ]] || {
    echo 'Mirror checkout does not match the triggering commit' >&2
    exit 1
}

case "$destination" in
    refs/heads/main|refs/heads/ci/*) ;;
    *) echo 'Only main and ci/ branches may be mirrored' >&2; exit 1 ;;
esac
git check-ref-format "$destination"
case "$mode" in
    dry-run) push_options=(--dry-run) ;;
    live) push_options=() ;;
    *) echo 'Invalid mirror mode' >&2; exit 1 ;;
esac

# The showcase is public. Inspect its current tip before minting a write token.
remote_ref=$(git ls-remote --refs "$url" "$destination")
if [[ -n "$remote_ref" ]]; then
    git fetch --no-tags "$url" "$destination"
    git merge-base --is-ancestor FETCH_HEAD "$SOURCE_SHA" || {
        echo "GitHub $destination has diverged; refusing to update it" >&2
        exit 1
    }
elif [[ "$destination" == refs/heads/main ]]; then
    echo 'GitHub main is missing; refusing to recreate it' >&2
    exit 1
fi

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
    git -c credential.helper= -c push.followTags=false push "${push_options[@]}" "$url" "$SOURCE_SHA:$destination"
