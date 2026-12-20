#!/usr/bin/env bash
# dep-audit: run (or read) the dependency audit and report it by mode.
#
#   dep-audit.sh          audit, then report: summary, annotation, outputs
#   dep-audit.sh comment  keep the one pull request comment in step
#   dep-audit.sh report   only run the audits into report.txt (dep-bump uses it)
#
# Environment (set by action.yml):
#   DA_MODE         auto, advisory or blocking
#   DA_REPORT_FILE  read this report instead of running the audits; a missing
#                   or empty file means the audit was clean
#   DA_LOCK_PATH    the mix.lock path in the repository, for the base lookup
#   DA_TOKEN        token for the contents and comments API
#   DA_PR           pull request number (comment only)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

out="${RUNNER_TEMP:-/tmp}/dep-audit"
mkdir -p "$out"
report="$out/report.txt"
run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
api="${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:-}"

output() { echo "$1=$2" >>"${GITHUB_OUTPUT:-/dev/null}"; }
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }
gh_api() { curl -fsSL -H "Authorization: Bearer $DA_TOKEN" -H "X-GitHub-Api-Version: 2022-11-28" "$@"; }

# Runs one audit task and appends its output to the report when it fails.
audit_task() {
  local log="$out/$1.log"
  echo "::group::mix $1"
  if mix "$1" >"$log" 2>&1; then
    cat "$log"
  else
    cat "$log"
    cat "$log" >>"$report"
  fi
  echo "::endgroup::"
}

# Runs the audits; report.txt holds the output of those that failed.
run_audits() {
  : >"$report"
  audit_task hex.audit
  # mix_audit, when the project has it.
  if mix help deps.audit >/dev/null 2>&1; then audit_task deps.audit; fi
}

audit() {
  local mode found packages introduced=""
  mode="$(audit_mode "${GITHUB_EVENT_NAME:-}" "${DA_MODE:-auto}")"

  if [ -z "${DA_REPORT_FILE:-}" ]; then
    run_audits
  elif [ -f "$DA_REPORT_FILE" ]; then
    cp "$DA_REPORT_FILE" "$report"
  else
    : >"$report"
  fi

  found=false
  [ -s "$report" ] && found=true
  packages="$(audit_packages "$report")"

  # In auto mode an advisory on a pull request is a warning, unless the pull
  # request itself brings the flagged version in: then it is the change that is
  # unsafe, not the base. An explicit advisory mode never fails.
  if [ "$found" = true ] && [ "$mode" = advisory ] && [ "${DA_MODE:-auto}" = auto ] && [ -n "${GITHUB_BASE_REF:-}" ]; then
    if ! gh_api -H "Accept: application/vnd.github.raw" \
      "$api/contents/${DA_LOCK_PATH:-mix.lock}?ref=$GITHUB_BASE_REF" >"$out/base.lock" 2>/dev/null; then
      echo "::warning title=Dependency audit::could not read the base branch's ${DA_LOCK_PATH:-mix.lock}, so every flagged package counts as brought in"
      : >"$out/base.lock"
    fi
    introduced="$(audit_introduced "$report" "$out/base.lock" | paste -sd, - | sed 's/,/, /g')"
    [ -n "$introduced" ] && mode=blocking
  fi

  output mode "$mode"
  output found "$found"
  output packages "$packages"
  output introduced "$introduced"
  output report "$report"

  if [ "$found" = false ]; then
    echo "Dependency audit: clean."
    echo "Dependency audit: clean." | summary
    return 0
  fi

  {
    echo "### Dependency audit: ${packages:-see the output} ($mode)"
    echo
    if [ -n "$introduced" ]; then
      echo "This change brings in $introduced, which the base branch does not lock."
    elif [ "$mode" = advisory ]; then
      echo "Advisory only on a pull request. The merge queue, the default branch and tags fail on it."
    fi
    echo
    echo '```'
    cat "$report"
    echo '```'
  } | summary

  if [ "$mode" = advisory ]; then
    echo "::warning title=Dependency advisory::${packages:-the audit} has a security advisory or is retired. Not blocking on a pull request; the merge queue and the default branch fail on it. Fix: mix deps.update ${packages:-<package>}"
    return 0
  fi
  if [ -n "$introduced" ]; then
    echo "::error title=Dependency advisory::this change brings in $introduced, which has a security advisory or is retired"
  else
    echo "::error title=Dependency advisory::${packages:-the audit} has a security advisory or is retired. Fix: mix deps.update ${packages:-<package>}"
  fi
  return 1
}

# Finds the comment by its marker among the bot's comments, then creates,
# updates or leaves it. Never fails the job: a comment is a courtesy, and a
# token that cannot write (a fork's pull request) must not turn the check red.
comment() {
  local marker id="" page body
  marker="$(audit_marker)"
  for page in 1 2 3 4 5 6 7 8 9 10; do
    body="$(gh_api "$api/issues/$DA_PR/comments?per_page=100&page=$page")" || {
      echo "::warning title=Dependency audit::could not list the pull request's comments"
      return 0
    }
    id="$(jq -r --arg m "$marker" '[.[] | select(.user.type == "Bot" and (.body | contains($m)))][0].id // empty' <<<"$body")"
    [ -n "$id" ] && break
    [ "$(jq length <<<"$body")" -lt 100 ] && break
  done

  if [ ! -s "$report" ] && [ -z "$id" ]; then
    return 0
  fi

  audit_comment_body "$report" "${DA_PACKAGES:-}" "$run_url" "${DA_INTRODUCED:-}" >"$out/comment.md"
  local payload
  payload="$(jq -Rs '{body: .}' "$out/comment.md")"
  if [ -n "$id" ]; then
    gh_api -X PATCH "$api/issues/comments/$id" -d "$payload" >/dev/null ||
      echo "::warning title=Dependency audit::could not update the pull request comment"
  else
    gh_api -X POST "$api/issues/$DA_PR/comments" -d "$payload" >/dev/null ||
      echo "::warning title=Dependency audit::could not comment on the pull request"
  fi
}

case "${1:-audit}" in
  audit) audit ;;
  comment) comment ;;
  report) run_audits ;;
  *)
    echo "usage: dep-audit.sh [audit|comment|report]" >&2
    exit 2
    ;;
esac
