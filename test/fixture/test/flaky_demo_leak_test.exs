defmodule FixtureLib.FlakyDemoLeakTest do
  # Exercised by flaky/test/run.sh: a test that fails only when the rest of
  # its leg runs too. The async test leaks VM-global state (Application env);
  # ExUnit runs async modules before sync ones, so the sync test below always
  # sees it in the whole leg and never when run alone. Only runs when asked for
  # by tag.
  use ExUnit.Case, async: true

  @tag :flaky_demo_leak
  test "leaks Application env" do
    Application.put_env(:fixture_lib, :leaked, true)
  end

  @tag :flaky_demo_twin
  test "twin name" do
    :ok
  end
end

defmodule FixtureLib.FlakyDemoLeakVictimTest do
  use ExUnit.Case, async: false

  @tag :flaky_demo_leak
  test "fails only after the leak" do
    refute Application.get_env(:fixture_lib, :leaked), "another test leaked Application env"
  end
end
