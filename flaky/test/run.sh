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

# --- tests_ran, seed_of, traced_tests -----------------------------------------
ran() { printf '%s\n' "$1" >"$tmp/log"; tests_ran "$tmp/log"; }
expect "ran: 1.20 all passed" 2 "$(ran "Result: 2 passed (1 doctest, 1 test), 4 excluded")"
expect "ran: 1.20 some failed" 303 "$(ran "Result: 302/303 passed")"
expect "ran: 1.20 nothing" 0 "$(ran "Result: 0 tests, 3 excluded")"
expect "ran: before 1.20" 3 "$(ran "5 tests, 1 failure, 2 excluded")"
expect "ran: no summary" "" "$(ran "boom")"
printf 'Running ExUnit with seed: 123, max_cases: 4\n' >"$tmp/log"
expect "seed: 1.20" 123 "$(seed_of "$tmp/log")"
printf 'Randomized with seed 456\n' >"$tmp/log"
expect "seed: before 1.20" 456 "$(seed_of "$tmp/log")"
printf 'nothing\n' >"$tmp/log"
expect "seed: none" "" "$(seed_of "$tmp/log")"
printf 'A.Test [test/a_test.exs]\n  * test one [L#3]\r  * test one (1.2ms) [L#3]\n  * test two [L#5]\r  * test two (excluded) [L#5]\n\nB.Test [test/b_test.exs]\n  * test one (2.0s) [L#9]\n' >"$tmp/log"
expect "traced: ran tests by file" "$(printf 'test/a_test.exs\ttest one\ntest/b_test.exs\ttest one')" "$(traced_tests "$tmp/log")"

# --- escaping and the list ----------------------------------------------------
expect "property escape" "a%3Ab%2Cc%25" "$(escape_property "a:b,c%")"
expect "data escape" "x%0Ay" "$(escape_data $'x\ny')"
printf '# comment\tx\na.exs\ttest one\thttps://x/1\t2026-01-01\n' >"$tmp/list"
expect "list has an entry" yes "$(list_has "$tmp/list" a.exs "test one" && echo yes || echo no)"
expect "list lacks another file" no "$(list_has "$tmp/list" b.exs "test one" && echo yes || echo no)"
expect "comments are not entries" 1 "$(list_entries "$tmp/list" | grep -c .)"

# --- collisions.exs -----------------------------------------------------------
if command -v elixir >/dev/null; then
  mkdir -p "$tmp/names/test"
  cat >"$tmp/names/test/a_test.exs" <<'EXS'
defmodule ATest do
  use ExUnit.Case
  describe "group" do
    test "shared", %{} do
    end
  end
  test "alone" do
  end
end
EXS
  cat >"$tmp/names/test/b_test.exs" <<'EXS'
defmodule BTest do
  use ExUnit.Case
  describe "group" do
    test "shared" do
    end
  end
  test "#{1} interpolated" do
  end
  property "alone" do
  end
end
EXS
  printf 'not elixir (\n' >"$tmp/names/test/broken_test.exs"
  printf 'test/a_test.exs\ntest/b_test.exs\ntest/broken_test.exs\n' >"$tmp/names/files"
  printf 'test/a_test.exs\tATest\ttest group shared\ntest/a_test.exs\tATest\ttest alone\n' >"$tmp/names/flakes"
  expect "collisions: a name in a describe of another file; none for a name only here" \
    "$(printf 'test/a_test.exs\tATest\ttest group shared\ttest/b_test.exs\ntest/a_test.exs\tATest\ttest alone\t')" \
    "$(cd "$tmp/names" && elixir "$root/flaky/collisions.exs" flakes files)"
else
  fail "collisions.exs needs elixir"
