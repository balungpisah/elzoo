# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Schema do
  @moduledoc """
  JSON Schema compilation and validation through the bounded untrusted checker
  of `core/payload-schema` (`Elzoo.PayloadSchema.Untrusted`: JSV, default
  dialect 2020-12, draft-07 accepted). Only local JSON Pointer references are
  accepted; a schema with a remote reference, an anchor, an in-place reference
  cycle, an unknown `$schema` or over the checker's size or depth bound fails
  to build and the request is refused `:invalid_request`. Building and
  validation run in a worker bounded by work and heap (a wall clock only as a
  backstop); a build or validation over budget is `{:error, :schema_mismatch}`
  (at admission any build failure refuses the request). Validation never casts
  or creates atoms; the caller keeps the original value.
  """

  alias Elzoo.PayloadSchema.Untrusted

  @doc "Compiles a decoded JSON Schema object."
  def build(schema) when is_map(schema) do
    case Untrusted.build(schema) do
      {:ok, checked} -> {:ok, checked}
      # A build over the budget: a refusal at admission (Prepare needs `{:ok, _}`),
      # and a mismatch where a schema that built at admission is rebuilt.
      {:error, :budget_exceeded} -> {:error, :schema_mismatch}
      _ -> {:error, :invalid_request}
    end
  end

  def build(_), do: {:error, :invalid_request}

  @doc "`:ok` when `value` validates against the compiled schema, else `{:error, :schema_mismatch}`."
  def validate(value, checked) do
    case Untrusted.check(checked, value) do
      :ok -> :ok
      _ -> {:error, :schema_mismatch}
    end
  end
end
