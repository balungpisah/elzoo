# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText.Binding do
  @moduledoc """
  Compile-time `delivery/effect-intent` binding for one text-model provider
  account: `use Elzoo.AiText.Binding, id: ..., provider_account: ...,
  recovery_grace_ms: ...` with optional `reference_only: false | true`
  (default `false`). The failure table is `Elzoo.AiText.Outcome.failures/0`;
  only `credentials_unavailable` and `input_unavailable` are attested no-send.
  No replay, no revision. The provider account (for example
  `"provider:<workspace label>"`) and the `reference_only` profile (`operation`
  `"generate"` vs. `"generate_reference_only"`) enter the binding digest and
  the intent key.
  """
  alias Elzoo.AiText.Outcome

  @required_keys [:id, :provider_account, :recovery_grace_ms]
  @allowed_keys [:id, :provider_account, :recovery_grace_ms, :reference_only]

  defmacro __using__(opts) do
    quote do
      @ai_text_options unquote(opts)
      @before_compile Elzoo.AiText.Binding
    end
  end

  defmacro __before_compile__(env) do
    raw_opts = Module.get_attribute(env.module, :ai_text_options)
    # Keep Map.new/1 semantics for legacy bindings. A profile must be unambiguous.
    pairs = Enum.to_list(raw_opts)
    true = Enum.count(pairs, &match?({:reference_only, _}, &1)) <= 1
    opts = Map.new(pairs)
    true = Enum.all?(@required_keys, &Map.has_key?(opts, &1))
    true = Enum.all?(Map.keys(opts), &(&1 in @allowed_keys))

    reference_only = Map.get(opts, :reference_only, false)
    true = is_boolean(reference_only)
    operation = if reference_only, do: "generate_reference_only", else: "generate"

    descriptor =
      Elzoo.EffectIntent.Binding.compile!(
        adapter: Elzoo.AiText.Adapter,
        id: opts.id,
        provider_account: opts.provider_account,
        operation: operation,
        clock: "unix-ms",
        failures: Outcome.failures(),
        no_send_attestations: Outcome.no_send(),
        recovery_grace_ms: opts.recovery_grace_ms,
        replay: :none
      )

    quote do
      def __effect_intent_binding__, do: unquote(Macro.escape(descriptor))
      def __ai_text_binding__, do: %{reference_only: unquote(reference_only)}
    end
  end

  @doc "Loads the descriptor and checks it is an ai-text binding with the Outcome table."
  def load(module), do: Elzoo.AiText.Prepare.load_binding(module, Elzoo.AiText.Adapter)

  @doc """
  Returns `true` when the loaded descriptor or binding module enables the
  `reference_only` profile (`operation: "generate_reference_only"`), and
  `false` otherwise.
  """
  def reference_only?(%{operation: "generate_reference_only"}), do: true
  def reference_only?(%{operation: "generate"}), do: false

  def reference_only?(module) when is_atom(module) do
    case load(module) do
      {:ok, b} -> reference_only?(b)
      _ -> false
    end
  end

  def reference_only?(_), do: false
end
