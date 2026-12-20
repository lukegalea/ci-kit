#!/usr/bin/env bash
# Files the flakes that flaky-rerun found: one issue per test (opened, or
# commented on when it flakes again), then one pull request per repository
# that adds the tests to the quarantine list.
#
# Environment:
#   FLAKY_DIR          directory holding the legs' flakes.tsv files (searched recursively)
#   GH_REPO            owner/name
#   GH_TOKEN           token for issues (issues: write)
#   FLAKY_PR_TOKEN     token for the branch and the pull request (contents and pull-requests: write).
#                      A pull request opened with the workflow's GITHUB_TOKEN starts no workflows,
#                      so its required checks never report; use a bot's token, or set FLAKY_DISPATCH.
#   FLAKY_LIST         quarantine list path in the repository (default test/flaky_tests.tsv)
#   FLAKY_LABEL_NAME   issue label (default flaky-test)
#   FLAKY_BRANCH       branch of the quarantine pull request (default flaky-quarantine)
#   FLAKY_BASE         base branch (default: the repository's default branch)
#   FLAKY_PR_TITLE     title of the pull request (default "test: quarantine flaky tests")
#   FLAKY_AUTO_MERGE   'true' to arm auto-merge (squash) on the pull request
#   FLAKY_DISPATCH     a workflow file to dispatch on the branch after each update, so the
#                      pull request gets its checks when its token cannot trigger them
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

: "${FLAKY_DIR:?}" "${GH_REPO:?}" "${GH_TOKEN:?}"
list="${FLAKY_LIST:-test/flaky_tests.tsv}"
label="${FLAKY_LABEL_NAME:-flaky-test}"
branch="${FLAKY_BRANCH:-flaky-quarantine}"
pr_token="${FLAKY_PR_TOKEN:-$GH_TOKEN}"
pr_title="${FLAKY_PR_TITLE:-test: quarantine flaky tests}"
today="$(date -u +%Y-%m-%d)"
work="$(mktemp -d)"
summary() { cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}"; }

find "$FLAKY_DIR" -type f -name flakes.tsv -exec cat {} + 2>/dev/null >"$work/all.tsv" || true
if [ ! -s "$work/all.tsv" ]; then
  echo "No flaky tests in this run."
  exit 0
fi
# One line per test (file, name), keeping the first leg that saw it.
awk -F '\t' '!seen[$1 FS $3]++' "$work/all.tsv" >"$work/tests.tsv"
base="${FLAKY_BASE:-$(gh api "repos/$GH_REPO" --jq .default_branch)}"

# A pr-token that is refused (expired, revoked) falls back to the issues token,
# with a warning, rather than losing the quarantine.
if [ "$pr_token" != "$GH_TOKEN" ] && ! GH_TOKEN="$pr_token" gh api "repos/$GH_REPO" --silent >/dev/null 2>&1; then
  echo "::warning::pr-token was refused (expired or revoked?), so github-token writes the quarantine branch and pull request. A pull request opened with GITHUB_TOKEN starts no workflows: close and reopen it, or push to it, to run its checks. Renew the token."
  pr_token="$GH_TOKEN"
fi

# The list as it is on a ref; empty when the file does not exist there.
list_at() {
  GH_TOKEN="$pr_token" gh api "repos/$GH_REPO/contents/$list?ref=$1" --jq .content 2>/dev/null | base64 -d 2>/dev/null || true
}
list_at "$base" >"$work/base-list"

# --- issues ------------------------------------------------------------------
gh label create "$label" --color FBCA04 \
  --description "A test that failed, then passed when rerun; quarantined" 2>/dev/null || true
gh issue list --state open --label "$label" --limit 1000 --json number,title,url >"$work/issues.json"

: >"$work/filed.tsv"
while IFS=$'\t' read -r file module name leg run_url; do
  title="$(issue_title "$file" "$name")"
  url="$(TITLE="$title" jq -r '.[] | select(.title == env.TITLE) | .url' "$work/issues.json" | head -n 1)"
  note=""
  if list_has "$work/base-list" "$file" "$name"; then
    note=$'\n\n'"It is already in \`$list\` on \`$base\`, yet it ran: check that the test helper excludes the list's tests."
  fi
  if [ -n "$url" ]; then
    gh issue comment "$url" --body "Flaked again in $run_url ($leg): failed, then passed when rerun.$note" >/dev/null
    echo "commented on $url"
  else
    body="$(
      cat <<EOF
