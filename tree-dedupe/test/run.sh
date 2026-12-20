#!/usr/bin/env bash
# Offline tests for tree-dedupe: the pure functions in lib.sh against fixtures,
# then tree-dedupe.sh end to end with curl replaced by a stub that serves
# fixture files. Run: tree-dedupe/test/run.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fx="$here/fixtures"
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

# --- event_may_skip ---------------------------------------------------------
may() { if event_may_skip "$1" "$2" >/dev/null; then echo yes; else echo no; fi; }
expect "push to a branch may skip" yes "$(may push refs/heads/main)"
expect "pull request may skip" yes "$(may pull_request refs/pull/7/merge)"
expect "tag push never skips" no "$(may push refs/tags/v1.0.0)"
expect "merge_group never skips" no "$(may merge_group refs/heads/gh-readonly-queue/main/pr-7-abc)"
expect "schedule never skips" no "$(may schedule refs/heads/main)"
expect "workflow_dispatch never skips" no "$(may workflow_dispatch refs/heads/main)"
expect "release never skips" no "$(may release refs/tags/v1.0.0)"
expect "pull_request_target never skips" no "$(may pull_request_target refs/heads/main)"
expect "tag reason" "a tag run never skips" "$(event_may_skip push refs/tags/v1 || true)"

# --- workflow_path and marker_name -----------------------------------------
expect "workflow path from ref" .github/workflows/ci.yml \
  "$(workflow_path "octo/widget/.github/workflows/ci.yml@refs/heads/main" octo/widget)"
expect "marker name" tree-dedupe-.github-workflows-ci.yml-abc123 \
  "$(marker_name .github/workflows/ci.yml abc123)"

# --- vouch -------------------------------------------------------------------
v() { vouch "$(cat "$fx/run-$1.json")" "$(cat "$fx/jobs-$2.json")" "$3" .github/workflows/ci.yml octo/widget 999; }
expect "green run with required jobs vouches" ok "$(v green green "test, lint")"
expect "newline-separated required list" ok "$(v green green $'test\nlint\n')"
expect "empty required list accepts a green run" ok "$(v green green "")"
expect "path with @ref still matches" ok "$(v green-ref green test)"
expect "failed run does not vouch" "it concluded failure" "$(v failed green test)"
expect "running run does not vouch" "it has not completed (in_progress)" "$(v running green test)"
expect "other workflow does not vouch" \
  "it is a run of .github/workflows/docs.yml, not .github/workflows/ci.yml" "$(v other-workflow green test)"
expect "fork run does not vouch" \
  "it ran on mallory/widget, not octo/widget" "$(v fork green test)"
expect "deduped run does not vouch (no chains)" \
  'its required job "test" did not succeed (skipped)' "$(v green deduped test)"
expect "missing required job does not vouch" \
  'its required job "test" did not run' "$(v green no-test test)"
expect "one failed matrix leg does not vouch" \
  'its required job "test" did not succeed (failure, success)' "$(v green one-leg-failed test)"
expect "this run does not vouch for itself" "it is this run" \
  "$(vouch "$(cat "$fx/run-green.json")" "$(cat "$fx/jobs-green.json")" test .github/workflows/ci.yml octo/widget 101)"

# --- tree-dedupe.sh end to end -----------------------------------------------
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git init -q "$work/repo"
git -C "$work/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
tree="$(git -C "$work/repo" rev-parse 'HEAD^{tree}')"

# A curl stand-in: serves $STUB/<name>.json for the API path, fails like
# `curl -f` when the file is absent, and logs every URL it was asked for.
mkdir -p "$work/bin"
cat >"$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"
echo "$url" >>"$STUB/urls.log"
case "$url" in
  */actions/artifacts\?*) f=artifacts ;;
  */actions/runs/*/jobs\?*) id="${url%/jobs\?*}"; f="jobs-${id##*/}" ;;
  */actions/runs/*) f="run-${url##*/}" ;;
  *) exit 22 ;;
esac
[ -f "$STUB/$f.json" ] || exit 22
cat "$STUB/$f.json"
EOF
chmod +x "$work/bin/curl"

