# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ToolRegistry do
  @moduledoc """
  Pure resolution of a model-proposed tool name to one callable over a caller-supplied
  snapshot of tool listings. Owns the alias, the descriptor version and the resolution;
  lists, dispatches and authorizes nothing. See the bundle README for the snapshot form.
  """
  alias Elzoo.AiText.Request
  alias Elzoo.PayloadSchema
  alias Elzoo.PayloadSchema.Untrusted

  @kinds ~w(pinned_skill host_listing other)
  @callables %{"adapter" => :adapter, "nested" => :nested}
  @source_keys ~w(callable id kind tools)
  @descriptor_keys ~w(annotations description input_schema name trust)
  @max_sources 64
  @max_tools 64
  # Model-facing description length returned by tools/1; raw descriptor descriptions
  # above @max_description_bytes are refused in descriptor_shape?/1 before hashing.
  @max_description 4096
  @max_description_bytes 65_536
  @max_json_depth 64
  @max_json_bytes 1_048_576
  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"

  @doc "Validates the declared sources; `{:ok, snapshot}` or `{:error, reason}`."
  def snapshot(sources) do
    with {:ok, entries} <- index(sources), do: {:ok, {:ToolRegistry, sources, entries, %{}}}
  end

  @doc "Replaces the listing of one declared source and records its removed aliases."
  def refresh({:ToolRegistry, sources, entries, removed}, source_id, descriptors) do
    case Enum.find_index(sources, &(&1["id"] == source_id)) do
      nil ->
        {:error, :unknown_source}

      at ->
        fresh = List.update_at(sources, at, &Map.put(&1, "tools", descriptors))

        with {:ok, fresh_entries} <- index(fresh) do
          gone = aliases(entries, source_id) -- aliases(fresh_entries, source_id)
          {:ok, {:ToolRegistry, fresh, fresh_entries, Map.put(removed, source_id, gone)}}
        end
    end
  end

  @doc "Listed tools in the ai-text tool shape, sorted by alias."
  def tools({:ToolRegistry, _, entries, _}) do
    entries
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, {tool, description}} ->
      %{"name" => name, "description" => description, "input_schema" => tool.input_schema}
    end)
  end

  @doc "Resolves a proposed name to one listed tool, or to an explicit non-resolution."
  def resolve(snapshot, name), do: decide(snapshot, name, false, nil)

  @doc "As `resolve/2`, comparing the version that the caller holds for the name."
  def resolve(snapshot, name, version), do: decide(snapshot, name, true, version)

  @doc """
  Pre-compiles a resolved tool's untrusted `input_schema` once inside the
  bounded `Elzoo.PayloadSchema.Untrusted` worker so a caller checking many
  proposals against the same tool can pass the result to `check/3` without
  storing structs inside durable plain-data state.
  """
  def compile_schema(%{input_schema: schema}) do
    if plain_map?(schema) and allowed_dialect?(schema) and json_bounded?(schema) do
      Untrusted.build(schema)
    else
      {:error, :invalid_schema}
    end
  end

  def compile_schema(_), do: {:error, :invalid_schema}

  @doc """
  The one argument check before dispatch, with the argument Port of the tool:
  the argument bounds of `Elzoo.PayloadSchema.check/3`, then the descriptor
  schema, which is untrusted, through `Elzoo.PayloadSchema.Untrusted` (a
  short-lived worker bounded by reductions and heap, with a wall-clock
  backstop).
  """
  def check(%{alias: name, version: version, input_schema: schema}, arguments) do
    port = port(name, version)

    # The argument bounds of `PayloadSchema.check/3` (JSON representation, depth
    # 32, 65,536 encoded bytes) stay, checked against a schema that accepts any
    # JSON value; then the bounded check against the untrusted schema.
    with {:ok, any} <- PayloadSchema.build(port, %{}),
         :ok <- PayloadSchema.check(any, port, arguments),
         {:ok, checked} <- Untrusted.build(schema),
         :ok <- Untrusted.check(checked, arguments) do
      :ok
    else
      {:error, reason} -> {:error, {:validator_disagreement, reason}}
    end
  end

  @doc "As `check/2`, reusing a compiled schema from `compile_schema/1`."
  def check(%{alias: name, version: version}, {Untrusted, _} = checked, arguments) do
    port = port(name, version)

    with {:ok, any} <- PayloadSchema.build(port, %{}),
         :ok <- PayloadSchema.check(any, port, arguments),
         :ok <- Untrusted.check(checked, arguments) do
      :ok
    else
      {:error, reason} -> {:error, {:validator_disagreement, reason}}
    end
  end

  @doc "Names a local mcp-client argument refusal after `check/2` passed."
  def outcome_note({:refused, :invalid_arguments}), do: :validator_disagreement
  def outcome_note(_outcome), do: :none

  defp decide({:ToolRegistry, _, entries, removed}, name, given, version) do
    listed = Map.get(entries, name)
    owners = for {_, {%{tool: ^name} = tool, _}} <- entries, do: tool.alias

    decision =
      apply(:"Cure.Elzoo.ToolRegistry", :decide, [
        listed != nil,
        given and listed != nil and elem(listed, 0).version != version,
        Enum.any?(removed, fn {_, gone} -> name in gone end),
        length(owners) >= 2
      ])

    case decision do
      :Resolved -> {:resolved, elem(listed, 0)}
      :Changed -> {:changed, elem(listed, 0).version}
      :Removed -> :removed
      :Ambiguous -> {:ambiguous, Enum.sort(owners)}
      :Unknown -> :unknown
    end
  end

  defp aliases(entries, source_id),
    do: for({name, {%{source: ^source_id}, _}} <- entries, do: name) |> Enum.sort()

  # Check source shape and total tool count BEFORE inspecting or compiling any
  # descriptor schema so oversized listings cannot trigger schema-compilation amplification.
  defp index(sources) do
    cond do
      not sources?(sources) ->
        {:error, :invalid_source}

      exceeds_max_tools?(sources, 0) ->
        {:error, :too_many_tools}

      not Enum.all?(sources, &descriptors_shape?(&1["tools"])) ->
        {:error, :invalid_descriptor}

      true ->
        with {:ok, entries} <- build_entries(sources) do
          cond do
            not Enum.all?(sources, fn s -> Enum.all?(s["tools"], &(&1["trust"] == "untrusted")) end) ->
              {:error, :invalid_trust}

            true ->
              index = Map.new(entries, &{elem(&1, 0).alias, &1})

              if map_size(index) == length(entries),
                do: {:ok, index},
                else: {:error, :alias_collision}
          end
        end
    end
  end

  defp sources?(sources), do: sources_ok?(sources, 0, MapSet.new())

  defp sources_ok?([], _count, _seen), do: true
  defp sources_ok?([_ | _], count, _seen) when count >= @max_sources, do: false

  defp sources_ok?([source | rest], count, seen) do
    if plain_map?(source) and Enum.sort(Map.keys(source)) == @source_keys and
         is_binary(source["id"]) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,32}\z/, source["id"]) and
         source["kind"] in @kinds and Map.has_key?(@callables, source["callable"]) and
         not MapSet.member?(seen, source["id"]) and
         bounded_proper?(source["tools"], @max_tools) != :invalid do
      sources_ok?(rest, count + 1, MapSet.put(seen, source["id"]))
    else
      false
    end
  end

  defp sources_ok?(_, _count, _seen), do: false

  defp exceeds_max_tools?([], _count), do: false

  defp exceeds_max_tools?([source | rest], count) do
    case count_tools(source["tools"], count) do
      :exceeded -> true
      next -> exceeds_max_tools?(rest, next)
    end
  end

  defp count_tools([], count), do: count
  defp count_tools([_ | _], count) when count >= @max_tools, do: :exceeded
  defp count_tools([_ | rest], count), do: count_tools(rest, count + 1)

  defp descriptors_shape?(descriptors) do
    Enum.all?(descriptors, &descriptor_shape?/1) and
      length(Enum.uniq_by(descriptors, & &1["name"])) == length(descriptors)
  end

  defp descriptor_shape?(d) do
    plain_map?(d) and Enum.sort(Map.keys(d)) == @descriptor_keys and is_binary(d["name"]) and
      Regex.match?(~r/\A[A-Za-z0-9_.-]{1,128}\z/, d["name"]) and
      (is_nil(d["description"]) or
         (is_binary(d["description"]) and byte_size(d["description"]) <= @max_description_bytes and
            String.valid?(d["description"]))) and
      (is_nil(d["annotations"]) or
         (plain_map?(d["annotations"]) and json_bounded?(d["annotations"]))) and
      plain_map?(d["input_schema"]) and
      allowed_dialect?(d["input_schema"]) and
      json_bounded?(d["input_schema"])
  end

  defp allowed_dialect?(schema) do
    not Map.has_key?(schema, "$schema") or schema["$schema"] == @draft_2020_12
  end

  defp build_entries(sources) do
    Enum.reduce_while(sources, {:ok, []}, fn source, {:ok, acc} ->
      Enum.reduce_while(source["tools"], {:ok, acc}, fn descriptor, {:ok, inner_acc} ->
        case Untrusted.build(descriptor["input_schema"]) do
          {:ok, _compiled} ->
            {:cont, {:ok, [entry(source, descriptor) | inner_acc]}}

          {:error, _reason} ->
            {:halt, {:error, :invalid_descriptor}}
        end
      end)
      |> case do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp entry(source, d) do
    name = alias_of(source["id"], d["name"])
    version = version(d)

    tool = %{
      alias: name,
      source: source["id"],
      source_kind: source["kind"],
      callable: {Map.fetch!(@callables, source["callable"]), source["id"], d["name"]},
      tool: d["name"],
      version: version,
      input_schema: d["input_schema"]
    }

    {tool, description(d["description"], d["name"])}
  end

  defp alias_of(id, name) do
    plain = id <> "_" <> name

    if Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, plain) do
      plain
    else
      kept =
        for <<byte <- binary_part(plain, 0, min(55, byte_size(plain)))>>, into: "", do: safe(byte)

      digest = :crypto.hash(:sha256, id <> <<0>> <> name) |> Base.encode16(case: :lower)
      kept <> "_" <> binary_part(digest, 0, 8)
    end
  end

  defp safe(byte) when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in [?_, ?-],
    do: <<byte>>

  defp safe(_), do: "_"

  defp version(d) do
    :crypto.hash(:sha256, Request.canonical(Map.delete(d, "trust"))) |> Base.encode16(case: :lower)
  end

  defp description(text, name) when text in [nil, ""], do: name
  defp description(text, _) when byte_size(text) <= @max_description, do: text
  # A cut is copied: a sub-binary keeps the full descriptor description alive.
  defp description(text, _), do: :binary.copy(whole(binary_part(text, 0, @max_description)))

  defp whole(prefix) do
    if String.valid?(prefix),
      do: prefix,
      else: whole(binary_part(prefix, 0, byte_size(prefix) - 1))
  end

  defp port(name, version) do
    %{
      "id" => name,
      "direction" => "input",
      "schema_id" => "elzoo.tool-registry.arguments." <> version,
      "schema_version" => 1
    }
  end

  defp plain_map?(value), do: is_map(value) and not is_struct(value)

  defp bounded_proper?([], _n), do: :ok
  defp bounded_proper?([_ | _], 0), do: :over_bound
  defp bounded_proper?([_ | rest], n) when n > 0, do: bounded_proper?(rest, n - 1)
  defp bounded_proper?(_, _), do: :invalid

  # Single-pass JSON structural validation enforcing both depth (<= 64) and
  # approximate encoded-byte budget (<= 1 MiB) before compiling any untrusted schema.
  defp json_bounded?(value) do
    match?({:ok, _}, walk_json(value, 0, @max_json_bytes))
  end

  defp walk_json(_value, depth, _budget) when depth > @max_json_depth, do: :error
  defp walk_json(_value, _depth, budget) when budget < 0, do: :error

  defp walk_json(value, _depth, budget) when is_binary(value) do
    remaining = budget - byte_size(value) - 2
    if remaining >= 0 and String.valid?(value), do: {:ok, remaining}, else: :error
  end

  defp walk_json(value, _depth, budget) when is_nil(value) or is_boolean(value) do
    remaining = budget - 5
    if remaining >= 0, do: {:ok, remaining}, else: :error
  end

  defp walk_json(value, _depth, budget) when is_integer(value) do
    cost = if value == 0, do: 1, else: div(bit_size(:binary.encode_unsigned(abs(value))), 3) + 2
    remaining = budget - cost
    if remaining >= 0, do: {:ok, remaining}, else: :error
  end

  defp walk_json(value, _depth, budget) when is_float(value) do
    remaining = budget - 24
    if remaining >= 0, do: {:ok, remaining}, else: :error
  end

  defp walk_json([], depth, budget) do
    remaining = budget - 2
    if depth < @max_json_depth and remaining >= 0, do: {:ok, remaining}, else: :error
  end

  defp walk_json(list, depth, budget) when is_list(list) do
    if depth >= @max_json_depth,
      do: :error,
      else: walk_json_list(list, depth + 1, budget - 2)
  end

  defp walk_json(value, depth, budget) when is_map(value) and not is_struct(value) do
    next_budget = budget - 2

    if depth >= @max_json_depth or next_budget < 0 do
      :error
    else
      Enum.reduce_while(value, {:ok, next_budget}, fn {key, item}, {:ok, rem_budget} ->
        key_rem = if is_binary(key), do: rem_budget - byte_size(key) - 4, else: -1

        if is_binary(key) and key_rem >= 0 and String.valid?(key) do
          case walk_json(item, depth + 1, key_rem) do
            {:ok, next} -> {:cont, {:ok, next}}
            :error -> {:halt, :error}
          end
        else
          {:halt, :error}
        end
      end)
    end
  end

  defp walk_json(_, _, _), do: :error

  defp walk_json_list([], _depth, budget) when budget >= 0, do: {:ok, budget}
  defp walk_json_list([], _depth, _budget), do: :error
  defp walk_json_list(_list, depth, _budget) when depth > @max_json_depth, do: :error
  defp walk_json_list(_list, _depth, budget) when budget < 0, do: :error

  defp walk_json_list([head | rest], depth, budget) when is_list(rest) do
    case walk_json(head, depth, budget - 1) do
      {:ok, next} -> walk_json_list(rest, depth, next)
      :error -> :error
    end
  end

  defp walk_json_list(_, _, _), do: :error
end
