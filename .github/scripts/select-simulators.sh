#!/bin/bash
# Prints the identifiers of the simulators the iOS suite runs on, one per line:
#
#   1. an iPhone on iOS 27.0, the oldest system the 27-gated tests support
#   2. an iPhone on the newest iOS 27 installed, for tests gated on a later 27.x
#
# Fails, rather than printing fewer, when either is missing. The second must be
# at least `newest_floor`: on anything older, the tests gated above 27.0 skip and
# the job is green without having run them (M6-PLAN D36). Raise the floor when a
# test is gated on a later release.
#
# Prints identifiers because a name is ambiguous: a runner can hold two runtimes
# with the same version and different devices.
set -euo pipefail

newest_floor=27.2

# "<version> <identifier> <name>" for each available iPhone on iOS 27, by version and
# then name, so that a new runner image doesn't change the device.
phones=$(xcrun simctl list devices available --json | jq -r '
  .devices | to_entries[]
  | (.key | capture("SimRuntime\\.iOS-(?<major>27)-(?<minor>[0-9]+)")) as $os
  | .value[] | select(.name | startswith("iPhone"))
  | "\($os.major).\($os.minor) \(.udid) \(.name)"' | sort -k1,1V -k3)

echo "Available iPhones on iOS 27:" >&2
echo "${phones:-none}" | sed 's/^/  /' >&2

oldest=$(awk '$1 == "27.0" { print; exit }' <<<"$phones")
if [ -z "$oldest" ]; then
  echo "::error::No iPhone simulator on iOS 27.0." >&2
  exit 1
fi

newest_version=$(tail -1 <<<"$phones" | cut -d' ' -f1)
newest=$(awk -v v="$newest_version" '$1 == v { print; exit }' <<<"$phones")
if [ "$(printf '%s\n' "$newest_floor" "$newest_version" | sort -V | head -1)" != "$newest_floor" ]; then
  echo "::error::The newest iOS 27 simulator is $newest_version, and tests gated on $newest_floor would skip." >&2
  exit 1
fi

for phone in "$oldest" "$newest"; do
  echo "Using $phone" >&2
  cut -d' ' -f2 <<<"$phone"
done
