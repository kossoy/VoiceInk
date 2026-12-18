#!/usr/bin/env bash
# Resolve the app's Swift packages from Package.resolved, retrying transient network
# failures (hosted macOS runners sometimes lose DNS mid-clone, e.g. mlx submodules).
# Usage: resolve-packages.sh [cloned-source-packages-dir]
set -uo pipefail
dir=${1:-.build/SourcePackages}
attempts=${OKLABS_RESOLVE_ATTEMPTS:-3}
log=$(mktemp)
trap 'rm -f "$log"' EXIT
for ((i = 1; i <= attempts; i++)); do
  if xcodebuild -resolvePackageDependencies -project VoiceInk.xcodeproj -scheme VoiceInk \
      -clonedSourcePackagesDirPath "$dir" -onlyUsePackageVersionsFromResolvedFile \
      -skipPackagePluginValidation -skipMacroValidation >"$log" 2>&1; then
    tail -20 "$log"
    exit 0
  fi
  tail -40 "$log"
  ((i < attempts)) || break
  echo "::warning::Swift package resolution failed (attempt $i/$attempts); retrying from a clean package cache"
  # A failed clone leaves checkouts and SwiftPM's repository cache inconsistent.
  rm -rf "$dir/checkouts" "$dir/repositories" "$HOME/Library/Caches/org.swift.swiftpm/repositories"
  sleep $((30 * i))
done
echo "::error::Swift package resolution failed after $attempts attempts"
exit 1
