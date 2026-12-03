# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.McpClient.Snapshot do
  @moduledoc """
  The local, pre-send admission filter over the caller's bounded discovery
  snapshot. It may only narrow admission: a tool absent from the snapshot is
  `unknown_tool`, arguments failing the snapshot input schema are
  `invalid_arguments`. Neither claims anything about the server's current tool
  set or schema.

  The snapshot schema is untrusted server data, so it is built and checked by
  `Elzoo.PayloadSchema.Untrusted` (`core/payload-schema`): local JSON Pointer
  references only, no in-place reference cycle, and a separate worker bounded
  by work and heap, with a wall clock only as a backstop. A schema that the
  checker refuses, or a check that exceeds the budget, is `invalid_arguments`.
  JSV never runs in the caller's process; only the `$id` scan and the
  dialect-keyword walk below do, after `build/1` has bounded the depth. This
  Piece also keeps its own rule that a schema with a `$id` key anywhere is
  refused.

  A schema with no `$schema` is read as 2020-12 (the MCP default). Before
  ELZ-471 this Piece read it as draft-07, so such a schema that uses a keyword
  whose meaning differs between the two (`dependencies`, `additionalItems`,
  array-form `items`, or a `$ref` with an assertion beside it, which draft-07
  ignores) is refused rather than read with a new meaning.
  """

  alias Elzoo.PayloadSchema.Untrusted

  # Keywords beside a `$ref` that assert nothing in either dialect.
  @annotations ~w($ref $schema $comment title description default examples deprecated readOnly writeOnly definitions $defs)
  @schema_maps ~w(properties patternProperties definitions $defs dependentSchemas)
  @schema_lists ~w(allOf anyOf oneOf prefixItems)
  @schema_single ~w(items additionalProperties not if then else contains propertyNames unevaluatedProperties unevaluatedItems)

  def check(%{tools: tools}, tool, arguments) when is_list(tools) do
    case Enum.find(tools, &(is_map(&1) and &1["name"] == tool)) do
      %{"input_schema" => schema} when is_map(schema) -> validate(schema, arguments)
      _ -> {:error, :unknown_tool}
    end
  end

  def check(_, _, _), do: {:error, :unknown_tool}

  defp validate(schema, arguments) do
    with {:ok, checked} <- Untrusted.build(schema),
         false <- has_id?(schema),
         false <- not Map.has_key?(schema, "$schema") and draft07_reading?(schema),
         :ok <- Untrusted.check(checked, arguments) do
      :ok
    else
      _ -> {:error, :invalid_arguments}
    end
  end

  defp has_id?(%{} = map), do: Map.has_key?(map, "$id") or Enum.any?(Map.values(map), &has_id?/1)
  defp has_id?(list) when is_list(list), do: Enum.any?(list, &has_id?/1)
  defp has_id?(_), do: false

  # Runs only after `Untrusted.build/1` accepted the schema, so it is plain
  # JSON of bounded size and depth whose every `$ref` is a local JSON Pointer
  # that resolves to a schema. Walks every subschema that validation can reach:
  # from the root through the listed applicators, and through each `$ref` to
  # its target wherever it lives (for example `#/default/s`). A path is
  # canonical (map keys as strings, list indices as integers, whether reached
  # through an applicator or a `$ref`), and each path is visited at most once,
  # so the walk is linear.
  defp draft07_reading?(root), do: root |> dialect_walk() |> elem(0)

  @doc false
  # For tests: `{draft07_reading, visited node count}`.
  def dialect_walk(root), do: walk([[]], root, MapSet.new())

  defp walk([], _root, seen), do: {false, MapSet.size(seen)}

  defp walk([path | rest], root, seen) do
    if MapSet.member?(seen, path) do
      walk(rest, root, seen)
    else
      seen = MapSet.put(seen, path)

      case at(root, path) do
        %{} = node ->
          if draft07_keyword?(node),
            do: {true, MapSet.size(seen)},
            else: walk(children(node, path, root) ++ rest, root, seen)

        _ ->
          walk(rest, root, seen)
      end
    end
  end

  defp draft07_keyword?(node) do
    Map.has_key?(node, "dependencies") or Map.has_key?(node, "additionalItems") or
      is_list(node["items"]) or
      (Map.has_key?(node, "$ref") and Enum.any?(Map.keys(node), &(&1 not in @annotations)))
  end

  defp children(node, path, root) do
    for(
      key <- @schema_maps,
      is_map(node[key]),
      name <- Map.keys(node[key]),
      do: path ++ [key, name]
    ) ++
      for(
        key <- @schema_lists,
        is_list(node[key]),
        index <- 0..(length(node[key]) - 1)//1,
        do: path ++ [key, index]
      ) ++
      for(key <- @schema_single, Map.has_key?(node, key), do: path ++ [key]) ++
      ref_target(node["$ref"], root)
  end

  # The canonical target path of a local JSON Pointer, decoded as `Untrusted`
  # decodes it (it refused any pointer that JSV would read differently); a
  # segment that indexes a list becomes its integer index.
  defp ref_target("#" <> fragment, root) do
    case fragment do
      "" ->
        [[]]

      "/" <> rest ->
        rest
        |> URI.decode()
        |> String.split("/")
        |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
        |> canonical(root, [])

      _ ->
        []
    end
  end

  defp ref_target(_, _root), do: []

  defp canonical([], _value, acc), do: [Enum.reverse(acc)]

  defp canonical([key | rest], %{} = map, acc),
    do: canonical(rest, Map.get(map, key), [key | acc])

  defp canonical([segment | rest], list, acc) when is_list(list) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 -> canonical(rest, Enum.at(list, index), [index | acc])
      _ -> []
    end
  end

  defp canonical(_, _, _), do: []

  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]) when is_binary(key), do: at(Map.get(map, key), rest)

  defp at(list, [index | rest]) when is_list(list) and is_integer(index),
    do: at(Enum.at(list, index), rest)

  defp at(_, _), do: nil
end
