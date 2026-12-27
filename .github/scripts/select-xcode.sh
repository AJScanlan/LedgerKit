#!/bin/bash
#
# Prints the developer directory of the newest installed Xcode with a macOS 27
# or later SDK. Both CI jobs run it. It changes nothing, so it is safe to run
# locally:
#
#   .github/scripts/select-xcode.sh
#
# Newest means the greatest SDK version, then the greatest SDK build. Comparing
# only the major version tied 27.0 with 27.3 and kept the first match, so CI ran
# on the older SDK and `sdkBuildIsPinned` passed against a stale pin (M9-PLAN
# D72).
#
# CI takes the newest rather than a pinned Xcode on purpose. When the runner
# gains a new SDK, `sdkBuildIsPinned` fails, and that is how we find out.
#
# A beta build sorts above the release of the same version (26A5419a, 26A425).
# If a runner ever has both, the pin fails instead of passing falsely.
#
# XCODE_SEARCH_DIR replaces /Applications, for testing this script.
set -euo pipefail

best=""
best_key="0"
for candidate in "${XCODE_SEARCH_DIR:-/Applications}"/Xcode*.app; do
  developer="$candidate/Contents/Developer"
  [ -d "$developer" ] || continue
  if ! version=$(DEVELOPER_DIR="$developer" xcrun --sdk macosx --show-sdk-version 2>/dev/null) ||
    ! build=$(DEVELOPER_DIR="$developer" xcrun --sdk macosx --show-sdk-build-version 2>/dev/null); then
    echo "  $candidate → skipped, it can't report a macOS SDK" >&2
    continue
  fi
  echo "  $candidate → macOS SDK $version build $build" >&2
  key="$version $build"
  if [ "$key" != "$best_key" ] && [ "$(printf '%s\n%s\n' "$best_key" "$key" | sort -V | tail -1)" = "$key" ]; then
    best_key=$key
    best=$developer
  fi
done

major=${best_key%%.*}
if [ "$major" -lt 27 ]; then
  echo "::error::No installed Xcode ships the macOS 27 SDK (best found: $best_key)." >&2
  echo "LedgerKit compiles against it: Session/ references 27 API behind" >&2
  echo "#available. Install Xcode 27, or point the CI_RUNNER repository" >&2
  echo "variable at a runner that has it." >&2
  exit 1
fi

echo "Using $best (macOS SDK $best_key)" >&2
echo "$best"
