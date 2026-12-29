#!/usr/bin/env bash
# Self-test for check-runner-job.sh, which keeps untrusted jobs off the
# self-hosted CI Mac. `ci.yml` runs it on a hosted Linux runner.
#
# Each case runs the check from a parent shell that stands in for the runner's
# worker process and then tries to run a step, as the runner does for
# `if: always()`. A refused job must never reach that step.
#
#   .github/scripts/test-check-runner-job.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

ours=AJScanlan/LedgerKit
echo "{\"pull_request\":{\"head\":{\"repo\":{\"full_name\":\"$ours\"}}}}" >"$tmp/ours.json"
echo '{"pull_request":{"head":{"repo":{"full_name":"someone/LedgerKit"}}}}' >"$tmp/fork.json"
echo '{"pull_request":{"head":{"repo":null}}}' >"$tmp/deleted.json"
echo 'not json' >"$tmp/broken.json"
echo '{}' >"$tmp/empty.json"

# Runs one job and records whether its step ran.
#   $1 case name, $2 repository, $3 actor, $4 event, $5 payload file
job() {
  env -i PATH="$PATH" GITHUB_REPOSITORY="$2" GITHUB_ACTOR="$3" \
    GITHUB_EVENT_NAME="$4" GITHUB_EVENT_PATH="$tmp/$5" \
    bash -c '"$1"; echo "exit $?" >"$2"' worker \
    "$here/check-runner-job.sh" "$tmp/$1.step" >"$tmp/$1.log" 2>&1 || true
}

allowed='push own-pr schedule dispatch'
refused='fork-pr fork-pr-by-owner deleted-fork broken-payload missing-payload
other-actor other-actor-schedule other-repo no-repo other-event'

# A refusal pauses before it kills, so the cases run side by side.
{
  job push "$ours" AJScanlan push empty.json &
  job own-pr "$ours" AJScanlan pull_request ours.json &
  job schedule "$ours" AJScanlan schedule empty.json &
  job dispatch "$ours" AJScanlan workflow_dispatch empty.json &
  job fork-pr "$ours" someone pull_request fork.json &
  # The owner can push to a fork's branch, which makes them the actor.
  job fork-pr-by-owner "$ours" AJScanlan pull_request fork.json &
  job deleted-fork "$ours" AJScanlan pull_request deleted.json &
  job broken-payload "$ours" AJScanlan pull_request broken.json &
  job missing-payload "$ours" AJScanlan pull_request missing.json &
  job other-actor "$ours" someone push empty.json &
  job other-actor-schedule "$ours" someone schedule empty.json &
  # Whisper has its own runner, so its jobs are refused like any other repo's.
  job other-repo AJScanlan/whisper AJScanlan push empty.json &
  job no-repo '' AJScanlan push empty.json &
  job other-event "$ours" AJScanlan pull_request_target ours.json &
  wait
} 2>/dev/null

failures=0
fail() { printf 'FAIL: %s\n' "$1" >&2; failures=$((failures + 1)); }

for name in $allowed; do
  [[ "$(cat "$tmp/$name.step" 2>/dev/null)" == "exit 0" ]] ||
    fail "$name was refused: $(cat "$tmp/$name.log")"
done
for name in $refused; do
  [[ ! -e "$tmp/$name.step" ]] || fail "$name reached the job's steps"
  grep -q 'This Mac refused the job' "$tmp/$name.log" ||
    fail "$name gave no reason: $(cat "$tmp/$name.log")"
done

if (( failures > 0 )); then
  printf '%d check(s) failed.\n' "$failures" >&2
  exit 1
fi
printf 'check-runner-job.sh self-test passed (%d allowed, %d refused).\n' \
  "$(wc -w <<<"$allowed")" "$(wc -w <<<"$refused")"