# scenario NAME EVENT REF REQUIRED [run_id:run_fixture:jobs_fixture ...]
# Runs tree-dedupe.sh with the given earlier runs of the tree and leaves its
# outputs in $work/NAME/out.
scenario() {
  local name="$1" event="$2" ref="$3" required="$4"
  shift 4
  local dir="$work/$name"
  mkdir -p "$dir"
  : >"$dir/out"
  : >"$dir/summary"
  if [ "$#" -gt 0 ]; then
    local ids=()
    for spec in "$@"; do
      IFS=: read -r id runf jobsf <<<"$spec"
      ids+=("$id")
      jq --argjson id "$id" '.id = $id' "$fx/run-$runf.json" >"$dir/run-$id.json"
      cp "$fx/jobs-$jobsf.json" "$dir/jobs-$id.json"
    done
    printf '%s\n' "${ids[@]}" | jq -R 'tonumber' | jq -s '{artifacts: map({workflow_run: {id: .}})}' >"$dir/artifacts.json"
  elif [ "$name" != api-error ]; then
    echo '{"artifacts": []}' >"$dir/artifacts.json"
  fi
  (
    cd "$work/repo" &&
      PATH="$work/bin:$PATH" STUB="$dir" \
        GITHUB_OUTPUT="$dir/out" GITHUB_STEP_SUMMARY="$dir/summary" \
        GITHUB_API_URL=https://api.example GITHUB_REPOSITORY=octo/widget GITHUB_RUN_ID=999 \
        GITHUB_WORKFLOW_REF="octo/widget/.github/workflows/ci.yml@$ref" \
        GITHUB_EVENT_NAME="$event" GITHUB_REF="$ref" \
        TD_TOKEN=t TD_WORKFLOW="" TD_JOBS_REQUIRED="$required" TD_MAX_CANDIDATES=10 TD_PATH="${TD_PATH:-.}" \
        "$here/../tree-dedupe.sh" >/dev/null
  )
}
output() { sed -n "s/^$2=//p" "$work/$1/out"; }

marker="tree-dedupe-.github-workflows-ci.yml-$tree"

scenario same-tree-green push refs/heads/main test 101:green:green
expect "e2e: same tree green -> skip" true "$(output same-tree-green skip)"
expect "e2e: skip names the vouching run" https://github.com/octo/widget/actions/runs/101 "$(output same-tree-green vouching-run)"
expect "e2e: a skipped run leaves no marker" "" "$(output same-tree-green marker)"
expect "e2e: looks up the marker of this tree" 1 \
  "$(grep -c "actions/artifacts?name=$marker&" "$work/same-tree-green/urls.log")"
if grep -q "vouching run: https://github.com/octo/widget/actions/runs/101" "$work/same-tree-green/summary"; then
  pass "e2e: summary names the vouching run"
else
  fail "e2e: summary names the vouching run"
fi

scenario new-tree push refs/heads/main test
expect "e2e: new tree -> no skip" false "$(output new-tree skip)"
expect "e2e: a full run leaves a marker" "$marker" "$(output new-tree marker)"

scenario pr-same-tree pull_request refs/pull/7/merge test 101:green:green
expect "e2e: pull request on a green tree -> skip" true "$(output pr-same-tree skip)"

for ev in merge_group schedule workflow_dispatch; do
  scenario "$ev" "$ev" refs/heads/main test 101:green:green
  expect "e2e: $ev with a green tree -> no skip" false "$(output "$ev" skip)"
  expect "e2e: $ev leaves a marker" "$marker" "$(output "$ev" marker)"
done
scenario tag push refs/tags/v1.2.3 test 101:green:green
expect "e2e: tag with a green tree -> no skip" false "$(output tag skip)"
if grep -q actions/ "$work/tag/urls.log" 2>/dev/null; then
  fail "e2e: tag run makes no API call"
else
  pass "e2e: tag run makes no API call"
fi

# A jobs response past the kernel's 128 KiB limit on one argument: 60 jobs of
# 40 steps each, as a large workflow's run returns.
jq '.jobs |= (. + [range(60) as $i | {name: "pad \($i)", conclusion: "success",
  steps: [range(40) as $j | {name: ("step \($j) " + ("x" * 60)), conclusion: "success", number: $j}]}])' \
  "$fx/jobs-green.json" >"$fx/jobs-large.json"
trap 'rm -rf "$work" "$fx/jobs-large.json"' EXIT
scenario large-jobs push refs/heads/main test 101:green:large
expect "e2e: a jobs response over 128 KiB still vouches" true "$(output large-jobs skip)"

scenario chain push refs/heads/main test 101:green:deduped
expect "e2e: only a deduped run of the tree -> no skip" false "$(output chain skip)"

scenario newest-failed push refs/heads/main test 101:green:green 102:failed:green
expect "e2e: an older green run vouches when the newest failed" true "$(output newest-failed skip)"
expect "e2e: ...and it is the older run" https://github.com/octo/widget/actions/runs/101 "$(output newest-failed vouching-run)"

scenario self push refs/heads/main test 999:green:green
expect "e2e: this run's own marker does not vouch" false "$(output self skip)"

scenario api-error push refs/heads/main test
expect "e2e: API error -> no skip (fails open)" false "$(output api-error skip)"

TD_PATH="$work/not-a-repo" scenario no-checkout push refs/heads/main test 101:green:green
expect "e2e: no checkout -> no skip" false "$(output no-checkout skip)"
expect "e2e: no checkout leaves no marker" "" "$(output no-checkout marker)"

echo
if [ "$failures" -eq 0 ]; then
  echo "all tree-dedupe tests passed"
else
  echo "$failures tree-dedupe test(s) failed"
  exit 1
fi
