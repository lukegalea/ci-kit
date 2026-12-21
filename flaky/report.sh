#!/usr/bin/env bash
# Files the flakes that flaky-rerun found, from a merge-queue run or a push to
# the default branch: one issue per test (opened, or commented on when it
# flakes again), then one pull request per repository that adds the tests to
# the quarantine list. A person reviews and merges that pull request; it is
# never merged automatically.
#
# A test whose name another test file also uses (flaky-rerun records them) is
# not added to that pull request: the quarantine excludes by name, so it would
# exclude the other test too. Its issue says so, and the step fails until one
# of the two is renamed.
#
# Any other run (a pull request, a push to another branch) files nothing: on a
# pull request it keeps one comment listing the flakes, since a flake there may
# be a race that pull request brings in, and must not quarantine a test on the
# default branch before, or without, it merging.
#
# Environment:
#   FLAKY_DIR          directory holding the legs' flakes.tsv files (searched recursively)
#   GH_REPO            owner/name
#   GH_TOKEN           token for issues and the pull request comment (issues and pull-requests: write)
#   FLAKY_PR_TOKEN     token for the branch and the pull request (contents and pull-requests: write).
#                      A pull request opened with the workflow's GITHUB_TOKEN starts no workflows,
#                      so its required checks never report: use a bot's token, or set FLAKY_DISPATCH.
#                      When neither works the step fails, naming FLAKY_PR_TOKEN_SECRET.
#   FLAKY_PR_TOKEN_SECRET  the name of the secret passed as pr-token, for that message
#   FLAKY_LIST         quarantine list path in the repository (default test/flaky_tests.tsv)
#   FLAKY_LABEL_NAME   issue label (default flaky-test)
#   FLAKY_BRANCH       branch of the quarantine pull request (default flaky-quarantine)
#   FLAKY_BASE         base branch (default: the repository's default branch)
#   FLAKY_PR_TITLE     title of the pull request (default "test: quarantine flaky tests")
#   FLAKY_DISPATCH     a workflow file to dispatch on the branch after each update, so the
#                      pull request gets its checks when its token cannot trigger them
#   FLAKY_QUARANTINE   'false' to file the issues only, with no list and no pull request: for
#                      a tier whose test helper cannot exclude a test by name (default true)
#   GITHUB_EVENT_NAME, GITHUB_REF, GITHUB_EVENT_PATH  which run this is (set by Actions)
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
quarantine="${FLAKY_QUARANTINE:-true}"
today="$(date -u +%Y-%m-%d)"
failed=false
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

# --- not a filing run: one comment on the pull request, nothing filed ---------
event="${GITHUB_EVENT_NAME:-}"
files=false
case "$event" in
  merge_group) files=true ;;
  push) [ "${GITHUB_REF:-}" = "refs/heads/$base" ] && files=true ;;
