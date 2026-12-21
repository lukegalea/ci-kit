# Finds, for each flaky test, the other test files that hold a test with the
# same full name. The quarantine excludes a test by name (`{:test, name}`), not
# by file, so such a test would be excluded too.
#
#     elixir collisions.exs <flakes> <files>
#
# <flakes> has one test per line (file, module and test name, tab-separated,
# as failures.exs prints them); <files> lists the test files to read, one per
# line. Prints each flake's line with a fourth column: the other files holding
# that name, comma-separated, or empty when there are none.
#
# It reads the files' code without running it: a name built at compile time
# (interpolated, or made by a macro) is not seen here. The nightly's presence
# check, which runs the suite, still catches those.
[flakes_path, files_path] = System.argv()

lines = fn path ->
  path |> File.read!() |> String.split("\n", trim: true)
end

# The full names of the literal tests in a file: "test <describe> <name>",
# "test <name>" outside a describe, and the same for `property`.
names_in = fn path ->
  collect = fn
    collect, {:describe, _, [desc, [do: body]]}, _describe, acc when is_binary(desc) ->
      collect.(collect, body, desc, acc)

    _collect, {kind, _, [name | _]}, describe, acc
    when kind in [:test, :property] and is_binary(name) ->
      full = Enum.join(Enum.reject([to_string(kind), describe, name], &is_nil/1), " ")
      MapSet.put(acc, full)

    collect, {_, _, args}, describe, acc when is_list(args) ->
      Enum.reduce(args, acc, &collect.(collect, &1, describe, &2))

    collect, list, describe, acc when is_list(list) ->
      Enum.reduce(list, acc, &collect.(collect, &1, describe, &2))

    collect, {a, b}, describe, acc ->
      collect.(collect, b, describe, collect.(collect, a, describe, acc))

    _collect, _other, _describe, acc ->
      acc
  end

  with {:ok, source} <- File.read(path),
       {:ok, ast} <- Code.string_to_quoted(source) do
    collect.(collect, ast, nil, MapSet.new())
  else
    # A file that does not parse does not compile either: it holds no test.
    _ -> MapSet.new()
  end
end

files = lines.(files_path)
index = Map.new(files, &{&1, names_in.(&1)})

for line <- lines.(flakes_path) do
  [file, _module, name | _] = String.split(line, "\t")

  others =
    for {other, names} <- index, other != file, MapSet.member?(names, name), do: other

  IO.puts(line <> "\t" <> (others |> Enum.sort() |> Enum.join(",")))
end
