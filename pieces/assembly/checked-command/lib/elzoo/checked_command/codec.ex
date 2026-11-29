# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckedCommand.Codec do
  @moduledoc false
  @record_tag :checked_command_record
  @request_tag :checked_command_request
  @mutation_tag :checked_command_mutation
  @marker_tag :checked_command_maintenance
  @checkpoint_tag :checked_command_checkpoint
  @stream_prefix "cc1:"
  @max_request_bytes 65_536
  @max_record_bytes 1_048_576

  @doc "The checkpoint fold version of this Piece (Store key and model tag)."
  def checkpoint_version, do: 2

  def stream(tenant) when is_binary(tenant) do
    encoded = :erlang.term_to_binary({:cc, 1, tenant}, [:deterministic])
    @stream_prefix <> Base.url_encode64(encoded, padding: false)
  end

  def decode_stream(<<@stream_prefix, encoded::binary>> = stream_name)
      when byte_size(stream_name) <= 200 do
    with {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         true <- Base.url_encode64(bytes, padding: false) == encoded,
         {:ok, {:cc, 1, tenant}} <- decode_term(bytes, 256),
         true <- is_binary(tenant) and stream(tenant) == stream_name do
      {:ok, tenant}
    else
      _ -> :error
    end
  end

  def decode_stream(_), do: :error

  @doc "Version 1 canonical request bytes (no issuance)."
  def canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        revision,
        payload,
        facts
      ),
      do:
        canonical_request(
          tenant,
          actor,
          operation_id,
          descriptor,
          resource,
          revision,
          payload,
          facts,
          nil
        )

  @doc "Canonical request bytes: version 1 without issuance, version 2 with it."
  def canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        revision,
        payload,
        facts,
        issued_at_ms
      ) do
    term =
      if issued_at_ms == nil,
        do:
          {@request_tag, 1, tenant, actor, operation_id, descriptor, resource, revision, payload,
           facts},
        else:
          {@request_tag, 2, tenant, actor, operation_id, descriptor, resource, revision, payload,
           facts, issued_at_ms}

    bytes = :erlang.term_to_binary(term, [:deterministic])
    if byte_size(bytes) <= @max_request_bytes, do: {:ok, bytes}, else: {:error, :too_large}
  rescue
    _ -> {:error, :invalid}
  end

  def mutation_binding(canonical, writes, response) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({@mutation_tag, 1, canonical, writes, response}, [:deterministic])
    )
  rescue
    _ -> nil
  end

  @doc "Encode a schema version 2 command record (every new command row)."
  def encode_record(record) when is_map(record) do
    tuple =
      {@record_tag, 2, record.identity, record.descriptor, record.canonical,
       record.canonical_digest, record.resource, record.expected_revision, record.payload,
       record.portable_payload, record.facts, record.prepared, record.mutation_binding,
       record.decision, record.outcome, record.delta, record.approval_events, record.issued_at_ms,
       record.watermark, record.window, record.outbox}

    bytes = :erlang.term_to_binary(tuple, [:deterministic])
    if byte_size(bytes) <= @max_record_bytes, do: {:ok, bytes}, else: {:error, :too_large}
  rescue
    _ -> {:error, :invalid}
  end

  @doc """
  Decode a command record of schema version 1 or 2. Version 1 records read
  with `issued_at_ms`, `watermark`, `window` and `outbox` set to nil.
  """
  def decode_record(bytes) do
    case decode_term(bytes, @max_record_bytes) do
      {:ok,
       {@record_tag, 1, identity, descriptor, canonical, canonical_digest, resource,
        expected_revision, payload, portable_payload, facts, prepared, binding, decision, outcome,
        delta, approval_events}} ->
        {:ok,
         record(
           1,
           [
             identity,
             descriptor,
             canonical,
             canonical_digest,
             resource,
             expected_revision,
             payload,
             portable_payload,
             facts,
             prepared,
             binding,
             decision,
             outcome,
             delta,
             approval_events
           ],
           [nil, nil, nil, nil]
         )}

      {:ok,
       {@record_tag, 2, identity, descriptor, canonical, canonical_digest, resource,
        expected_revision, payload, portable_payload, facts, prepared, binding, decision, outcome,
        delta, approval_events, issued_at_ms, watermark, window, outbox}} ->
        {:ok,
         record(
           2,
           [
             identity,
             descriptor,
             canonical,
             canonical_digest,
             resource,
             expected_revision,
             payload,
             portable_payload,
             facts,
             prepared,
             binding,
             decision,
             outcome,
             delta,
             approval_events
           ],
           [issued_at_ms, watermark, window, outbox]
         )}

      _ ->
        {:error, :invalid}
    end
  end

  defp record(version, common, [issued_at_ms, watermark, window, outbox]) do
    [
      identity,
      descriptor,
      canonical,
      canonical_digest,
      resource,
      expected_revision,
      payload,
      portable_payload,
      facts,
      prepared,
      binding,
      decision,
      outcome,
      delta,
      approval_events
    ] = common

    %{
      version: version,
      identity: identity,
      descriptor: descriptor,
      canonical: canonical,
      canonical_digest: canonical_digest,
      resource: resource,
      expected_revision: expected_revision,
      payload: payload,
      portable_payload: portable_payload,
      facts: facts,
      prepared: prepared,
      mutation_binding: binding,
      decision: decision,
      outcome: outcome,
      delta: delta,
      approval_events: approval_events,
      issued_at_ms: issued_at_ms,
      watermark: watermark,
      window: window,
      outbox: outbox
    }
  end

  @doc "Maintenance marker (row kind `checked_command_maintenance`, version 1)."
  def encode_marker(watermark),
    do: :erlang.term_to_binary({@marker_tag, 1, watermark}, [:deterministic])

  def decode_marker(bytes) do
    case decode_term(bytes, 256) do
      {:ok, {@marker_tag, 1, watermark}} -> {:ok, watermark}
      _ -> {:error, :invalid}
    end
  end

  @doc "Deterministic checkpoint model bytes."
  def encode_model(tenant, removal, watermark, window, resources, receipts, approval) do
    :erlang.term_to_binary(
      {@checkpoint_tag, checkpoint_version(), tenant, removal, watermark, window, resources,
       receipts, approval},
      [:deterministic]
    )
  end

  def decode_model(bytes) do
    version = checkpoint_version()

    case decode_term(bytes, :infinity) do
      {:ok,
       {@checkpoint_tag, ^version, tenant, removal, watermark, window, resources, receipts,
        approval}} ->
        {:ok,
         %{
           tenant: tenant,
           removal: removal,
           watermark: watermark,
           window: window,
           resources: resources,
           receipts: receipts,
           approval: approval
         }}

      _ ->
        {:error, :invalid}
    end
  end

  # Safe decode of one canonical deterministic term: preload persisted atom
  # vocabularies (Approval/Authorization/Cure modules) and intern this Piece's
  # own persisted atoms directly in Codec bytecode, forbid arbitrary new atoms,
  # and require exact deterministic round-trip bytes.
  @vocabulary_modules [
    Elzoo.Approval,
    Elzoo.Approval.State,
    :"Cure.Elzoo.Approval",
    Elzoo.Authorization,
    :"Cure.Elzoo.Authorization",
    Elzoo.PayloadSchema,
    Elzoo.PatternStep,
    Elzoo.CheckedCommand.Values
  ]

  @persisted_atoms [
    :absent,
    :action,
    :allow,
    :allowed,
    :approval_pending,
    :approve,
    :ask,
    :authority_exceeded,
    :authorization,
    :bound_exceeded,
    :canonical,
    :canonical_digest,
    :completed,
    :conflict,
    :control_field,
    :decision,
    :delta,
    :denied,
    :deny,
    :descriptor,
    :digest,
    :domain,
    :domain_failure,
    :escrowed,
    :evidence,
    :evidence_id,
    :expected_revision,
    :expiry,
    :facts,
    :facts_digest,
    :fields,
    :gate,
    :identity,
    :invalid,
    :invalid_input,
    :issued_at,
    :issued_at_ms,
    :item,
    :key,
    :kind,
    :leave,
    :malformed,
    :mutation_binding,
    :no_matching_rule,
    :nonce,
    :none,
    :ok,
    :once,
    :open,
    :origin,
    :outcome,
    :payload,
    :permitted,
    :policy,
    :portable_payload,
    :prepared,
    :read,
    :reason,
    :receipts,
    :refused,
    :released,
    :released_at,
    :removal,
    :remove,
    :request,
    :requested,
    :requirement,
    :resource,
    :resources,
    :response,
    :reviewer,
    :revision,
    :root,
    :rule,
    :rule_id,
    :rules,
    :run,
    :scope,
    :stale_revision,
    :state,
    :status,
    :tenant,
    :verdict,
    :verifier,
    :version,
    :watermark,
    :window,
    :writes
  ]

  @doc false
  def persisted_atoms, do: @persisted_atoms

  defp ensure_vocabularies_loaded do
    _ = persisted_atoms()
    Enum.each(@vocabulary_modules, &Code.ensure_loaded/1)
  end

  defp decode_term(bytes, max)
       when is_binary(bytes) and byte_size(bytes) >= 3 and
              (max == :infinity or byte_size(bytes) <= max) do
    case bytes do
      <<131, tag, _::binary>> when tag in [104, 105] ->
        ensure_vocabularies_loaded()
        term = :erlang.binary_to_term(bytes, [:safe])

        if :erlang.term_to_binary(term, [:deterministic]) == bytes,
          do: {:ok, term},
          else: {:error, :invalid}

      _ ->
        {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  catch
    _, _ -> {:error, :invalid}
  end

  defp decode_term(_, _), do: {:error, :invalid}
end