fi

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
  expect "the whole leg was rerun with the first run's seed" yes "$(grep -q 'rerunning the whole leg once, same seed' "$d/log" && echo yes || echo no)"
  expect "it is annotated" yes "$(grep -q '^::warning file=test/flaky_demo_test.exs,title=Flaky test::' "$d/log" && echo yes || echo no)"
  expect "it is in the summary" yes "$(grep -q 'fails on its first run' "$d/summary" && echo yes || echo no)"

  expect "no other file holds its name" "" "$(cut -f6 "$d/flakes.tsv")"

  # Without a reset the rerun sees the marker the first run wrote; resetting
  # it puts back the first run's state, so the test fails again: red.
  d="$tmp/reset" && mkdir -p "$d"
  export FLAKY_DEMO_DIR="$d"
  expect "a rerun from the first run's state fails again" 2 "$(FLAKY_RESET="rm -f '$d/ran'" rerun "$d" "mix test --only flaky_demo_flaky")"
  expect "the reset ran before the rerun" yes "$(grep -q 'Resetting before the rerun' "$d/log" && echo yes || echo no)"
  expect "and it is no flake" 0 "$(grep -c . "$d/flakes.tsv")"

  d="$tmp/reset-fails" && mkdir -p "$d"
  export FLAKY_DEMO_DIR="$d"
  expect "a failed reset keeps the leg red" 2 "$(FLAKY_RESET="exit 7" rerun "$d" "mix test --only flaky_demo_flaky")"
  expect "and nothing is rerun" 1 "$(grep -c 'with seed' "$d/log")"
  expect "it says why" yes "$(grep -q '^::error::The reset before the rerun (exit 7) exited 7' "$d/log" && echo yes || echo no)"

  d="$tmp/reset-ok" && mkdir -p "$d"
  export FLAKY_DEMO_DIR="$d"
  expect "a reset that keeps the state still finds the flake" 0 "$(FLAKY_RESET="true" rerun "$d" "mix test --only flaky_demo_flaky")"

  d="$tmp/failing" && mkdir -p "$d"
  expect "a failing test stays red" 2 "$(rerun "$d" "mix test --only flaky_demo_failing")"
  expect "a failing test was rerun" "reran=true" "$(grep reran "$d/out")"
  expect "a failing test is no flake" 0 "$(grep -c . "$d/flakes.tsv")"

  d="$tmp/leak" && mkdir -p "$d"
  expect "a test that fails only with the rest of its leg stays red" 2 "$(rerun "$d" "mix test --only flaky_demo_leak")"
  expect "it was rerun" "reran=true" "$(grep reran "$d/out")"
  expect "and is no flake" 0 "$(grep -c . "$d/flakes.tsv")"

  d="$tmp/max" && mkdir -p "$d"
  export FLAKY_DEMO_DIR="$d"
  expect "more failures than max-reruns stay red" 2 "$(FLAKY_MAX=0 rerun "$d" "mix test --only flaky_demo_flaky")"
  expect "and are not rerun" "reran=false" "$(grep reran "$d/out")"

  d="$tmp/crash" && mkdir -p "$d"
  expect "a command that fails outside a test stays red" 3 "$(rerun "$d" "exit 3")"
  expect "and is not rerun" "reran=false" "$(grep reran "$d/out")"

  nightly() { # dir list ; prints the exit status
    (cd "$fixture" && env -u GH_TOKEN FLAKY_COMMAND="mix test" FLAKY_LIST="$2" FLAKY_SEEDS=2 \
      GITHUB_STEP_SUMMARY="$1/summary" "$root/flaky/nightly.sh" >"$1/log" 2>&1)
    echo $?
  }
  d="$tmp/nightly" && mkdir -p "$d"
  expect "nightly is red when a quarantined test fails under every seed" 1 "$(nightly "$d" test/flaky_tests.tsv)"
  expect "and calls it broken" yes \
    "$(grep -q '^test/flaky_demo_test.exs: test quarantined: excluded by the list: failed 2 of 2: broken, not flaky' "$d/log" && echo yes || echo no)"

  d="$tmp/nightly-pass" && mkdir -p "$d"
  printf 'test/flaky_demo_leak_test.exs\ttest leaks Application env\t-\t2026-01-01\n' >"$d/list"
  expect "nightly is green when the quarantined tests pass" 0 "$(nightly "$d" "$d/list")"
  expect "a pass is not called a fix" yes "$(grep -q 'passed under every seed (not a fix' "$d/log" && echo yes || echo no)"
  expect "it ran inside its whole file" yes "$(grep -q 'Seed [0-9]* (1 of 2): test/flaky_demo_leak_test.exs' "$d/log" && echo yes || echo no)"

  d="$tmp/nightly-gone" && mkdir -p "$d"
  printf 'test/flaky_demo_test.exs\ttest renamed away\t-\t2026-01-01\n' >"$d/list"
  expect "nightly is red when a quarantined test no longer exists" 1 "$(nightly "$d" "$d/list")"
  expect "and says it did not run" yes "$(grep -q 'test renamed away: failed 0 of 2: did not run' "$d/log" && echo yes || echo no)"

  d="$tmp/nightly-twin" && mkdir -p "$d"
  printf 'test/flaky_demo_test.exs\ttest twin name\t-\t2026-01-01\n' >"$d/list"
  expect "nightly is red when the name also matches another file's test" 1 "$(nightly "$d" "$d/list")"
  expect "and names that file" yes "$(grep -q 'also matches a test in test/flaky_demo_leak_test.exs' "$d/log" && echo yes || echo no)"

  d="$tmp/nightly-many" && mkdir -p "$d"
  printf 'test/flaky_demo_leak_test.exs\ttest leaks Application env\t-\t2026-01-01\n' >"$d/list"
  expect "nightly is red when the list is over its bound" 1 "$( (cd "$fixture" && env -u GH_TOKEN FLAKY_COMMAND="mix test" FLAKY_LIST="$d/list" FLAKY_SEEDS=1 FLAKY_MAX_ENTRIES=0 "$root/flaky/nightly.sh" >"$d/log" 2>&1); echo $?)"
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
# Filing runs: a push to the default branch (and merge_group).
export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=p \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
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
expect "auto-merge is never armed" 0 "$(grep -c '^pr merge' "$tmp/gh.log")"

