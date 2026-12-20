#!/usr/bin/env bash
# Offline tests for dep-audit and dep-bump: the pure functions in lib.sh
# against fixtures, then dep-audit.sh and dep-bump.sh end to end with mix,
# curl and gh replaced by stubs. Run: dep-audit/test/run.sh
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
has() { # name grep-args...
  local name="$1"
  shift
  if grep -q "$@"; then pass "$name"; else fail "$name"; fi
}

# --- audit_mode --------------------------------------------------------------
expect "pull request is advisory" advisory "$(audit_mode pull_request auto)"
expect "pull_request_target is advisory" advisory "$(audit_mode pull_request_target auto)"
expect "empty mode means auto" advisory "$(audit_mode pull_request "")"
expect "merge queue blocks" blocking "$(audit_mode merge_group auto)"
expect "push blocks" blocking "$(audit_mode push auto)"
expect "schedule blocks" blocking "$(audit_mode schedule auto)"
expect "dispatch blocks" blocking "$(audit_mode workflow_dispatch auto)"
expect "explicit blocking wins on a pull request" blocking "$(audit_mode pull_request blocking)"
expect "explicit advisory wins on a push" advisory "$(audit_mode push advisory)"
audit_mode push sometimes 2>/dev/null
expect "an unknown mode is an error" 2 "$?"

# --- parsing -----------------------------------------------------------------
expect "hex.audit pairs" "phoenix_live_view 1.2.16,postgrex 0.23.0" "$(audit_pairs "$fx/hex-audit.txt" | paste -sd, -)"
expect "hex.audit packages" "phoenix_live_view postgrex" "$(audit_packages "$fx/hex-audit.txt")"
expect "mix_audit pairs" "decimal 3.2.0" "$(audit_pairs "$fx/mix-audit.txt")"
expect "mix_audit with colour codes" "decimal 3.2.0" "$(audit_pairs "$fx/mix-audit-colour.txt")"
expect "a missing report names nothing" "" "$(audit_packages "$fx/none.txt")"

# --- audit_introduced -----------------------------------------------------------
expect "versions the base locks are not brought in" "" "$(audit_introduced "$fx/hex-audit.txt" "$fx/base.lock")"
expect "a version the base does not lock is brought in" "decimal 3.2.0" "$(audit_introduced "$fx/mix-audit.txt" "$fx/base.lock")"
expect "no base lock: everything is brought in" "phoenix_live_view 1.2.16,postgrex 0.23.0" \
  "$(audit_introduced "$fx/hex-audit.txt" "$fx/none.lock" | paste -sd, -)"

# --- audit_comment_body ------------------------------------------------------
body="$(audit_comment_body "$fx/hex-audit.txt" "phoenix_live_view postgrex" https://run)"
expect "body starts with the marker" "$(audit_marker)" "$(head -1 <<<"$body")"
has "advisory body says it does not block" "does not block" <<<"$body"
has "body holds the report" "EEF-CVE-2026-151446" <<<"$body"
body="$(audit_comment_body "$fx/mix-audit.txt" decimal https://run "decimal 3.2.0")"
has "introduced body names the version" "brings in decimal 3.2.0" <<<"$body"
body="$(audit_comment_body "$fx/none.txt" "" https://run)"
has "clean body" "clean" <<<"$body"

# --- end to end ----------------------------------------------------------------
# Stubs: mix prints a fixture and exits with STUB_MIX_STATUS for hex.audit, and
# says deps.audit is absent; curl serves the base lock and records comment
# calls; gh is not needed by dep-audit.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat >"$tmp/bin/mix" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  hex.audit)
    if [ "${STUB_MIX_STATUS:-0}" = 0 ]; then echo "No retired or security advisory packages found"; else cat "$STUB_REPORT"; fi
    exit "${STUB_MIX_STATUS:-0}"
    ;;
  help) exit 1 ;;
  deps.update) shift; echo "$*" >"$STUB_UPDATED"; sed -i 's/0.23.0/0.23.1/' mix.lock ;;
esac
STUB
cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
echo "$*" >>"$STUB_CURL_LOG"
case "$url" in
  */contents/*) cat "$STUB_BASE_LOCK" ;;
  */comments\?*) echo "${STUB_COMMENTS:-[]}" ;;
  *) echo '{}' ;;
esac
STUB
chmod +x "$tmp/bin/mix" "$tmp/bin/curl"

run_audit() { # event mode base_ref -> sets status, reads outputs
  local event="$1" mode="$2" base="$3"
  rm -rf "$tmp/runner" && mkdir -p "$tmp/runner"
  : >"$tmp/curl.log"
  (
    cd "$tmp" || exit 99
    PATH="$tmp/bin:$PATH" RUNNER_TEMP="$tmp/runner" GITHUB_OUTPUT="$tmp/runner/out" \
      GITHUB_STEP_SUMMARY="$tmp/runner/summary" GITHUB_EVENT_NAME="$event" GITHUB_BASE_REF="$base" \
      GITHUB_REPOSITORY=octo/widget GITHUB_RUN_ID=1 DA_MODE="$mode" DA_TOKEN=t \
      STUB_CURL_LOG="$tmp/curl.log" "$here/../dep-audit.sh" audit >"$tmp/runner/log" 2>&1
  )
  status=$?
}
out() { sed -n "s/^$1=//p" "$tmp/runner/out"; }

export STUB_REPORT="$fx/hex-audit.txt" STUB_BASE_LOCK="$fx/base.lock"

STUB_MIX_STATUS=0 run_audit pull_request auto main
expect "clean pull request passes" 0 "$status"
expect "clean pull request: found false" false "$(out found)"