\`$name\` (\`$module\`, in \`$file\`) failed and then passed when rerun alone, in $run_url ($leg). It is flaky.

What happens now:
- A pull request adds it to \`$list\`. Once merged, the test helper excludes it from every run, so it cannot fail one.
- A nightly job runs the quarantined tests and comments here on each run. A run of green nights suggests it may be fixed.

To release it: fix the test, delete its line from \`$list\`, and close this issue.$note
EOF
    )"
    url="$(gh issue create --title "$title" --label "$label" --body "$body")"
    echo "opened $url"
  fi
  printf '%s\t%s\t%s\n' "$file" "$name" "$url" >>"$work/filed.tsv"
done <"$work/tests.tsv"

# --- the quarantine pull request ---------------------------------------------
export GH_TOKEN="$pr_token"
pr="$(gh pr list --head "$branch" --base "$base" --state open --json url --jq '.[0].url // empty')"
added=0
for attempt in 1 2 3; do
  if [ -z "$pr" ]; then
    # No open pull request: the branch starts again from the base.
    base_sha="$(gh api "repos/$GH_REPO/git/ref/heads/$base" --jq .object.sha)"
    if gh api "repos/$GH_REPO/git/ref/heads/$branch" >/dev/null 2>&1; then
      gh api -X PATCH "repos/$GH_REPO/git/refs/heads/$branch" -f sha="$base_sha" -F force=true >/dev/null
    else
      gh api -X POST "repos/$GH_REPO/git/refs" -f ref="refs/heads/$branch" -f sha="$base_sha" >/dev/null
    fi
  fi
  list_at "$branch" >"$work/branch-list"
  file_sha="$(gh api "repos/$GH_REPO/contents/$list?ref=$branch" --jq .sha 2>/dev/null || true)"
  cp "$work/branch-list" "$work/new-list"
  [ -s "$work/new-list" ] || list_header >"$work/new-list"
  added=0
  while IFS=$'\t' read -r file name url; do
    list_has "$work/new-list" "$file" "$name" && continue
    printf '%s\t%s\t%s\t%s\n' "$file" "$name" "$url" "$today" >>"$work/new-list"
    added=$((added + 1))
  done <"$work/filed.tsv"
  [ "$added" -gt 0 ] || break
  args=(-X PUT "repos/$GH_REPO/contents/$list" -f branch="$branch"
    -f message="test: quarantine $added flaky test(s)"
    -f content="$(base64 -w0 <"$work/new-list")")
  [ -z "$file_sha" ] || args+=(-f sha="$file_sha")
  if gh api "${args[@]}" >/dev/null; then break; fi
  # Another run updated the branch first: read it again.
  echo "The branch moved; retrying ($attempt)."
  [ "$attempt" -lt 3 ] || exit 1
done

if [ "$added" -gt 0 ]; then
  if [ -z "$pr" ]; then
    body="$(
      cat <<EOF
Adds tests to \`$list\`, the quarantine list. Each failed in CI and then passed when rerun alone, so it is flaky; each has an issue. Once this merges, the test helper excludes them from every run and the nightly job runs them.

$(while IFS=$'\t' read -r file name url; do echo "- \`$file\`: $(md_cell "$name") ($url)"; done <"$work/filed.tsv")

Opened by the flaky-report action. It adds later flakes to this same pull request while it is open. Releasing a test is a human change: fix it and delete its line.
EOF
    )"
    if pr="$(gh api "repos/$GH_REPO/pulls" -f base="$base" -f head="$branch" -f title="$pr_title" -f body="$body" --jq .html_url)"; then
      echo "opened $pr"
    else
      # Usually the repository does not let GitHub Actions create pull
      # requests, and no bot token was given. The branch is pushed; a person
      # opens the pull request from it.
      pr=""
      compare="${GITHUB_SERVER_URL:-https://github.com}/$GH_REPO/compare/$base...$branch?expand=1"
      echo "::warning::Could not open the quarantine pull request (pass a pr-token that may, or allow GitHub Actions to create pull requests). The branch $branch has the entries: $compare"
      echo "Open the quarantine pull request by hand: $compare" | summary
    fi
  else
    gh pr comment "$pr" --body "Added $added more flaky test(s) from ${GITHUB_SERVER_URL:-https://github.com}/$GH_REPO/actions/runs/${GITHUB_RUN_ID:-}." >/dev/null
    echo "updated $pr"
  fi
  if [ -n "$pr" ] && [ "${FLAKY_AUTO_MERGE:-false}" = "true" ]; then
    gh pr merge "$pr" --auto --squash || echo "::warning::Could not arm auto-merge on $pr."
  fi
  if [ -n "$pr" ] && [ -n "${FLAKY_DISPATCH:-}" ]; then
    gh workflow run "$FLAKY_DISPATCH" --ref "$branch" || echo "::warning::Could not dispatch $FLAKY_DISPATCH on $branch."
  fi
fi

{
  echo "### Flaky tests filed"
  echo
  while IFS=$'\t' read -r file name url; do echo "- \`$file\`: $(md_cell "$name"): $url"; done <"$work/filed.tsv"
  echo
  if [ "$added" -gt 0 ]; then echo "Quarantine pull request: $pr"; else echo "Already in the quarantine pull request or list: ${pr:-none open}"; fi
} | summary