: >"$tmp/gh.log"
rm -rf "$tmp/report/leg-1"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=p \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "no flakes: report does nothing" 0 "$(grep -c . "$tmp/gh.log")"

# A repository where Actions may not open pull requests: the branch is still
# written, and the step fails with a compare link.
: >"$tmp/gh.log"
mkdir -p "$tmp/report/leg-2"
printf 'c_test.exs\tC\ttest third\tleg 2\thttps://x/runs/2\n' >"$tmp/report/leg-2/flakes.tsv"
cp "$tmp/bin/gh" "$tmp/gh-ok"
sed -i 's|^  "api repos/o/r/pulls "\*) echo "https://x/pull/10" ;;|  "api repos/o/r/pulls "*) exit 1 ;;|' "$tmp/bin/gh"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=p \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "no pull request allowed: report fails" 1 "$?"
expect "the list is still written" 1 "$(grep -c -- '-X PUT repos/o/r/contents/test/flaky_tests.tsv' "$tmp/gh.log")"
expect "it errors with a compare link" 1 "$(grep -c '^::error::Could not open the quarantine pull request.*compare/main...flaky-quarantine' "$tmp/report.log")"
cp "$tmp/gh-ok" "$tmp/bin/gh"

# A refused pr-token falls back to the issues token, and the step fails naming the secret.
: >"$tmp/gh.log"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=bad \
  FLAKY_PR_TOKEN_SECRET=BOT_TOKEN "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "a refused pr-token: report fails" 1 "$?"
expect "it names the secret" 1 "$(grep -c '^::error::pr-token was refused: BOT_TOKEN is expired' "$tmp/report.log")"
expect "the list is written with the issues token" 1 "$(grep -c -- '-X PUT repos/o/r/contents/test/flaky_tests.tsv' "$tmp/gh.log")"

# An empty pr-token (a missing secret) fails too.
: >"$tmp/gh.log"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN='' \
  FLAKY_PR_TOKEN_SECRET=BOT_TOKEN "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "a missing pr-token: report fails" 1 "$?"
expect "it says the secret is missing" 1 "$(grep -c '^::error::pr-token is empty: BOT_TOKEN is missing' "$tmp/report.log")"