esac
if [ "$files" != true ]; then
  run_link="${GITHUB_SERVER_URL:-https://github.com}/$GH_REPO/actions/runs/${GITHUB_RUN_ID:-}"
  rows="$(while IFS=$'\t' read -r file _module name leg _url _others; do echo "- \`$file\`: $(md_cell "$name") ($leg, $run_link)"; done <"$work/tests.tsv")"
  {
    echo "### Flaky tests (not filed)"
    echo
    echo "This is a \`${event:-local}\` run, so nothing is filed: only merge-queue runs and pushes to \`$base\` file flakes."
    echo
    echo "$rows"
  } | summary
  number=""
  [ -z "${GITHUB_EVENT_PATH:-}" ] || number="$(jq -r '.pull_request.number // empty' "$GITHUB_EVENT_PATH" 2>/dev/null || true)"
  if [ -z "$number" ]; then
    echo "Not a filing run ($event); flakes are in the step summary."
    exit 0
  fi
  marker="<!-- flaky-report -->"
  existing="$(gh api --paginate "repos/$GH_REPO/issues/$number/comments" \
    --jq ".[] | select(.body | startswith(\"$marker\")) | .id" 2>/dev/null | head -n 1 || true)"
  if [ -n "$existing" ]; then
    previous="$(gh api "repos/$GH_REPO/issues/comments/$existing" --jq .body 2>/dev/null || true)"
    body="$previous"$'\n'"$rows"
  else
    body="$marker
**Flaky tests in this pull request's runs.** Each failed, then passed when its whole leg was rerun with the same seed, so the run stayed green. Nothing is filed from a pull request. If one comes from this change (a race it adds), fix it here. If not, the merge queue or \`$base\` files it when it flakes there.

$rows"
  fi
  if [ -n "$existing" ]; then
    gh api -X PATCH "repos/$GH_REPO/issues/comments/$existing" -f body="$body" --silent ||
      echo "::warning::Could not update the flaky-test comment on #$number (a read-only token?)."
  else
    gh api "repos/$GH_REPO/issues/$number/comments" -f body="$body" --silent ||
      echo "::warning::Could not comment on #$number (a read-only token: Dependabot or a fork). The flakes are in the step summary and annotations."
  fi
  exit 0
fi

# A pr-token that is empty or refused (missing, expired, revoked) falls back to
# the issues token rather than losing the quarantine, and the step fails at the
# end: a pull request opened with GITHUB_TOKEN starts no workflows.
secret="${FLAKY_PR_TOKEN_SECRET:-the secret passed as pr-token}"
token_problem=""
if [ -z "${FLAKY_PR_TOKEN:-}" ]; then
  token_problem="pr-token is empty: $secret is missing or not readable by this run"
elif [ "$pr_token" != "$GH_TOKEN" ] && ! GH_TOKEN="$pr_token" gh api "repos/$GH_REPO" --silent >/dev/null 2>&1; then
  token_problem="pr-token was refused: $secret is expired, revoked or not a token"
  pr_token="$GH_TOKEN"
elif [ "$pr_token" = "$GH_TOKEN" ]; then
  token_problem="pr-token is the workflow's own token"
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
: >"$work/collided.tsv"
while IFS=$'\t' read -r file module name leg run_url others; do
  # Nothing is quarantined, so a name shared with another file excludes nothing.
  [ "$quarantine" = true ] || others=""
  title="$(issue_title "$file" "$name")"
  url="$(TITLE="$title" jq -r '.[] | select(.title == env.TITLE) | .url' "$work/issues.json" | head -n 1)"
  note=""
  if list_has "$work/base-list" "$file" "$name"; then
    note=$'\n\n'"It is already in \`$list\` on \`$base\`, yet it ran: check that the test helper excludes the list's tests."
  fi
  case "$others" in
    "") ;;
    "?") note="$note"$'\n\n'"It is **not** quarantined: the leg could not check whether another test file has a test of the same name, which the quarantine would exclude too. Check by hand, then add its line to \`$list\` yourself." ;;
    *) note="$note"$'\n\n'"It is **not** quarantined: a test of the same name is also in \`${others//,/\`, \`}\`, and the quarantine excludes by name, so it would exclude that test too. Rename one of them; the next time it flakes it is quarantined." ;;
  esac
  if [ -n "$url" ]; then
    gh issue comment "$url" --body "Flaked again in $run_url ($leg): failed, then passed when the whole leg was rerun with the same seed.$note" >/dev/null
    echo "commented on $url"
  elif [ "$quarantine" != true ]; then
    body="$(
      cat <<EOF
\`$name\` (\`$module\`, in \`$file\`) failed and then passed when its whole leg was rerun with the same seed, in $run_url ($leg). It is flaky.

This tier is not quarantined: its rerun keeps absorbing the flake, and each time it flakes on \`$base\` this issue gets a comment. Fix the test, then close this issue.$note
EOF
    )"
    url="$(gh issue create --title "$title" --label "$label" --body "$body")"
    echo "opened $url"
  else
    body="$(
      cat <<EOF
\`$name\` (\`$module\`, in \`$file\`) failed and then passed when its whole leg was rerun with the same seed, in $run_url ($leg). It is flaky.

What happens now:
- A pull request adds it to \`$list\`. A person reviews and merges it; once merged, the test helper excludes it from every run, so it cannot fail one.
- A nightly job runs it in its whole file under several seeds and comments here. If it fails every time it is broken, not flaky, and the nightly goes red. Passing nights are not a fix: release it once the cause is found and fixed.

To release it: fix the test, delete its line from \`$list\`, and close this issue.$note
EOF
    )"
    url="$(gh issue create --title "$title" --label "$label" --body "$body")"
    echo "opened $url"
  fi
  if [ -n "$others" ]; then
    printf '%s\t%s\t%s\t%s\n' "$file" "$name" "$url" "$others" >>"$work/collided.tsv"
    annotate error "$file" "Flaky test not quarantined" "$name: another test file may hold a test of the same name (${others}), which the quarantine would exclude too. See $url."
    failed=true
  else
    printf '%s\t%s\t%s\n' "$file" "$name" "$url" >>"$work/filed.tsv"
  fi
done <"$work/tests.tsv"

if [ "$quarantine" != true ]; then
  {
    echo "### Flaky tests filed (issues only; this tier is not quarantined)"
    echo
    while IFS=$'\t' read -r file name url; do echo "- \`$file\`: $(md_cell "$name"): $url"; done <"$work/filed.tsv"
  } | summary
  exit 0
fi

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
Adds tests to \`$list\`, the quarantine list. Each failed in a merge-queue or default-branch run and then passed when its whole leg was rerun with the same seed, so it is flaky; each has an issue. Once this merges, the test helper excludes them from every run and the nightly job runs them.

Read each failure before you merge: quarantining a test that is broken, not flaky, hides a real failure. This pull request is never merged automatically.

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
      echo "::error::Could not open the quarantine pull request (pass a pr-token that may, or allow GitHub Actions to create pull requests). The branch $branch has the entries: $compare"
      echo "Open the quarantine pull request by hand: $compare" | summary
      failed=true
    fi
  else
    gh pr comment "$pr" --body "Added $added more flaky test(s) from ${GITHUB_SERVER_URL:-https://github.com}/$GH_REPO/actions/runs/${GITHUB_RUN_ID:-}." >/dev/null
    echo "updated $pr"
  fi
  if [ -n "$pr" ] && [ -n "${FLAKY_DISPATCH:-}" ]; then
    if ! gh workflow run "$FLAKY_DISPATCH" --ref "$branch"; then
      echo "::error::Could not dispatch $FLAKY_DISPATCH on $branch, so $pr has no checks."
      failed=true
    fi
  elif [ -n "$pr" ] && [ -n "$token_problem" ]; then
    echo "::error::$token_problem, so $pr was written with GITHUB_TOKEN and no workflow starts on it: its checks never report. Set $secret to a bot token that may write contents and pull requests, or set dispatch-workflow. Until then, close and reopen $pr to run its checks."
    failed=true
  fi
fi

{
  echo "### Flaky tests filed"
  echo
  while IFS=$'\t' read -r file name url; do echo "- \`$file\`: $(md_cell "$name"): $url"; done <"$work/filed.tsv"
  echo
  if [ "$added" -gt 0 ]; then echo "Quarantine pull request: $pr"; else echo "Already in the quarantine pull request or list: ${pr:-none open}"; fi
  if [ -s "$work/collided.tsv" ]; then
    echo
    echo "Not quarantined, because the name may select another test too (rename one of them):"
    while IFS=$'\t' read -r file name url others; do echo "- \`$file\`: $(md_cell "$name"): $url (also: $others)"; done <"$work/collided.tsv"
  fi
} | summary
[ "$failed" != true ] || exit 1
