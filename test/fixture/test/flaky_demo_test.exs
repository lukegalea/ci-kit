defmodule FixtureLib.FlakyDemoTest do
  # Exercised by flaky/test/run.sh and the flaky job of ci-kit's own CI. The
  # first two only run when asked for by tag; the third is in
  # test/flaky_tests.tsv, so a plain `mix test` excludes it.
  use ExUnit.Case, async: true

  @tag :flaky_demo_flaky
  test "fails on its first run, passes on the next" do
    marker = Path.join(System.fetch_env!("FLAKY_DEMO_DIR"), "ran")
    first_run? = not File.exists?(marker)
    File.write!(marker, "")
    refute first_run?, "deliberately red on the first run"
  end

  @tag :flaky_demo_failing
  test "always fails" do
    flunk("deliberately red")
  end

  # Shares its name with a test in flaky_demo_leak_test.exs, for the nightly's
  # presence check.
  @tag :flaky_demo_twin
  test "twin name" do
    :ok
  end

  test "quarantined: excluded by the list" do
    flunk("the quarantine list should have excluded this test")
  end
end
