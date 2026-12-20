#!/usr/bin/env bash
# Tests for the flaky-test scripts: the pure functions in lib.sh, then
# rerun.sh and nightly.sh end to end against the fixture Mix project
# (test/fixture, needs elixir and its deps fetched), then report.sh against a
# stubbed gh. Run: flaky/test/run.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
fixture="$root/test/fixture"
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
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# --- rerun_ran_clean ----------------------------------------------------------
clean() {
  printf '%s\n' "$1" >"$tmp/log"
  if rerun_ran_clean "$tmp/log" "$2"; then echo yes; else echo no; fi
}
expect "one test, no failures" yes "$(clean "1 test, 0 failures" 1)"
expect "doctests and tests add up" yes "$(clean "2 doctests, 3 tests, 0 failures" 5)"
expect "fewer ran than failed" no "$(clean "1 test, 0 failures" 2)"
expect "a failure" no "$(clean "2 tests, 1 failure" 1)"
expect "excluded do not count" no "$(clean "2 tests, 0 failures, 2 excluded" 1)"
expect "invalid is not clean" no "$(clean "2 tests, 0 failures, 1 invalid" 1)"
expect "no summary line" no "$(clean "There are no tests to run" 1)"
expect "colours are ignored" yes "$(clean $'\e[32m1 test, 0 failures\e[0m' 1)"
expect "last summary wins" no "$(clean $'1 test, 0 failures\n1 test, 1 failure' 1)"
expect "1.20: all passed" yes "$(clean "Result: 2 passed (1 doctest, 1 test), 4 excluded" 2)"
expect "1.20: some failed" no "$(clean $'Result: 1/2 passed, 4 excluded\nFailed: 1 test' 1)"
expect "1.20: fewer ran than failed" no "$(clean "Result: 1 passed" 2)"
expect "1.20: nothing ran" no "$(clean "Result: 0 tests, 3 excluded" 1)"
expect "1.20: invalid" no "$(clean "Result: 1 passed, 1 invalid" 1)"

# --- escaping and the list ----------------------------------------------------
expect "property escape" "a%3Ab%2Cc%25" "$(escape_property "a:b,c%")"
expect "data escape" "x%0Ay" "$(escape_data $'x\ny')"
printf '# comment\tx\na.exs\ttest one\thttps://x/1\t2026-01-01\n' >"$tmp/list"
expect "list has an entry" yes "$(list_has "$tmp/list" a.exs "test one" && echo yes || echo no)"
expect "list lacks another file" no "$(list_has "$tmp/list" b.exs "test one" && echo yes || echo no)"
expect "comments are not entries" 1 "$(list_entries "$tmp/list" | grep -c .)"

# --- rerun.sh and nightly.sh on the fixture -------------------------------------
if command -v mix >/dev/null && [ -d "$fixture/deps" ]; then
  export MIX_ENV=test
  (cd "$fixture" && mix compile >/dev/null 2>&1)
  rerun() { # out-dir command... ; prints the exit status
    (cd "$fixture" && FLAKY_OUT="$1" FLAKY_COMMAND="$2" GITHUB_OUTPUT="$1/out" GITHUB_STEP_SUMMARY="$1/summary" \
      "$root/flaky/rerun.sh" >"$1/log" 2>&1)
    echo $?
  }

  d="$tmp/green" && mkdir -p "$d"
  expect "a green suite passes" 0 "$(rerun "$d" "mix test")"
  expect "a green suite is not rerun" "reran=false" "$(grep reran "$d/out")"
  expect "the quarantined test was excluded" yes "$(grep -q 'test quarantined: excluded by the list"}' "$d/log" && ! grep -q 'should have excluded' "$d/log" && echo yes || echo no)"

  d="$tmp/flaky" && mkdir -p "$d"
  export FLAKY_DEMO_DIR="$d"
  expect "a flaky test passes the leg" 0 "$(rerun "$d" "mix test --only flaky_demo_flaky")"
  expect "it was rerun" "reran=true" "$(grep reran "$d/out")"
  expect "one flake counted" "flakes=1" "$(grep '^flakes=' "$d/out")"
  expect "the flake is recorded by file and name" \
    "test/flaky_demo_test.exs	FixtureLib.FlakyDemoTest	test fails on its first run, passes on the next" \
    "$(cut -f1-3 "$d/flakes.tsv")"
  expect "it is annotated" yes "$(grep -q '^::warning file=test/flaky_demo_test.exs,title=Flaky test::' "$d/log" && echo yes || echo no)"
  expect "it is in the summary" yes "$(grep -q 'fails on its first run' "$d/summary" && echo yes || echo no)"

  d="$tmp/failing" && mkdir -p "$d"
  expect "a failing test stays red" 2 "$(rerun "$d" "mix test --only flaky_demo_failing")"
  expect "a failing test was rerun" "reran=true" "$(grep reran "$d/out")"
  expect "a failing test is no flake" 0 "$(grep -c . "$d/flakes.tsv")"

  d="$tmp/max" && mkdir -p "$d"
  export FLAKY_DEMO_DIR="$d"
  expect "more failures than max-reruns stay red" 2 "$(FLAKY_MAX=0 rerun "$d" "mix test --only flaky_demo_flaky")"
  expect "and are not rerun" "reran=false" "$(grep reran "$d/out")"

  d="$tmp/crash" && mkdir -p "$d"
  expect "a command that fails outside a test stays red" 3 "$(rerun "$d" "exit 3")"
  expect "and is not rerun" "reran=false" "$(grep reran "$d/out")"

  d="$tmp/nightly" && mkdir -p "$d"
  (cd "$fixture" && env -u GH_TOKEN FLAKY_COMMAND="mix test" GITHUB_STEP_SUMMARY="$d/summary" \
    "$root/flaky/nightly.sh" >"$d/log" 2>&1)
  expect "nightly exits 0 when a quarantined test fails" 0 "$?"
  expect "nightly ran the quarantined test" yes \
    "$(grep -q '^failed: test/flaky_demo_test.exs: test quarantined: excluded by the list' "$d/log" && echo yes || echo no)"