STUB_MIX_STATUS=1 run_audit pull_request auto main
expect "inherited advisory on a pull request passes" 0 "$status"
expect "inherited advisory: mode advisory" advisory "$(out mode)"
expect "inherited advisory: packages" "phoenix_live_view postgrex" "$(out packages)"
has "inherited advisory: a warning" '::warning title=Dependency advisory::' "$tmp/runner/log"
has "inherited advisory: a summary line" '(advisory)' "$tmp/runner/summary"

STUB_MIX_STATUS=1 STUB_BASE_LOCK="$fx/none.lock" run_audit pull_request auto main
expect "brought-in advisory on a pull request fails" 1 "$status"
expect "brought-in advisory: mode blocking" blocking "$(out mode)"
expect "brought-in advisory: introduced" "phoenix_live_view 1.2.16, postgrex 0.23.0" "$(out introduced)"

STUB_MIX_STATUS=1 STUB_BASE_LOCK="$fx/none.lock" run_audit pull_request advisory main
expect "explicit advisory never fails, even brought in" 0 "$status"
expect "explicit advisory makes no API call" "" "$(cat "$tmp/curl.log")"

for event in merge_group push schedule; do
  STUB_MIX_STATUS=1 run_audit "$event" auto ""
  expect "advisory on $event fails" 1 "$status"
  has "$event: an error annotation" '::error title=Dependency advisory::' "$tmp/runner/log"
  expect "$event makes no API call" "" "$(cat "$tmp/curl.log")"
done

STUB_MIX_STATUS=0 run_audit merge_group auto ""
expect "clean merge queue passes" 0 "$status"

# report-file: the caller's own script ran the audit.
(
  cd "$tmp" || exit 99
  rm -rf runner && mkdir runner
  PATH="$tmp/bin:$PATH" RUNNER_TEMP="$tmp/runner" GITHUB_OUTPUT="$tmp/runner/out" GITHUB_EVENT_NAME=merge_group \
    DA_REPORT_FILE="$fx/mix-audit.txt" "$here/../dep-audit.sh" audit >/dev/null 2>&1
)
expect "report-file finding blocks the merge queue" 1 "$?"
expect "report-file packages" decimal "$(out packages)"
(
  cd "$tmp" || exit 99
  rm -rf runner && mkdir runner
  PATH="$tmp/bin:$PATH" RUNNER_TEMP="$tmp/runner" GITHUB_OUTPUT="$tmp/runner/out" GITHUB_EVENT_NAME=merge_group \
    DA_REPORT_FILE="$tmp/missing.txt" "$here/../dep-audit.sh" audit >/dev/null 2>&1
)
expect "missing report-file is clean" 0 "$?"

# comment: create, then update the one found by the marker.
comment() {
  : >"$tmp/curl.log"
  (
    cd "$tmp" || exit 99
    PATH="$tmp/bin:$PATH" RUNNER_TEMP="$tmp/runner" GITHUB_REPOSITORY=octo/widget GITHUB_RUN_ID=1 \
      DA_TOKEN=t DA_PR=7 DA_PACKAGES=postgrex STUB_CURL_LOG="$tmp/curl.log" "$here/../dep-audit.sh" comment >/dev/null 2>&1
  )
}
STUB_MIX_STATUS=1 run_audit pull_request auto main
STUB_COMMENTS='[]' comment
has "first finding creates a comment" -- "-X POST .*/issues/7/comments" "$tmp/curl.log"
STUB_COMMENTS='[{"id":42,"user":{"type":"Bot"},"body":"<!-- ci-kit:dep-audit -->\nold"}]' comment
has "a later finding updates the marked comment" -- "-X PATCH .*/issues/comments/42" "$tmp/curl.log"
STUB_COMMENTS='[{"id":43,"user":{"type":"User"},"body":"<!-- ci-kit:dep-audit --> quoted"}]' comment
has "a person's comment with the marker is not edited" -- "-X POST" "$tmp/curl.log"
STUB_MIX_STATUS=0 run_audit pull_request auto main
STUB_COMMENTS='[]' comment
expect "clean with no comment: no write" "" "$(grep -e '-X' "$tmp/curl.log")"
STUB_COMMENTS='[{"id":42,"user":{"type":"Bot"},"body":"<!-- ci-kit:dep-audit -->\nold"}]' comment
has "clean again: the comment says so" -- "-X PATCH .*/issues/comments/42" "$tmp/curl.log"

# dep-bump prepare: updates only the flagged packages.
mkdir -p "$tmp/proj" && cp "$fx/base.lock" "$tmp/proj/mix.lock"
git -C "$tmp/proj" init -q && git -C "$tmp/proj" add mix.lock &&
  git -C "$tmp/proj" -c user.name=t -c user.email=t@t commit -qm init
(
  cd "$tmp/proj" || exit 99
  rm -rf "$tmp/runner" && mkdir -p "$tmp/runner"
  PATH="$tmp/bin:$PATH" RUNNER_TEMP="$tmp/runner" GITHUB_OUTPUT="$tmp/runner/out" STUB_MIX_STATUS=1 \
    STUB_UPDATED="$tmp/updated" "$here/../../dep-bump/dep-bump.sh" prepare >/dev/null 2>&1
)
expect "prepare succeeds" 0 "$?"
expect "prepare updates the flagged packages only" "phoenix_live_view postgrex" "$(cat "$tmp/updated")"
expect "prepare: changed" true "$(out changed)"
has "prepare keeps the new mix.lock" '0.23.1' "$tmp/runner/dep-bump/mix.lock"

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
