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

```yaml
uses: lukegalea/ci-kit/tree-dedupe@v1
uses: lukegalea/ci-kit/.github/workflows/elixir-lib.yml@v1
uses: lukegalea/ci-kit/dep-audit@v1
uses: lukegalea/ci-kit/dep-bump@v1
uses: lukegalea/ci-kit/dep-bump/publish@v1
uses: lukegalea/ci-kit/flaky-rerun@v1
uses: lukegalea/ci-kit/flaky-report@v1
uses: lukegalea/ci-kit/flaky-nightly@v1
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
   tested. A run that skips uploads nothing, so a skipped run can never vouch for a later one: no chains of runs
   vouching for each other with nothing underneath.
4. **Vouching run.** It looks up the marker artifacts for its tree (newest first, `max-candidates` of them) and
   accepts the first run that
   - is not this run,
   - has completed with conclusion `success`,
   - is a run of the same workflow file,
   - ran in this repository (a fork's pull-request run never vouches), and
   - has every job named in `jobs-required` present and successful (all of a matrix's legs, all of a called
     reusable workflow's jobs).
5. **Fails open.** No checkout, an API error, or no vouching run: `skip=false`, and everything runs.

It writes the decision, the tree and the vouching run's URL to the job's step summary.

Why markers and not `head_commit.tree_id` from the runs API: for a pull request the runs API reports the head
commit, but the run tested the merge commit, whose tree is different whenever the base branch has moved. Only the
run itself knows the tree it tested, so it records it.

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
  last and after a failure too, so a red run still says whether the lock has an advisory. It cannot comment on the
  pull request (a called workflow cannot ask for `pull-requests: write` without every caller granting it), so the
  warning and the step summary carry it.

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

`dep-bump/publish`:

- uses one branch (`dep-bump/advisories`), so there is never more than one bump pull request;
- leaves an approved or queued pull request alone (a push would dismiss the approval or drop it from the queue),
  and one holding a commit by anyone but its own author, so a person's fix on the branch is kept;
- pushes nothing when the branch already holds the same `mix.lock`;
- arms auto-merge only when `auto-merge` says so (`squash`, `merge`, `rebase`, or `queue` for a merge queue). Use
  it only where your repository already merges dependency pull requests on green.

**Token.** A pull request opened with the default `GITHUB_TOKEN` starts no workflows, so its required checks never
report. Pass a personal access token or a GitHub App token with contents and pull-requests write. Without one, the
pull request opens but CI does not run until someone pushes to it (or closes and reopens it), and opening it at
all needs the repository setting that lets Actions create pull requests.

| input | default |
|---|---|
| `token` | `github.token` |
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
2. **`flaky-report`** (one job after the legs, `if: always()`) files only from a **merge-queue run or a push to the
   default branch**. It opens one issue per flaky test, labelled `flaky-test` and titled
   `Flaky test: <file>: <test name>`, or comments on the open one with the run's link. Then it opens one pull request
   (branch `flaky-quarantine`) that adds the tests to the quarantine list, or adds to that pull request while it is
   open. **A person reviews and merges that pull request; it is never merged automatically.** On any other run (a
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
  (`describe` included) is excluded too. ExUnit's filters cannot match a name and a file together; the nightly's
  presence check finds such a collision and fails, so rename one of the two tests.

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

## How this repository tests itself

`.github/workflows/ci.yml` uses both parts on itself, with the gate pattern above:

- `lint`: actionlint, yamllint and shellcheck;
- `unit`: `tree-dedupe/test/run.sh`, which checks the decision functions against fixtures and runs the action's
  script end to end against a stubbed API: skip on a green tree, no skip on a new tree, no skip on a tag,
  `merge_group`, `schedule` or `workflow_dispatch`, no skip when the only earlier run was itself deduped, a failed
  or in-progress or fork run never vouching, failing open on an API error;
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
- `gate`: the only required check.

## Licence

MIT
