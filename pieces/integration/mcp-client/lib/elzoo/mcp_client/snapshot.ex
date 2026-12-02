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
  # JSON of bounded size and depth.
  defp draft07_reading?(%{} = schema) do
    Map.has_key?(schema, "dependencies") or Map.has_key?(schema, "additionalItems") or
      is_list(schema["items"]) or
      (Map.has_key?(schema, "$ref") and Enum.any?(Map.keys(schema), &(&1 not in @annotations))) or
      Enum.any?(subschemas(schema), &draft07_reading?/1)
  end

  defp draft07_reading?(_), do: false

  defp subschemas(schema) do
    Enum.flat_map(@schema_maps, &(schema |> Map.get(&1) |> map_values())) ++
      Enum.flat_map(@schema_lists, &(schema |> Map.get(&1) |> list_values())) ++
      Enum.map(@schema_single, &Map.get(schema, &1))
  end

  defp map_values(%{} = map), do: Map.values(map)
  defp map_values(_), do: []
  defp list_values(list) when is_list(list), do: list
  defp list_values(_), do: []
end