# The workflow's own token with dispatch-workflow: the pull request gets checks that way.
: >"$tmp/gh.log"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=t \
  FLAKY_DISPATCH=ci.yml "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "own token plus dispatch: report exits 0" 0 "$?"
expect "it dispatches the workflow on the branch" 1 "$(grep -c '^workflow run ci.yml --ref flaky-quarantine' "$tmp/gh.log")"

# A flake whose name another file also uses, and one whose leg could not
# check: their issues, but no quarantine.
: >"$tmp/gh.log"
mv "$tmp/report/leg-2" "$tmp/leg-2"
mkdir -p "$tmp/report/leg-3"
printf 'd_test.exs\tD\ttest twin\tleg 3\thttps://x/runs/3\te_test.exs\nf_test.exs\tF\ttest unchecked\tleg 3\thttps://x/runs/3\t?\n' >"$tmp/report/leg-3/flakes.tsv"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=p \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "a name used twice: report fails" 1 "$?"
expect "it still opens both issues" 2 "$(grep -c '^issue create --title Flaky test: [df]_test.exs' "$tmp/gh.log")"
expect "the issue names the other file" 1 "$(grep -c 'also in .e_test.exs.' "$tmp/gh.log")"
expect "neither is written to the list" 0 "$(grep -c -- '-X PUT repos/o/r/contents/test/flaky_tests.tsv' "$tmp/gh.log")"
expect "no pull request" 0 "$(grep -c '^api repos/o/r/pulls' "$tmp/gh.log")"
expect "both are annotated" 2 "$(grep -c '^::error file=[df]_test.exs,title=Flaky test not quarantined::' "$tmp/report.log")"

# Issues only (quarantine false): no list, no pull request, and a shared name
# does not matter.
: >"$tmp/gh.log"
GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t FLAKY_PR_TOKEN=p \
  FLAKY_QUARANTINE=false "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "issues only: report exits 0" 0 "$?"
expect "issues only: it opens the issues" 2 "$(grep -c '^issue create --title Flaky test: [df]_test.exs' "$tmp/gh.log")"
expect "issues only: they say the tier is not quarantined" 2 "$(grep -c 'This tier is not quarantined' "$tmp/gh.log")"
expect "issues only: no list, branch or pull request" 0 "$(grep -c -E -- '-X PUT|git/refs|^api repos/o/r/pulls|^pr ' "$tmp/gh.log")"
rm -rf "$tmp/report/leg-3"
mv "$tmp/leg-2" "$tmp/report/leg-2"

# Not a filing run: a push to another branch files nothing.
: >"$tmp/gh.log"
GITHUB_REF=refs/heads/topic GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r \
  GH_TOKEN=t FLAKY_PR_TOKEN=p "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "a push to another branch: exits 0" 0 "$?"
expect "and files nothing" 0 "$(grep -c -E '^issue (create|comment)|contents/test/flaky_tests.tsv -f|^api repos/o/r/pulls' "$tmp/gh.log")"

# A pull request run: one comment on the pull request, nothing filed.
: >"$tmp/gh.log"
echo '{"pull_request":{"number":7}}' >"$tmp/event.json"
GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/pull/7/merge GITHUB_EVENT_PATH="$tmp/event.json" \
  GH_STUB_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" FLAKY_DIR="$tmp/report" GH_REPO=o/r GH_TOKEN=t \
  "$root/flaky/report.sh" >"$tmp/report.log" 2>&1
expect "a pull request run: exits 0" 0 "$?"
expect "it comments on the pull request" 1 "$(grep -c '^api repos/o/r/issues/7/comments -f body=<!-- flaky-report -->' "$tmp/gh.log")"
expect "and files nothing" 0 "$(grep -c -E '^issue (create|comment)|contents/test/flaky_tests.tsv|^api repos/o/r/pulls' "$tmp/gh.log")"

echo
if [ "$failures" -eq 0 ]; then echo "all passed"; else echo "$failures failed"; fi
[ "$failures" -eq 0 ]
