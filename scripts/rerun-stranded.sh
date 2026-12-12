#!/usr/bin/env bash
# Runs again the jobs of a workflow run that never got a machine.
#
# GitHub gives up on a job after about 15 minutes without a macOS runner
# ("The job was not acquired by Runner of type hosted even after multiple
# attempts") and cancels it. Rerunning is all there is to do, so this does
# it, waits for that attempt, and goes on until the run gets its machines.
# It stops when the run failed for another reason, a newer run of the same
# workflow on the branch supersedes it, the branch is gone, or after
# MAX_ATTEMPTS attempts of a run (counted by GitHub, so the budget holds
# across the watchers that each completion starts).
#
# On the default branch, a stranded run whose commit is no longer the
# branch's newest is not rerun: its release could not tag that commit once
# main has changed its workflows since (GITHUB_TOKEN gets HTTP 403). It
# dispatches the workflow on the branch instead, so main's newest commit,
# which holds the stranded one's changes, builds and releases, and it
# follows that run.
#
#   GH_TOKEN=... GITHUB_REPOSITORY=owner/repo scripts/rerun-stranded.sh <run id>
set -euo pipefail

repo=${GITHUB_REPOSITORY:?}
run=${1:?run id}
max=${MAX_ATTEMPTS:-6}
default=$(gh api "repos/$repo" --jq .default_branch)

while :; do
    # Returns at once when the run is already done.
    gh run watch "$run" -R "$repo" --interval 30 >/dev/null 2>&1 || true

    read -r status conclusion attempt workflow branch sha < <(gh api "repos/$repo/actions/runs/$run" \
        --jq '"\(.status) \(.conclusion) \(.run_attempt) \(.workflow_id) \(.head_branch) \(.head_sha)"')
    if [ "$status" != completed ]; then sleep 30; continue; fi
    if [ "$conclusion" = success ]; then echo "run $run: success"; exit 0; fi

    # A merged branch is gone: nothing to build for it any more.
    if ! tip=$(gh api "repos/$repo/git/ref/heads/$branch" --jq .object.sha 2>/dev/null); then
        echo "branch $branch is gone: leaving run $run"
        exit 0
    fi
    # A newer run of the same workflow on the branch has its own result.
    # Not "the newest commit": a later commit on main that runs no build
    # (docs, CI) would leave the last app change without its release.
    # Not a run that does nothing either: another label on a pull request,
    # or an evening with nothing to release, skips every job but the plan.
    superseded=
    for newer in $(gh api -X GET "repos/$repo/actions/workflows/$workflow/runs" -f branch="$branch" -F per_page=20 \
        --jq ".workflow_runs[] | select(.id > $run) | .id"); do
        if [ "$(gh api "repos/$repo/actions/runs/$newer/jobs" \
            --jq '[.jobs[] | select(.name != "Plan" and .conclusion != "skipped")] | length')" -gt 0 ]; then
            superseded=$newer
            break
        fi
    done
    if [ -n "$superseded" ]; then
        echo "run $superseded supersedes run $run on $branch: leaving it"
        exit 0
    fi

    stranded=()
    while read -r job name; do
        [ -n "$job" ] || continue
        if gh api "repos/$repo/check-runs/$job/annotations" --jq '.[].message' |
            grep -q "not acquired by Runner"; then
            stranded+=("$name")
        fi
    done < <(gh api "repos/$repo/actions/runs/$run/attempts/$attempt/jobs" \
        --jq '.jobs[] | select(.conclusion == "cancelled" or .conclusion == "failure") | "\(.id) \(.name)"')

    if [ ${#stranded[@]} -eq 0 ]; then
        echo "run $run attempt $attempt: $conclusion, and not for want of a machine"
        exit 0
    fi
    if [ "$attempt" -ge "$max" ]; then
        echo "run $run: no machine after $attempt attempts, giving up"
        exit 1
    fi

    if [ "$branch" = "$default" ] && [ "$tip" != "$sha" ]; then
        echo "run $run attempt $attempt: no machine for ${stranded[*]}, and $branch has moved on: running the workflow on $branch's newest commit"
        since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        gh workflow run "$workflow" -R "$repo" --ref "$branch"
        new=
        for _ in $(seq 20); do
            sleep 15
            new=$(gh api -X GET "repos/$repo/actions/workflows/$workflow/runs" -f branch="$branch" \
                -f event=workflow_dispatch -f created=">=$since" -F per_page=1 --jq '.workflow_runs[0].id // empty')
            [ -n "$new" ] && break
        done
        if [ -z "$new" ]; then
            echo "the dispatched run on $branch did not show up"
            exit 1
        fi
        echo "following run $new"
        run=$new
        continue
    fi

    echo "run $run attempt $attempt: no machine for ${stranded[*]}, running it again"
    # The dispatched run's own watcher may have rerun it already.
    gh run rerun "$run" -R "$repo" --failed || echo "rerun of run $run not accepted; watching it"
    # Let the new attempt show up before watching it.
    sleep 20
done
