# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.JsonBoundary do
  @moduledoc """
  Validates input and translates exceptions around the trusted JSON adapter.

  Jason's implementation is upstream-owned. Cure's `@extern` declaration and
  this boundary make that assumption explicit; neither claims to prove Jason.
  """

  @adapter :"Cure.Elzoo.Adapter"

  @spec encode(term()) :: {:ok, binary()} | {:error, term()}
  def encode(value), do: encode(@adapter, value)

  @spec encode(module(), term()) :: {:ok, binary()} | {:error, term()}
  def encode(adapter, value)
      when is_atom(adapter) and not is_nil(adapter) and not is_boolean(adapter) and
             is_binary(value) do
    if String.valid?(value) do
      try do
        case apply(adapter, :encode, [{:String, String.to_charlist(value)}]) do
          {:String, codepoints} when is_list(codepoints) -> decode_cure_string(codepoints)
          _other -> {:error, :invalid_type}
        end
      rescue
        error -> {:error, {:library, error.__struct__}}
      end
    else
      {:error, :invalid_utf8}
    end
  end

  def encode(_adapter, _value), do: {:error, :invalid_type}

  @doc false
  @spec encode_cure_string!(term()) :: {:String, [non_neg_integer()]}
  def encode_cure_string!({:String, codepoints}) when is_list(codepoints) do
    case decode_cure_string(codepoints) do
      {:ok, binary} ->
        {:String, String.to_charlist(Jason.encode!(binary))}

      {:error, :invalid_utf8} ->
        raise ArgumentError, "invalid UTF-8 codepoints in Cure String"

      {:error, :invalid_type} ->
        raise ArgumentError, "expected Cure String {:String, codepoints}"
    end
  end

  def encode_cure_string!(_other) do
    raise ArgumentError, "expected Cure String {:String, codepoints}"
  end

  defp decode_cure_string(codepoints) do
    if flat_codepoints?(codepoints) do
      case :unicode.characters_to_binary(codepoints) do
        binary when is_binary(binary) -> {:ok, binary}
        _ -> {:error, :invalid_utf8}
      end
    else
      {:error, :invalid_type}
    end
  end

  defp flat_codepoints?([]), do: true
  defp flat_codepoints?([cp | rest]) when is_integer(cp), do: flat_codepoints?(rest)
  defp flat_codepoints?(_), do: false
end
