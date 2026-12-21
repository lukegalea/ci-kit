#!/usr/bin/env bash
# Keeps one open issue per workflow while it is red where nobody is watching a
# pull request: a push to the default branch, a tag, a scheduled run, or a
# dispatch on the default branch, or a workflow_run run triggered by a run on
# the default branch. A red run opens the issue (or comments on the
# open one) with the run link and the jobs that failed; the next green run
# comments and closes it. Every other event (pull requests, merge queues,
# other branches) does nothing.
#
# The issue is found by a marker in its body that names the workflow file, so
# renaming the workflow or the issue does not lose it.
#
# Environment:
#   MRI_FAILED          'true' when the run failed, 'false' when it is green
#   MRI_LABEL           issue label (default main-red)
#   MRI_DEFAULT_BRANCH  the default branch (default: asked of the API when needed)
#   GH_REPO, GH_TOKEN   owner/name and a token with issues: write (actions: read
#                       as well, to list the failed jobs)
#   GITHUB_*            the runner's own variables
#
# It never fails the job: an API error is a warning, so a broken reporter
# cannot turn a green run red or hide why a red one failed.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

: "${GH_REPO:?}" "${GITHUB_EVENT_NAME:?}" "${GITHUB_REF:?}" "${GITHUB_WORKFLOW_REF:?}"
failed="${MRI_FAILED:-}"
label="${MRI_LABEL:-main-red}"
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }
warn() {
  echo "::warning title=main-red-issue::$1"
  printf 'main-red-issue: %s\n' "$1" | summary
  exit 0
}

case "$failed" in
  true | false) ;;
  *) warn "input failed must be 'true' or 'false', got '$failed'; no issue was touched." ;;
esac

# A workflow_run run (a deploy after CI, say) always has the default branch as
# its ref; what it acts on is the run that triggered it, so that run's branch
# and commit decide.
ref="$GITHUB_REF"
sha="${GITHUB_SHA:-}"
case "$GITHUB_EVENT_NAME" in
  push | schedule | workflow_dispatch) ;;
  workflow_run)
    head_branch="$(jq -r '.workflow_run.head_branch // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null)" ||
      head_branch=""
    [ -n "$head_branch" ] || warn "could not read the triggering run's branch from the event; no issue was touched."
    ref="refs/heads/$head_branch"
    sha="$(jq -r '.workflow_run.head_sha // empty' "$GITHUB_EVENT_PATH" 2>/dev/null || true)"
    ;;
  *)
    echo "main-red-issue: a $GITHUB_EVENT_NAME run is not watched; nothing to do."
    exit 0
    ;;
esac
default_branch="${MRI_DEFAULT_BRANCH:-}"
if [ -z "$default_branch" ]; then
  default_branch="$(gh api "repos/$GH_REPO" --jq .default_branch)" && [ -n "$default_branch" ] ||
    warn "could not read the default branch of $GH_REPO; no issue was touched."
fi
if ! watched "$GITHUB_EVENT_NAME" "$ref" "$default_branch"; then
  echo "main-red-issue: a $GITHUB_EVENT_NAME run on $ref is not watched; nothing to do."
  exit 0
fi

workflow="$(workflow_path "$GITHUB_WORKFLOW_REF" "$GH_REPO")"
marker="$(marker_for "$workflow")"
name="${GITHUB_WORKFLOW:-$workflow}"
run_url="${GITHUB_SERVER_URL:-https://github.com}/$GH_REPO/actions/runs/${GITHUB_RUN_ID:-0}"
what="$(describe_run "$GITHUB_EVENT_NAME" "$ref" "$sha")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

gh issue list --state open --label "$label" --limit 200 --json number,body >"$work/open.json" ||
  warn "could not list the open '$label' issues (does the job have issues: write?); no issue was touched."
open_numbers() { MARKER="$marker" jq -r '[.[] | select(.body | contains(env.MARKER)) | .number] | sort | .[]' "$1"; }
mapfile -t numbers < <(open_numbers "$work/open.json")

if [ "$failed" = false ]; then
  if [ "${#numbers[@]}" -eq 0 ]; then
    echo "main-red-issue: $name is green and no issue is open."
    exit 0
  fi
  for n in "${numbers[@]}"; do
    gh issue close "$n" --comment "Green again: $run_url ($what)." >/dev/null ||
      warn "could not close #$n."
    echo "main-red-issue: closed #$n"
    printf 'main-red-issue: green again, closed #%s\n' "$n" | summary
  done
  exit 0
fi

# The failed jobs of this attempt. Without actions: read the list is left out.
attempt="${GITHUB_RUN_ATTEMPT:-1}"
if gh api --paginate "repos/$GH_REPO/actions/runs/${GITHUB_RUN_ID:-0}/attempts/$attempt/jobs?per_page=100" >"$work/jobs.json" 2>/dev/null; then
  jobs="$(failed_jobs "$work/jobs.json")"
  [ -n "$jobs" ] || jobs="(no job reported a failure yet; see the run)"
else
  jobs="(could not list the jobs: the reporting job needs actions: read)"
fi

if [ "${#numbers[@]}" -gt 0 ]; then
  n="${numbers[0]}"
  gh issue comment "$n" --body "$(printf 'Still red: %s (%s).\n\nFailed jobs:\n%s\n' "$run_url" "$what" "$jobs")" >/dev/null ||
    warn "could not comment on #$n."
  echo "main-red-issue: commented on #$n"
  printf 'main-red-issue: still red, commented on #%s\n' "$n" | summary
  exit 0
fi

gh label create "$label" --color B60205 \
  --description "CI is red on the default branch, a tag or a schedule; the next green run closes it" >/dev/null 2>&1 || true
body="$(
  cat <<EOF
$marker
**$name** (\`$workflow\`) failed on $what: $run_url

Failed jobs:
$jobs

Nobody sees this failure on a pull request: it ran after the merge, on a tag or on a schedule. Fix it, or switch the
failing part off with a dated note saying why and what turns it back on.

This issue stays open while the workflow is red: each red run adds a comment, and the next green run closes it.
EOF
)"
url="$(gh issue create --title "CI red on $default_branch: $name" --label "$label" --body "$body")" ||
  warn "could not open an issue (does the job have issues: write?)."
echo "main-red-issue: opened $url"
printf 'main-red-issue: opened %s\n' "$url" | summary

# Two red runs finishing together can both open one. Keep the oldest.
if gh issue list --state open --label "$label" --limit 200 --json number,body >"$work/open.json"; then
  mapfile -t numbers < <(open_numbers "$work/open.json")
  for n in "${numbers[@]:1}"; do
    gh issue close "$n" --reason "not planned" --comment "Duplicate of #${numbers[0]}." >/dev/null || true
  done
fi
exit 0
