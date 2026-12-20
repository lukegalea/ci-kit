# A project that locks a package with a published advisory (decimal 3.2.0,
# EEF-CVE-2026-137152), so CI can prove dep-audit's two modes on a live audit.
# Nothing compiles or runs it.
defmodule FixtureAdvisory.MixProject do
  use Mix.Project

  def project do
    [app: :fixture_advisory, version: "0.1.0", elixir: "~> 1.18", deps: [{:decimal, "3.2.0"}]]
  end
end
