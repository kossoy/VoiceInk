#!/bin/bash
set -euo pipefail

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

if ! command -v shellcheck >/dev/null; then
    curl --fail --silent --show-error --location --retry 2 \
        https://github.com/koalaman/shellcheck/releases/download/v0.11.0/shellcheck-v0.11.0.linux.x86_64.tar.xz \
        -o "$T/shellcheck.tar.xz"
    printf '%s  %s\n' 8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 "$T/shellcheck.tar.xz" | sha256sum -c
    tar -xJf "$T/shellcheck.tar.xz" -C "$T" --strip-components=1 shellcheck-v0.11.0/shellcheck
fi
if ! command -v actionlint >/dev/null; then
    curl --fail --silent --show-error --location --retry 2 \
        https://github.com/rhysd/actionlint/releases/download/v1.7.8/actionlint_1.7.8_linux_amd64.tar.gz \
        -o "$T/actionlint.tar.gz"
    printf '%s  %s\n' be92c2652ab7b6d08425428797ceabeb16e31a781c07bc388456b4e592f3e36a "$T/actionlint.tar.gz" | sha256sum -c
    tar -xzf "$T/actionlint.tar.gz" -C "$T" actionlint
fi
export PATH="$T:$PATH"

# Existing scripts intentionally carry literal shell syntax in Xcode settings and fixtures.
shellcheck -e SC2016 .oklabs/ci/*.sh .oklabs/ci/tests/sync.sh
actionlint -ignore 'label "macos-26-intel" is unknown' \
    -ignore 'SC2016:info:' -ignore 'SC2129:style:' .github/workflows/oklabs-*.yml
printf '%s\n' 'self-hosted-runner:' '  labels: [light]' > "$T/forgejo.yaml"
actionlint -config-file "$T/forgejo.yaml" \
    -ignore 'specifying action "https://code.forgejo.org/actions/checkout@v4" in invalid format' \
    .forgejo/workflows/*.yml
