#!/usr/bin/env bash
# Tests for push-gate/gate-pushed-commits: real pushes to a bare remote from a
# repository whose pre-push hook runs the script, with a check that fails when
# a tracked file says BROKEN.
# Run: push-gate/test/run.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
gate="$here/../gate-pushed-commits"

failures=0
pass() { echo "ok   $1"; }
fail() {
  echo "FAIL $1"
  failures=$((failures + 1))
}
contains() { # name needle haystack
  case "$3" in *"$2"*) pass "$1" ;; *) fail "$1: [$2] not in [$3]" ;; esac
}
lacks() { # name needle haystack
  case "$3" in *"$2"*) fail "$1: [$2] found in [$3]" ;; *) pass "$1" ;; esac
}
expect() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$2], got [$3]"; fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp/scratch"
mkdir -p "$TMPDIR"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

git init -q --bare "$tmp/remote.git"
git init -q -b main "$tmp/w"
cd "$tmp/w" || exit 1
git remote add origin "$tmp/remote.git"
mkdir -p scripts .githooks
# The check: fails when code.txt says BROKEN; records where it ran, the HEAD
# it saw, and whether the seeded deps/ is there; then writes into deps/, which
# must never reach this checkout's copy.
cat >scripts/check <<'EOF'
#!/usr/bin/env bash
echo "ran-in=$PWD head=$(git rev-parse HEAD) seed=$(cat deps/seed 2>/dev/null || echo none)" >>"$CHECK_LOG"
echo scribbled >deps/seed 2>/dev/null || true
! grep -q BROKEN code.txt
EOF
cat >.githooks/pre-push <<EOF
#!/usr/bin/env bash
exec "$gate" --stdin -- scripts/check
EOF
chmod +x scripts/check .githooks/pre-push
printf 'deps/\n' >.gitignore
mkdir -p deps && echo seeded >deps/seed
git config core.hooksPath .githooks
echo good >code.txt
git add -A && git commit -qm good
export CHECK_LOG="$tmp/check.log"

push() { : >"$CHECK_LOG"; git push "$@" 2>&1; }
worktrees() { git worktree list --porcelain | grep -c '^worktree '; }

# --- HEAD, clean: in place ------------------------------------------------------
out="$(push -q origin main)"; st=$?
expect "a clean HEAD push passes" 0 "$st"
contains "a clean HEAD push runs in place" "in place" "$out"
contains "in place means in this checkout" "ran-in=$tmp/w " "$(cat "$CHECK_LOG")"
echo seeded >deps/seed

# --- another branch, broken, pushed while main is checked out -----------------
git checkout -q -b broken
echo BROKEN >code.txt && git commit -qam broken
broken_sha="$(git rev-parse HEAD)"
git checkout -q main
out="$(push origin broken)"; st=$?
expect "a broken branch that is not HEAD is refused" 1 "$st"
contains "it was checked in a temporary worktree" "temporary worktree: it is not the checked-out commit" "$out"
contains "the check saw the pushed commit as HEAD" "head=$broken_sha" "$(cat "$CHECK_LOG")"
contains "the temporary worktree was seeded" "seed=seeded" "$(cat "$CHECK_LOG")"
lacks "it did not run in this checkout" "ran-in=$tmp/w " "$(cat "$CHECK_LOG")"
expect "the seed copy is a copy: this checkout's deps/ is untouched" seeded "$(cat deps/seed)"
expect "the temporary worktree is gone" 1 "$(worktrees)"
expect "no temporary directory is left" "" "$(ls "$TMPDIR")"
git ls-remote --exit-code origin refs/heads/broken >/dev/null 2>&1
expect "the remote did not get the broken branch" 2 "$?"

# --- a commit fetched into a ref that is not checked out ---------------------
git fetch -q . "$broken_sha:refs/heads/collected"
out="$(push origin collected)"; st=$?
expect "a fetched-in broken commit is refused" 1 "$st"

git checkout -q -b side main
echo good-too >code.txt && git commit -qam good-too
good_sha="$(git rev-parse HEAD)"
git checkout -q main
git fetch -q . "$good_sha:refs/heads/collected-good"
out="$(push origin collected-good)"; st=$?
expect "a fetched-in good commit passes" 0 "$st"
contains "and was checked in a temporary worktree" "temporary worktree" "$out"

# The same commit as a clean HEAD is the same tree: in place is exact.
git fetch -q . "main:refs/heads/main-copy"
out="$(push origin main-copy)"; st=$?
contains "a ref on the clean HEAD commit runs in place" "in place" "$out"

# --- a fix on disk over a broken HEAD commit ---------------------------------
git checkout -q broken
echo good >code.txt # the fix, not committed
out="$(push origin broken)"; st=$?
expect "a dirty fix over a broken commit is refused" 1 "$st"
contains "it says why it did not run in place" "uncommitted changes" "$out"
expect "the uncommitted fix is still on disk" good "$(cat code.txt)"
git checkout -q -- code.txt

# --- an untracked file makes the tree dirty too ---------------------------------
git checkout -q main
git commit -q --allow-empty -m next
touch scratch.txt
out="$(push origin main)"; st=$?
expect "HEAD with an untracked file passes when the commit is good" 0 "$st"
contains "but is checked in a temporary worktree" "temporary worktree" "$out"
rm scratch.txt

# --- several refs in one push ------------------------------------------------------
git branch -f also-good main
out="$(push origin main also-good broken)"; st=$?
expect "one broken ref among several refuses the push" 1 "$st"
expect "each distinct commit is checked once" 2 "$(wc -l <"$CHECK_LOG" | tr -d ' ')"
contains "the failure names the broken ref" "refs/heads/broken" "$out"

out="$(push origin main also-good)"; st=$?
expect "two good refs on one commit pass" 0 "$st"
expect "and the commit is checked once" 1 "$(wc -l <"$CHECK_LOG" | tr -d ' ')"

# --- a deletion is not checked ---------------------------------------------------
out="$(push origin :also-good)"; st=$?
expect "a deletion passes" 0 "$st"
expect "and runs no check" 0 "$(wc -l <"$CHECK_LOG" | tr -d ' ')"

# --- by hand: HEAD ----------------------------------------------------------------
git checkout -q broken
: >"$CHECK_LOG"
"$gate" -- scripts/check >/dev/null 2>&1 </dev/null
expect "by hand, a broken HEAD fails" 1 "$?"
git checkout -q main
"$gate" -- scripts/check >/dev/null 2>&1 </dev/null
expect "by hand, a good HEAD passes" 0 "$?"

# --- usage ---------------------------------------------------------------------------
"$gate" >/dev/null 2>&1
expect "no command is a usage error" 2 "$?"
"$gate" --bogus -- true >/dev/null 2>&1
expect "an unknown option is a usage error" 2 "$?"

# --- GIT_DIR from the hook environment does not leak ------------------------------
out="$(GIT_DIR="$tmp/w/.git" GIT_WORK_TREE="$tmp/w" bash -c "printf 'refs/heads/broken %s refs/heads/broken %s\n' $broken_sha 0000000000000000000000000000000000000000 | '$gate' --stdin -- scripts/check" 2>&1)"; st=$?
expect "a hook's GIT_DIR does not point the check back at this checkout" 1 "$st"
lacks "and the check ran in the worktree" "ran-in=$tmp/w " "$(tail -n 1 "$CHECK_LOG")"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
