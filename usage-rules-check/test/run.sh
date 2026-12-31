#!/usr/bin/env bash
# Tests for usage-rules-check/check-usage-rules: a small library in a real git
# repository, one case per commit on a fresh branch. Needs elixir.
# Run: usage-rules-check/test/run.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/../check-usage-rules"
unset GITHUB_EVENT_NAME GITHUB_BASE_REF

failures=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git init -q -b main "$tmp/w"
cd "$tmp/w" || exit 1

mkdir -p lib/mix/tasks test usage-rules
cat >lib/acme.ex <<'EX'
defmodule Acme do
  @moduledoc "The library."
  @doc "Greets."
  def greet(name), do: {:ok, helper(name)}
  @doc false
  def hidden(x), do: x
  defp helper(name), do: name
end
EX
cat >lib/dsl.ex <<'EX'
defmodule Acme.Dsl do
  @moduledoc false
  @entity %Spark.Dsl.Entity{
    name: :widget,
    schema: [size: [type: :integer, default: 1, doc: "Its size."]]
  }
  def entity, do: @entity
end
EX
cat >lib/optional.ex <<'EX'
if Code.ensure_loaded?(Phoenix) do
  defmodule Acme.Live do
    @moduledoc "Only with Phoenix."
    def mount(x), do: x
  end
end
EX
cat >lib/traced.ex <<'EX'
with {:module, Tracer} <- Code.ensure_compiled(Tracer) do
  defmodule Acme.Traced do
    @moduledoc "Only with a tracer."
    def trace(x), do: x
  end
end
case Code.ensure_compiled(Meter) do
  {:module, _} -> defmodule(Acme.Metered, do: def(meter(x), do: x))
  _ -> nil
end
EX
cat >lib/helper.ex <<'EX'
defmodule Acme.Helper do
  @moduledoc "Not named by the rules."
  def one(x), do: x
end
EX
cat >lib/mix/tasks/acme.sync.ex <<'EX'
defmodule Mix.Tasks.Acme.Sync do
  @moduledoc "Syncs."
  use Mix.Task
  def run(argv), do: OptionParser.parse(argv, strict: [dry_run: :boolean])
end
EX
echo 'defmodule Acme.ExampleTest do end' >test/example_test.exs
cat >usage-rules.md <<'MD'
Call `Acme.greet/1`. With Phoenix, use `Acme.Live`, `Acme.Traced` or `Acme.Metered`. Run `mix acme.sync`. See `Acme.ExampleTest` and `Other.Thing`.
MD
cat >usage-rules/dsl.md <<'MD'
A `widget` has a size.
MD
git add . && git commit -qm base

