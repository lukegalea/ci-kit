defmodule FixtureLib do
  @moduledoc "A tiny library that the reusable workflow's self-test builds and tests."

  @doc "Adds two numbers."
  @spec add(number(), number()) :: number()
  def add(a, b), do: a + b
end
