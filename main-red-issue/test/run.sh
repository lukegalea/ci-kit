#!/usr/bin/env bash
# Tests for main-red-issue: the pure functions in lib.sh, then
# main-red-issue.sh end to end against a stubbed gh that records its calls.
# Run: main-red-issue/test/run.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../main-red-issue.sh"
# shellcheck source=../lib.sh
. "$here/../lib.sh"

failures=0
pass() { echo "ok   $1"; }
fail() {
  echo "FAIL $1"
  failures=$((failures + 1))
}
expect() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$2], got [$3]"; fi
}
contains() { # name needle haystack
  case "$3" in *"$2"*) pass "$1" ;; *) fail "$1: [$2] not in [$3]" ;; esac
}
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# --- lib.sh -------------------------------------------------------------------
w() { if watched "$1" "$2" "$3"; then echo yes; else echo no; fi; }
expect "push to the default branch" yes "$(w push refs/heads/main main)"
expect "push to master as default" yes "$(w push refs/heads/master master)"
expect "push to another branch" no "$(w push refs/heads/feature main)"
expect "push of a tag" yes "$(w push refs/tags/v1.2.0 main)"
expect "schedule" yes "$(w schedule refs/heads/main main)"
expect "dispatch on the default branch" yes "$(w workflow_dispatch refs/heads/main main)"
expect "dispatch on another branch" no "$(w workflow_dispatch refs/heads/x main)"
expect "pull request" no "$(w pull_request refs/pull/3/merge main)"
expect "workflow_run after a default-branch run" yes "$(w workflow_run refs/heads/main main)"
expect "workflow_run after another branch's run" no "$(w workflow_run refs/heads/x main)"
expect "merge queue" no "$(w merge_group refs/heads/gh-readonly-queue/main/pr-1 main)"
expect "no default branch known" no "$(w push refs/heads/main "")"
expect "workflow path" .github/workflows/ci.yml "$(workflow_path o/r/.github/workflows/ci.yml@refs/heads/main o/r)"
expect "workflow path of a tag run" .github/workflows/elixir.yml "$(workflow_path o/r/.github/workflows/elixir.yml@refs/tags/v1 o/r)"
expect "marker" "<!-- ci-kit/main-red-issue workflow=.github/workflows/ci.yml -->" "$(marker_for .github/workflows/ci.yml)"
expect "describe a tag" "tag v2.0.0" "$(describe_run push refs/tags/v2.0.0 abc)"
expect "describe a push" "push to main, 0123456789ab" "$(describe_run push refs/heads/main 0123456789abcdef)"
cat >"$tmp/jobs.json" <<'J'
{"jobs":[{"name":"test","conclusion":"success","html_url":"u1"},{"name":"dialyzer","conclusion":"failure","html_url":"u2"}]}
{"jobs":[{"name":"docs","conclusion":"timed_out","html_url":"u3"},{"name":"main red issue","conclusion":null,"html_url":"u4"}]}
J
expect "failed jobs across pages" "- [dialyzer](u2) (failure)
- [docs](u3) (timed_out)" "$(failed_jobs "$tmp/jobs.json")"

# --- main-red-issue.sh against a stubbed gh -------------------------------------
# The stub logs each call to $STUB/calls and answers from files in $STUB:
# default (the default branch), open.json (the open issues; open2.json, when
# present, from the second listing on), jobs.json (the
# jobs API; absent means the call fails), fail-list (gh issue list fails).
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'G'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB/calls"
case "$1 $2" in
  "api repos/"*/jobs*) [ -f "$STUB/jobs.json" ] && cat "$STUB/jobs.json" || exit 1 ;;
  "api --paginate") [ -f "$STUB/jobs.json" ] && cat "$STUB/jobs.json" || exit 1 ;;
  "api repos/"*) cat "$STUB/default" ;;
  "issue list")
    [ -f "$STUB/fail-list" ] && exit 1
    # A second listing answers from open2.json when there is one.
    if [ -f "$STUB/open2.json" ] && [ "$(grep -c '^issue list' "$STUB/calls")" -gt 1 ]; then
      cat "$STUB/open2.json"
    else
      cat "$STUB/open.json"
    fi
    ;;
  "issue create") echo "https://github.com/o/r/issues/9" ;;
  *) : ;;
esac
G
chmod +x "$tmp/bin/gh"

scenario() { # name: resets the stub
  export STUB="$tmp/$1"
  mkdir -p "$STUB"
  echo main >"$STUB/default"
  echo '[]' >"$STUB/open.json"
  : >"$STUB/calls"
}
run() { # failed event ref
  PATH="$tmp/bin:$PATH" MRI_FAILED="$1" GITHUB_EVENT_NAME="$2" GITHUB_REF="$3" \
    GH_REPO=o/r GH_TOKEN=t GITHUB_WORKFLOW=CI GITHUB_WORKFLOW_REF="o/r/.github/workflows/ci.yml@$3" \
    GITHUB_RUN_ID=77 GITHUB_RUN_ATTEMPT=1 GITHUB_SHA=0123456789abcdef GITHUB_SERVER_URL=https://github.com \
    GITHUB_EVENT_PATH="${EVENT_PATH:-/dev/null}" GITHUB_STEP_SUMMARY="$STUB/summary" "$script" >"$STUB/out" 2>&1
  echo "$?"
}
marker='<!-- ci-kit/main-red-issue workflow=.github/workflows/ci.yml -->'
issue_json() { jq -n --arg m "$marker" --argjson n "$1" '[{number: 5, body: "another workflow"}, {number: $n, body: ("x\n" + $m + "\ny")}]'; }

