#!/usr/bin/env bash
# Decides whether this run may skip because a green run of the same workflow
# already tested the same git tree. See README.md for the gate pattern.
#
# Fails open: any lookup error means skip=false, so the suites run.
#
# Inputs (environment): TD_TOKEN, TD_WORKFLOW, TD_JOBS_REQUIRED,
# TD_MAX_CANDIDATES, TD_PATH, plus the runner's GITHUB_* variables.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

out() { echo "$1=$2" >>"$GITHUB_OUTPUT"; }

skip=false
vouching=""
marker=""
tree=""
commit=""

finish() {
  local reason="$1"
  out skip "$skip"
  out reason "$reason"
  out tree "$tree"
  out vouching-run "$vouching"
  out marker "$marker"
  out commit "$commit"
  echo "tree-dedupe: skip=$skip: $reason"
  {
    echo "### tree-dedupe"
    echo
    echo "- skip: **$skip**"
    echo "- tree: \`${tree:-unknown}\`"
    echo "- why: $reason"
    [ -n "$vouching" ] && echo "- vouching run: $vouching"
  } >>"$GITHUB_STEP_SUMMARY"
  exit 0
}

api() {
  curl -fsSL \
    -H "Authorization: Bearer $TD_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/$1"
}

wf="${TD_WORKFLOW:-}"
[ -n "$wf" ] || wf="$(workflow_path "$GITHUB_WORKFLOW_REF" "$GITHUB_REPOSITORY")"

if ! tree="$(git -C "${TD_PATH:-.}" rev-parse 'HEAD^{tree}' 2>/dev/null)"; then
  tree=""
  finish "no git checkout at ${TD_PATH:-.} to read the tree from; running in full"
fi

commit="$(git -C "${TD_PATH:-.}" rev-parse HEAD)"

# From here on this run tests the tree in full unless a voucher turns up, so it
# leaves a marker that a later run of the same tree can find.
marker="$(marker_name "$wf" "$tree")"

if ! why="$(event_may_skip "$GITHUB_EVENT_NAME" "$GITHUB_REF")"; then
  finish "$why"
fi

if ! artifacts="$(api "actions/artifacts?name=$marker&per_page=100")"; then
  finish "could not list earlier runs of this tree (API error); running in full"
fi

# "run:artifact" per earlier run, newest run first, one (its newest) marker each.
candidates="$(jq -r --arg self "$GITHUB_RUN_ID" \
  '[.artifacts[] | select((.expired // false) | not) | {run: .workflow_run.id, id}
    | select((.run | tostring) != $self)]
   | group_by(.run) | map(max_by(.id)) | sort_by(.run) | reverse | .[] | "\(.run):\(.id)"' \
  <<<"$artifacts" | head -n "${TD_MAX_CANDIDATES:-10}")"

if [ -z "$candidates" ]; then
  finish "no earlier run of $wf tested tree $tree; running in full"
fi

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

reasons=""
for spec in $candidates; do
  id="${spec%%:*}"
  artifact="${spec#*:}"
  # Only the fields vouch reads: a full jobs response (every step of every job)
  # passes 128 KiB on a workflow with a few dozen jobs, and one argument that
  # long is more than the kernel lets jq take.
  if ! run="$(api "actions/runs/$id" |
    jq -c '{id, status, conclusion, path, html_url, event, head_sha, head_repository: {full_name: .head_repository.full_name}}')" ||
    ! jobs="$(api "actions/runs/$id/jobs?filter=latest&per_page=100" | jq -c '{jobs: [.jobs[] | {name, conclusion}]}')"; then
    reasons+=" run $id: lookup failed;"
    continue
  fi
  verdict="$(vouch "$run" "$jobs" "${TD_JOBS_REQUIRED:-}" "$wf" "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID")"
  # The artifact's name only says which tree the run claims; the marker inside
  # records what it tested. A marker that cannot be read does not vouch.
  if [ "$verdict" = ok ]; then
    rm -f "$scratch/marker.zip"
    if ! api "actions/artifacts/$artifact/zip" >"$scratch/marker.zip" ||
      ! content="$(unzip -p "$scratch/marker.zip" marker.json 2>/dev/null)"; then
      verdict="its marker could not be read"
    else
      verdict="$(marker_ok "$content" "$tree" "$run")"
    fi
  fi
  if [ "$verdict" = ok ]; then
    skip=true
    marker=""
    vouching="$(jq -r .html_url <<<"$run")"
    finish "run $id of $wf tested this tree and succeeded"
  fi
  reasons+=" run $id: $verdict;"
done

finish "earlier runs of this tree do not vouch for it:${reasons%;}; running in full"
