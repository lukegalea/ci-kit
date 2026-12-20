#!/usr/bin/env bash
# Runs the quarantined tests the way they flaked, not alone: each one inside
# its whole test file, with every other test of that file, under several
# seeds (`<command> <files> --include test:<name> ... --seed <n>`). Comments the
# result on each test's issue, and fails the run when:
#
# - a quarantined test failed under every seed: it is broken, not flaky;
# - a quarantined test did not run at all (renamed, moved or deleted), or its
#   name also matches a test in another file, which the quarantine then
#   excludes too: the presence check, one `--trace` run of the whole suite;
# - an entry's issue is closed or missing, or the list holds more than
#   FLAKY_MAX_ENTRIES tests;
# - the tests could not run (the suite did not load).
#
# Passing nights are reported, not counted: they are not a fix.
#
# Environment:
#   FLAKY_COMMAND      the test command, evaluated by bash (for example `mix test`)
#   FLAKY_LIST         quarantine list (default test/flaky_tests.tsv)
#   FLAKY_SEEDS        how many seeds (default 5)
#   FLAKY_MAX_ENTRIES  the most tests the list may hold (default 20)
#   GH_TOKEN           token for issue reads and comments (issues: write); unset to skip them
#   GH_REPO            owner/name
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

: "${FLAKY_COMMAND:?FLAKY_COMMAND is required}"
list="${FLAKY_LIST:-test/flaky_tests.tsv}"
seeds="${FLAKY_SEEDS:-5}"
max_entries="${FLAKY_MAX_ENTRIES:-20}"
build_root="${MIX_BUILD_PATH:-${MIX_BUILD_ROOT:-_build}}"
run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
work="$(mktemp -d)"
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }
red=false
problem() { # file message
  annotate error "$1" "Quarantine" "$2"
  echo "- \`$1\`: $(md_cell "$2")" >>"$work/problems.md"
  red=true
}
: >"$work/problems.md"

clear_manifests() { find_manifests "$build_root" | while IFS= read -r m; do rm -f "$m"; done; }
failures() { # prints the failed tests of the last run, or `all`
  local manifests=()
  while IFS= read -r m; do manifests+=("$m"); done < <(find_manifests "$build_root")
  [ "${#manifests[@]}" -eq 0 ] || elixir "$here/failures.exs" "${manifests[@]}"
}

list_entries "$list" >"$work/entries.tsv"
if [ ! -s "$work/entries.tsv" ]; then
  echo "No quarantined tests in $list."
  echo "No quarantined tests in \`$list\`." | summary
  exit 0
fi
n_entries="$(grep -c . "$work/entries.tsv")"
if [ "$n_entries" -gt "$max_entries" ]; then
  problem "$list" "$n_entries tests are quarantined, more than the $max_entries allowed: fix some before quarantining more."
fi

only=()
include=()
while IFS=$'\t' read -r _file name _rest; do
  only+=(--only "test:$name")
  include+=(--include "test:$name")
done <"$work/entries.tsv"
files=()
while IFS= read -r f; do files+=("$f"); done < <(cut -f1 "$work/entries.tsv" | sort -u)

# --- presence: which tests do the quarantined names select, suite-wide? --------
echo "::group::Presence: the whole suite, --only the quarantined names, --trace"
clear_manifests
# shellcheck disable=SC2294 # the command is a string by design; the arguments stay quoted.
(eval "$FLAKY_COMMAND" '"${only[@]}"' --trace) >"$work/presence.log" 2>&1
cat "$work/presence.log"
echo "::endgroup::"
if [ -z "$(summary_line "$work/presence.log")" ]; then
  echo "::error::The presence run printed no summary line: the suite did not load."
  exit 1
fi
traced_tests "$work/presence.log" >"$work/ran.tsv"

# --- seeded runs, each quarantined test inside its whole file ------------------
: >"$work/fails.tsv"
seed_list=()
for i in $(seq 1 "$seeds"); do
  seed=$(((RANDOM * 32768 + RANDOM) % 1000000 + i))
  seed_list+=("$seed")
  echo "::group::Seed $seed ($i of $seeds): ${files[*]}"
  clear_manifests
  # shellcheck disable=SC2294
  (eval "$FLAKY_COMMAND" '"${files[@]}"' '"${include[@]}"' --seed "$seed") >"$work/seed-$i.log" 2>&1
  status=$?
  cat "$work/seed-$i.log"
  echo "::endgroup::"
  failures >"$work/failed-$i.tsv"
  if grep -qx all "$work/failed-$i.tsv" || { [ "$status" -ne 0 ] && [ ! -s "$work/failed-$i.tsv" ]; }; then
    echo "::error::Seed $seed: the tests did not run (exit $status, no list of failed tests)."
    exit 1
  fi
  cat "$work/failed-$i.tsv" >>"$work/fails.tsv"
done

{
  echo "### Quarantined tests, nightly"
  echo
  echo "Each ran inside its whole file under $seeds seeds (${seed_list[*]})."
  echo
  echo "| file | test | failed | verdict |"
  echo "|---|---|---|---|"
} | summary

while IFS=$'\t' read -r file name issue _date; do
  in_file="$(awk -F '\t' -v f="$file" -v n="$name" '$1 == f && $2 == n' "$work/ran.tsv" | grep -c .)"
  elsewhere="$(awk -F '\t' -v f="$file" -v n="$name" '$1 != f && $2 == n {print $1}' "$work/ran.tsv" | paste -sd, -)"
  failed="$(awk -F '\t' -v f="$file" -v n="$name" '$1 == f && $3 == n' "$work/fails.tsv" | grep -c .)"
  if [ "$in_file" -eq 0 ]; then
    verdict="did not run: renamed, moved or deleted? Fix its line in $list."
    problem "$file" "$name $verdict"
  elif [ "$failed" -ge "$seeds" ]; then
    verdict="broken, not flaky: it failed under every seed. Fix it; the nightly stays red until then."
    problem "$file" "$name is $verdict"
  elif [ "$failed" -gt 0 ]; then
    verdict="still flaky"
  else
    verdict="passed under every seed (not a fix: release it once the cause is found and fixed)"
  fi
  if [ -n "$elsewhere" ]; then
    problem "$file" "$name: the same name also selects a test in $elsewhere, which the quarantine excludes too. Rename one of them."
    verdict="$verdict; its name also matches a test in $elsewhere"
  fi
  if [ -n "${GH_TOKEN:-}" ]; then
    if [[ "$issue" != http* ]]; then
      problem "$file" "$name has no issue in $list."
    else
      state="$(gh api "repos/$GH_REPO/issues/${issue##*/}" --jq .state 2>/dev/null || echo unknown)"
      if [ "$state" = closed ]; then
        problem "$file" "$name is still quarantined but its issue $issue is closed: delete its line, or reopen the issue."
      fi
      gh issue comment "$issue" --body "Nightly run ($run_url): ran inside \`$file\` under $seeds seeds, failed under $failed. Verdict: $verdict." >/dev/null ||
        echo "::warning::Could not comment on $issue."
    fi
  fi
  echo "| \`$file\` | $(md_cell "$name") | $failed of $seeds | $(md_cell "$verdict") |" | summary
  echo "$file: $name: failed $failed of $seeds: $verdict"
done <"$work/entries.tsv"

if [ "$red" = true ]; then
  { echo; echo "**Needs a person:**"; cat "$work/problems.md"; } | summary
  echo "::error::The quarantine needs a person: see the annotations and the step summary."
  exit 1
fi
exit 0
