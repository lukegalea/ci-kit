#!/usr/bin/env bash
# Runs the quarantined tests (`<command> <files> --only test:<name> ...`) and
# comments the result on each test's issue, with the count of green nights in
# a row, so a person can see when a test may be fixed.
#
# Environment:
#   FLAKY_COMMAND   the test command, evaluated by bash (for example `mix test`)
#   FLAKY_LIST      quarantine list (default test/flaky_tests.tsv)
#   GH_TOKEN        token for issue comments (issues: write); unset to skip comments
#   GH_REPO         owner/name
# Exits non-zero only when the tests could not run (the suite did not load).
# A quarantined test that fails is expected and is reported, not a red run.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

: "${FLAKY_COMMAND:?FLAKY_COMMAND is required}"
list="${FLAKY_LIST:-test/flaky_tests.tsv}"
build_root="${MIX_BUILD_PATH:-${MIX_BUILD_ROOT:-_build}}"
run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
work="$(mktemp -d)"
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }
marker_pass="<!-- flaky-nightly:pass -->"
marker_fail="<!-- flaky-nightly:fail -->"

list_entries "$list" >"$work/entries.tsv"
if [ ! -s "$work/entries.tsv" ]; then
  echo "No quarantined tests in $list."
  echo "No quarantined tests in \`$list\`." | summary
  exit 0
fi

args=()
while IFS=$'\t' read -r file _rest; do args+=("$file"); done < <(cut -f1 "$work/entries.tsv" | sort -u)
while IFS=$'\t' read -r _file name _rest; do args+=(--only "test:$name"); done <"$work/entries.tsv"

find_manifests "$build_root" | while IFS= read -r m; do rm -f "$m"; done
# shellcheck disable=SC2294 # the command is a string by design; the arguments stay quoted.
(eval "$FLAKY_COMMAND" '"${args[@]}"') 2>&1 | tee "$work/run.log"
status="${PIPESTATUS[0]}"

manifests=()
while IFS= read -r m; do manifests+=("$m"); done < <(find_manifests "$build_root")
: >"$work/failed.tsv"
[ "${#manifests[@]}" -eq 0 ] || elixir "$here/failures.exs" "${manifests[@]}" >"$work/failed.tsv"
if grep -qx all "$work/failed.tsv" || { [ "$status" -ne 0 ] && [ ! -s "$work/failed.tsv" ]; }; then
  echo "::error::The quarantined tests did not run (exit $status, no list of failed tests)."
  [ "$status" -ne 0 ] || status=1
  exit "$status"
fi

{
  echo "### Quarantined tests, nightly"
  echo
  echo "| file | test | tonight | green nights in a row |"
  echo "|---|---|---|---|"
} | summary
while IFS=$'\t' read -r file name issue _date; do
  if awk -F '\t' -v f="$file" -v n="$name" '$1 == f && $3 == n {found = 1} END {exit !found}' "$work/failed.tsv"; then
    result=failed marker="$marker_fail"
  else
    result=passed marker="$marker_pass"
  fi
  streak="-"
  if [ -n "${GH_TOKEN:-}" ] && [[ "$issue" == http* ]]; then
    number="${issue##*/}"
    # Consecutive passes before tonight, from this job's own earlier comments.
    before="$(gh api --paginate "repos/$GH_REPO/issues/$number/comments" --jq '.[].body' 2>/dev/null |
      grep -oE '<!-- flaky-nightly:(pass|fail) -->' | awk '/fail/ {n = 0; next} {n++} END {print n + 0}')"
    if [ "$result" = passed ]; then streak=$((before + 1)); else streak=0; fi
    gh issue comment "$issue" --body "Nightly run: **$result** ($run_url). Green nights in a row: $streak.
$marker" >/dev/null || echo "::warning::Could not comment on $issue."
  fi
  echo "| \`$file\` | $(md_cell "$name") | $result | $streak |" | summary
  echo "$result: $file: $name (green nights in a row: $streak)"
done <"$work/entries.tsv"
exit 0
