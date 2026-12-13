# Full hosted PR checks also exercise changed ready Pieces without a fixed
# consumer in their own copied dependency closure, as affected mode does. The
# selection is Git-backed: a Piece whose change is prose only (the README and the
# prose fields of piece.json) keeps its Piece tests but skips this run.
[base] = System.argv()
registry = Elzoo.Registry.load!()

selection =
  case Elzoo.CheckSelection.changed_piece_consumers(registry, base) do
    {:ok, selection} -> selection
    {:error, reason} -> Mix.raise("cannot select changed Piece consumers: #{reason}")
  end

for line <- Elzoo.CheckSelection.prose_only_lines(selection), do: Mix.shell().info(line)
ids = Map.get(selection, :new_piece_consumers, [])
Mix.shell().info("Changed Piece own consumers: #{inspect(ids)}")

if ids != [] do
  args = ["--warnings-as-errors"] ++ Enum.flat_map(ids, &["--only", "new_piece_consumer:#{&1}"])
  Mix.Task.run("test", args ++ ["test/export_test.exs"])
end
