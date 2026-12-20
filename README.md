# ci-kit

Two small GitHub Actions building blocks for keeping CI fast without letting red code merge.

- **`tree-dedupe`**: a composite action that lets a run skip its heavy jobs when a green run of the same
  workflow already tested the same git **tree**.
- **`elixir-lib.yml`**: a reusable workflow that checks an Elixir library in one job on one toolchain:
  format, compile with warnings as errors, credo, tests.

```yaml
uses: lukegalea/ci-kit/tree-dedupe@v1
uses: lukegalea/ci-kit/.github/workflows/elixir-lib.yml@v1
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
      - uses: actions/checkout@v4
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
      - uses: actions/checkout@v4
      - run: make lint

  test:
    needs: [route, lint] # fail fast: a lint miss skips the tests ...
    if: ${{ !cancelled() && needs.route.outputs.skip != 'true' && needs.lint.result == 'success' }}
    runs-on: ubuntu-latest
    strategy:
      matrix:
        shard: [1, 2, 3]
    steps:
      - uses: actions/checkout@v4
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
- `mix test`.

| input | default | |
|---|---|---|
| `elixir-version` | `1.20.4` | |
| `otp-version` | `27.3.4` | |
| `postgres` | `false` | start Postgres on `localhost:5432`, user and password `postgres`; `PGHOST`, `PGPORT`, `PGUSER` and `PGPASSWORD` are set |
| `postgres-image` | `postgres:17` | |
| `extra-test-args` | empty | appended to `mix test` |
| `pre-ci-script` | empty | a script that runs instead of the format, compile and credo steps |
| `working-directory` | `.` | the Mix project's directory |

**`pre-ci-script`.** If your repository keeps its static checks in one script so that a pre-push hook and CI run
the same list (for example `scripts/pre-ci`), pass it here. CI then runs exactly what the hook runs, and the two
cannot drift.

The caller's job shows up as `<caller job> / lint and test`, which is the name to give `tree-dedupe`'s
`jobs-required` (or just the caller job's name: `lib` matches `lib / lint and test`).

## How this repository tests itself

`.github/workflows/ci.yml` uses both parts on itself, with the gate pattern above:

- `lint`: actionlint, yamllint and shellcheck;
- `unit`: `tree-dedupe/test/run.sh`, which checks the decision functions against fixtures and runs the action's
  script end to end against a stubbed API: skip on a green tree, no skip on a new tree, no skip on a tag,
  `merge_group`, `schedule` or `workflow_dispatch`, no skip when the only earlier run was itself deduped, a failed
  or in-progress or fork run never vouching, failing open on an API error;
- `fixture (...)`: the reusable workflow against the tiny Mix project in `test/fixture`, once with the fixed steps
  and Postgres, once with a `pre-ci-script`;
- `gate`: the only required check.

## Licence

MIT
