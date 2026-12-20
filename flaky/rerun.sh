#!/usr/bin/env bash
# Runs an ExUnit test command; when it fails, reruns only the tests that failed
# (`<command> --failed`) once. A test that failed and then passed is a flake:
# it is written to flakes.tsv, annotated and listed in the step summary, and
# the step passes. A rerun that fails, or a failure that is not a list of
# failed tests (the suite did not load, the command crashed, too many tests
# failed), keeps the step red.
#
# Environment:
#   FLAKY_COMMAND    the test command, evaluated by bash; `--failed` is appended for the rerun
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

echo "::group::$n failed test(s): rerunning only those, once (--failed)"
cat "$work/first.tsv"
echo "::endgroup::"
reran=true
run "$work/rerun.log" --failed
rerun_status=$?

if [ "$rerun_status" -ne 0 ] || ! rerun_ran_clean "$work/rerun.log" "$n"; then
  echo "::error::The rerun of the $n failed test(s) did not pass, so this leg stays red."
  [ "$rerun_status" -ne 0 ] || rerun_status=1
  exit "$rerun_status"
fi

while IFS=$'\t' read -r file module name; do
  printf '%s\t%s\t%s\t%s\t%s\n' "$file" "$module" "$name" "$label" "$run_url" >>"$flakes"
  annotate warning "$file" "Flaky test" "$name failed, then passed when rerun. It is reported and quarantined; see the step summary."
done <"$work/first.tsv"
n_flakes="$n"

{
  echo "### Flaky tests ($label)"
  echo
  echo "These failed, then passed when rerun alone, so the leg passes. Each is reported as a flaky test."
  echo
  echo "| file | test |"
  echo "|---|---|"
  while IFS=$'\t' read -r file _module name; do
    echo "| \`$file\` | $(md_cell "$name") |"
  done <"$work/first.tsv"
} | summary
exit 0