scenario pr
expect "pull request: exit 0" 0 "$(run true pull_request refs/pull/1/merge)"
expect "pull request: no gh call" "" "$(cat "$STUB/calls")"

scenario branch
expect "other branch: exit 0" 0 "$(run true push refs/heads/feature)"
expect "other branch: only the default-branch lookup" "api repos/o/r --jq .default_branch" "$(cat "$STUB/calls")"

scenario open
cp "$tmp/jobs.json" "$STUB/jobs.json"
expect "red, none open: exit 0" 0 "$(run true push refs/heads/main)"
calls="$(cat "$STUB/calls")"
contains "red, none open: label created" "label create main-red" "$calls"
contains "red, none open: issue created" "issue create --title CI red on main: CI --label main-red" "$calls"
contains "red, none open: body has the marker" "$marker" "$calls"
contains "red, none open: body has the run" "https://github.com/o/r/actions/runs/77" "$calls"
contains "red, none open: body has the failed job" "- [dialyzer](u2) (failure)" "$calls"
contains "red, none open: jobs of this attempt" "actions/runs/77/attempts/1/jobs" "$calls"
contains "red, none open: summary" "opened https://github.com/o/r/issues/9" "$(cat "$STUB/summary")"

scenario comment
cp "$tmp/jobs.json" "$STUB/jobs.json"
issue_json 12 >"$STUB/open.json"
expect "red, one open: exit 0" 0 "$(run true schedule refs/heads/main)"
calls="$(cat "$STUB/calls")"
contains "red, one open: comments on it" "issue comment 12 --body Still red: https://github.com/o/r/actions/runs/77 (the scheduled run on 0123456789ab)." "$calls"
expect "red, one open: no new issue" 0 "$(grep -c 'issue create' <<<"$calls")"
expect "red, one open: the other workflow's issue is untouched" 0 "$(grep -c ' 5 ' <<<"$calls")"

scenario nojobs
expect "red, jobs API refused: exit 0" 0 "$(run true push refs/tags/v1.0.0)"
calls="$(cat "$STUB/calls")"
contains "red, jobs API refused: still opens" "issue create" "$calls"
contains "red, jobs API refused: says why" "needs actions: read" "$calls"
contains "red tag: names the tag" "failed on tag v1.0.0" "$calls"

scenario race
jq -n --arg m "$marker" '[{number: 9, body: $m}, {number: 8, body: $m}]' >"$STUB/open2.json"
expect "two red runs at once: exit 0" 0 "$(run true push refs/heads/main)"
contains "two red runs at once: the newer is closed as a duplicate" "issue close 9 --reason not planned --comment Duplicate of #8." "$(cat "$STUB/calls")"
expect "two red runs at once: the older stays open" 0 "$(grep -c 'issue close 8' "$STUB/calls")"

scenario close
issue_json 12 >"$STUB/open.json"
expect "green, one open: exit 0" 0 "$(run false push refs/heads/main)"
contains "green, one open: closes it" "issue close 12 --comment Green again: https://github.com/o/r/actions/runs/77 (push to main, 0123456789ab)." "$(cat "$STUB/calls")"

scenario green
expect "green, none open: exit 0" 0 "$(run false workflow_dispatch refs/heads/main)"
expect "green, none open: no write" 0 "$(grep -c -E 'issue (create|close|comment)' "$STUB/calls")"

# workflow_run: GITHUB_REF is always the default branch; the triggering run's
# branch and commit decide.
scenario wfrun
echo '{"workflow_run":{"head_branch":"main","head_sha":"fedcba9876543210"}}' >"$STUB/event.json"
expect "workflow_run after main, red: exit 0" 0 "$(EVENT_PATH="$STUB/event.json" run true workflow_run refs/heads/main)"
contains "workflow_run after main, red: opens, naming the commit" "failed on the run after a main run, fedcba987654" "$(cat "$STUB/calls")"

scenario wfrun-branch
echo '{"workflow_run":{"head_branch":"feature","head_sha":"fedcba9876543210"}}' >"$STUB/event.json"
expect "workflow_run after a branch, red: exit 0" 0 "$(EVENT_PATH="$STUB/event.json" run true workflow_run refs/heads/main)"
expect "workflow_run after a branch: no write" 0 "$(grep -c -E 'issue (create|close|comment)' "$STUB/calls")"

scenario wfrun-noevent
expect "workflow_run without an event: exit 0" 0 "$(run true workflow_run refs/heads/main)"
contains "workflow_run without an event: a warning" "could not read the triggering run's branch" "$(cat "$STUB/out")"
expect "workflow_run without an event: no gh call" "" "$(cat "$STUB/calls")"

scenario listfails
touch "$STUB/fail-list"
expect "issues unreadable: exit 0" 0 "$(run true push refs/heads/main)"
contains "issues unreadable: a warning" "::warning title=main-red-issue::" "$(cat "$STUB/out")"
expect "issues unreadable: no write" 0 "$(grep -c -E 'issue (create|close|comment)' "$STUB/calls")"

scenario badinput
expect "bad input: exit 0" 0 "$(run maybe push refs/heads/main)"
contains "bad input: a warning" "must be 'true' or 'false'" "$(cat "$STUB/out")"
expect "bad input: no gh call" "" "$(cat "$STUB/calls")"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all passed"