start() { git checkout -q -f main && git checkout -q -B case; }
commit() { git add -A && git commit -qm "$1"; }
expect() { # name status needle [args...]
  local name="$1" want="$2" needle="$3" out status
  shift 3
  out="$("$check" --base main "$@" 2>&1)"
  status=$?
  if [ "$status" = "$want" ] && [[ "$out" == *"$needle"* ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name: expected $want with [$needle], got $status:"
    echo "$out"
    failures=$((failures + 1))
  fi
}

start
expect "nothing changed" 0 "offers its callers the same"

# --- changes that need no rule
sed -i 's/, do: {:ok, helper(name)}/ do\n    {:ok, helper(name)}\n  end/' lib/acme.ex && commit reformat
expect "a reformat passes with the reminder" 0 "not checked"
start
sed -i 's/helper/other/g; s/def hidden(x), do: x/def hidden(x, 1), do: x\n  def hidden(x, _y), do: x/' lib/acme.ex && commit internals
expect "private and @doc false functions do not count" 0 "offers its callers the same"
start
sed -i 's/one(x), do: x/one(x), do: x\n  def two(x), do: x/' lib/helper.ex && commit helper
expect "a function of a module the rules do not name does not count" 0 "offers its callers the same"
start
sed -i 's/def entity/def renamed/' lib/dsl.ex && commit hidden-module
expect "a function of a @moduledoc false module does not count" 0 "offers its callers the same"

# --- changes that do
start
sed -i 's/greet(name)/greet(name, opts \\\\ [])/' lib/acme.ex && commit function
expect "a new arity of a named module" 1 "+ function Acme.greet/2"
start
sed -i 's/default: 1/default: 2/' lib/dsl.ex && commit default
expect "a changed DSL default, in a hidden module" 1 "+ option size default: 2"
start
sed -i 's/name: :widget/name: :gadget/' lib/dsl.ex && commit entity
expect "a renamed DSL entity" 1 "- dsl entity widget"
start
sed -i 's/dry_run: :boolean/dry_run: :boolean, force: :boolean/' lib/mix/tasks/acme.sync.ex && commit switch
expect "a new task switch" 1 "+ switch --force"
start
sed -i 's/{:ok, helper(name)}/{:error, "the name is not one we greet"}/' lib/acme.ex && commit refusal
expect "a new refusal" 1 '+ refusal "the name is not one we greet"'
start
printf 'defmodule Acme.New do\n  @moduledoc "New."\n  @callback go(term) :: :ok\n  def a, do: 1\nend\n' >lib/new.ex && commit module
expect "a new module" 1 "+ module Acme.New"
expect "a new callback" 1 "+ callback Acme.New.go/1"
start
printf 'defmodule Acme.Thing do\n  use Ash.Resource\n  actions do\n    create :open do\n      argument :who, :string\n    end\n  end\nend\n' >lib/thing.ex && commit action
expect "an action's argument" 1 "+ argument who (Acme.Thing create open)"

# --- saying so
echo 'It takes options.' >>usage-rules/dsl.md && commit rules
expect "changed rules, in a sub-rule" 0 "and so did the rules"
start
sed -i 's/greet(name)/greet(name, opts \\\\ [])/' lib/acme.ex
commit $'function\n\nUsage-rules: unchanged, only our own tests pass it'
expect "a reason in the trailer" 0 "only our own tests pass it"
echo x >README && commit later
expect "a later commit that offers nothing new keeps the reason" 0 "only our own tests pass it"
sed -i 's/dry_run: :boolean/dry_run: :boolean, force: :boolean/' lib/mix/tasks/acme.sync.ex && commit switch
expect "an old reason does not cover a later change" 1 "+ switch --force"
start
sed -i 's/greet(name)/greet(name, opts \\\\ [])/' lib/acme.ex
commit $'function\n\nUsage-rules: unchanged, internal'
expect "a one-word reason is not one" 1 "+ function Acme.greet/2"
start
sed -i 's/greet(name)/greet(name, opts \\\\ [])/' lib/acme.ex && commit function
git checkout -q main && git checkout -q -B moved && sed -i 's/dry_run/dry/' lib/mix/tasks/acme.sync.ex && commit elsewhere
git checkout -q case && git merge -q --no-edit moved
out="$("$check" --base moved 2>&1)"
if [[ "$out" == *"Acme.greet/2"* && "$out" != *"--dry"* ]]; then echo "ok   a merged-in base is not this branch's change"; else
  echo "FAIL a merged-in base is not this branch's change: $out"; failures=$((failures + 1)); fi

# --- dead names
start
sed -i 's/Acme.Live/Acme.Gone/; s/acme.sync/acme.pull/' usage-rules.md && commit dead
expect "a dead module" 1 "usage-rules.md:1: Acme.Gone"
expect "a dead task" 1 "mix acme.pull"
expect "names that are allowed" 0 "every module" --allow Acme.Gone --allow "mix acme.pull"
start
rm lib/optional.ex && commit removed
expect "the module went and the rules still name it" 1 "usage-rules.md:1: Acme.Live"

# --- when it cannot check
start
expect "a missing base is an error" 2 "fetch-depth: 0" --base nowhere
echo 'defmodule Acme do' >lib/acme.ex && commit broken
expect "a file that does not parse is an error" 2 "does not parse"
start
git rm -rq usage-rules.md usage-rules && commit none
expect "no rules at all is an error" 2 "no usage-rules.md"

# --- in Actions
start
sed -i 's/greet(name)/greet(name, opts \\\\ [])/' lib/acme.ex && commit function
git update-ref refs/remotes/origin/main main
if out="$(GITHUB_EVENT_NAME=push "$check" 2>&1)" && [[ "$out" == *"checked on the pull request"* ]]; then
  echo "ok   a push run checks the names only"
else
  echo "FAIL a push run: $out"
  failures=$((failures + 1))
fi
out="$(GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main "$check" 2>&1)"
if [ $? = 1 ] && [[ "$out" == *"Acme.greet/2"* ]]; then echo "ok   a pull request run compares with its base branch"; else
  echo "FAIL a pull request run: $out"; failures=$((failures + 1)); fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
