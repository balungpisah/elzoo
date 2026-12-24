# SPDX-License-Identifier: Apache-2.0
defmodule Mix.Tasks.Elzoo.Take do
  use Mix.Task
  @requirements ["app.config"]
  @shortdoc "Copy selected piece sources and provenance into an existing Mix project"
  def run(args) do
    {options, ids, invalid} =
      OptionParser.parse(args, strict: [to: [:string, :keep], dry_run: :boolean])

    to_values = Keyword.get_values(options, :to)

    cond do
      length(to_values) > 1 ->
        Mix.raise("duplicate --to option; usage: mix elzoo.take ID [ID ...] --to PATH [--dry-run]")

      invalid != [] or ids == [] or to_values == [] ->
        Mix.raise("usage: mix elzoo.take ID [ID ...] --to PATH [--dry-run]")

      true ->
        :ok
    end

    [destination] = to_values
    plan = Elzoo.Registry.load!() |> Elzoo.Export.plan!(ids, destination)
    Mix.shell().info("Pieces: " <> Enum.map_join(plan.pieces, ", ", & &1["id"]))
    Mix.shell().info("Files: #{map_size(plan.files)}; install instructions: #{plan.instructions}")

    if options[:dry_run] do
      Enum.each(Enum.sort(Map.keys(plan.files)), fn path -> Mix.shell().info(path) end)
      Mix.shell().info("Dry run; no files written")
    else
      Elzoo.Export.write!(plan)

      Mix.shell().info(
        "Copied sources to #{plan.destination}. Merge the dependencies and update test/test_helper.exs:\n" <>
          Elzoo.Export.consumer_test_helper()
      )
    end
  rescue
    error in ArgumentError -> Mix.raise(Exception.format(:error, error, __STACKTRACE__))
  end
end
