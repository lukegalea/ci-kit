#!/usr/bin/env bash
# dep-bump: the two halves of a scheduled dependency bump.
#
#   dep-bump.sh prepare  in the caller's own job, after its setup and
#                        mix deps.get: audit, then mix deps.update for the
#                        flagged packages only. Writes mix.lock, the report and
#                        the package list to $RUNNER_TEMP/dep-bump. Holds no
#                        write token: mix runs code from the new versions.
#   dep-bump.sh publish  in a job that runs no mix: put that mix.lock on one
#                        branch, then open or update its pull request.
#
# prepare reads DB_WORKING_DIRECTORY. publish reads DB_BRANCH, DB_BASE,
# DB_LOCK_PATH, DB_TITLE, DB_AUTO_MERGE, DB_LABELS, DB_GIT_NAME, DB_GIT_EMAIL,
# DB_IN (the downloaded artifact) and GH_TOKEN.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../dep-audit/lib.sh
. "$here/../dep-audit/lib.sh"

out="${RUNNER_TEMP:-/tmp}/dep-bump"
output() { echo "$1=$2" >>"${GITHUB_OUTPUT:-/dev/null}"; }
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }

prepare() {
  local report="${RUNNER_TEMP:-/tmp}/dep-audit/report.txt" packages changed=false
  mkdir -p "$out"
  "$here/../dep-audit/dep-audit.sh" report
  packages="$(audit_packages "$report")"

  if [ ! -s "$report" ]; then
    echo "Dependency audit: clean; nothing to bump."
    echo "Dependency audit: clean; nothing to bump." | summary
    output found false
    output changed false
    return 0
  fi

  if [ -n "$packages" ]; then
    # Word splitting is intended: one argument per package.
    # shellcheck disable=SC2086
    mix deps.update $packages
    git diff --quiet -- mix.lock || changed=true
  fi

  cp mix.lock "$out/mix.lock"
  cp "$report" "$out/report.txt"
  echo "$packages" >"$out/packages.txt"
  output found true
  output packages "$packages"
  output changed "$changed"

  {
    echo "### Dependency audit: ${packages:-see the output}"
    echo
    if [ "$changed" = true ]; then
      echo "\`mix deps.update $packages\` changed mix.lock; the publish job opens or updates the pull request."
    elif [ -n "$packages" ]; then
      echo "\`mix deps.update $packages\` changed nothing: no release clears it within the requirements in mix.exs, so a person has to change a requirement."
    else
      echo "The audit failed without naming a package; read its output."
    fi
    echo
    echo '```'
    cat "$report"
    echo '```'
  } | summary
}

publish() {
  local base="${DB_BASE:-}" branch="$DB_BRANCH" lock="${DB_LOCK_PATH:-mix.lock}" packages number state foreign
  packages="$(cat "$DB_IN/packages.txt")"
  [ -n "$base" ] || base="$(gh api "repos/$GITHUB_REPOSITORY" --jq .default_branch)"

  git fetch --no-tags origin "+refs/heads/$base:refs/remotes/origin/$base"
  git fetch --no-tags origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null || true

  number="$(gh pr list --head "$branch" --base "$base" --state open --json number --jq '.[0].number // empty')"
  if [ -n "$number" ]; then
    # A push dismisses an approval and drops a queued pull request out of the
    # queue: leave an approved or queued one alone until it lands.
    state="$(gh pr view "$number" --json reviewDecision,isInMergeQueue --jq '"\(.reviewDecision) \(.isInMergeQueue)"')"
    case "$state" in
      APPROVED\ * | *\ true)
        echo "#$number is approved or queued ($state): left alone."
        return 0
        ;;
    esac
    # A person who pushed a fix to the branch keeps it.
    foreign="$(git log --format=%ae "origin/$base..origin/$branch" | grep -vxF "$DB_GIT_EMAIL" || true)"
    if [ -n "$foreign" ]; then
      echo "#$number holds commits by $(echo "$foreign" | sort -u | paste -sd' ' -): left alone."
      return 0
    fi
  fi

  git checkout -B "$branch" "origin/$base"
  cp "$DB_IN/mix.lock" "$lock"
  if git diff --quiet -- "$lock"; then
    echo "$base already locks these versions: nothing to publish."
    return 0
  fi
  if git rev-parse -q --verify "origin/$branch" >/dev/null && git diff --quiet "origin/$branch" -- "$lock"; then
    echo "The branch already holds this mix.lock: nothing to push."
  else
    git -c user.name="$DB_GIT_NAME" -c user.email="$DB_GIT_EMAIL" commit -q -m "$DB_TITLE" \
      -m "mix deps.update $packages, for the advisories the scheduled dependency audit found." -- "$lock"
    git -c core.hooksPath=/dev/null push --force origin "$branch"
  fi

  {
    echo "The scheduled dependency audit found an advisory or a retired package on \`$base\`. This runs"
    echo "\`mix deps.update $packages\` and nothing else; CI decides whether it is safe."
    echo
    echo '```'
    cat "$DB_IN/report.txt"
    echo '```'
  } >"$out-body.md"

  if [ -n "$number" ]; then
    gh pr edit "$number" --body-file "$out-body.md" >/dev/null
  else
    gh pr create --base "$base" --head "$branch" --title "$DB_TITLE" --body-file "$out-body.md"
    number="$(gh pr list --head "$branch" --base "$base" --state open --json number --jq '.[0].number')"
  fi
  if [ -n "${DB_LABELS:-}" ]; then
    gh pr edit "$number" --add-label "$DB_LABELS" >/dev/null ||
      echo "::warning title=dep-bump::could not add the labels $DB_LABELS"
  fi

  local method=()
  case "${DB_AUTO_MERGE:-off}" in
    off) ;;
    queue) ;;
    squash | merge | rebase) method=("--$DB_AUTO_MERGE") ;;
    *)
      echo "::error title=dep-bump::auto-merge must be off, queue, squash, merge or rebase"
      return 2
      ;;
  esac
  if [ "${DB_AUTO_MERGE:-off}" != off ]; then
    gh pr merge "$number" --auto "${method[@]}" ||
      echo "::warning title=dep-bump::could not arm auto-merge on #$number"
  fi
  echo "Pull request: #$number" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

case "${1:-}" in
  prepare) prepare ;;
  publish) publish ;;
  *)
    echo "usage: dep-bump.sh prepare|publish" >&2
    exit 2
    ;;
esac
