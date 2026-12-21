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
# prepare reads DB_LOCKFILES: other Mix projects' lockfiles (paths relative
# to the project) that get the same `mix deps.update`, for the packages each
# one locks. publish reads DB_BRANCH, DB_BASE, DB_LOCK_PATH, DB_TITLE,
# DB_AUTO_MERGE, DB_LABELS, DB_GIT_NAME, DB_GIT_EMAIL, DB_IN (the downloaded
# artifact), GH_TOKEN, DB_TOKEN_STATE (ok, empty or default) and
# DB_TOKEN_SECRET (the secret's name, for the error).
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

  # The other lockfiles the repository checks, each for the flagged packages
  # it locks.
  local lockfile dir in_lock p
  for lockfile in ${DB_LOCKFILES:-}; do
    [ -f "$lockfile" ] || {
      echo "::error title=dep-bump::lockfiles names $lockfile, which does not exist"
      return 1
    }
    in_lock=""
    for p in $packages; do
      grep -q "^  \"$p\": " "$lockfile" && in_lock="$in_lock $p"
    done
    [ -n "$in_lock" ] || continue
    dir="$(dirname "$lockfile")"
    # shellcheck disable=SC2086
    (cd "$dir" && mix deps.update $in_lock)
    git diff --quiet -- "$lockfile" || changed=true
    mkdir -p "$out/locks/$dir"
    cp "$lockfile" "$out/locks/$lockfile"
  done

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

  case "${DB_TOKEN_STATE:-ok}" in
    empty)
      echo "::error title=dep-bump::token is empty: ${DB_TOKEN_SECRET:-the secret passed as token} is missing or not readable by this run"
      return 1
      ;;
  esac

  git checkout -B "$branch" "origin/$base"
  cp "$DB_IN/mix.lock" "$lock"
  # The other lockfiles prepare bumped, at the same paths under the project.
  local locks=("$lock") extra rel
  if [ -d "$DB_IN/locks" ]; then
    while IFS= read -r extra; do
      rel="${extra#"$DB_IN/locks/"}"
      rel="$(dirname "$lock")/$rel"
      rel="${rel#./}"
      cp "$extra" "$rel"
      locks+=("$rel")
    done < <(find "$DB_IN/locks" -type f -name mix.lock | sort)
  fi
  lock="${locks[*]}"
  if git diff --quiet -- "${locks[@]}"; then
    echo "$base already locks these versions: nothing to publish."
    return 0
  fi
  if git rev-parse -q --verify "origin/$branch" >/dev/null && git diff --quiet "origin/$branch" -- "${locks[@]}"; then
    echo "The branch already holds these lockfiles ($lock): nothing to push."
  else
    git -c user.name="$DB_GIT_NAME" -c user.email="$DB_GIT_EMAIL" commit -q -m "$DB_TITLE" \
      -m "mix deps.update $packages, for the advisories the scheduled dependency audit found." -- "${locks[@]}"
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
  if [ "${DB_TOKEN_STATE:-ok}" = default ]; then
    echo "::error title=dep-bump::#$number was opened or pushed with the workflow's own GITHUB_TOKEN, so no workflow starts on it and its checks never report. Pass ${DB_TOKEN_SECRET:-a bot token} as token. Until then, close and reopen #$number to run its checks."
    return 1
  fi
}

case "${1:-}" in
  prepare) prepare ;;
  publish) publish ;;
  *)
    echo "usage: dep-bump.sh prepare|publish" >&2
    exit 2
    ;;
esac
