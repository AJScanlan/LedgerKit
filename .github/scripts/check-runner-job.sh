#!/bin/bash
# Decides whether the self-hosted CI Mac may run a job, and kills the job if not.
#
# The repo is public, so a fork's pull request can carry its own ci.yml that
# asks for this Mac. Nothing in the repo can stop that, so the check runs on
# the Mac: the runner calls an installed, root-owned copy of this file before
# a job's first step, through ACTIONS_RUNNER_HOOK_JOB_STARTED. After editing
# this file, install it again (Documentation/CI-RUNNER.md).
#
# It allows a job only if AJScanlan triggered it, by a push to this repo, a
# pull request whose branch is in this repo, the weekly schedule or a manual
# run. Anything else, including an event it can't read, is refused.
#
# Exiting 1 is not enough to refuse. The runner marks the job failed, but
# still runs every step that says `if: always()`. So a refusal kills the
# parent process, Runner.Worker, which runs the steps.
#
# Usage: called by the runner, with no arguments. Reads GITHUB_REPOSITORY,
# GITHUB_ACTOR, GITHUB_EVENT_NAME and GITHUB_EVENT_PATH.
# Exit status: 0 if the job may run.
set -uo pipefail
PATH=/usr/bin:/bin

repository=AJScanlan/LedgerKit
owner=AJScanlan

# Kills the job, giving the reason in $1. The pause lets the runner send the
# message to GitHub first; no step can start while this script is running.
refuse() {
  echo "::error::This Mac refused the job: $1"
  sleep 2
  kill -KILL "$PPID"
  exit 1
}

[ "${GITHUB_REPOSITORY:-}" = "$repository" ] || refuse "it is not from $repository"
[ "${GITHUB_ACTOR:-}" = "$owner" ] || refuse "$owner did not trigger it"

case "${GITHUB_EVENT_NAME:-}" in
  # Only this repo's own branches can raise these.
  push | schedule | workflow_dispatch) ;;
  pull_request)
    # Empty if the fork was deleted or the payload can't be read.
    head=$(jq -r '.pull_request.head.repo.full_name // ""' "${GITHUB_EVENT_PATH:-}") || head=
    [ "$head" = "$repository" ] || refuse "its branch is not in $repository"
    ;;
  *) refuse "its event is not one that may run here" ;;
esac

echo "This Mac accepted the job."
