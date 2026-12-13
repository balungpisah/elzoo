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

  def check(%{tools: tools} = snap, tool, arguments)
      when not is_struct(snap) and is_list(tools) and length(tools) >= 0 do
    case Enum.find(tools, &(is_map(&1) and not is_struct(&1) and &1["name"] == tool)) do
      %{"input_schema" => schema} when is_map(schema) and not is_struct(schema) ->
        validate(schema, arguments)

      _ ->
        {:error, :unknown_tool}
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
  # wherever it lives (for example `#/x-defs/s`). One pass first gives every
  # schema object an integer identifier and turns every list into a tuple; the
  # walk then reaches a list item by index in constant time and remembers
  # visited objects by identifier, so each object is visited once and no key is
  # read again for it.
  defp draft07_reading?(root), do: root |> dialect_walk() |> elem(0)

  @doc false
  # For tests: `{draft07_reading, visited objects, steps, membership-key
  # bytes}`. A step is one worklist item taken or one pointer segment followed;
  # the membership-key bytes are the external sizes of the keys handed to
  # `MapSet.member?/2`, one per object taken from the worklist (the same key is
  # then handed to `MapSet.put/2` at most once, and is not counted again).
  def dialect_walk(root) do
    {tree, _next} = indexed(root, 0)
    walk([tree], tree, MapSet.new(), {0, 0})
  end

  defp walk([], _tree, seen, {steps, bytes}), do: {false, MapSet.size(seen), steps, bytes}

  defp walk([{:object, id, map} | rest], tree, seen, {steps, bytes}) do
    counts = {steps + 1, bytes + :erlang.external_size(id)}

    cond do
      MapSet.member?(seen, id) ->
        walk(rest, tree, seen, counts)

      draft07_keyword?(map) ->
        {true, MapSet.size(seen) + 1, elem(counts, 0), elem(counts, 1)}

      true ->
        {children, hops} = children(map, tree)
        {steps, bytes} = counts
        walk(children ++ rest, tree, MapSet.put(seen, id), {steps + hops, bytes})
    end
  end

  defp walk([_ | rest], tree, seen, {steps, bytes}), do: walk(rest, tree, seen, {steps + 1, bytes})

  defp draft07_keyword?(map) do
    Map.has_key?(map, "dependencies") or Map.has_key?(map, "additionalItems") or
      match?({:list, _}, map["items"]) or
      (Map.has_key?(map, "$ref") and Enum.any?(Map.keys(map), &(&1 not in @annotations)))
  end

  defp children(map, tree) do
    {target, hops} = ref_target(map["$ref"], tree)

    children =
      for(
        key <- @schema_maps,
        match?({:object, _, _}, map[key]),
        {_name, child} <- elem(map[key], 2),
        do: child
      ) ++
        for(
          key <- @schema_lists,
          match?({:list, _}, map[key]),
          {:list, items} = map[key],
          index <- 0..(tuple_size(items) - 1)//1,
          do: elem(items, index)
        ) ++
        for(key <- @schema_single, Map.has_key?(map, key), do: map[key]) ++
        target

    {children, hops}
  end

  # The target of a local JSON Pointer, decoded as `Untrusted` decodes it (it
  # refused any pointer that JSV would read differently): `{[node] or [],
  # segments followed}`.
  defp ref_target("#", tree), do: {[tree], 0}

  defp ref_target("#/" <> rest, tree) do
    rest
    |> URI.decode()
    |> String.split("/")
    |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
    |> follow(tree, 0)
  end

  defp ref_target(_, _tree), do: {[], 0}

  defp follow([], node, hops), do: {[node], hops}

  defp follow([key | rest], {:object, _, map}, hops) do
    case Map.fetch(map, key) do
      {:ok, child} -> follow(rest, child, hops + 1)
      :error -> {[], hops + 1}
    end
  end

  defp follow([segment | rest], {:list, items}, hops) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 and index < tuple_size(items) ->
        follow(rest, elem(items, index), hops + 1)

      _ ->
        {[], hops + 1}
    end
  end

  defp follow(_, _, hops), do: {[], hops + 1}

  # One pass: each object becomes `{:object, id, map}` with a fresh integer
  # `id`, each list `{:list, tuple}`; scalars stay as they are.
  defp indexed(%{} = map, next) do
    {pairs, after_children} =
      Enum.map_reduce(map, next + 1, fn {key, value}, n ->
        {value, n} = indexed(value, n)
        {{key, value}, n}
      end)

    {{:object, next, Map.new(pairs)}, after_children}
  end

  defp indexed(list, next) when is_list(list) do
    {items, next} = Enum.map_reduce(list, next, &indexed/2)
    {{:list, List.to_tuple(items)}, next}
  end

  defp indexed(value, next), do: {value, next}
end
