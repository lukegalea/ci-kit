#!/usr/bin/env bash
# Runs an ExUnit test command; when it fails, reruns the whole command once
# with the same seed (`<command> --seed <n>`): the same files, the same order,
# the same load. A test that failed and then passed in that identical rerun is
# a flake: it is written to flakes.tsv, annotated and listed in the step
# summary, and the step passes. Anything else keeps the step red: a rerun that
# fails (a test that fails only with the rest of the leg fails again here), a
# failure that is not a list of failed tests (the suite did not load, the
# command crashed), too many failed tests, or a rerun that ran fewer tests.
#
# The rerun starts from what the first run left behind (rows a test committed
# outside the sandbox, files, caches) unless FLAKY_RESET puts it back first, for
# example by dropping the test database so the test command recreates it. When
# the reset fails, nothing is rerun and the step stays red.
#
# Each flake also records the other test files that hold a test of the same
# name (collisions.exs): the quarantine excludes by name, so flaky-report
# leaves such a test out of the quarantine pull request.
#
# Environment:
#   FLAKY_COMMAND    the test command, evaluated by bash; `--seed <n>` is appended for the rerun
#   FLAKY_RESET      optional command, evaluated by bash, run before the rerun to restore the
#                    state the first run started from
#   FLAKY_LOG        optional file that receives both runs' output (appended)
#   FLAKY_MAX        rerun only when at most this many tests failed (default 10)
#   FLAKY_OUT        directory for flakes.tsv (default a new directory under $RUNNER_TEMP)
#   FLAKY_LABEL      what to call this leg in reports (default $GITHUB_JOB)
#   FLAKY_RUN_URL    link to this run (default built from GITHUB_* variables)
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

: "${FLAKY_COMMAND:?FLAKY_COMMAND is required}"
max="${FLAKY_MAX:-10}"
out="${FLAKY_OUT:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/flaky-$$-$RANDOM}"
label="${FLAKY_LABEL:-${GITHUB_JOB:-test}}"
run_url="${FLAKY_RUN_URL:-${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}}"
build_root="${MIX_BUILD_PATH:-${MIX_BUILD_ROOT:-_build}}"
mkdir -p "$out"
flakes="$out/flakes.tsv"
: >"$flakes"
work="$(mktemp -d)"

reran=false
n_flakes=0
artifact="flaky-tests-${GITHUB_JOB:-job}-$(basename "$out")"
# Outputs are written once, on exit, whatever the path.
# shellcheck disable=SC2329 # called by the EXIT trap
write_outputs() {
  printf 'reran=%s\nflakes=%s\nflakes-file=%s\nartifact-name=%s\n' \
    "$reran" "$n_flakes" "$flakes" "$artifact" >>"${GITHUB_OUTPUT:-/dev/null}"
}
trap write_outputs EXIT
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }

# run <log>: evaluates the command (plus any extra words) and keeps its output.
run() {
  local log="$1"
  shift
  if [ -n "${FLAKY_LOG:-}" ]; then
    (eval "$FLAKY_COMMAND $*") 2>&1 | tee "$log" | tee -a "$FLAKY_LOG"
  else
    (eval "$FLAKY_COMMAND $*") 2>&1 | tee "$log"
  fi
  return "${PIPESTATUS[0]}"
}

failed_tests() { # prints manifest_failures over every manifest under the build root
  local manifests=()
  while IFS= read -r m; do manifests+=("$m"); done < <(find_manifests "$build_root")
  [ "${#manifests[@]}" -gt 0 ] || return 0
  elixir "$here/failures.exs" "${manifests[@]}"
}

# A manifest left by an earlier run (a restored _build) would make --failed
# rerun tests this run never failed. Start clean.
find_manifests "$build_root" | while IFS= read -r m; do rm -f "$m"; done

run "$work/first.log"
status=$?
[ "$status" -eq 0 ] && exit 0

failed_tests >"$work/first.tsv"
n="$(grep -c . "$work/first.tsv")"
if [ "$n" -eq 0 ] || grep -qx all "$work/first.tsv"; then
  echo "::error::The test command exited $status without a list of failed tests (the suite did not load or the command failed outside a test), so nothing is rerun."
  exit "$status"
fi
if [ "$n" -gt "$max" ]; then
  echo "::error::$n tests failed, more than the $max this leg reruns: that is not flakiness. Nothing is rerun."
  exit "$status"
fi

seed="$(seed_of "$work/first.log")"
first_ran="$(tests_ran "$work/first.log")"
if [ -z "$seed" ] || [ -z "$first_ran" ]; then
  echo "::error::The first run printed no seed or no summary line, so it cannot be repeated exactly. Nothing is rerun."
  exit "$status"
fi

echo "::group::$n failed test(s): rerunning the whole leg once, same seed ($seed)"
cat "$work/first.tsv"
echo "::endgroup::"
reran=true
started=$SECONDS
if [ -n "${FLAKY_RESET:-}" ]; then
  echo "::group::Resetting before the rerun: $FLAKY_RESET"
  (eval "$FLAKY_RESET") 2>&1 | tee -a "${FLAKY_LOG:-/dev/null}"
  reset_status="${PIPESTATUS[0]}"
  echo "::endgroup::"
  if [ "$reset_status" -ne 0 ]; then
    echo "::error::The reset before the rerun ($FLAKY_RESET) exited $reset_status, so the rerun would not start from the first run's state. Nothing is rerun and this leg stays red."
    exit "$status"
  fi
fi
run "$work/rerun.log" --seed "$seed"
rerun_status=$?
rerun_secs=$((SECONDS - started))

if [ "$rerun_status" -ne 0 ] || ! rerun_ran_clean "$work/rerun.log" "$first_ran"; then
  echo "::error::The rerun of the whole leg with the same seed ($seed) did not pass, or ran fewer than the first run's $first_ran tests, so this leg stays red. A test that fails only alongside the rest of the leg fails here too: look for another test leaking state, or a timeout under load."
  [ "$rerun_status" -ne 0 ] || rerun_status=1
  exit "$rerun_status"
fi

# The other test files holding the same name. `?` when they could not be read:
# flaky-report then quarantines nothing it cannot check.
test_files >"$work/test-files.txt"
if ! elixir "$here/collisions.exs" "$work/first.tsv" "$work/test-files.txt" >"$work/checked.tsv" 2>"$work/collisions.err" ||
  [ "$(grep -c . "$work/checked.tsv")" -ne "$n" ]; then
  echo "::warning::Could not look for other tests of the same name: $(head -c 500 "$work/collisions.err")"
  awk -F '\t' -v OFS='\t' '{print $1, $2, $3, "?"}' "$work/first.tsv" >"$work/checked.tsv"
fi

while IFS=$'\t' read -r file module name others; do
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$file" "$module" "$name" "$label" "$run_url" "$others" >>"$flakes"
  annotate warning "$file" "Flaky test" "$name failed, then passed when the whole leg was rerun with the same seed ($seed). See the step summary."
done <"$work/checked.tsv"
n_flakes="$n"

{
  echo "### Flaky tests ($label)"
  echo
  echo "These failed, then passed when the whole leg was rerun with the same seed ($seed), so the leg passes. The rerun took ${rerun_secs}s."
  echo
  echo "| file | test |"
  echo "|---|---|"
  while IFS=$'\t' read -r file _module name; do
    echo "| \`$file\` | $(md_cell "$name") |"
  done <"$work/first.tsv"
} | summary
exit 0
