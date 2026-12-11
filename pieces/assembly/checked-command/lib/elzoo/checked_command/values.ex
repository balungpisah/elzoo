# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckedCommand.Values do
  @moduledoc false
  # Bounded value checks shared by the ingress of `Elzoo.CheckedCommand` and
  # the replay of `Elzoo.CheckedCommand.Projection`.

  alias Elzoo.Authorization

  @max_i64 9_223_372_036_854_775_807
  @max_identity_bytes 128
  @max_field_bytes 128
  @max_value_depth 16
  @max_value_nodes 4_096
  @max_fields 64
  @max_writes 16
  @max_resource_bytes 65_536
  @remove_field "$checked_command.remove"

  def max_i64, do: @max_i64
  def remove_field, do: @remove_field

  @doc "The exact reserved write that authorizes the removal of `target`."
  def removal_write(target), do: %{target: target, field: @remove_field, value: true}

  def identity(value) when is_binary(value) do
    if String.valid?(value) and byte_size(value) in 1..@max_identity_bytes and
         :binary.match(value, <<0>>) == :nomatch,
       do: {:ok, value},
       else: {:error, :identity}
  end

  def identity(_), do: {:error, :identity}

  def field_name(value) when is_binary(value) do
    if String.valid?(value) and byte_size(value) in 1..@max_field_bytes and
         :binary.match(value, <<0>>) == :nomatch, do: {:ok, value}, else: {:error, :field}
  end

  def field_name(_), do: {:error, :field}

  def valid_code(code) when is_binary(code) and byte_size(code) in 1..64 do
    if Regex.match?(~r/\A[a-z0-9_]+\z/, code), do: :ok, else: {:error, :code}
  end

  def valid_code(_), do: {:error, :code}

  def validate_identity({tenant, actor, operation_id}) do
    with {:ok, tenant} <- identity(tenant),
         {:ok, actor} <- identity(actor),
         {:ok, operation_id} <- identity(operation_id) do
      {:ok, {tenant, actor, operation_id}}
    else
      _ -> {:error, :invalid_identity}
    end
  end

  def validate_identity(_), do: {:error, :invalid_identity}

  def valid_descriptor_identity({id, version, hash}) do
    with {:ok, id} <- identity(id),
         true <- uint?(version, 1, 2_147_483_647),
         true <- is_binary(hash) and byte_size(hash) == 32 do
      {:ok, {id, version, hash}}
    else
      _ -> {:error, :descriptor}
    end
  end

  def valid_descriptor_identity(_), do: {:error, :descriptor}

  def approval_key({owner, action_id, requirement, version, revision}) do
    with {:ok, owner} <- identity(owner),
         {:ok, action_id} <- identity(action_id),
         {:ok, requirement} <- identity(requirement),
         true <- uint?(version, 1, 2_147_483_647),
         true <- uint?(revision, 1, 2_147_483_647) do
      {:ok, {owner, action_id, requirement, version, revision}}
    else
      _ -> {:error, :evidence}
    end
  end

  def approval_key(_), do: {:error, :evidence}

  @doc """
  The opaque, versioned Approval owner (request line run) of one identity.

  Tenant-scoped (`nil` or `"cc1:"`) streams use version 1 `{tenant, actor, operation_id}`.
  Resource-scoped (`"cc2:"`) streams use version 2 `{stream, tenant, actor, operation_id}`
  so one-time approval evidence for one resource shard cannot authorize another resource
  sharing the same operation identity.
  """
  def approval_owner(identity, stream \\ nil)

  def approval_owner({tenant, actor, operation_id}, "cc2:" <> _ = stream) do
    digest =
      :crypto.hash(
        :sha256,
        Elzoo.CheckedCommand.Codec.encode_term(
          {:checked_command_owner, 2, stream, tenant, actor, operation_id}
        )
      )

    "command:" <> Base.encode16(digest, case: :lower)
  end

  def approval_owner({tenant, actor, operation_id}, _stream) do
    digest =
      :crypto.hash(
        :sha256,
        Elzoo.CheckedCommand.Codec.encode_term(
          {:checked_command_owner, 1, tenant, actor, operation_id}
        )
      )

    "command:" <> Base.encode16(digest, case: :lower)
  end

  def exact_keys?(map, required, optional) when is_map(map) and not is_struct(map) do
    keys = Map.keys(map)
    Enum.all?(required, &(&1 in keys)) and Enum.all?(keys, &(&1 in required or &1 in optional))
  end

  def exact_keys?(_, _, _), do: false

  def exact_map_keys?(map, keys) when is_map(map),
    do: MapSet.new(Map.keys(map)) == MapSet.new(keys)

  def exact_map_keys?(_, _), do: false

  def uint?(value, min, max), do: is_integer(value) and value >= min and value <= max

  def bounded_list_length(list, max) when is_list(list) and is_integer(max) and max >= 0,
    do: bounded_list_length(list, 0, max)

  def bounded_list_length(_, _), do: {:error, :bound}

  defp bounded_list_length([], count, _max), do: {:ok, count}

  defp bounded_list_length([_ | tail], count, max) when count < max,
    do: bounded_list_length(tail, count + 1, max)

  defp bounded_list_length(_, _count, _max), do: {:error, :bound}

  def proper_list?([]), do: true
  def proper_list?([_ | rest]), do: proper_list?(rest)
  def proper_list?(_), do: false

  @doc "Bounded Authorization portable value, normalized."
  def portable_value(value) do
    with {:ok, _nodes} <- bounded_value(value, 1, 0),
         {:ok, normalized} <- Authorization.validate_value(value) do
      {:ok, normalized}
    else
      _ -> {:error, :portable}
    end
  rescue
    _ -> {:error, :portable}
  catch
    _, _ -> {:error, :portable}
  end

  @doc "A JSON-shaped request payload converted to its portable value."
  def json_payload(value) do
    with {:ok, _nodes} <- bounded_value(value, 1, 0),
         {:ok, portable} <- json_value(value, 1),
         {:ok, normalized} <- Authorization.validate_value(portable) do
      {:ok, normalized}
    else
      _ -> {:error, :portable}
    end
  rescue
    _ -> {:error, :portable}
  catch
    _, _ -> {:error, :portable}
  end

  defp json_value(_value, depth) when depth > @max_value_depth, do: {:error, :portable}

  defp json_value(value, _depth) when is_nil(value) or is_boolean(value) or is_integer(value),
    do: {:ok, value}

  defp json_value(value, _depth) when is_binary(value),
    do: if(String.valid?(value), do: {:ok, {:text, value}}, else: {:error, :portable})

  defp json_value(value, depth) when is_map(value) and not is_struct(value) do
    pairs = Map.to_list(value)

    if Enum.all?(pairs, fn {key, _} -> is_binary(key) and String.valid?(key) end) do
      Enum.sort_by(pairs, &elem(&1, 0))
      |> Enum.reduce_while({:ok, []}, fn {key, child}, {:ok, acc} ->
        case json_value(child, depth + 1) do
          {:ok, normalized} -> {:cont, {:ok, [{key, normalized} | acc]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, fields} -> {:ok, {:record, Enum.reverse(fields)}}
        error -> error
      end
    else
      {:error, :portable}
    end
  end

  defp json_value(value, depth) when is_list(value) do
    if proper_list?(value) do
      Enum.reduce_while(value, {:ok, []}, fn child, {:ok, acc} ->
        case json_value(child, depth + 1) do
          {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, items} -> {:ok, {:list, Enum.reverse(items)}}
        error -> error
      end
    else
      {:error, :portable}
    end
  end

  defp json_value(_, _), do: {:error, :portable}

  defp bounded_value(_value, depth, _nodes) when depth > @max_value_depth,
    do: {:error, :portable}

  defp bounded_value(_value, _depth, nodes) when nodes >= @max_value_nodes,
    do: {:error, :portable}

  defp bounded_value(value, _depth, nodes)
       when is_nil(value) or is_boolean(value) or is_integer(value) or is_binary(value),
       do: {:ok, nodes + 1}

  defp bounded_value(value, depth, nodes) when is_map(value) and not is_struct(value) do
    if map_size(value) > @max_value_nodes - nodes - 1 do
      {:error, :portable}
    else
      bounded_pairs(Map.to_list(value), depth, nodes + 1)
    end
  end

  defp bounded_value(value, depth, nodes) when is_list(value),
    do: bounded_list(value, depth + 1, nodes + 1)

  defp bounded_value({tag, _value}, _depth, nodes) when tag in [:text, :bytes],
    do: {:ok, nodes + 1}

  defp bounded_value({:list, values}, depth, nodes) when is_list(values),
    do: bounded_list(values, depth + 1, nodes + 1)

  defp bounded_value({:record, pairs}, depth, nodes) when is_list(pairs),
    do: bounded_pairs(pairs, depth, nodes + 1)

  defp bounded_value(_, _, _), do: {:error, :portable}

  defp bounded_list([], _depth, nodes), do: {:ok, nodes}

  defp bounded_list([head | tail], depth, nodes) do
    with {:ok, next} <- bounded_value(head, depth, nodes), do: bounded_list(tail, depth, next)
  end

  defp bounded_list(_, _, _), do: {:error, :portable}

  defp bounded_pairs([], _depth, nodes), do: {:ok, nodes}

  defp bounded_pairs([{key, value} | rest], depth, nodes) do
    with {:ok, next} <- bounded_value(key, depth, nodes),
         {:ok, next} <- bounded_value(value, depth + 1, next),
         do: bounded_pairs(rest, depth, next)
  end

  defp bounded_pairs(_, _, _), do: {:error, :portable}

  @doc """
  Normalize prepared field writes for `resource`. An identity of version 2
  origin may not write the reserved removal field as an ordinary field; one of
  version 1 origin keeps it as an ordinary field.
  """
  def normalize_writes(writes, resource, origin) when is_list(writes) do
    with {:ok, _count} <- bounded_list_length(writes, Authorization.bounds().authority),
         {:ok, normalized} <- Authorization.validate_authority(writes),
         true <- length(normalized) in 1..@max_writes,
         {:ok, canonical} <- Authorization.validate_writes(normalized),
         true <- canonical == normalized,
         true <- Enum.all?(canonical, &match?({:ok, _}, field_name(&1.field))),
         true <- Enum.all?(canonical, &(&1.target == resource)),
         true <- origin == 1 or Enum.all?(canonical, &(&1.field != @remove_field)) do
      {:ok, normalized}
    else
      _ -> {:error, :writes}
    end
  end

  def normalize_writes(_, _, _), do: {:error, :writes}

  @doc "True for the exact prepared removal of `resource` (version 2 origin only)."
  def removal?([write], resource), do: write == removal_write(resource)
  def removal?(_, _), do: false

  def apply_writes(fields, writes) when is_map(fields) and is_list(writes) do
    next = Enum.reduce(writes, fields, fn write, acc -> Map.put(acc, write.field, write.value) end)

    if map_size(next) <= @max_fields and
         Enum.all?(Map.keys(next), &match?({:ok, _}, field_name(&1))) do
      {:ok, next}
    else
      {:error, :capacity}
    end
  end

  def apply_writes(_, _), do: {:error, :invalid_writes}

  @doc "Encoded resource bound: exactly `%{revision: revision, fields: fields}`."
  def resource_size(revision, fields) do
    bytes = Elzoo.CheckedCommand.Codec.encode_term(%{revision: revision, fields: fields})

    if map_size(fields) <= @max_fields and byte_size(bytes) <= @max_resource_bytes,
      do: :ok,
      else: {:error, :capacity}
  rescue
    _ -> {:error, :capacity}
  end

  def digest(term), do: :crypto.hash(:sha256, Elzoo.CheckedCommand.Codec.encode_term(term))
end
