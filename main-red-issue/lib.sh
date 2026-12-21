#!/usr/bin/env bash
# Pure functions of main-red-issue.sh, sourced by it and by test/run.sh.

# watched EVENT REF DEFAULT_BRANCH: true for the runs nobody watches on a pull
# request: a push to the default branch or of a tag, a scheduled run, a
# dispatch on the default branch, and a workflow_run run whose triggering run
# was on the default branch (REF is then that run's branch).
watched() {
  case "$1/$2" in
    push/refs/tags/*) return 0 ;;
    schedule/*) return 0 ;;
    push/refs/heads/* | workflow_dispatch/refs/heads/* | workflow_run/refs/heads/*) [ -n "$3" ] && [ "$2" = "refs/heads/$3" ] ;;
    *) return 1 ;;
  esac
}

# workflow_path WORKFLOW_REF REPO: the workflow file, from GITHUB_WORKFLOW_REF
# (owner/name/.github/workflows/ci.yml@refs/heads/main). In a called workflow
# this is still the caller's file, so the issue is the top-level workflow's.
workflow_path() {
  local ref="${1%@*}"
  printf '%s\n' "${ref#"$2"/}"
}

# marker_for WORKFLOW: the hidden line that identifies the workflow's issue.
marker_for() { printf '<!-- ci-kit/main-red-issue workflow=%s -->\n' "$1"; }

# describe_run EVENT REF SHA: how the run is named in the issue.
describe_run() {
  local sha="${3:0:12}"
  case "$1/$2" in
    push/refs/tags/*) printf 'tag %s\n' "${2#refs/tags/}" ;;
    schedule/*) printf 'the scheduled run on %s\n' "$sha" ;;
    workflow_dispatch/*) printf 'a manual run of %s on %s\n' "${2#refs/heads/}" "$sha" ;;
    workflow_run/*) printf 'the run after a %s run, %s\n' "${2#refs/heads/}" "$sha" ;;
    *) printf 'push to %s, %s\n' "${2#refs/heads/}" "$sha" ;;
  esac
}

# failed_jobs JOBS_JSON: a Markdown list of the jobs that failed, from one or
# more pages of the run attempt's jobs API.
failed_jobs() {
  jq -r '.jobs[]
    | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "cancelled" or .conclusion == "startup_failure")
    | "- [\(.name)](\(.html_url)) (\(.conclusion))"' "$1"
}