else
  fail "the fixture tests need mix and test/fixture/deps (cd test/fixture && mix deps.get)"
fi

# --- report.sh against a stubbed gh ---------------------------------------------
mkdir -p "$tmp/bin" "$tmp/report/leg-1"
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Records every call; answers the few reads report.sh makes.
echo "$*" >>"$GH_STUB_LOG"
[ "${GH_TOKEN:-}" = bad ] && exit 1
case "$*" in
  "api repos/o/r --jq .default_branch") echo main ;;
  "issue list"*) echo '[{"number":4,"title":"Flaky test: a_test.exs: test old","url":"https://x/issues/4"}]' ;;
  "issue create"*) echo "https://x/issues/9" ;;
  "pr list"*) ;;
  "api repos/o/r/git/ref/heads/main"*) echo abc123 ;;
  "api repos/o/r/git/ref/heads/flaky-quarantine") exit 1 ;;
  "api repos/o/r/contents/"*"ref=main --jq .content") printf 'a_test.exs\ttest old\thttps://x/issues/4\t2026-01-01\n' | base64 ;;
  "api repos/o/r/contents/"*"--jq .content") printf 'a_test.exs\ttest old\thttps://x/issues/4\t2026-01-01\n' | base64 ;;
  "api repos/o/r/contents/"*"--jq .sha") echo filesha ;;
  "api repos/o/r/pulls "*) echo "https://x/pull/10" ;;
esac
exit 0
STUB
chmod +x "$tmp/bin/gh"
printf 'b_test.exs\tB\ttest new\tleg 1\thttps://x/runs/1\na_test.exs\tA\ttest old\tleg 1\thttps://x/runs/1\n' >"$tmp/report/leg-1/flakes.tsv"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t \
  FLAKY_AUTO_MERGE=true "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "report exits 0" 0 "$?"
[ "$failures" -eq 0 ] || cat "$tmp/report.log"
expect "a new flake opens an issue" 1 "$(grep -c '^issue create --title Flaky test: b_test.exs: test new' "$tmp/gh.log")"
expect "a known flake gets a comment" 1 "$(grep -c '^issue comment https://x/issues/4' "$tmp/gh.log")"
expect "the branch is created from the base" 1 "$(grep -c 'git/refs -f ref=refs/heads/flaky-quarantine -f sha=abc123' "$tmp/gh.log")"
put="$(grep -- '-X PUT repos/o/r/contents/test/flaky_tests.tsv' "$tmp/gh.log")"
expect "the list is written to the branch" yes "$([ -n "$put" ] && echo yes || echo no)"
expect "only the new test is added" "$(printf 'a_test.exs\ttest old\thttps://x/issues/4\t2026-01-01\nb_test.exs\ttest new\thttps://x/issues/9\t%s' "$(date -u +%Y-%m-%d)")" \
  "$(echo "$put" | grep -oE 'content=[^ ]+' | cut -d= -f2- | base64 -d)"
expect "a pull request is opened" 1 "$(grep -c '^api repos/o/r/pulls -f base=main -f head=flaky-quarantine' "$tmp/gh.log")"
expect "auto-merge is armed" 1 "$(grep -c '^pr merge https://x/pull/10 --auto --squash' "$tmp/gh.log")"

: >"$tmp/gh.log"
rm -rf "$tmp/report/leg-1"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "no flakes: report does nothing" 0 "$(grep -c . "$tmp/gh.log")"

# A repository where Actions may not open pull requests: the branch is still
# written, and the step warns with a compare link instead of failing.
: >"$tmp/gh.log"
mkdir -p "$tmp/report/leg-2"
printf 'c_test.exs\tC\ttest third\tleg 2\thttps://x/runs/2\n' >"$tmp/report/leg-2/flakes.tsv"
sed -i 's|^  "api repos/o/r/pulls "\*) echo "https://x/pull/10" ;;|  "api repos/o/r/pulls "*) exit 1 ;;|' "$tmp/bin/gh"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t \
  FLAKY_AUTO_MERGE=true "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "no pull request allowed: report still exits 0" 0 "$?"
expect "the list is still written" 1 "$(grep -c -- '-X PUT repos/o/r/contents/test/flaky_tests.tsv' "$tmp/gh.log")"
expect "it warns with a compare link" 1 "$(grep -c '^::warning::Could not open the quarantine pull request.*compare/main...flaky-quarantine' "$tmp/report.log")"
expect "no auto-merge without a pull request" 0 "$(grep -c '^pr merge' "$tmp/gh.log")"

# A refused pr-token falls back to the issues token, with a warning.
: >"$tmp/gh.log"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=bad \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "a refused pr-token: report still exits 0" 0 "$?"
expect "it warns that the token was refused" 1 "$(grep -c '^::warning::pr-token was refused' "$tmp/report.log")"
expect "the list is written with the issues token" 1 "$(grep -c -- '-X PUT repos/o/r/contents/test/flaky_tests.tsv' "$tmp/gh.log")"

echo
if [ "$failures" -eq 0 ]; then echo "all passed"; else echo "$failures failed"; fi
[ "$failures" -eq 0 ]
