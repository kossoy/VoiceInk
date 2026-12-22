#!/bin/bash
# Ship cohere-metal's kernels as source files, which is how its engine loads them.
#
# The package declares them as `.copy` resources and compiles them on the user's Mac as Metal 4.
# Xcode 27 copies them into the resource bundle. Xcode 26 compiles them at build time for the
# package's macOS 15 target, which fails, and a metallib would not satisfy the engine anyway.
# So CI excludes them from the build and puts the sources into the bundle itself.
#
# Usage, from the repository root:
#   metal-sources.sh excluded <SourcePackages>        file names for EXCLUDED_SOURCE_FILE_NAMES
#   metal-sources.sh install <SourcePackages> <App>   copy the sources into the app and check them
# Both do nothing while the app does not depend on cohere-metal.
set -euo pipefail

resolved=VoiceInk.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
mode="${1:?}"
checkouts="${2:?}/checkouts"
package="$checkouts/cohere-metal"
sources="$package/Sources/CohereMetal"

[[ -f "$resolved" ]] || { echo "error: $resolved not found; run from the repository root" >&2; exit 1; }
grep -Eq '"identity" *: *"cohere-metal"' "$resolved" || exit 0

names="$(sed -n '/^[[:space:]]*\/\//d; s/\.copy(/\
&/g; p' "$package/Package.swift" | sed -n 's/^\.copy("\([A-Za-z0-9_-]*\.metal\)").*/\1/p')"
[[ -n "$names" ]] || { echo "error: cohere-metal no longer declares .copy Metal sources; review $0" >&2; exit 1; }
for name in $names; do
    [[ -f "$sources/$name" ]] || { echo "error: missing kernel source: $sources/$name" >&2; exit 1; }
done

case "$mode" in
    excluded)
        # The exclusion matches by file name in every target, so a second match would silently drop it.
        for name in $names; do
            matches="$(find "$checkouts" VoiceInk -type f -name "$name")"
            [[ "$matches" == "$sources/$name" ]] || {
                printf 'error: %s is not unique, excluding it would affect another target:\n%s\n' "$name" "$matches" >&2
                exit 1
            }
        done
        # shellcheck disable=SC2086
        echo $names
        ;;
    install)
        bundle="${3:?}/Contents/Resources/cohere-metal_CohereMetal.bundle"
        [[ -d "$bundle/Contents" ]] || { echo "error: resource bundle missing: $bundle" >&2; exit 1; }
        mkdir -p "$bundle/Contents/Resources"
        for name in $names; do
            # SwiftPM checkouts are read-only; the shipped copy must stay replaceable.
            install -m 644 "$sources/$name" "$bundle/Contents/Resources/$name"
            cmp "$sources/$name" "$bundle/Contents/Resources/$name"
            echo "kernel source in app: $name"
        done
        ;;
    *) echo "error: unknown mode: $mode" >&2; exit 64 ;;
esac
