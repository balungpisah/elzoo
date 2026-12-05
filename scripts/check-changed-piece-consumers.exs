# Full hosted PR checks also exercise changed ready Pieces without a fixed
# consumer in their own copied dependency closure, as affected mode does.
[base] = System.argv()
registry = Elzoo.Registry.load!()

paths =
  case Elzoo.CheckSelection.changed_paths(File.cwd!(), base) do
    {:ok, %{paths: paths}} -> paths
    {:error, reason} -> Mix.raise("cannot select changed Piece consumers: #{reason}")
  end

selection = Elzoo.CheckSelection.for_changes(registry, {:ok, paths})
ids = Map.get(selection, :new_piece_consumers, [])
Mix.shell().info("Changed Piece own consumers: #{inspect(ids)}")

if ids != [] do
  args = ["--warnings-as-errors"] ++ Enum.flat_map(ids, & ["--only", "new_piece_consumer:#{&1}"])
  Mix.Task.run("test", args ++ ["test/export_test.exs"])
end
