# Reads ExUnit failure manifests (the `.mix_test_failures` files `mix test`
# writes and `mix test --failed` reads) and prints the failed tests, one per
# line: file, module and test name, tab-separated, file relative to the
# current directory.
#
# Prints the single word `all` instead when a manifest marks the whole suite
# as failed (the suite did not load) or cannot be read: there is then no list
# of tests to rerun.
#
#     elixir failures.exs _build/test/lib/my_app/.mix/.mix_test_failures ...
clean = fn text -> String.replace(text, ["\t", "\r", "\n"], " ") end

manifests =
  Enum.map(System.argv(), fn path ->
    with {:ok, binary} <- File.read(path),
         {1, %{} = manifest} <- (try do
                                   :erlang.binary_to_term(binary)
                                 rescue
                                   ArgumentError -> :unreadable
                                 end) do
      manifest
    else
      _ -> :all
    end
  end)

if :all in manifests do
  IO.puts("all")
else
  manifests
  |> Enum.flat_map(&Map.to_list/1)
  |> Enum.map(fn {{module, name}, file} ->
    Enum.join(
      [clean.(Path.relative_to_cwd(file)), clean.(inspect(module)), clean.(to_string(name))],
      "\t"
    )
  end)
  |> Enum.sort()
  |> Enum.uniq()
  |> Enum.each(&IO.puts/1)
end
