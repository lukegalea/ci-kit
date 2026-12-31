# ci-kit

Small GitHub Actions building blocks for keeping CI fast without letting red code merge.

- **`tree-dedupe`**: a composite action that lets a run skip its heavy jobs when a green run of the same
  workflow already tested the same git **tree**.
- **`elixir-lib.yml`**: a reusable workflow that checks an Elixir library in one job on one toolchain:
  format, compile with warnings as errors, credo, tests.
- **`dep-audit`**: a composite action that runs `mix hex.audit` (and `mix deps.audit` when mix_audit is
  there): a warning and one comment on a pull request, a red step on the merge queue, a push, a tag or a schedule.
- **`dep-bump`** and **`dep-bump/publish`**: a scheduled job that audits the default branch and opens one pull
  request running `mix deps.update` for the flagged packages only.
- **`flaky-rerun`**, **`flaky-report`** and **`flaky-nightly`**: rerun an ExUnit leg's failed tests once,
  report and quarantine the tests that fail and then pass, and run the quarantined tests nightly.
- **`main-red-issue`**: one open issue per workflow while it is red on the default branch, a tag or a schedule,
  closed by the next green run.
- **`push-gate`**: a script for a pre-push hook that runs its check against exactly the commits a push sends,
  in a temporary worktree when they are not the clean checked-out commit.
- **`usage-rules-check`**: a script that fails when a library's code offers its callers something new, or no longer
  has something, and its `usage-rules.md` does not say so.

```yaml
uses: lukegalea/ci-kit/tree-dedupe@v1
uses: lukegalea/ci-kit/.github/workflows/elixir-lib.yml@v1
uses: lukegalea/ci-kit/dep-audit@v1
uses: lukegalea/ci-kit/dep-bump@v1
uses: lukegalea/ci-kit/dep-bump/publish@v1
uses: lukegalea/ci-kit/flaky-rerun@v1
uses: lukegalea/ci-kit/flaky-report@v1
uses: lukegalea/ci-kit/flaky-nightly@v1
uses: lukegalea/ci-kit/main-red-issue@v1
```

`v1` moves with compatible releases; pin a full tag (`v1.0.0`) or a commit SHA if you want it fixed.

## tree-dedupe

The same tree is often tested more than once: a branch push and its pull request, a pull request and the squash
commit that lands on `main` from it, a `ci/*` branch and the branch it became. Each of those runs tests the same
files. `tree-dedupe` finds the earlier green run and lets the later one skip.

### How it decides

1. **Events.** Only a `push` to a branch and a `pull_request` may skip. A tag, `merge_group`, `schedule`,
   `workflow_dispatch` or any other event always runs in full, and never makes an API call to look.
2. **Tree.** It reads `git rev-parse HEAD^{tree}` from your checkout. For a pull request that is the tree of the
   merge commit GitHub tests, not of the pull request's head.
3. **Marker.** Every run that does not skip uploads a tiny artifact named after the workflow and the tree it
   tested. Inside, `marker.json` records the tree and commit of the checkout, the event and the run's URL. A run
   that skips uploads nothing, so a skipped run can never vouch for a later one: no chains of runs vouching for
   each other with nothing underneath.
