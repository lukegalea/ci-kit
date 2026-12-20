defmodule FixtureLibTest do
  use ExUnit.Case, async: true

  test "add/2" do
    assert FixtureLib.add(1, 2) == 3
  end

  @tag :postgres
  test "the Postgres service accepts connections" do
    host = System.get_env("PGHOST", "localhost") |> String.to_charlist()
    port = System.get_env("PGPORT", "5432") |> String.to_integer()
    assert {:ok, socket} = :gen_tcp.connect(host, port, [:binary, active: false], 5_000)
    :gen_tcp.close(socket)
  end
end
