# shellcheck shell=bash
# Pure functions for dep-audit and dep-bump. No network and no mix: the caller
# runs the audits and passes the output in, so test/run.sh can drive them with
# fixtures.

# audit_mode EVENT MODE
# Prints advisory or blocking. MODE advisory or blocking wins; auto (or empty)
# is advisory on a pull request and blocking on every other event: the merge
# queue, a push, a tag, a schedule, a manual run. Anything else is an error.
audit_mode() {
  local event="$1" mode="${2:-auto}"
  case "$mode" in
    advisory | blocking) echo "$mode" ;;
    auto)
      case "$event" in
        pull_request | pull_request_target) echo advisory ;;
        *) echo blocking ;;
      esac
      ;;
    *)
      echo "dep-audit: mode must be auto, advisory or blocking, not '$mode'" >&2
      return 2
      ;;
  esac
}

# audit_pairs FILE
# "name version" for each package an audit report names, sorted and unique.
# It reads both reports: `mix hex.audit` ("  name 1.2.3 - ..." under Retired:
# and Advisories:) and mix_audit's `mix deps.audit` ("Name: name", then
# "Version: 1.2.3").
audit_pairs() {
  [ -s "$1" ] || return 0
  # Colour codes, when the task wrote them, are dropped first.
  sed $'s/\x1b\\[[0-9;]*m//g' "$1" | awk '
    /^  [a-z][a-z0-9_]* [0-9][^ ]* - / { print $1, $2; next }
    /^Name: / { name = $2; next }
    /^Version: / && name != "" { print name, $2; name = "" }
  ' | sort -u
}

# audit_packages FILE
# The package names of the report, space-separated, sorted and unique.
audit_packages() {
  audit_pairs "$1" | cut -d' ' -f1 | sort -u | paste -sd' ' -
}

# audit_introduced REPORT_FILE BASE_LOCK_FILE
# The "name version" pairs of the report that the base branch's mix.lock does
# not hold at that version: what the change itself brings in, as opposed to an
# advisory published against what the base already locks. A missing or empty
# base lock counts everything as brought in.
audit_introduced() {
  local name version
  audit_pairs "$1" | while read -r name version; do
    if [ ! -s "$2" ] || ! grep -qF "\"$name\": {:hex, :$name, \"$version\"" "$2"; then
      echo "$name $version"
    fi
  done
}

# audit_marker
# The hidden line that finds the pull request comment again.
audit_marker() { echo "<!-- ci-kit:dep-audit -->"; }

# audit_comment_body REPORT_FILE PACKAGES RUN_URL [INTRODUCED]
# The pull request comment. An empty or missing report means the audit is
# clean now, and the body says the earlier advisory is gone. INTRODUCED names
# what the pull request itself brings in; then the check fails.
audit_comment_body() {
  local report="$1" packages="$2" run_url="$3" introduced="${4:-}"
  audit_marker
  if [ ! -s "$report" ]; then
    echo "**Dependency audit: clean.** The advisory reported earlier on this pull request is gone ([run]($run_url))."
    return 0
  fi
  if [ -n "$introduced" ]; then
    echo "**Dependency audit: this pull request brings in ${introduced}, which has an advisory or is retired.**"
    echo "The base branch does not lock that version, so the check fails. Move to a version without the advisory"
    echo "and commit \`mix.lock\`."
  else
    echo "**Dependency audit: advisory in ${packages:-the packages below}.** This does not block the pull request;"
    echo "the merge queue and the default branch still fail on it. The fix is \`mix deps.update ${packages:-<package>}\`"
    echo "and a commit of \`mix.lock\`, here or in its own pull request. A scheduled job opens that bump by itself"
    echo "when it finds the advisory on the default branch."
  fi
  echo
  echo "<details><summary>Audit output (<a href=\"$run_url\">run</a>)</summary>"
  echo
  echo '```'
  cat "$report"
  echo '```'
  echo
  echo '</details>'
}
