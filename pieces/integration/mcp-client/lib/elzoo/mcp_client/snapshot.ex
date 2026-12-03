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

  # Runs in the admission caller, only after `Untrusted.build/1` accepted the
  # schema, so it is plain JSON of at most 1,048,576 encoded bytes and 64
  # levels whose every `$ref` is a local JSON Pointer that resolves to a
  # schema. Walks every subschema that validation can reach: from the root
  # through the listed applicators, and through each `$ref` to its target
  # wherever it lives (for example `#/default/s`). Lists are turned into tuples
  # once, so a list item or a pointer segment is reached in constant time; each
  # path (map keys as strings, list indices as integers, whether reached through
  # an applicator or a `$ref`) is visited at most once. The cost is linear in
  # the schema's size plus the length of its pointers.
  defp draft07_reading?(root), do: root |> dialect_walk() |> elem(0)

  @doc false
  # For tests: `{draft07_reading, visited paths, steps}`, where a step is one
  # worklist item taken or one pointer segment followed.
  def dialect_walk(root) do
    tree = indexed(root)
    walk([{[], tree}], tree, MapSet.new(), 0)
  end

  defp walk([], _tree, seen, steps), do: {false, MapSet.size(seen), steps}

  defp walk([{path, node} | rest], tree, seen, steps) do
    steps = steps + 1

    cond do
      MapSet.member?(seen, path) ->
        walk(rest, tree, seen, steps)

      is_map(node) ->
        seen = MapSet.put(seen, path)

        if draft07_keyword?(node) do
          {true, MapSet.size(seen), steps}
        else
          {children, hops} = children(node, path, tree)
          walk(children ++ rest, tree, seen, steps + hops)
        end

      true ->
        walk(rest, tree, MapSet.put(seen, path), steps)
    end
  end

  defp draft07_keyword?(node) do
    Map.has_key?(node, "dependencies") or Map.has_key?(node, "additionalItems") or
      is_tuple(node["items"]) or
      (Map.has_key?(node, "$ref") and Enum.any?(Map.keys(node), &(&1 not in @annotations)))
  end

  defp children(node, path, tree) do
    {target, hops} = ref_target(node["$ref"], tree)

    children =
      for(
        key <- @schema_maps,
        is_map(node[key]),
        {name, child} <- node[key],
        do: {path ++ [key, name], child}
      ) ++
        for(
          key <- @schema_lists,
          is_tuple(node[key]),
          index <- 0..(tuple_size(node[key]) - 1)//1,
          do: {path ++ [key, index], elem(node[key], index)}
        ) ++
        for(key <- @schema_single, Map.has_key?(node, key), do: {path ++ [key], node[key]}) ++
        target

    {children, hops}
  end

  # The target of a local JSON Pointer with its canonical path, decoded as
  # `Untrusted` decodes it (it refused any pointer that JSV would read
  # differently): `{[{path, node}] or [], segments followed}`.
  defp ref_target("#", tree), do: {[{[], tree}], 0}

  defp ref_target("#/" <> rest, tree) do
    rest
    |> URI.decode()
    |> String.split("/")
    |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
    |> follow(tree, [], 0)
  end

  defp ref_target(_, _tree), do: {[], 0}

  defp follow([], node, path, hops), do: {[{Enum.reverse(path), node}], hops}

  defp follow([key | rest], %{} = map, path, hops) do
    case Map.fetch(map, key) do
      {:ok, child} -> follow(rest, child, [key | path], hops + 1)
      :error -> {[], hops + 1}
    end
  end

  defp follow([segment | rest], tuple, path, hops) when is_tuple(tuple) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 and index < tuple_size(tuple) ->
        follow(rest, elem(tuple, index), [index | path], hops + 1)

      _ ->
        {[], hops + 1}
    end
  end

  defp follow(_, _, _, hops), do: {[], hops + 1}

  # The schema with every list turned into a tuple, in one pass.
  defp indexed(%{} = map), do: Map.new(map, fn {key, value} -> {key, indexed(value)} end)
  defp indexed(list) when is_list(list), do: list |> Enum.map(&indexed/1) |> List.to_tuple()
  defp indexed(value), do: value
end
