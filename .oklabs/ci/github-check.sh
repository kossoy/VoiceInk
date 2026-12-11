#!/bin/bash
# Publish an exact candidate, or reconcile PR checks without a long-running job.
set -euo pipefail
here="$(dirname "$0")"

github_read_token() {
    python3 "$here/../baldr/gh-app-token" \
        "$APP_CLIENT_ID" <(printf '%s' "$APP_KEY_B64" | base64 --decode) kossoy/VoiceInk --read
}

case ${1:-} in
    --reconcile)
        GITHUB_READ_TOKEN="$(github_read_token)"
        export GITHUB_READ_TOKEN
        unset APP_KEY_B64
        exec python3 "$here/forgejo-tracker.py" reconcile-macos
        ;;
    ''|--publish-only) ;;
    *) echo 'Unknown macOS check mode' >&2; exit 64 ;;
esac
: "${SOURCE_SHA:?}" "${MIRROR_BRANCH:?}"
[[ "$MIRROR_BRANCH" =~ ^ci/(pr-[0-9]+|upstream)-[0-9a-f]{12}$ ]]

MIRROR_MODE=live bash "$here/github-mirror.sh"
if [[ ${1:-} == --publish-only ]]; then exit 0; fi

# The nightly upstream promotion still consumes the synchronous result.
api=https://api.github.com/repos/kossoy/VoiceInk/actions/workflows/oklabs-test.yml/runs
deadline=$((SECONDS + 5400))
refresh_at=0
last_url=

while (( SECONDS < deadline )); do
    if (( SECONDS >= refresh_at )); then
        read_token=$(github_read_token)
        refresh_at=$((SECONDS + 2700))
    fi
    if response=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github+json' -K /dev/fd/3 --get "$api" \
        --data-urlencode "branch=$MIRROR_BRANCH" --data-urlencode "head_sha=$SOURCE_SHA" \
        --data-urlencode 'event=push' --data-urlencode 'per_page=1' \
        3< <(printf 'header = "Authorization: Bearer %s"\n' "$read_token")); then
        run=$(jq -c --arg sha "$SOURCE_SHA" --arg branch "$MIRROR_BRANCH" \
            '.workflow_runs[] | select(.head_sha == $sha and .head_branch == $branch)' <<<"$response")
        if [[ -n "$run" ]]; then
            url=$(jq -er .html_url <<<"$run")
            if [[ -n "${GITHUB_OUTPUT:-}" && "$url" != "$last_url" ]]; then
                printf 'url=%s\n' "$url" >> "$GITHUB_OUTPUT"
                last_url=$url
            fi
            if [[ "$(jq -r .status <<<"$run")" == completed ]]; then
                conclusion=$(jq -r .conclusion <<<"$run")
                printf 'GitHub macOS checks: %s (%s)\n' "$conclusion" "$url"
                [[ "$conclusion" == success ]]
                exit
            fi
        fi
    fi
    sleep 45
done
echo "Timed out waiting for oklabs-test on $SOURCE_SHA ($MIRROR_BRANCH)" >&2
exit 1
