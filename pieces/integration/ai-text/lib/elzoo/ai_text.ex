# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiText do
  @moduledoc """
  The provider-neutral text-model interface: trusted construction
  (`configure/1`), admission of a `core/effect` declaration (`admission/2`,
  which refuses locally decided requests before any intent exists), the
  `delivery/effect-intent` Adapter (`Elzoo.AiText.Adapter`), the Contract
  outcome of a failure tag (`outcome/1`) and the bounded retry decision
  (`Elzoo.AiText.Retry`). The Contract is in the Piece documentation.
  """
  alias Elzoo.AiText.{Binding, Config, Outcome, Prepare, Provider, Request}

  @capability "integration/ai-text"
  @operation "generate"
  @staged_operation "generate_staged"
  @schema_id "elzoo/ai-text-request"
  @max_bigint 9_223_372_036_854_775_807
  @options [
    :binding,
    :tenant,
    :provider,
    :provider_config,
    :credentials,
    :models,
    :max_request_bytes,
    :max_output_tokens,
    :receive_timeout_ms,
    :total_timeout_ms,
    :call_supervisor,
    :sink,
    :artifacts,
    :image_bounds,
    :reference_only,
    :staged_texts,
    :host_scope
  ]
  @default_image_bounds %{max_image_bytes: 5_242_880, max_total_image_bytes: 20_971_520}

  @doc """
  Builds the trusted Config. Options: `binding` (a module using
  `Elzoo.AiText.Binding`), `tenant`, `provider` (a module implementing
  `Elzoo.AiText.Provider`), `provider_config` (the provider's own construction
  term, checked by the provider's `translate/2`), `credentials` (the injected
  credential Need: a zero-arity function returning `{:ok, binary}`), `models`
  (the model allowlist, 1..64 identifiers), `sink` (see `Elzoo.AiText.Sink`),
  optional `max_request_bytes` (1..65,536, default 65,536), `max_output_tokens`
  (cap, 1..1,000,000, default 64,000), `receive_timeout_ms` (1..600,000,
  default 120,000: the provider's inactivity bound of one wait for data),
  `total_timeout_ms` (1..3,600,000, default 600,000: the whole provider call,
  through `runtime/bounded-call`, whose stop begins at this bound; an answer
  or crash that reaches the guard before the work is ended wins, ELZ-507 P4;
  no ordering rule against `receive_timeout_ms`) and `call_supervisor` (see
  below). Fixed for the Config's lifetime; no hot update.

  `call_supervisor` (optional, default `nil`) names where each provider call
  runs, through `runtime/bounded-call`: `nil` (the plain form; no supervisor's
  stop waits for the call), `:owner` (the `Task.Supervisor` at the head of the
  send task's `$ancestors`, else the plain form), a pid, or a name of a
  `Task.Supervisor` (an atom other than `nil`, `true`, `false` and `:owner`,
  `{:global, n}`, `{:via, mod, n}` with `mod` an atom, or `{name, node}` with
  both atoms). With it, each call that runs under that supervisor is a
  temporary child of it, and an orderly stop of that supervisor
  (`Supervisor.stop/1`, its parent's stop or death) returns only after the call
  has ended (ELZ-507 P9); a direct kill of it does not wait. A pid or a name
  whose start does not commit (not a live local `Task.Supervisor`, at
  `max_children`, or a start that did not commit) is followed by the plain form
  with the time left. A remote pid, `{name, node}` for another node, or a name
  that resolves to a pid on another node is used unchecked, and the call,
  credential included, runs there. Any other value is `{:error,
  :configuration}`. The README call path has the details.

  Image input (Contract amendment 2): optional `artifacts`, the artifact read
  Need, a one-arity function given `%{artifact_id, version}` that returns what
  `Elzoo.Artifact.get/4` returns (the host wraps it with its own store and
  caller), and optional `image_bounds`, `%{max_image_bytes: 1..5,242,880,
  max_total_image_bytes: 1..41,943,040}` (default 5,242,880 and 20,971,520).
  Without `artifacts`, a request with image parts is refused
  `:unsupported_feature`.

  Reference-only mode and staged text references: optional `reference_only`
  (boolean, default `false`; must match the compile-time `reference_only`
  setting of `binding`), optional `staged_texts` (a two-arity Need given
  `(%{id: ref_id, tenant: tenant}, host_scope)` returning
  `{:ok, %{id: ^ref_id, raw_bytes: raw, hmac_key: <<_::256>>, source: src}}`;
  required when `reference_only: true`, optional when `reference_only: false`),
  and optional `host_scope` (host-opaque scope term passed to `staged_texts`,
  default `nil`, redacted from `Inspect`). Without `staged_texts`, a request
  with `text_ref` parts is refused `:unsupported_feature`.
  """
  def configure(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         keys = Keyword.keys(opts),
         true <- length(Enum.uniq(keys)) == length(keys) and Enum.all?(keys, &(&1 in @options)),
         {:ok, b} <- Binding.load(opts[:binding]),
         true <- Outcome.verify(),
         true <- Elzoo.AiModel.text?(opts[:tenant], 256),
         provider when is_atom(provider) <- opts[:provider],
         true <- Code.ensure_loaded?(provider) and function_exported?(provider, :capabilities, 0),
         true <- Provider.valid_capabilities?(provider.capabilities()),
         true <- is_function(opts[:credentials], 0) and is_function(opts[:sink], 2),
         models when is_list(models) and length(models) in 1..64 <- opts[:models],
         true <- Enum.all?(models, &Elzoo.AiModel.text?(&1, 256)),
         max when is_integer(max) and max in 1..65_536 <-
           Keyword.get(opts, :max_request_bytes, 65_536),
         out when is_integer(out) and out in 1..1_000_000 <-
           Keyword.get(opts, :max_output_tokens, 64_000),
         timeout when is_integer(timeout) and timeout in 1..600_000 <-
           Keyword.get(opts, :receive_timeout_ms, 120_000),
         total when is_integer(total) and total in 1..3_600_000 <-
           Keyword.get(opts, :total_timeout_ms, 600_000),
         call_supervisor = Keyword.get(opts, :call_supervisor),
         true <- call_supervisor?(call_supervisor),
         true <- opts[:artifacts] == nil or is_function(opts[:artifacts], 1),
         bounds = Keyword.get(opts, :image_bounds, @default_image_bounds),
         true <- image_bounds?(bounds),
         reference_only = Keyword.get(opts, :reference_only, false),
         true <- is_boolean(reference_only),
         true <- Binding.reference_only?(b) == reference_only,
         staged_texts = Keyword.get(opts, :staged_texts),
         true <-
           (reference_only and is_function(staged_texts, 2)) or
             (not reference_only and (staged_texts == nil or is_function(staged_texts, 2))),
         host_scope = Keyword.get(opts, :host_scope) do
      {:ok,
       %Config{
         binding: opts[:binding],
         tenant: opts[:tenant],
         provider: provider,
         provider_config: Keyword.get(opts, :provider_config),
         credentials: opts[:credentials],
         models: models,
         max_request_bytes: max,
         max_output_tokens: out,
         receive_timeout_ms: timeout,
         total_timeout_ms: total,
         call_supervisor: call_supervisor,
         sink: opts[:sink],
         seal_key: :crypto.strong_rand_bytes(32),
         artifacts: opts[:artifacts],
         image_bounds: bounds,
         reference_only: reference_only,
         staged_texts: staged_texts,
         host_scope: host_scope
       }}
    else
      _ -> {:error, :configuration}
    end
  rescue
    _ -> {:error, :configuration}
  end

  def configure(_), do: {:error, :configuration}

  # The values runtime/bounded-call accepts as `supervisor:`, and nil.
  defp call_supervisor?(nil), do: true
  defp call_supervisor?(:owner), do: true
  defp call_supervisor?(pid) when is_pid(pid), do: true
  defp call_supervisor?(name) when is_atom(name), do: name not in [true, false]
  defp call_supervisor?({:global, _}), do: true
  defp call_supervisor?({:via, mod, _}) when is_atom(mod), do: true
  defp call_supervisor?({name, node}) when is_atom(name) and is_atom(node), do: true
  defp call_supervisor?(_), do: false

  defp image_bounds?(%{max_image_bytes: one, max_total_image_bytes: all} = b),
    do:
      map_size(b) == 2 and is_integer(one) and one in 1..5_242_880 and is_integer(all) and
        all in 1..41_943_040

  defp image_bounds?(_), do: false

  @doc """
  Admits a `core/effect` declaration: untrusted classification, capability
  `integration/ai-text`, operation `generate` (use `generate_staged` for requests
  containing staged text), command schema
  `elzoo/ai-text-request` version 1, explicit `idempotency_key` (the logical
  request reference) and `deadline_unix_ms`, payload the request JSON. Returns
  `{:ok, %{key, identity, arguments, deadline}}` for the host to start
  `Elzoo.EffectIntent` with `adapter_context: config`, `{:error, {:refused,
  reason}}` for a locally decided refusal (`:invalid_request`,
  `:unsupported_feature`, `:too_large`, `:input_unavailable`,
  `:inline_text_forbidden`), or `{:error, :declaration}`. It never creates an
  intent, reads the credential or calls the provider's transport; for a request
  with image or `text_ref` parts it calls the respective Need once per part
  (see `check/2`).
  """
  def admission(%Config{} = c, declaration) do
    with {:ok, _} <- Elzoo.Effect.validate(declaration),
         "untrusted" <- declaration["classification"],
         @capability <- declaration["capability_id"],
         op when op in [@operation, @staged_operation] <- declaration["operation"],
         command = declaration["command"],
         @schema_id <- command["schema_id"],
         1 <- command["schema_version"],
         ref when is_binary(ref) <- command["idempotency_key"],
         true <- Elzoo.AiModel.text?(ref, 256),
         deadline when is_integer(deadline) and deadline >= 0 and deadline <= @max_bigint <-
           command["deadline_unix_ms"],
         payload when is_binary(payload) <- command["payload"],
         {:ok, b} <- Binding.load(c.binding),
         true <- Prepare.valid_reference_config?(c, b),
         {:ok, _} <- Elzoo.EffectIntent.Binding.recovery_deadline(deadline, b.recovery_grace_ms) do
      with {:ok, request, canonical} <-
             Request.decode(payload, c.max_request_bytes, reference_only: c.reference_only),
           :ok <- check_operation(op, request),
           {:ok, _wire} <- check(c, request) do
        identity = [c.tenant, b.provider_account, b.id, b.operation, ref]

        {:ok,
         %{
           key: Elzoo.EffectIntent.Model.key(identity),
           identity: identity,
           arguments: canonical,
           deadline: deadline
         }}
      else
        {:error, reason}
        when reason in [
               :invalid_request,
               :unsupported_feature,
               :too_large,
               :input_unavailable,
               :inline_text_forbidden
             ] ->
          {:error, {:refused, reason}}

        _ ->
          {:error, {:refused, :invalid_request}}
      end
    else
      _ -> {:error, :declaration}
    end
  rescue
    _ -> {:error, :declaration}
  end

  def admission(_, _), do: {:error, :declaration}

  # Legacy callers may replay admission to rebuild facts after committing an
  # allow decision. A volatile lookup cannot be replayed that way.
  defp check_operation(op, request) do
    staged? =
      Enum.any?(request.messages, fn message ->
        Enum.any?(Map.get(message, :parts, []), &(&1.type == :text_ref))
      end)

    if staged? == (op == @staged_operation), do: :ok, else: {:error, :unsupported_feature}
  end

  @doc """
  The neutral checks shared by admission and the Adapter: model allowlist,
  output cap, cache-hint tenant equality, declared features and reasoning
  levels, declared and valid provider options, compilable schemas, and
  `reference_only: true` request rules; then the resolution of each image and
  `text_ref` part through the artifact and `staged_texts` Needs; then the
  provider's pure `translate/2`. Returns `{:ok, wire}` or `{:error, reason}`.

  Image resolution (Contract amendment 2) calls the artifact Need once per
  image part, in order, and accepts an answer `{:ok, %{record: record, bytes:
  bytes}}` whose record names the referenced `artifact_id` and `version`, whose
  `size_bytes` equals `byte_size(bytes)` and whose `sha256` equals the
  lowercase hex SHA-256 of `<<hash_format::8, bytes>>`; a record `media_type`
  other than the part's, or an image of zero bytes, is `:invalid_request`
  (decided after the hash); an image over `max_image_bytes`, or images together
  over `max_total_image_bytes`, is `:too_large` (checked before the hash); any
  other failure (an error, a raise, another shape, a mismatch) is
  `:input_unavailable`. The provider then gets each image part as
  `%{type: :image, media_type: m, bytes: bytes}`.

  Staged text resolution calls `staged_texts.(%{id: ref_id, tenant: tenant},
  host_scope)` once per `text_ref` part, in order, checks `byte_size(raw) <=
  min(max_bytes, 4_096)` before computing the keyed HMAC, verifies constant-time
  `HMAC-SHA-256(hmac_key, raw_bytes)` against the part's `hmac_sha256`, checks
  non-empty valid UTF-8, wraps `raw_bytes` through `Elzoo.UntrustedContent`
  (`<= 4,608` rendered bytes), collapses text-only user `parts` into
  `%{role: :user, text: ...}`, and bounds total resolved text bytes to
  `max_request_bytes`.
  """
  def check(%Config{} = c, request), do: Prepare.check(c, request)

  @doc false
  # check/2 with a resolution failure kept apart as {:error, {:resolve, reason}},
  # so that the Adapter reports it as the attested no-send input_unavailable.
  def prepare(%Config{} = c, request), do: Prepare.prepare(c, request)

  @doc "Contract outcome of a failure tag: `{:ok, {:refused | :unknown, reason}}`."
  def outcome(tag), do: Outcome.contract(tag)
end