4. **Vouching run.** It looks up the marker artifacts for its tree (newest first, `max-candidates` of them) and
   accepts the first run that
   - is not this run,
   - has completed with conclusion `success`,
   - is a run of the same workflow file,
   - ran in this repository (a fork's pull-request run never vouches), and
   - has every job named in `jobs-required` present and successful (all of a matrix's legs, all of a called
     reusable workflow's jobs), and
   - wrote a marker, read from inside the artifact, that records this tree, that run's URL and that run's event,
     and, for a push run, the commit the runs API says the run tested. The artifact's name is only a lookup key: a
     marker whose contents disagree, or that cannot be read, does not vouch, and the next candidate is tried.
5. **Fails open.** No checkout, an API error, or no vouching run: `skip=false`, and everything runs.

It writes the decision, the tree and the vouching run's URL to the job's step summary.

Why markers and not `head_commit.tree_id` from the runs API: for a pull request the runs API reports the head
commit, but the run tested the merge commit, whose tree is different whenever the base branch has moved. Only the
run itself knows the tree it tested, so it records it.

**The marker speaks for the route job's checkout.** It records the tree that the job running this action checked
out. If another job in the workflow checks out something else (a pull request's head instead of its merge commit,
say), the marker does not describe what that job tested: either check out the same ref everywhere, or do not run
the action (and so leave no marker) on a run whose jobs tested different trees.

### Inputs and outputs

| input | default | |
|---|---|---|
| `github-token` | `github.token` | needs `actions: read` |
| `workflow` | the calling workflow | e.g. `.github/workflows/ci.yml` |
| `jobs-required` | empty | jobs (comma- or newline-separated) that must have succeeded in the vouching run |
| `max-candidates` | `10` | earlier runs of the tree to inspect |
| `path` | `.` | the checkout whose tree is compared |
| `retention-days` | `14` | how long a marker is kept |

| output | |
|---|---|
| `skip` | `'true'` when a run vouches, else `'false'` |
| `reason` | why |
| `tree` | the tree of `HEAD` |
| `vouching-run` | URL of the vouching run |

**Set `jobs-required` to your suites.** A run whose suites were skipped for a reason of their own (an
`if: github.event_name == 'push'`, a path filter) still concludes `success`. Naming the suites makes sure the
vouching run actually ran them.

### The gate pattern

In GitHub a **skipped required check counts as passed**. So the suites must never be the required checks
themselves: when they skip because a fast job failed, the pull request would go green. Make one aggregator job the
only required check, run it with `if: always()`, and have it pass only when

- the route job succeeded and said `skip=true` (and nothing that did run failed), or
- every suite succeeded.

Anything else, including a suite that was skipped on a run that did not dedupe, fails it.

```yaml
name: CI

on:
  push:
    branches: [main]
    tags: ["v*"]
  pull_request:
  merge_group:

permissions:
  contents: read
  actions: read # tree-dedupe reads earlier runs

jobs:
  route:
    runs-on: ubuntu-latest
    outputs:
      skip: ${{ steps.dedupe.outputs.skip }}
      vouching-run: ${{ steps.dedupe.outputs.vouching-run }}
    steps:
      - uses: actions/checkout@v7
      - id: dedupe
        uses: lukegalea/ci-kit/tree-dedupe@v1
        with:
          jobs-required: lint, test

  lint:
    needs: route
    # !cancelled(): if the route job itself fails, the suites still run.
    if: ${{ !cancelled() && needs.route.outputs.skip != 'true' }}
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - run: make lint

  test:
    needs: [route, lint] # fail fast: a lint miss skips the tests ...
    if: ${{ !cancelled() && needs.route.outputs.skip != 'true' && needs.lint.result == 'success' }}
    runs-on: ubuntu-latest
    strategy:
      matrix:
        shard: [1, 2, 3]
    steps:
      - uses: actions/checkout@v7
      - run: make test SHARD=${{ matrix.shard }}

  # ... and this job, the only required check, turns that skip into a red X.
  gate:
    if: always()
    needs: [route, lint, test]
    runs-on: ubuntu-latest
    steps:
      - env:
          NEEDS: ${{ toJSON(needs) }}
        run: |
          jq -c 'map_values(.result)' <<<"$NEEDS"
          if jq -e '.route.result == "success" and .route.outputs.skip == "true"
                    and (del(.route) | all(.[]; .result == "success" or .result == "skipped"))' <<<"$NEEDS" >/dev/null; then
            echo "Deduped: $(jq -r '.route.outputs["vouching-run"]' <<<"$NEEDS") already tested this tree."
            exit 0
          fi
          jq -e 'del(.route) | all(.[]; .result == "success")' <<<"$NEEDS" >/dev/null || {
            echo "A suite did not succeed."
            exit 1
          }
```

How `gate` ends in each case:

| what happened | suites | `gate` |
|---|---|---|
| `lint` fails | `test` skipped | **red**: `lint` is `failure`, `test` is `skipped`, and the run did not dedupe |
| a `test` leg fails | | **red** |
| everything passes | all `success` | green |
| deduped: a green run of this tree with `lint` and `test` successful exists | all `skipped` | green, naming the vouching run |
| `route` fails | suites run anyway | green only if every suite succeeded |
| run cancelled | `cancelled` | **red** |
| tag or `merge_group` run | never deduped | green only if every suite succeeded |

Then require only `gate` in the branch's protection or ruleset.

## elixir-lib.yml

```yaml
jobs:
  lib:
    uses: lukegalea/ci-kit/.github/workflows/elixir-lib.yml@v1
    with:
      postgres: true # optional
```

One job: checkout, `erlef/setup-beam`, a `deps` and `_build` cache keyed on OTP, Elixir and `mix.lock`,
`mix deps.get`, then

- `mix format --check-formatted`,
- `mix compile --warnings-as-errors`,
- `mix credo --strict` when credo is available in `MIX_ENV=test`,
- `mix test`,
- the dependency audit (`dep-audit`, below): a warning on a pull request, a failure on every other event. It runs
  after a failure too, so a red run still says whether the lock has an advisory. It cannot comment on the
  pull request (a called workflow cannot ask for `pull-requests: write` without every caller granting it), so the
  warning and the step summary carry it;
- `main-red-issue` (below), unless `main-red-issue: false`.

| input | default | |
|---|---|---|
| `elixir-version` | `1.20.4` | |
| `otp-version` | `27.3.4` | |
| `postgres` | `false` | start Postgres on `localhost:5432`, user and password `postgres`; `PGHOST`, `PGPORT`, `PGUSER` and `PGPASSWORD` are set |
| `postgres-image` | `postgres:17` | |
| `extra-test-args` | empty | appended to `mix test` |
| `pre-ci-script` | empty | a script that runs instead of the format, compile and credo steps |
| `working-directory` | `.` | the Mix project's directory |
| `audit` | `true` | run the dependency audit |
| `audit-mode` | `auto` | `dep-audit`'s mode |
| `main-red-issue` | `true` | report the job through `main-red-issue` (below) on the default branch, tags and schedules |

**`main-red-issue`.** The last step reports the job through `main-red-issue`: red on a push to the default
branch, a tag, a schedule or a dispatch on the default branch opens (or updates) one issue for the calling
workflow; the next green run closes it. Pull requests are left alone. Grant the calling job `issues: write` and
`actions: read`; without them the step only warns. The workflow sets no permissions of its own, so the job has
exactly what the caller grants (a called workflow that asked for `issues: write` would fail to start under a
caller that grants less). If the calling workflow has other jobs, set `main-red-issue: false` and report the whole
workflow from its last job instead: one workflow, one reporter, or a green job here would close the issue a red
job elsewhere opened.

**`pre-ci-script`.** If your repository keeps its static checks in one script so that a pre-push hook and CI run
the same list (for example `scripts/pre-ci`), pass it here. CI then runs exactly what the hook runs, and the two
cannot drift.

The caller's job shows up as `<caller job> / lint and test`, which is the name to give `tree-dedupe`'s
`jobs-required` (or just the caller job's name: `lib` matches `lib / lint and test`).

## dep-audit

A new advisory against a package you already lock is news about the world, not about the pull request in front
of you. Failing every open pull request on it at once teaches people to ignore red. So `dep-audit` splits by
event:

| event | an advisory or retired package |
|---|---|
| `pull_request` | a warning annotation, a step-summary line and one pull request comment; the step stays green |
| `pull_request`, when the pull request itself locks the flagged version and the base branch does not | the step fails |
| `merge_group`, `push`, tags, `schedule`, anything else | the step fails |

So nothing with an advisory reaches the default branch through a merge queue, a pull request cannot bring one in,
and a red default branch (or scheduled run) still says "bump this".

```yaml
- run: mix deps.get
- uses: lukegalea/ci-kit/dep-audit@v1
  # with: mode: auto (the default), advisory or blocking
```

The comment is found again by a hidden marker and updated on each run; when the advisory is gone it says so. It
needs `pull-requests: write`; without it (a fork's pull request) the step warns and carries on. Reading the base
branch's `mix.lock` needs `contents: read`; if that fails, every flagged package counts as brought in.

| input | default | |
|---|---|---|
| `mode` | `auto` | `auto`: advisory on a pull request (unless it brings the version in), blocking otherwise. `advisory`: never fails. `blocking`: fails on any finding |
| `working-directory` | `.` | the Mix project, after your own setup and `mix deps.get` |
| `report-file` | empty | report on an audit your own script already ran: a file holding the output of the audits that failed (missing or empty means clean) |
| `comment` | `true` | keep the pull request comment |
| `github-token` | `github.token` | |

Outputs: `mode`, `found`, `packages` (space-separated), `introduced`.

**One list of checks.** If your static checks live in one script that both a pre-push hook and CI run, let that
script run the audit, in advisory mode under the hook and on pull requests (an advisory published upstream should
not stop a push), writing what failed to a file. Then pass the file as `report-file` from a job with
`pull-requests: write` that checks out no code. The script stays the one place the audit is defined; the action
only reports it.

## dep-bump

A daily job that opens the fix: audit the default branch, run `mix deps.update` for the flagged packages only,
and open (or update) one pull request from one branch. CI decides whether the bump is safe. It never merges.

Two jobs, because `mix deps.update` evaluates code from the new versions: the job that runs mix holds no write
token, and the job that holds the token runs no mix.

```yaml
on:
  schedule: [{cron: "23 6 * * *"}]
  workflow_dispatch:

jobs:
  audit:
    runs-on: ubuntu-latest
    permissions: {contents: read}
    outputs:
      changed: ${{ steps.bump.outputs.changed }}
    steps:
      - uses: actions/checkout@v7
      - uses: erlef/setup-beam@v1
        with: {elixir-version: "1.20.4", otp-version: "27.3.4"}
      - run: mix deps.get
      - id: bump
        uses: lukegalea/ci-kit/dep-bump@v1

  publish:
    needs: audit
    if: always() && needs.audit.outputs.changed == 'true'
    runs-on: ubuntu-latest
    permissions: {contents: write, pull-requests: write}
    steps:
      - uses: lukegalea/ci-kit/dep-bump/publish@v1
        with:
          token: ${{ secrets.BUMP_TOKEN }}
          title: "chore(deps): bump packages with security advisories"
```

`dep-bump` fails the audit job when the audit flags anything, after uploading the new `mix.lock`, so the scheduled
run stays red until the fix lands. When `mix deps.update` cannot clear it within the requirements in `mix.exs`, it
says so and opens nothing.

A repository that checks more than one `mix.lock` (a test battery, a sub-project) lists the others in `lockfiles`
(paths relative to `working-directory`, space-separated). Each gets the same `mix deps.update`, for the flagged
packages it locks, and lands in the same pull request, so the bump does not leave one lock behind for its own
check to fail on.

`dep-bump/publish`:

- uses one branch (`dep-bump/advisories`), so there is never more than one bump pull request;
- leaves an approved or queued pull request alone (a push would dismiss the approval or drop it from the queue),
  and one holding a commit by anyone but its own author, so a person's fix on the branch is kept;
- pushes nothing when the branch already holds the same `mix.lock`;
- arms auto-merge only when `auto-merge` says so (`squash`, `merge`, `rebase`, or `queue` for a merge queue). Use
  it only where your repository already merges dependency pull requests on green.

**Token.** A pull request opened with the default `GITHUB_TOKEN` starts no workflows, so its required checks never
report. Pass a personal access token or a GitHub App token with contents and pull-requests write, and its secret's
name as `token-secret`. With the workflow's own token, the pull request opens and the step then **fails**, saying
no CI will run on it until someone pushes to it (or closes and reopens it); opening it at all needs the repository
setting that lets Actions create pull requests. With an empty token (a missing secret), the step fails before
anything, naming the secret.

| input | default |
|---|---|
| `token` | `github.token` |
| `token-secret` | empty (the secret's name, for the errors) |
| `branch` | `dep-bump/advisories` |
| `base` | the default branch |
| `working-directory` | `.` |
| `title` | `Bump dependencies with security advisories` |
| `labels` | empty |
| `auto-merge` | `off` |
| `git-user-name`, `git-user-email` | `github-actions[bot]` |

## Flaky tests: flaky-rerun, flaky-report, flaky-nightly

A test that fails and then passes on the same code is flaky. Left alone it turns unrelated changes red, and people
learn to press "re-run". These three actions instead rerun the leg once, let it pass when the failure does not
repeat, and propose a quarantine with an issue, so the test stops failing runs and someone can fix it.

1. **`flaky-rerun`** (in each test leg) runs your test command. If it fails, it reads the failed tests from ExUnit's
   failure manifest and the seed from its output, and reruns the **whole command once with the same seed**
   (`<command> --seed <n>`): the same files, order and load. If that rerun passes, the step passes, and each test
   that failed the first time is a flake: annotated, listed in the step summary (with what the rerun cost) and
   uploaded as a `flaky-tests-*` artifact. If the rerun fails, the step stays red: a test that fails only alongside
   the rest of its leg (another test leaking global state, a timeout under the leg's load) fails again there, so it
   is never taken for a flake. It does not rerun at all, and stays red, when the failure is not a list of failed
   tests (the suite did not load, the command crashed), when the output has no seed, or when more than `max-reruns`
   tests failed (default 10: that is not flakiness). The rerun costs one more leg run, on red legs only.

   **Same seed is not same state** unless you say how to reset it. The rerun starts from whatever the first run
   left behind: rows a test committed outside the SQL sandbox, files, a migrated database. Pass `reset-command`
   (for example `mix ecto.drop --quiet`, when your test alias creates and migrates the database) and it runs
   before the rerun; when it fails, nothing is rerun and the step stays red. Without it, a test that passes only
   because the first run left data behind can be taken for a flake.

   It also records, for each flake, the other test files that hold a test of the same name (read from their code,
   so a name built by a macro or interpolation is not seen; the nightly's presence check catches those).
2. **`flaky-report`** (one job after the legs, `if: always()`) files only from a **merge-queue run or a push to the
   default branch**. It opens one issue per flaky test, labelled `flaky-test` and titled
   `Flaky test: <file>: <test name>`, or comments on the open one with the run's link. Then it opens one pull request
   (branch `flaky-quarantine`) that adds the tests to the quarantine list, or adds to that pull request while it is
   open. **A person reviews and merges that pull request; it is never merged automatically.** A flake whose name
   another test file also uses is left out of that pull request, because the quarantine excludes by name and would
   exclude the other test too: its issue says so, and the step fails until one of the two is renamed (it also
   fails, and quarantines nothing, for a flake whose leg could not check). On any other run (a
   pull request, a push to another branch) it files nothing: on a pull request it keeps one comment listing the
   flakes, because a flake there may be a race that pull request adds, and must not quarantine a test on the default
   branch before, or without, it merging.
3. The **quarantine list** (`test/flaky_tests.tsv`) has one test per line: file, test name, issue, date added,
   tab-separated. The test helper excludes its tests (below), so a merged entry stops the test from running.
   Releasing a test is a human change: fix it and delete its line.
4. **`flaky-nightly`** (a scheduled workflow) runs each quarantined test inside its whole test file, with the rest of
   that file, under several seeds (`seeds`, default 5), and comments on each issue. It **fails** when a quarantined
   test failed under every seed (broken, not flaky), when one did not run at all (renamed, moved or deleted), when
   its name also selects a test in another file (that test is excluded too), when an entry's issue is closed or
   missing, or when the list holds more than `max-entries` tests (default 20). Passing nights are reported, not
   counted: they are not a fix.

### The test helper

```elixir
# Quarantined flaky tests (test/flaky_tests.tsv): excluded from every run. The
# nightly job runs them with `--include test:<name>`, which wins over this.
flaky =
  for line <- String.split(File.read!("test/flaky_tests.tsv"), "\n"),
      not String.starts_with?(line, "#"),
      [_file, name | _] <- [String.split(line, "\t")],
      do: {:test, name}

ExUnit.start(exclude: [:integration] ++ flaky)
```

Two limits of ExUnit's filters to know:

- **Include wins over exclude.** A leg that runs with `--include <tag>` or `--only <tag>` still runs a quarantined
  test that carries that tag. Select such tests some other way in the legs that should honour the quarantine (for
  example an environment variable the test helper reads to decide whether to exclude the tag).
- **The filter matches the test's name**, not its module: another module's test with exactly the same name
  (`describe` included) is excluded too. ExUnit's filters cannot match a name and a file together. `flaky-report`
  will not quarantine a test whose name it sees in another file, and the nightly's presence check finds any
  collision it missed and fails, so rename one of the two tests.

### The workflow

```yaml
jobs:
  test:
    strategy:
      matrix:
        part: [1, 2, 3]
    steps:
      # ... checkout, toolchain, database ...
      - uses: lukegalea/ci-kit/flaky-rerun@v1
        with:
          command: mix test --partitions 3
          # The test alias creates and migrates it again before the rerun.
          reset-command: mix ecto.drop --quiet
        env:
          MIX_TEST_PARTITION: ${{ matrix.part }}

  flaky-report:
    needs: test
    # Also after a red leg: another leg's flakes are still flakes. It files
    # only from merge_group runs and pushes to the default branch; on a pull
    # request it comments (a read-only token, Dependabot or a fork: a warning).
    if: ${{ always() }}
    runs-on: ubuntu-latest
    permissions:
      contents: write
      issues: write
      pull-requests: write
      actions: write # only for dispatch-workflow
    steps:
      - uses: lukegalea/ci-kit/flaky-report@v1
        with:
          pr-token: ${{ secrets.BOT_TOKEN }}
          pr-token-secret: BOT_TOKEN
```

| input of `flaky-report` | default | |
|---|---|---|
| `github-token` | `github.token` | for the issues |
| `pr-token` | `github.token` | for the branch and the pull request |
| `list` | `test/flaky_tests.tsv` | |
| `label` | `flaky-test` | |
| `branch` | `flaky-quarantine` | |
| `base` | the default branch | |
| `pr-title` | `test: quarantine flaky tests` | |
| `pr-token-secret` | empty | the secret's name, for the error when it is missing or refused |
| `dispatch-workflow` | empty | a workflow to dispatch on the branch after each update |
| `artifacts` | `flaky-tests-*` | which legs' artifacts to read (`flaky-tests-<job id>-*`), to report one tier apart |
| `quarantine` | `true` | `false`: issues only, no list and no pull request (below) |

**A tier that cannot be quarantined.** ExUnit's include wins over its exclude, so a tier whose test helper
selects its tests with `include:` (or that runs with `--only`) cannot exclude a quarantined test by name, and the
nightly, which runs the list with the default helper, would run such a test outside its tier. Give that tier's
legs `flaky-rerun` as usual, and report them in a job of their own with `quarantine: "false"` and `artifacts`
naming their jobs: their flakes get issues, and comments when they flake again, but no quarantine entry. Point the
other report at its own legs' artifacts so it does not quarantine them.

**Tokens.** A pull request opened or pushed with the workflow's own `GITHUB_TOKEN` starts no workflows, so its
required checks never report. Pass a bot's token as `pr-token`, or, if your CI workflow has a `workflow_dispatch`
trigger and its checks are the required ones, set `dispatch-workflow` so the branch's commit gets them that way.
Opening a pull request with `GITHUB_TOKEN` at all needs the repository setting that lets GitHub Actions create pull
requests. The step **fails** (after filing the issues and writing the branch) when the pull request would get no
checks: `pr-token` is empty, refused or the workflow's own token and no `dispatch-workflow` is set, or the pull
request cannot be opened at all (with a link to open it by hand). The error names `pr-token-secret`.

**The gate.** `flaky-rerun` changes a leg's result only from red to green, and only when every failed test passed
on its rerun; the report job is not a required check. A merge queue or `main` run treats a flake the same way: the
rerun passed, so the leg passes, and the flake is recorded.

The nightly job needs the same environment as a test leg (database and so on):

```yaml
on:
  schedule:
    - cron: "0 5 * * *"
  workflow_dispatch:

jobs:
  quarantined:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      issues: write
    steps:
      # ... checkout, toolchain, database ...
      - uses: lukegalea/ci-kit/flaky-nightly@v1
        with:
          command: mix test
```

## main-red-issue

A pull request shows its checks to the person who opened it. A push to the default branch, a tag or a scheduled
run shows them to nobody: when it goes red, the first to notice is often the next pull request, days later. This
action makes such a failure an issue, and only one: a red run opens it, or comments on the one already open; the
next green run comments and closes it.

| event | what it does |
|---|---|
| `push` to the default branch, `push` of a tag, `schedule`, `workflow_dispatch` on the default branch | red: open the issue, or comment on it; green: close it |
| `workflow_run` whose triggering run was on the default branch (a deploy after CI, say) | the same; the issue names the triggering run's commit |
| anything else (`pull_request`, `merge_group`, other branches) | nothing, and no API call beyond reading the default branch |

In a `workflow_run` workflow whose job skips when the triggering run failed (a deploy that only follows a green
CI), report only when that job ran (`if: needs.deploy.result != 'skipped'`): otherwise the skipped run counts as
green and closes the issue though nothing was deployed.

There is one issue per repository and workflow file. It is found by a hidden marker in its body naming the file
(`<!-- ci-kit/main-red-issue workflow=.github/workflows/ci.yml -->`), so renaming the issue or the workflow's
`name:` does not lose it. In a called workflow the file is the caller's, so a reusable workflow's report lands on
the workflow that runs it. The issue and each comment carry the run link and the jobs that failed. Two red runs
finishing together can both open one; the later is closed as a duplicate of the earlier.

Call it from the last job, which needs every other job, unless the run was cancelled:

```yaml
  main-red:
    name: main red issue
    needs: [gate]  # or every job, in a workflow without an aggregator
    if: ${{ !cancelled() && github.event_name != 'pull_request' }}
    runs-on: ubuntu-latest
    permissions:
      issues: write   # open, comment, close
      actions: read   # list the failed jobs
    steps:
      - uses: lukegalea/ci-kit/main-red-issue@v1
        with:
          failed: ${{ contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled') }}
```

A job skipped because `tree-dedupe` found a green run of the same tree is not a failure, so a deduped run counts
as green. Keep the reporting job out of the gate's `needs`: it reports the gate, it is not part of it.

It never fails its job. An API error (most often a missing `issues: write`) is a warning annotation and a
step-summary line, so a broken reporter cannot turn a green run red.

| input | default | |
|---|---|---|
| `failed` | required | `'true'` when the run failed, `'false'` when it is green |
| `github-token` | `github.token` | needs `issues: write`, and `actions: read` to list the failed jobs |
| `label` | `main-red` | label of the issues (created when missing) |

## push-gate

A pre-push hook that runs its checks on the working tree checks the wrong thing whenever the working tree is not
what is pushed: `git push origin other-branch`, a commit fetched into a branch that is not checked out, or a fix
on disk over a broken commit. `push-gate/gate-pushed-commits` runs a check against exactly the commits a push
sends.

```bash
# .githooks/pre-push
exec scripts/gate-pushed-commits --stdin -- scripts/pre-ci --only push
```

For each distinct commit the push sends (a deleted ref is not checked):

| the commit is | the check runs |
|---|---|
| HEAD, and `git status --porcelain` prints nothing | in place: the fast path, and the usual case |
| anything else | in a temporary detached worktree of that commit, removed afterwards |

A temporary worktree gets copies of the paths in `GATE_SEED` (default `deps _build`) from the checkout first, so
dependencies are neither fetched nor compiled again. They are copies (`cp -a --reflink=auto`), not hardlinks:
compilers rewrite files in place, and a hardlink would let the check rewrite the checkout's own build. The check
runs at the top of the tree with HEAD at the pushed commit, so a check that skips steps by comparing HEAD with its
merge base compares the pushed commit. Without `--stdin` it checks HEAD, for a run by hand.

It is a plain script, not an action: copy it into the repository unchanged (the hook must work offline and run
nothing fetched at push time), keep its version line, and fix it here. A pre-push hook managed by `pre-commit` or
`prek` cannot use it: those run a pre-push hook once, for the first ref only, and do not pass the ref lines on, so
the hook has to be a plain script that receives git's stdin.

An Elixir build records its project directory, so the application itself compiles again in a temporary worktree
(its dependencies do not). That is the price of checking a commit that is not checked out.

## usage-rules-check

`usage-rules.md` is what an application's coding agent reads instead of a library's source. Nothing else notices when
the code moves on without it. `usage-rules-check/check-usage-rules` checks two things, from source text alone (about
two seconds, nothing compiled):

- **Dead names.** A module or mix task of the library that the rules name must exist.
- **Unstated changes.** Commits that change what `lib/` offers its callers must also change the rules, or give the
  reason in a commit message trailer:

  ```text
  Usage-rules: unchanged, the new option is for this package's own tests
  ```

  The reason needs three words or more. It counts on the last commit that changes what is offered, or on a later one.

What is offered comes from parsing `lib/` before and after: public modules, functions and callbacks, DSL sections,
entities and options, Ash actions and attributes, mix task switches, and the texts a caller is refused with. So
reformatting and internal changes do not count, and a failure lists exactly what changed. Mark a helper module
`@moduledoc false` and it is not offered. A change of behaviour behind the same surface passes with a reminder: the
script cannot judge that, a reviewer has to.

It is a plain script, not an action, for the same reason as `push-gate`: copy it into the repository unchanged, run it
from the pre-push hook, and run the same file in a job that branch protection requires. That job needs the history:

```yaml
- uses: actions/checkout@v7
  with:
    fetch-depth: 0
- run: scripts/check-usage-rules
```

A base it cannot find is exit 2, never a pass. On events other than a pull request only the dead names are checked.

An application that copies its dependencies' rules into its own `AGENTS.md` has the other half of the problem, and
`mix usage_rules.sync --check` covers that.

## How this repository tests itself

`.github/workflows/ci.yml` uses both parts on itself, with the gate pattern above:

- `lint`: actionlint, yamllint and shellcheck;
- `unit`: `tree-dedupe/test/run.sh`, which checks the decision functions against fixtures and runs the action's
  script end to end against a stubbed API: skip on a green tree, no skip on a new tree, no skip on a tag,
  `merge_group`, `schedule` or `workflow_dispatch`, no skip when the only earlier run was itself deduped, a failed
  or in-progress or fork run never vouching, a marker whose contents name another tree, run, event or commit (or
  cannot be read, or has expired) never vouching, failing open on an API error;
- `unit` also runs `dep-audit/test/run.sh`: the mode for each event, both report formats, what a pull request
  brings in, the comment found again by its marker, and `dep-bump` updating only the flagged packages;
- `dep-audit (live advisory)`: a real `mix hex.audit` on `test/fixture-advisory`, which locks a package with a
  published advisory: advisory mode passes and comments, blocking mode fails;
- `flaky`: `flaky/test/run.sh`, which checks the scripts' functions, runs `flaky-rerun`'s and `flaky-nightly`'s
  scripts against the fixture's demo tests (a test that fails once passes as a flake; a test that always fails, too
  many failures and a crash stay red; the quarantined test is excluded and the nightly runs it) and `flaky-report`'s
  against a stubbed `gh`; then the `flaky-rerun` action itself on both demo tests;
- `fixture (...)`: the reusable workflow against the tiny Mix project in `test/fixture`, once with the fixed steps
  and Postgres, once with a `pre-ci-script`;
- `unit` also runs `main-red-issue/test/run.sh`: which events are watched, the workflow file and its marker, the
  failed jobs across pages, and the script end to end against a stubbed `gh` (open with the marker, comment on the
  open issue and leave other workflows' alone, close on green, close a duplicate, warn and touch nothing when the
  API refuses);
- `unit` also runs `push-gate/test/run.sh`: real pushes to a bare remote through a hook that runs the script. A
  clean HEAD runs in place; a broken branch that is not checked out, a broken commit fetched into a branch, and a
  fix on disk over a broken commit are each refused from a seeded temporary worktree that is removed afterwards;
  several refs check each commit once and fail on any; a deletion checks nothing; a hook's `GIT_DIR` does not leak;
- `usage-rules` runs `usage-rules-check/test/run.sh`: a small library in a real repository, with changes that must
  and must not need new rules, dead names, the trailer on the wrong commit, and a base that is missing;
- `gate`: the only required check;
- `main-red`: `main-red-issue` on this workflow's own pushes to `main`, tags and dispatches.

`.github/workflows/main-red-issue-proof.yml` proves `main-red-issue` live: dispatch it on `main` with `fail`
ticked and it opens an issue; dispatch it again without and the issue closes.

## Licence

MIT
