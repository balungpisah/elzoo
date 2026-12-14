# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RecipeConfig do
  @moduledoc """
  Pure check of tenant settings against a caller-supplied versioned schema
  descriptor. Secret settings are credential references, never values; nothing
  is resolved. Schema compilation and validation are the ready
  `Elzoo.PayloadSchema`. Failures are fixed tags only; see the README.
  """

  @keys ["id", "port", "revision", "schema", "secrets", "version"]
  @max_revision 2_147_483_647
  @reference %{
    "type" => "object",
    "properties" => %{
      "ref" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
      "scope" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
    },
    "additionalProperties" => false
  }

  @doc "Build a checked schema from an exact version 1 descriptor."
  def build(descriptor) do
    with :ok <- bounded(descriptor, :invalid_descriptor),
         :ok <- version(descriptor),
         :ok <- descriptor(descriptor),
         :ok <- settings_schema(descriptor["schema"], descriptor["secrets"]) do
      %{"id" => id, "revision" => revision, "port" => port, "schema" => schema} = descriptor

      case Elzoo.PayloadSchema.build(port, schema) do
        {:ok, checked} ->
          {:ok, {__MODULE__, {id, revision, 1}, port, descriptor["secrets"], checked}}

        {:error, :invalid_port} ->
          {:error, :invalid_descriptor}

        _ ->
          {:error, :invalid_schema}
      end
    end
  end

  @doc "Check settings: bounds, then secret reference shape, then the ready schema check."
  def check({__MODULE__, _identity, port, secrets, checked}, settings) do
    with :ok <- bounded(settings, :invalid_settings),
         :ok <- references(settings, secrets) do
      case Elzoo.PayloadSchema.check(checked, port, settings) do
        :ok -> {:ok, settings}
        {:error, :validation_failed} -> {:error, :validation_failed}
        _ -> {:error, :invalid_settings}
      end
    end
  end

  def check(_, _), do: {:error, :validation_failed}

  defp version(%{"version" => version}) when is_integer(version) and version != 1,
    do: {:error, :unsupported_version}

  defp version(_), do: :ok

  defp descriptor(%{"id" => id, "revision" => revision, "port" => port, "secrets" => secrets} = d)
       when map_size(d) == 6 and is_integer(revision) and revision in 1..@max_revision and
              is_map(port) and is_list(secrets) and length(secrets) <= 64 do
    if Enum.sort(Map.keys(d)) == @keys and d["version"] === 1 and name?(id) and
         port["direction"] == "input" and Enum.all?(secrets, &is_binary/1) and
         length(Enum.uniq(secrets)) == length(secrets),
       do: :ok,
       else: {:error, :invalid_descriptor}
  end

  defp descriptor(_), do: {:error, :invalid_descriptor}

  defp settings_schema(
         %{"type" => "object", "properties" => properties, "additionalProperties" => false} =
           schema,
         secrets
       )
       when is_map(properties) and map_size(properties) <= 64 do
    cond do
      Map.has_key?(schema, "patternProperties") or Map.has_key?(schema, "unevaluatedProperties") or
          not Enum.all?(Map.keys(properties), &name?/1) ->
        {:error, :invalid_schema}

      not Enum.all?(secrets, &Map.has_key?(properties, &1)) ->
        {:error, :invalid_descriptor}

      Enum.all?(secrets, &reference_schema?(properties[&1])) ->
        :ok

      true ->
        {:error, :invalid_schema}
    end
  end

  defp settings_schema(_, _), do: {:error, :invalid_schema}

  defp reference_schema?(%{"required" => required} = schema) when is_list(required) do
    Enum.sort(required) === ["ref", "scope"] and Map.delete(schema, "required") === @reference
  end

  defp reference_schema?(_), do: false

  defp name?(name), do: is_binary(name) and byte_size(name) in 1..128 and String.valid?(name)

  defp references(settings, secrets) when is_map(settings) do
    if Enum.all?(secrets, &(not Map.has_key?(settings, &1) or reference?(settings[&1]))),
      do: :ok,
      else: {:error, :invalid_secret}
  end

  defp references(_, _), do: :ok

  defp reference?(%{"ref" => ref, "scope" => scope} = reference),
    do: map_size(reference) == 2 and identifier?(ref) and identifier?(scope)

  defp reference?(_), do: false

  defp identifier?(value), do: is_binary(value) and byte_size(value) in 1..128

  # Plain JSON data, container depth at most 32 and compact JSON at most 65,536
  # bytes, enforced incrementally before calling Jason.encode/1 so oversized
  # inputs are rejected without allocating unbounded JSON binaries.
  @max_json_bytes 65_536

  defp bounded(value, invalid) do
    with {:ok, _bytes} <- plain(value, 0, 0),
         {:ok, json} <- Jason.encode(value) do
      if byte_size(json) <= @max_json_bytes, do: :ok, else: bound_error(:too_large, invalid)
    else
      {:error, :too_deep} -> bound_error(:too_deep, invalid)
      {:error, :too_large} -> bound_error(:too_large, invalid)
      _ -> {:error, invalid}
    end
  end

  defp bound_error(_, :invalid_descriptor), do: {:error, :invalid_descriptor}
  defp bound_error(reason, _), do: {:error, reason}

  defp plain(value, depth, bytes) when is_map(value) and not is_struct(value) do
    cond do
      depth == 32 ->
        {:error, :too_deep}

      true ->
        with {:ok, bytes} <- add_bytes(bytes, 2 + max(map_size(value) - 1, 0)) do
          Enum.reduce_while(value, {:ok, bytes}, fn {k, v}, {:ok, acc} ->
            with {:ok, acc} <- plain_key(k, acc),
                 {:ok, acc} <- add_bytes(acc, 1),
                 {:ok, acc} <- plain(v, depth + 1, acc) do
              {:cont, {:ok, acc}}
            else
              error -> {:halt, error}
            end
          end)
        end
    end
  end

  defp plain(value, depth, bytes) when is_list(value) do
    if depth == 32 do
      {:error, :too_deep}
    else
      with {:ok, bytes} <- add_bytes(bytes, 2) do
        plain_list(value, depth + 1, bytes, true)
      end
    end
  end

  defp plain(value, _depth, bytes) when is_binary(value) do
    cond do
      byte_size(value) + 2 > @max_json_bytes - bytes ->
        {:error, :too_large}

      not String.valid?(value) ->
        {:error, :invalid}

      true ->
        add_bytes(bytes, byte_size(Jason.encode!(value)))
    end
  end

  defp plain(nil, _depth, bytes), do: add_bytes(bytes, 4)
  defp plain(true, _depth, bytes), do: add_bytes(bytes, 4)
  defp plain(false, _depth, bytes), do: add_bytes(bytes, 5)

  defp plain(value, _depth, bytes) when is_integer(value) do
    if bytes + min_int_bytes(value) > @max_json_bytes,
      do: {:error, :too_large},
      else: add_bytes(bytes, byte_size(Integer.to_string(value)))
  end

  defp plain(value, _depth, bytes) when is_float(value) do
    case Jason.encode(value) do
      {:ok, json} -> add_bytes(bytes, byte_size(json))
      _ -> {:error, :invalid}
    end
  end

  defp plain(_, _, _), do: {:error, :invalid}

  defp min_int_bytes(0), do: 1

  defp min_int_bytes(n) do
    k = byte_size(:binary.encode_unsigned(abs(n)))
    div((k - 1) * 2408, 1000) + 1 + if(n < 0, do: 1, else: 0)
  end

  defp plain_key(k, bytes) when is_binary(k), do: plain(k, 0, bytes)
  defp plain_key(_, _), do: {:error, :invalid}

  defp plain_list([], _depth, bytes, _first?), do: {:ok, bytes}

  defp plain_list([head | tail], depth, bytes, first?) do
    with {:ok, bytes} <- if(first?, do: {:ok, bytes}, else: add_bytes(bytes, 1)),
         {:ok, bytes} <- plain(head, depth, bytes) do
      plain_list(tail, depth, bytes, false)
    end
  end

  defp plain_list(_, _depth, _bytes, _first?), do: {:error, :invalid}

  defp add_bytes(bytes, delta) do
    next = bytes + delta
    if next <= @max_json_bytes, do: {:ok, next}, else: {:error, :too_large}
  end
end
