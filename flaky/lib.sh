#!/usr/bin/env bash
# Shared functions of the flaky-test scripts. Pure where they can be, so
# flaky/test/run.sh can check them offline.

# find_manifests <build root>: the ExUnit failure manifests under it.
find_manifests() {
  [ -d "$1" ] || return 0
  find "$1" -type f -name .mix_test_failures -path '*/.mix/*' 2>/dev/null
}

# rerun_ran_clean <log> <n>: true when the log's last ExUnit summary line
# reports no failures and at least <n> tests run (not excluded or skipped).
# Guards against a rerun that exits 0 having run nothing. Reads both summary
# formats: "Result: 3 passed (1 doctest, 2 tests), 1 excluded" (Elixir 1.20
# and later) and "1 doctest, 2 tests, 0 failures, 1 excluded" (earlier).
rerun_ran_clean() {
  local line total excluded skipped
  line="$(sed 's/\x1b\[[0-9;]*m//g' "$1" |
    grep -E '^Result: |^[0-9]+ (doctests?|tests?|propert(y|ies))(, [0-9]+ (doctests?|tests?|propert(y|ies)))*, [0-9]+ failures?' |
    tail -n 1)"
  [ -n "$line" ] || return 1
  if echo "$line" | grep -qE ', [1-9][0-9]* invalid'; then return 1; fi
  if [[ "$line" == Result:* ]]; then
    # "Result: N passed" only when every test that ran passed; "Result: M/N passed" otherwise.
    total="$(echo "$line" | sed -nE 's/^Result: ([0-9]+) passed.*/\1/p')"
    [ -n "$total" ] && [ "$total" -ge "$2" ]
    return
  fi
  echo "$line" | grep -qE ', 0 failures' || return 1
  total="$(echo "$line" | grep -oE '[0-9]+ (doctests?|tests?|propert(y|ies))' | awk '{s += $1} END {print s + 0}')"
  excluded="$(echo "$line" | grep -oE '[0-9]+ excluded' | awk '{s += $1} END {print s + 0}')"
  skipped="$(echo "$line" | grep -oE '[0-9]+ skipped' | awk '{s += $1} END {print s + 0}')"
  [ $((total - excluded - skipped)) -ge "$2" ]
}

# Escaping for workflow commands (::warning ...::message).
escape_data() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}
escape_property() {
  local s
  s="$(escape_data "$1")"
  s="${s//:/%3A}"
  s="${s//,/%2C}"
  printf '%s' "$s"
}

# annotate <level> <file> <title> <message>
annotate() {
  printf '::%s file=%s,title=%s::%s\n' "$1" "$(escape_property "$2")" "$(escape_property "$3")" "$(escape_data "$4")"
}

# md_cell <text>: safe inside a Markdown table cell.
md_cell() {
  local s="$1"
  s="${s//|/\\|}"
  printf '%s' "$s"
}

# issue_title <file> <test name>
issue_title() {
  printf 'Flaky test: %s: %s' "$1" "$2"
}

# list_has <list file> <file> <test name>: true when the quarantine list has
# an entry for that test.
list_has() {
  [ -f "$1" ] || return 1
  awk -F '\t' -v f="$2" -v n="$3" '!/^#/ && $1 == f && $2 == n {found = 1} END {exit !found}' "$1"
}

# list_entries <list file>: the entries, comments and blank lines dropped.
list_entries() {
  [ -f "$1" ] || return 0
  grep -v '^#' "$1" | grep -v '^[[:space:]]*$' || true
}

# list_header: the comment a new quarantine list starts with.
list_header() {
  cat <<'EOF'
# Quarantined flaky tests: one per line, tab-separated: file, test name, issue, date added.
#
# CI adds a line when a test fails and then passes when rerun alone. The test
# helper excludes these tests from every run; a nightly job runs them and
# comments on their issues. To release a test, fix it and delete its line.
EOF
}
