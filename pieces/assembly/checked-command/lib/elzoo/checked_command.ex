# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckedCommand do
  @moduledoc """
  Caller-held checked commands over one atomic DurableLog Store.

  The host owns identity authentication, serialization of domain callbacks,
  duplicate-JSON-key rejection, the freshness of authority and revocation
  facts, and the trusted clock and issuance time of each command. This module
  never starts a process or performs a remote effect.
  """

  alias Elzoo.CheckedCommand.{Codec, Projection, Values}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Record, Store}
  alias Elzoo.DurableLog.Codec, as: StoreCodec
  alias Elzoo.{Approval, Authorization, PayloadSchema, PatternStep}

  @version 2
  @max_i64 9_223_372_036_854_775_807
  @max_expected_revision @max_i64 - 1
  @max_scope_resources 64
  @max_response_bytes 8_192
  @max_record_bytes 1_048_576
  @min_checkpoint_bytes 2_097_152
  @default_window_ms 86_400_000
  @default_max_skew_ms 60_000
  @default_checkpoint_rows 64
  @max_checkpoint_rows 1_024
  @max_reloads 3
  @read_acks_batch_size 500

  defmodule Handle do
    @moduledoc false
    defstruct [:store, :descriptor]
  end

  @doc """
  Return the canonical DurableLog stream name for `tenant`, or
  `{:error, :invalid_request}` when `tenant` is outside the Piece's identity
  bound (1..128 valid UTF-8 bytes without NUL).
  """
  def stream(tenant) do
    case Values.identity(tenant) do
      {:ok, valid} -> {:ok, Codec.stream(valid)}
      _ -> {:error, :invalid_request}
    end
  end

  @doc """
  Return the canonical DurableLog stream name for `{tenant, resource}` under
  `stream_scope: :resource` (`"cc2:"` + lowercase SHA-256 hex digest), or
  `{:error, :invalid_request}` when either identity is invalid.
  """
  def stream(tenant, resource) do
    with {:ok, valid_tenant} <- Values.identity(tenant),
         {:ok, valid_resource} <- Values.identity(resource) do
      {:ok, Codec.stream(valid_tenant, valid_resource)}
    else
      _ -> {:error, :invalid_request}
    end
  end

  @doc """
  Decode a canonical `"cc1:"` tenant stream name back to `{:ok, tenant}`, or
  `:error` for any malformed, oversized, non-canonical, `"cc2:"`, or
  invalid-tenant stream name.
  """
  def decode_stream(stream_name) do
    with true <- StoreCodec.stream?(stream_name),
         {:ok, tenant} <- Codec.decode_stream(stream_name),
         {:ok, valid} <- Values.identity(tenant),
         true <- Codec.stream(valid) == stream_name do
      {:ok, valid}
    else
      _ -> :error
    end
  end

  @doc """
  Return the DurableLog fold map for `assembly/checked-command` streams.

  Options:
  - `:destinations` — proper list of valid DurableLog outbox destinations (default `[]`).
  """
  def fold(opts \\ []) do
    if not valid_keyword_opts?(opts, [:destinations]) do
      raise ArgumentError, "invalid options for Elzoo.CheckedCommand.fold/1"
    end

    destinations = Keyword.get(opts, :destinations, [])

    if not (Values.proper_list?(destinations) and
              Enum.all?(destinations, &StoreCodec.destination?/1)) do
      raise ArgumentError, "invalid :destinations for Elzoo.CheckedCommand.fold/1"
    end

    %{
      initial: nil,
      kinds: %{
        "checked_command" => :state_bearing,
        "checked_command_maintenance" => :state_bearing
      },
      versions: [1, 2],
      destinations: destinations,
      reduce: fn state, _kind, _version, _payload -> state end
    }
  end

  @doc """
  Return a valid DurableLog limits map meeting `assembly/checked-command`'s
  record and checkpoint bounds (`max_checkpoint_bytes >= 2_097_152`).

  Options:
  - `:max_record_bytes` — `1_048_576..9_223_372_036_854_775_807` (default `1_048_576`)
  - `:max_batch_size` — `1..9_223_372_036_854_775_807` (default `1`)
  - `:max_checkpoint_bytes` — `2_097_152..9_223_372_036_854_775_807` (default `2_097_152`)
  """
  def limits(opts \\ []) do
    if not valid_keyword_opts?(opts, [:max_record_bytes, :max_batch_size, :max_checkpoint_bytes]) do
      raise ArgumentError, "invalid options for Elzoo.CheckedCommand.limits/1"
    end

    max_record_bytes = Keyword.get(opts, :max_record_bytes, @max_record_bytes)
    max_batch_size = Keyword.get(opts, :max_batch_size, 1)
    max_checkpoint_bytes = Keyword.get(opts, :max_checkpoint_bytes, @min_checkpoint_bytes)

    if not Values.uint?(max_record_bytes, @max_record_bytes, @max_i64) do
      raise ArgumentError, "invalid :max_record_bytes for Elzoo.CheckedCommand.limits/1"
    end

    if not Values.uint?(max_batch_size, 1, @max_i64) do
      raise ArgumentError, "invalid :max_batch_size for Elzoo.CheckedCommand.limits/1"
    end

    if not Values.uint?(max_checkpoint_bytes, @min_checkpoint_bytes, @max_i64) do
      raise ArgumentError, "invalid :max_checkpoint_bytes for Elzoo.CheckedCommand.limits/1"
    end

    %{
      max_record_bytes: max_record_bytes,
      max_batch_size: max_batch_size,
      max_checkpoint_bytes: max_checkpoint_bytes
    }
  end

  defp valid_keyword_opts?(opts, allowed) do
    is_list(opts) and Keyword.keyword?(opts) and
      opts |> Keyword.keys() |> Enum.all?(&(&1 in allowed)) and
      length(Enum.uniq(Keyword.keys(opts))) == length(opts)
  end

  @doc "Build a validated immutable handle over a caller-owned atomic Store."
  def new(store, descriptor) do
    with :ok <- validate_store(store),
         :ok <- validate_descriptor(descriptor),
         %{append_visibility: :atomic} <- Store.read(store, :capabilities, []) do
      {:ok, %Handle{store: store, descriptor: descriptor}}
    else
      _ -> {:error, :invalid_descriptor}
    end
  rescue
    _ -> {:error, :invalid_descriptor}
  catch
    _, _ -> {:error, :invalid_descriptor}
  end

  @doc "Execute one checked command or return its retained identity result."
  def execute(handle, context, request) do
    with {:ok, handle} <- validate_handle_local(handle),
         {:ok, context} <- validate_context(context, handle.descriptor, :execute),
         {:ok, request} <- validate_request(request),
         {:ok, portable_payload} <- Values.json_payload(request.payload),
         :ok <- schema_check(handle.descriptor, request.payload),
         {:ok, pattern} <- gate_frame(handle.descriptor, request),
         {:ok, canonical} <-
           canonical_execute(
             handle.descriptor,
             context,
             request,
             portable_payload
           ) do
      command = %{
        context: context,
        request: request,
        stream: resolve_stream(handle.descriptor, context.tenant, request.resource),
        portable_payload: portable_payload,
        pattern: pattern,
        canonical: canonical
      }

      execute_attempt(handle, command, 0, false)
    else
      {:error, :context} ->
        {:unavailable, :context}

      {:error, {:schema, reason}} ->
        {:refused, {:schema, reason}}

      _ ->
        {:refused, :invalid_request}
    end
  rescue
    _ -> {:refused, :invalid_request}
  catch
    _, _ -> {:refused, :invalid_request}
  end

  @doc "Release one retained ASK on a `:tenant`-scoped handle using fresh command-purpose evidence."
  def release(handle, context, identity, envelope) do
    with {:ok, handle} <- validate_handle_local(handle),
         :tenant <- stream_scope(handle.descriptor),
         {:ok, context} <- validate_context(context, handle.descriptor, :release),
         {:ok, identity} <- Values.validate_identity(identity),
         true <- elem(identity, 0) == context.tenant and elem(identity, 1) == context.actor,
         {:ok, evidence} <-
           validate_evidence_envelope(
             envelope,
             context.tenant,
             handle.descriptor.approval.verifiers
           ),
         true <-
           elem(evidence.request, 0) == Values.approval_owner(identity) and
             elem(evidence.request, 1) == elem(identity, 2) do
      command = %{
        context: context,
        stream: Codec.stream(context.tenant),
        identity: identity,
        evidence: evidence
      }

      release_attempt(handle, command, 0, false)
    else
      {:error, :context} -> {:unavailable, :context}
      _ -> {:release_refused, :invalid_request}
    end
  rescue
    _ -> {:release_refused, :invalid_request}
  catch
    _, _ -> {:release_refused, :invalid_request}
  end

  @doc "Release one retained ASK on a `:resource`-scoped handle using fresh command-purpose evidence."
  def release(handle, context, resource_id, identity, envelope) do
    with {:ok, handle} <- validate_handle_local(handle),
         :resource <- stream_scope(handle.descriptor),
         {:ok, resource_id} <- Values.identity(resource_id),
         {:ok, context} <- validate_context(context, handle.descriptor, :release),
         {:ok, identity} <- Values.validate_identity(identity),
         true <- elem(identity, 0) == context.tenant and elem(identity, 1) == context.actor,
         {:ok, evidence} <-
           validate_evidence_envelope(
             envelope,
             context.tenant,
             handle.descriptor.approval.verifiers
           ),
         stream = Codec.stream(context.tenant, resource_id),
         true <-
           elem(evidence.request, 0) == Values.approval_owner(identity, stream) and
             elem(evidence.request, 1) == elem(identity, 2) do
      command = %{
        context: context,
        stream: stream,
        identity: identity,
        evidence: evidence
      }

      release_attempt(handle, command, 0, false)
    else
      {:error, :context} -> {:unavailable, :context}
      _ -> {:release_refused, :invalid_request}
    end
  rescue
    _ -> {:release_refused, :invalid_request}
  catch
    _, _ -> {:release_refused, :invalid_request}
  end

  @doc "Return a retained terminal or pending result within the exact identity scope on a `:tenant`-scoped handle."
  def result(handle, scope, identity) do
    with {:ok, scope} <- validate_result_scope(scope),
         {:ok, identity} <- Values.validate_identity(identity),
         {:ok, handle} <- validate_handle_local(handle),
         :tenant <- stream_scope(handle.descriptor) do
      do_result(handle, scope, Codec.stream(scope.tenant), identity)
    else
      _ -> {:refused, :invalid_request}
    end
  rescue
    _ -> {:unknown, :storage}
  catch
    _, _ -> {:unknown, :storage}
  end

  @doc "Return a retained terminal or pending result within the exact identity scope on a `:resource`-scoped handle."
  def result(handle, scope, resource_id, identity) do
    with {:ok, scope} <- validate_result_scope(scope),
         {:ok, resource_id} <- Values.identity(resource_id),
         {:ok, identity} <- Values.validate_identity(identity),
         {:ok, handle} <- validate_handle_local(handle),
         :resource <- stream_scope(handle.descriptor) do
      do_result(handle, scope, Codec.stream(scope.tenant, resource_id), identity)
    else
      _ -> {:refused, :invalid_request}
    end
  rescue
    _ -> {:unknown, :storage}
  catch
    _, _ -> {:unknown, :storage}
  end

  defp do_result(handle, scope, stream, identity) do
    if elem(identity, 0) == scope.tenant and elem(identity, 1) == scope.actor do
      case load(handle.store, scope.tenant, stream, 0) do
        {:ok, projection} ->
          case Map.get(projection.receipts, identity) do
            nil -> {:unknown, :not_observed}
            receipt -> receipt.outcome
          end

        {:error, reason} ->
          history_error(reason)
      end
    else
      :not_found
    end
  end

  @doc "Read one host-authorized resource snapshot."
  def resource(handle, scope, resource_id) do
    with {:ok, scope} <- validate_resource_scope(scope),
         {:ok, resource_id} <- Values.identity(resource_id),
         true <- resource_id in scope.resources,
         {:ok, handle} <- validate_handle_local(handle) do
      stream = resolve_stream(handle.descriptor, scope.tenant, resource_id)

      case load(handle.store, scope.tenant, stream, 0) do
        {:ok, projection} ->
          value = Projection.resource_view(projection, resource_id)

          {:ok,
           %{
             tenant: scope.tenant,
             resource: resource_id,
             revision: value.revision,
             fields: value.fields
           }}

        {:error, reason} ->
          history_error(reason)
      end
    else
      false -> :not_found
      _ -> {:refused, :invalid_request}
    end
  rescue
    _ -> {:unknown, :storage}
  catch
    _, _ -> {:unknown, :storage}
  end

  @doc """
  Run one maintenance cycle for `tenant` (on a `:tenant`-scoped handle) at the
  trusted time `now` (Unix ms): evict expired receipts, write and confirm a
  checkpoint, and retain the rows it covers.
  """
  def maintain(handle, tenant, now) do
    with {:ok, handle} <- validate_handle_local(handle),
         :tenant <- stream_scope(handle.descriptor),
         {:ok, tenant} <- Values.identity(tenant),
         true <- Values.uint?(now, 0, @max_i64) do
      cycle(handle, tenant, Codec.stream(tenant), now)
    else
      _ -> {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :storage}
  catch
    _, _ -> {:error, :storage}
  end

  @doc """
  Run one maintenance cycle for `{tenant, resource}` (on a `:resource`-scoped
  handle) at the trusted time `now` (Unix ms): evict expired receipts, write
  and confirm a checkpoint, and retain the rows it covers.
  """
  def maintain(handle, tenant, resource_id, now) do
    with {:ok, handle} <- validate_handle_local(handle),
         :resource <- stream_scope(handle.descriptor),
         {:ok, tenant} <- Values.identity(tenant),
         {:ok, resource_id} <- Values.identity(resource_id),
         true <- Values.uint?(now, 0, @max_i64) do
      cycle(handle, tenant, Codec.stream(tenant, resource_id), now)
    else
      _ -> {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :storage}
  catch
    _, _ -> {:error, :storage}
  end

  defp stream_scope(descriptor), do: Map.get(descriptor, :stream_scope, :tenant)

  defp resolve_stream(descriptor, tenant, resource_id) do
    case stream_scope(descriptor) do
      :tenant -> Codec.stream(tenant)
      :resource -> Codec.stream(tenant, resource_id)
    end
  end

  # ------------------------------------------------------------------ execute

  defp canonical_execute(descriptor, context, request, portable_payload) do
    case canonical_request(descriptor, context, request, portable_payload, request.issued_at_ms) do
      {:ok, canonical} ->
        {:ok, canonical}

      {:error, :too_large} ->
        case canonical_request(descriptor, context, request, portable_payload, nil) do
          {:ok, v1_canonical} -> {:ok, {:v1_only, v1_canonical}}
          error -> error
        end

      error ->
        error
    end
  end

  defp execute_attempt(handle, command, reloads, compacted) do
    context = command.context

    case Projection.load(handle.store, context.tenant, command.stream) do
      {:ok, projection} ->
        case clock_checks(handle.descriptor, projection, context.now) do
          :ok ->
            identity = {context.tenant, context.actor, command.request.operation_id}

            case {Map.get(projection.receipts, identity), command.canonical} do
              {nil, canonical} when is_binary(canonical) ->
                execute_new(handle, command, projection, reloads, compacted)

              {nil, {:v1_only, _}} ->
                {:refused, :invalid_request}

              {%{origin: 2}, {:v1_only, _}} ->
                {:refused, :invalid_request}

              {receipt, _} ->
                if retry_of?(receipt, handle, command),
                  do: receipt.outcome,
                  else: {:conflict, :identity}
            end

          {:error, reason} ->
            {:refused, reason}
        end

      {:error, :changed} when reloads < @max_reloads ->
        execute_attempt(handle, command, reloads + 1, compacted)

      {:error, reason} ->
        history_error(reason)
    end
  end

  # A retry is compared with the canonical bytes of the identity's origin: a
  # receipt first written by a version 1 row has no issuance in its identity.
  defp retry_of?(%{origin: 2} = receipt, _handle, command) when is_binary(command.canonical),
    do: :crypto.hash(:sha256, command.canonical) == receipt.canonical_digest

  defp retry_of?(%{origin: 1} = receipt, _handle, %{canonical: {:v1_only, v1_canonical}}),
    do: :crypto.hash(:sha256, v1_canonical) == receipt.canonical_digest

  defp retry_of?(%{origin: 1} = receipt, handle, command) do
    case canonical_request(
           handle.descriptor,
           command.context,
           command.request,
           command.portable_payload,
           nil
         ) do
      {:ok, canonical} -> :crypto.hash(:sha256, canonical) == receipt.canonical_digest
      _ -> false
    end
  end

  defp retry_of?(_, _, _), do: false

  defp execute_new(handle, command, projection, reloads, compacted) do
    {window_ms, max_skew_ms} = window(handle.descriptor)
    effective = max(command.context.now, projection.watermark)
    issued = command.request.issued_at_ms

    again = fn next_reloads, next_compacted ->
      execute_attempt(handle, command, next_reloads, next_compacted)
    end

    cond do
      issued > effective + max_skew_ms ->
        {:refused, :issued_in_future}

      issued <= effective - window_ms ->
        {:refused, :expired}

      true ->
        case decide(handle, command, projection, effective) do
          {:record, record} ->
            admit(handle, command.context, record, projection, :execute, again, reloads, compacted)

          :no_room ->
            no_room(handle, command.context, projection, again, compacted, :execute)

          outcome ->
            outcome
        end
    end
  end

  defp decide(handle, command, projection, effective) do
    %{context: context, request: request} = command

    case gate(handle.descriptor, command.pattern, context) do
      {:deny, code} ->
        command_record(handle, command, effective, nil, {:denied, {:gate, code}}, :none, [], :none)

      :allow ->
        snapshot = snapshot(context.tenant, request.resource, projection)

        if snapshot.revision != request.expected_revision do
          command_record(
            handle,
            command,
            effective,
            nil,
            {:conflict, :stale_revision},
            :none,
            [],
            :none
          )
        else
          prepare_and_decide(handle, command, projection, effective, snapshot)
        end
    end
  end

  defp prepare_and_decide(handle, command, projection, effective, snapshot) do
    %{context: context, request: request} = command

    record = fn prepared, outcome, delta, events, decision ->
      command_record(handle, command, effective, prepared, outcome, delta, events, decision)
    end

    case prepare(handle.descriptor, context, request, snapshot, 2) do
      {:refused, code} ->
        record.(nil, {:conflict, {:domain, code}}, :none, [], :none)

      :domain_failure ->
        record.(nil, {:refused, :domain_failure}, :none, [], :none)

      {:ok, writes, response} ->
        proposal = proposal(context, handle.descriptor, request, command.portable_payload, writes)

        case Authorization.decide(context.policy, proposal, context.authority) do
          {:ok, %{verdict: :allow, permitted: ^writes} = decision} ->
            case mutation(projection, request.resource, snapshot, writes, response, 2) do
              {:ok, outcome, delta} -> record.({writes, response}, outcome, delta, [], decision)
              {:error, :capacity} -> {:refused, :capacity}
            end

          {:ok, %{verdict: :allow}} ->
            record.(nil, {:refused, :domain_failure}, :none, [], :none)

          {:ok, %{verdict: :deny, reason: reason} = decision} ->
            record.({writes, response}, {:denied, {:authorization, reason}}, :none, [], decision)

          {:ok, %{verdict: :ask, requirement: %{scope: :once} = requirement} = decision} ->
            owner =
              Values.approval_owner(
                {context.tenant, context.actor, request.operation_id},
                projection.stream
              )

            case Approval.request(projection.approval, owner, decision) do
              {:ok, _state, %{key: key}, event} when not is_nil(event) ->
                expected_key =
                  {owner, request.operation_id, requirement.name, requirement.version, 1}

                case Values.approval_key(key) do
                  {:ok, ^expected_key} ->
                    pending = {:approval_pending, %{key: key, requirement: requirement}}
                    record.({writes, response}, pending, :none, [event], decision)

                  _ ->
                    {:unavailable, :context}
                end

              {:error, {:invalid_input, {:bound_exceeded, :state}}} ->
                :no_room

              _ ->
                {:refused, :unsupported_approval_scope}
            end

          {:ok, %{verdict: :ask}} ->
            {:refused, :unsupported_approval_scope}

          {:error, {:unavailable_context, _}} ->
            {:unavailable, :context}

          _ ->
            record.(nil, {:refused, :domain_failure}, :none, [], :none)
        end
    end
  end

  # A removal leaves the projection and moves L to the sequence of its own row;
  # a write adds one to the resource revision.
  defp mutation(projection, resource, snapshot, writes, response, origin) do
    if origin == 2 and Values.removal?(writes, resource) do
      absent = projection.revision + 1

      {:ok, {:completed, %{revision: absent, response: response}},
       {:remove, resource, snapshot.revision, absent}}
    else
      next_revision = snapshot.revision + 1

      with {:ok, fields} <- Values.apply_writes(snapshot.fields, writes),
           :ok <- Values.resource_size(next_revision, fields) do
        {:ok, {:completed, %{revision: next_revision, response: response}},
         {resource, snapshot.revision, next_revision, writes}}
      else
        _ -> {:error, :capacity}
      end
    end
  end

  defp command_record(handle, command, effective, prepared, outcome, delta, events, decision) do
    %{context: context, request: request} = command
    descriptor = handle.descriptor

    binding =
      if prepared,
        do: Codec.mutation_binding(command.canonical, elem(prepared, 0), elem(prepared, 1))

    {:record,
     %{
       identity: {context.tenant, context.actor, request.operation_id},
       descriptor: descriptor_identity(descriptor),
       canonical: command.canonical,
       canonical_digest: :crypto.hash(:sha256, command.canonical),
       resource: request.resource,
       expected_revision: request.expected_revision,
       payload: request.payload,
       portable_payload: command.portable_payload,
       facts: context.facts,
       prepared: prepared || :none,
       mutation_binding: binding,
       decision: decision,
       outcome: outcome,
       delta: delta,
       approval_events: events,
       issued_at_ms: request.issued_at_ms,
       watermark: effective,
       window: window(descriptor),
       outbox: outbox_destination(descriptor, delta)
     }}
  end

  # ------------------------------------------------------------------ release

  defp release_attempt(handle, command, reloads, compacted) do
    context = command.context

    case Projection.load(handle.store, context.tenant, command.stream) do
      {:ok, projection} ->
        case clock_checks(handle.descriptor, projection, context.now) do
          :ok ->
            release_receipt(handle, command, projection, reloads, compacted)

          {:error, reason} ->
            {:release_refused, reason}
        end

      {:error, :changed} when reloads < @max_reloads ->
        release_attempt(handle, command, reloads + 1, compacted)

      {:error, reason} ->
        history_error(reason)
    end
  end

  defp release_receipt(handle, command, projection, reloads, compacted) do
    context = command.context

    case Map.get(projection.receipts, command.identity) do
      nil ->
        :not_found

      %{outcome: {:approval_pending, _}} = receipt ->
        effective = max(context.now, projection.watermark)

        again = fn next_reloads, next_compacted ->
          release_attempt(handle, command, next_reloads, next_compacted)
        end

        case release_pending(handle, command, receipt, projection, effective) do
          {:record, record} ->
            admit(handle, context, record, projection, :release, again, reloads, compacted)

          :no_room ->
            no_room(handle, context, projection, again, compacted, :release)

          outcome ->
            outcome
        end

      receipt ->
        if receipt.descriptor == descriptor_identity(handle.descriptor) and
             receipt.facts_digest == Values.digest(context.facts),
           do: receipt.outcome,
           else: {:release_refused, :binding_mismatch}
    end
  end

  defp release_pending(handle, command, receipt, projection, effective) do
    context = command.context

    request = %{
      operation_id: elem(command.identity, 2),
      resource: receipt.resource,
      expected_revision: receipt.expected_revision,
      payload: receipt.payload
    }

    with {:ok, portable_payload} <- Values.json_payload(request.payload),
         true <- portable_payload == receipt.portable_payload,
         {:ok, canonical} <-
           canonical_request(
             handle.descriptor,
             context,
             request,
             portable_payload,
             receipt.issued_at_ms
           ),
         true <- canonical == receipt.canonical,
         :ok <- schema_check(handle.descriptor, request.payload),
         {:ok, pattern} <- gate_frame(handle.descriptor, request) do
      case gate(handle.descriptor, pattern, context) do
        {:deny, code} ->
          {:release_refused, {:gate, code}}

        :allow ->
          snapshot = snapshot(context.tenant, receipt.resource, projection)

          if snapshot.revision != receipt.expected_revision do
            release_record(handle, receipt, effective, {:conflict, :stale_revision}, :none, [])
          else
            release_reprepared(
              handle,
              command,
              request,
              portable_payload,
              receipt,
              projection,
              snapshot,
              effective
            )
          end
      end
    else
      false -> {:release_refused, :binding_mismatch}
      {:error, {:schema, reason}} -> {:release_refused, {:schema, reason}}
      _ -> {:release_refused, :invalid_request}
    end
  end

  defp release_reprepared(
         handle,
         command,
         request,
         portable_payload,
         receipt,
         projection,
         snapshot,
         effective
       ) do
    case prepare(handle.descriptor, command.context, request, snapshot, receipt.origin) do
      {:ok, writes, response} when receipt.prepared == {writes, response} ->
        release_approval(
          handle,
          command,
          {request, portable_payload},
          receipt,
          projection,
          snapshot,
          {writes, response},
          effective
        )

      {:ok, _writes, _response} ->
        {:release_refused, :binding_mismatch}

      {:refused, code} ->
        {:release_refused, {:domain, code}}

      :domain_failure ->
        {:release_refused, :domain_failure}
    end
  end

  defp release_approval(
         handle,
         command,
         {request, portable_payload},
         receipt,
         projection,
         snapshot,
         {writes, response},
         effective
       ) do
    context = command.context
    proposal = proposal(context, handle.descriptor, request, portable_payload, writes)
    owner = Values.approval_owner(command.identity, projection.stream)
    {:approval_pending, %{key: key}} = receipt.outcome

    approval_context = %{
      now: effective,
      max_age: handle.descriptor.approval.max_age,
      verifiers: handle.descriptor.approval.verifiers,
      run: %{id: owner, root: owner, ancestry: []},
      policy: context.policy,
      proposal: proposal,
      authority: context.authority,
      approver: context.approver
    }

    case apply_revocations(projection.approval, context.revoked) do
      {:ok, state} ->
        case Approval.release(state, key, command.evidence, approval_context) do
          {:released, _next, ^writes, event} when not is_nil(event) ->
            case mutation(projection, request.resource, snapshot, writes, response, receipt.origin) do
              {:ok, outcome, delta} ->
                release_record(handle, receipt, effective, outcome, delta, [event])

              {:error, :capacity} ->
                {:release_refused, :capacity}
            end

          {:released, _next, _other_writes, _event} ->
            {:release_refused, :binding_mismatch}

          {:error, {:invalid_input, {:bound_exceeded, :state}}, _state} ->
            :no_room

          _ ->
            {:release_refused, :evidence}
        end

      :no_room ->
        :no_room

      _ ->
        {:release_refused, :evidence}
    end
  end

  defp release_record(handle, receipt, effective, outcome, delta, events) do
    {:record,
     %{
       identity: receipt.identity,
       descriptor: receipt.descriptor,
       canonical: receipt.canonical,
       canonical_digest: receipt.canonical_digest,
       resource: receipt.resource,
       expected_revision: receipt.expected_revision,
       payload: receipt.payload,
       portable_payload: receipt.portable_payload,
       facts: receipt.facts,
       prepared: receipt.prepared,
       mutation_binding: receipt.mutation_binding,
       decision: receipt.decision,
       outcome: outcome,
       delta: delta,
       approval_events: events,
       issued_at_ms: receipt.issued_at_ms,
       watermark: effective,
       window: window(handle.descriptor),
       outbox: outbox_destination(handle.descriptor, delta)
     }}
  end

  # ------------------------------------------------------------------ append

  # The candidate row is applied with the replay fold itself: a row that replay
  # would refuse is never appended, and the projection after it must fit the
  # checkpoint budget and the Approval state.
  defp admit(handle, context, record, projection, mode, again, reloads, compacted) do
    case Codec.encode_record(record) do
      {:ok, payload} ->
        row = command_row(projection, payload)

        case Projection.apply_row(projection, row) do
          {:ok, next} ->
            if approval_room?(mode, next.approval) and fits?(handle.store, next) do
              append(
                handle,
                context,
                {row, record, next},
                projection,
                mode,
                again,
                reloads,
                compacted
              )
            else
              no_room(handle, context, projection, again, compacted, mode)
            end

          {:error, :no_room} ->
            no_room(handle, context, projection, again, compacted, mode)

          {:error, _} ->
            invalid(mode)
        end

      _ ->
        capacity(mode)
    end
  end

  defp approval_room?(:release, _approval), do: true

  defp approval_room?(:execute, %{cure: {:ApprState, rs, cs, rels, consumed, revoked}}) do
    limit = Approval.bounds().state
    Enum.all?([rs, cs, rels, consumed, revoked], &(length(&1) < limit))
  end

  defp approval_room?(:execute, _), do: false

  # One compaction cycle reloading current Store state, then reload: the
  # decision is made again from the Store, never from memory.
  defp no_room(_handle, _context, _projection, _again, true, mode), do: capacity(mode)

  defp no_room(handle, context, projection, again, false, _mode) do
    _ = cycle(handle, context.tenant, projection.stream, context.now, false)
    again.(0, true)
  end

  defp capacity(:execute), do: {:refused, :capacity}
  defp capacity(:release), do: {:release_refused, :capacity}
  defp invalid(:execute), do: {:refused, :invalid_request}
  defp invalid(:release), do: {:release_refused, :invalid_request}

  defp fits?(store, projection) do
    model = Projection.model(projection)
    Projection.checkpoint_size(projection, model) <= checkpoint_budget(store)
  end

  defp command_row(projection, payload) do
    row = %Record{
      stream: projection.stream,
      sequence: projection.revision + 1,
      kind: Projection.kind(),
      schema_version: @version,
      payload: payload,
      nonce: :crypto.strong_rand_bytes(16)
    }

    %{row | digest: Log.digest(row)}
  end

  defp append(handle, context, {row, record, next}, projection, mode, again, reloads, compacted) do
    outcome = record.outcome
    items = outbox_items(handle.descriptor, record, row)
    expected = projection.revision

    request = %{
      operation: :append,
      stream: row.stream,
      expected: expected,
      target: row.sequence,
      nonce: row.nonce,
      digest: StoreCodec.hash([Log.canonical_bytes(row)])
    }

    case Store.write(handle.store, :append, [row.stream, expected, [row], items], request) do
      {:committed, sequence} when sequence == row.sequence ->
        after_commit(handle, context, next)
        outcome

      {:conflict, _} when reloads < @max_reloads ->
        again.(reloads + 1, compacted)

      {:conflict, _} ->
        contended(mode)

      {:indeterminate, _} ->
        confirm_record(handle, context, row, expected, next, outcome)

      {:rejected, _} ->
        {:unknown, :storage}
    end
  rescue
    _ -> {:unknown, :storage}
  catch
    _, _ -> {:unknown, :storage}
  end

  defp contended(_mode), do: {:refused, :contended}

  # The cadence: once the tail since the loaded checkpoint reaches
  # `checkpoint_rows`, reload verified current Store state (anchor, low_water,
  # and newest checkpoint) and run steps 1–4 without retaining. Failure leaves
  # the committed result.
  defp after_commit(handle, context, next) do
    threshold = checkpoint_rows(handle.descriptor)

    if next.revision - next.anchor >= threshold do
      with {:ok, current} <- cycle_load(handle.store, context.tenant, next.stream, 0),
           true <- current.revision - current.anchor >= threshold do
        cycle_with(handle, current, context.now, false)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp confirm_record(handle, context, row, expected, next, outcome) do
    expected_sequence = row.sequence

    case Log.confirm(handle.store, row.stream, expected, row.nonce, [row]) do
      {:committed, ^expected_sequence} ->
        after_commit(handle, context, next)
        outcome

      :superseded ->
        {:unknown, :not_observed}

      {:unknown, _} ->
        {:unknown, :unresolved}

      _ ->
        {:unknown, :storage}
    end
  rescue
    _ -> {:unknown, :storage}
  catch
    _, _ -> {:unknown, :storage}
  end

  defp load(store, tenant, stream, reloads) do
    case Projection.load(store, tenant, stream) do
      {:error, :changed} when reloads < @max_reloads -> load(store, tenant, stream, reloads + 1)
      other -> other
    end
  end

  # ------------------------------------------------------------------ maintenance

  defp cycle(handle, tenant, stream, now, retain? \\ true) do
    with {:ok, projection} <- cycle_load(handle.store, tenant, stream, 0),
         do: cycle_with(handle, projection, now, retain?)
  rescue
    _ -> {:error, :storage}
  catch
    _, _ -> {:error, :storage}
  end

  defp cycle_with(handle, projection, now, retain?) do
    with :ok <- clock_checks(handle.descriptor, projection, now) do
      if projection.revision == 0,
        do: {:ok, %{checkpoint: 0, low_water: projection.low_water}},
        else: compact_and_retain(handle.store, projection, now, retain?)
    end
  rescue
    _ -> {:error, :storage}
  catch
    _, _ -> {:error, :storage}
  end

  defp compact_and_retain(store, projection, now, retain?) do
    with {:ok, projection, marked, items} <- advance(store, projection, now),
         {evicted, _items} = evictable(store, projection, projection.watermark, items),
         {:ok, compacted} <- compact(projection, evicted),
         model = Projection.model(compacted),
         :ok <- within_budget(store, compacted, model),
         {:ok, anchored} <- anchor(store, compacted, model, marked),
         {:ok, low_water} <- maybe_retain(store, anchored, retain?) do
      {:ok, %{checkpoint: anchored.revision, low_water: low_water}}
    end
  end

  defp maybe_retain(store, projection, true), do: retain(store, projection)
  defp maybe_retain(_store, projection, false), do: {:ok, projection.low_water}

  defp cycle_load(store, tenant, stream, reloads) do
    case Projection.load(store, tenant, stream) do
      {:ok, projection} ->
        {:ok, projection}

      {:error, :changed} when reloads < @max_reloads ->
        cycle_load(store, tenant, stream, reloads + 1)

      {:error, :changed} ->
        {:error, :contended}

      {:error, :storage} ->
        {:error, :storage}

      {:error, _} ->
        {:error, :unresolved}
    end
  end

  # Step 2: time alone frees room. With `now` past the committed watermark,
  # a marker records `now` when that makes one more receipt evictable.
  defp advance(store, projection, now) do
    case projection.window do
      {window_ms, _skew} when now > projection.watermark ->
        later =
          for {_identity, receipt} <- Projection.time_evictable(projection, now),
              receipt.issued_at_ms > projection.watermark - window_ms,
              do: receipt

        {freed, items} = any_receipt_free?(store, projection, later, %{})

        if freed do
          with {:ok, marked} <- append_marker(store, projection, now),
               do: {:ok, marked, true, items}
        else
          {:ok, projection, false, items}
        end

      _ ->
        {:ok, projection, false, %{}}
    end
  end

  defp any_receipt_free?(store, projection, receipts, cache) do
    if supports_read_acks?(store) do
      if Enum.any?(receipts, &is_nil(&1.item)) do
        {true, cache}
      else
        receipts
        |> Enum.chunk_every(@read_acks_batch_size)
        |> Enum.reduce_while({false, cache}, fn chunk, {false, acc_cache} ->
          uncached =
            chunk
            |> Enum.reduce([], fn receipt, acc ->
              if Map.has_key?(acc_cache, receipt.item), do: acc, else: [receipt.item | acc]
            end)
            |> Enum.uniq()

          next_cache = prefetch_items(store, projection, uncached, acc_cache)

          if Enum.any?(chunk, &Map.get(next_cache, &1.item, false)),
            do: {:halt, {true, next_cache}},
            else: {:cont, {false, next_cache}}
        end)
      end
    else
      Enum.reduce_while(receipts, {false, cache}, fn receipt, {false, acc_cache} ->
        case item_free?(store, projection, receipt.item, acc_cache) do
          {true, next_cache} -> {:halt, {true, next_cache}}
          {false, next_cache} -> {:cont, {false, next_cache}}
        end
      end)
    end
  end

  defp evictable(store, projection, watermark, items) do
    candidates = Projection.time_evictable(projection, watermark)

    cache =
      if supports_read_acks?(store) do
        uncached =
          candidates
          |> Enum.reduce([], fn {_identity, receipt}, acc ->
            case receipt.item do
              nil -> acc
              item -> if Map.has_key?(items, item), do: acc, else: [item | acc]
            end
          end)
          |> Enum.uniq()

        prefetch_items(store, projection, uncached, items)
      else
        items
      end

    Enum.reduce(candidates, {[], cache}, fn {identity, receipt}, {evicted, acc_cache} ->
      case item_free?(store, projection, receipt.item, acc_cache) do
        {true, next_cache} -> {[identity | evicted], next_cache}
        {false, next_cache} -> {evicted, next_cache}
      end
    end)
  end

  defp supports_read_acks?({module, _opts}) when is_atom(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :read_acks, 2)

  defp supports_read_acks?(_), do: false

  defp prefetch_items(_store, _projection, [], cache), do: cache

  defp prefetch_items(store, projection, items, cache) do
    {next_cache, _head_lw} =
      items
      |> Enum.chunk_every(@read_acks_batch_size)
      |> Enum.reduce({cache, :unset}, fn chunk, {acc_cache, head_lw} ->
        keyed =
          Enum.map(chunk, fn {sequence, _nonce} = item ->
            {item, StoreCodec.item_key(projection.stream, sequence, 1)}
          end)

        keys = Enum.map(keyed, &elem(&1, 1))

        case Store.read(store, :read_acks, [keys]) do
          {:ok, rows} when is_map(rows) ->
            Enum.reduce(keyed, {acc_cache, head_lw}, fn {{sequence, nonce} = item, key},
                                                        {inner_cache, lw_state} ->
              case Map.get(rows, key, :error) do
                :absent ->
                  if sequence <= projection.low_water do
                    {Map.put(inner_cache, item, true), lw_state}
                  else
                    next_lw = fetch_head_low_water(store, projection.stream, lw_state)

                    free =
                      case next_lw do
                        {:ok, lw} -> sequence <= lw
                        :error -> false
                      end

                    {Map.put(inner_cache, item, free), next_lw}
                  end

                row when is_map(row) ->
                  free =
                    StoreCodec.item_valid?(row) and row.idempotency_key == key and
                      row.nonce == nonce and row.state == :acked

                  {Map.put(inner_cache, item, free), lw_state}

                _ ->
                  {Map.put(inner_cache, item, false), lw_state}
              end
            end)

          _ ->
            {Enum.reduce(chunk, acc_cache, &Map.put(&2, &1, false)), head_lw}
        end
      end)

    next_cache
  end

  defp fetch_head_low_water(store, stream, :unset) do
    case Store.read(store, :head, [stream]) do
      {:ok, %{low_water: lw}} -> {:ok, lw}
      _ -> :error
    end
  end

  defp fetch_head_low_water(_store, _stream, cached), do: cached

  # An outbox item no longer blocks eviction when its known key and nonce read
  # acknowledged, or when it is absent at or below a valid low_water (confirmed
  # retention removed it). An absent item above low_water proves nothing.
  defp item_free?(_store, _projection, nil, cache), do: {true, cache}

  defp item_free?(store, projection, {sequence, nonce} = item, cache) do
    case Map.fetch(cache, item) do
      {:ok, free} ->
        {free, cache}

      :error ->
        key = StoreCodec.item_key(projection.stream, sequence, 1)

        free =
          case Store.read(store, :read_ack, [key]) do
            {:ok, :absent} ->
              if sequence <= projection.low_water do
                true
              else
                case Store.read(store, :head, [projection.stream]) do
                  {:ok, %{low_water: lw}} -> sequence <= lw
                  _ -> false
                end
              end

            {:ok, row} when is_map(row) ->
              StoreCodec.item_valid?(row) and row.idempotency_key == key and row.nonce == nonce and
                row.state == :acked

            _ ->
              false
          end

        {free, Map.put(cache, item, free)}
    end
  end

  defp compact(projection, evicted) do
    case Projection.compact(projection, evicted) do
      {:ok, compacted} -> {:ok, compacted}
      _ -> {:error, :unresolved}
    end
  end

  defp within_budget(store, projection, model) do
    if Projection.checkpoint_size(projection, model) <= checkpoint_budget(store),
      do: :ok,
      else: {:error, :capacity}
  end

  # Step 4: reuse a confirmed checkpoint at the head only when it holds exactly
  # this projection; an occupied head that does not gets a new anchor. The model
  # is validated through the loader's checks and the current retention floor is
  # verified before any checkpoint write or retention authorization.
  defp anchor(store, projection, model, marked) do
    if Projection.valid_model?(model, projection) do
      with {:ok, head} <- anchor_head(store, projection) do
        if head.low_water != projection.low_water do
          {:error, :contended}
        else
          case Store.read(store, :read_checkpoint, [
                 projection.stream,
                 projection.revision,
                 Codec.checkpoint_version()
               ]) do
            {:ok, :absent} ->
              put_checkpoint(store, projection, model)

            {:ok, existing} ->
              cond do
                Projection.represents?(existing, projection, model) ->
                  {:ok, projection}

                marked ->
                  {:error, :contended}

                true ->
                  with {:ok, next} <- append_marker(store, projection, projection.watermark),
                       do: put_checkpoint(store, next, model)
              end

            _ ->
              {:error, :storage}
          end
        end
      end
    else
      {:error, :unresolved}
    end
  end

  defp anchor_head(store, projection) do
    case Store.read(store, :head, [projection.stream]) do
      {:ok, head} -> {:ok, head}
      _ -> {:error, :storage}
    end
  end

  defp put_checkpoint(store, projection, model) do
    if Projection.valid_model?(model, projection) do
      checkpoint = Projection.checkpoint(projection, model)
      sequence = checkpoint.sequence

      request = %{
        operation: :put_checkpoint,
        stream: checkpoint.stream,
        expected: sequence,
        target: sequence,
        nonce: checkpoint.nonce,
        digest: checkpoint.digest
      }

      case Store.write(store, :put_checkpoint, [checkpoint], request) do
        {:committed, ^sequence} ->
          {:ok, projection}

        {:indeterminate, _} ->
          case Log.confirm_checkpoint(store, checkpoint) do
            {:committed, ^sequence} -> {:ok, projection}
            _ -> {:error, :storage}
          end

        {:conflict, _} ->
          case Store.read(store, :read_checkpoint, [
                 checkpoint.stream,
                 sequence,
                 Codec.checkpoint_version()
               ]) do
            {:ok, existing} ->
              if Projection.represents?(existing, projection, model),
                do: {:ok, projection},
                else: {:error, :contended}

            _ ->
              {:error, :storage}
          end

        {:rejected, :checkpoint_too_large} ->
          {:error, :capacity}

        _ ->
          {:error, :contended}
      end
    else
      {:error, :unresolved}
    end
  end

  defp append_marker(store, projection, watermark) do
    row = Projection.marker_row(projection, watermark)

    with {:ok, next} <- Projection.apply_row(projection, row) do
      expected = projection.revision

      request = %{
        operation: :append,
        stream: row.stream,
        expected: expected,
        target: row.sequence,
        nonce: row.nonce,
        digest: StoreCodec.hash([Log.canonical_bytes(row)])
      }

      case Store.write(store, :append, [row.stream, expected, [row], []], request) do
        {:committed, sequence} when sequence == row.sequence ->
          {:ok, next}

        {:conflict, _} ->
          {:error, :contended}

        {:indeterminate, _} ->
          case Log.confirm(store, row.stream, expected, row.nonce, [row]) do
            {:committed, _} -> {:ok, next}
            _ -> {:error, :storage}
          end

        _ ->
          {:error, :storage}
      end
    else
      _ -> {:error, :unresolved}
    end
  end

  @max_retain_chunk 10_000

  # Step 5: retain through min(checkpoint, first pending item - 1) when that is
  # above the observed low_water; the confirmed checkpoint authorizes it.
  defp retain(store, projection) do
    stream = projection.stream

    with {:ok, pending} <- Store.read(store, :pending, [stream, 1]),
         {:ok, first} <- first_pending(pending, stream) do
      through =
        if first, do: min(projection.revision, first - 1), else: projection.revision

      retain_chunks(store, stream, projection.low_water, through)
    else
      _ -> {:error, :storage}
    end
  end

  defp retain_chunks(_store, _stream, expected, through) when through <= expected,
    do: {:ok, expected}

  defp retain_chunks(store, stream, expected, through) do
    chunk_through = min(through, expected + @max_retain_chunk)
    nonce = :crypto.strong_rand_bytes(16)
    request = StoreCodec.receipt(:retain, stream, expected, chunk_through, nonce)

    case Store.write(store, :retain, [stream, expected, chunk_through, nonce], request) do
      {:committed, ^chunk_through} ->
        retain_chunks(store, stream, chunk_through, through)

      {:indeterminate, _} ->
        case Log.confirm_retention(store, request) do
          {:committed, ^chunk_through} -> retain_chunks(store, stream, chunk_through, through)
          _ -> {:error, :storage}
        end

      _ ->
        {:error, :contended}
    end
  end

  defp first_pending([], _stream), do: {:ok, nil}

  defp first_pending([item], stream) do
    if StoreCodec.item_valid?(item) and item.stream == stream and item.state == :pending,
      do: {:ok, item.sequence},
      else: {:error, :malformed}
  end

  defp first_pending(_, _), do: {:error, :malformed}

  # ------------------------------------------------------------------ time

  defp window(descriptor),
    do:
      {Map.get(descriptor, :window_ms, @default_window_ms),
       Map.get(descriptor, :max_skew_ms, @default_max_skew_ms)}

  defp checkpoint_rows(descriptor),
    do: Map.get(descriptor, :checkpoint_rows, @default_checkpoint_rows)

  # Before any effect: the stream keeps the window of its first version 2 row,
  # and a clock more than max_skew_ms behind its watermark is refused.
  defp clock_checks(descriptor, projection, now) do
    {_window_ms, max_skew_ms} = descriptor_window = window(descriptor)

    cond do
      projection.window != nil and projection.window != descriptor_window ->
        {:error, :window_changed}

      now < projection.watermark - max_skew_ms ->
        {:error, :clock_behind}

      true ->
        :ok
    end
  end

  defp checkpoint_budget({_module, %{limits: %{max_checkpoint_bytes: bytes}}}), do: bytes

  # ------------------------------------------------------------------ callbacks

  defp history_error(:storage), do: {:unknown, :storage}
  defp history_error(_), do: {:unknown, :unresolved}

  defp snapshot(tenant, resource, projection) do
    current = Projection.resource_view(projection, resource)
    %{tenant: tenant, resource: resource, revision: current.revision, fields: current.fields}
  end

  defp gate(descriptor, pattern, context) do
    frame_context = %{
      proposer: context.actor,
      effect_class: descriptor.effect_class,
      tenant: context.tenant
    }

    try do
      case descriptor.gate.call.(pattern, frame_context) do
        :allow ->
          :allow

        {:deny, code} ->
          {:deny, if(Values.valid_code(code) == :ok, do: code, else: "gate_failure")}

        _ ->
          {:deny, "gate_failure"}
      end
    rescue
      _ -> {:deny, "gate_failure"}
    catch
      _, _ -> {:deny, "gate_failure"}
    end
  end

  # The preparer gets exactly the four-field request. A version 2 identity may
  # return `[{:remove, target}]`, authorized as the reserved removal write.
  defp prepare(descriptor, context, request, snapshot, origin) do
    facts = %{tenant: context.tenant, actor: context.actor, data: context.facts}
    dto = Map.take(request, [:operation_id, :resource, :expected_revision, :payload])

    try do
      case descriptor.prepare.(snapshot, dto, facts) do
        {:ok, [{:remove, target}], response} when origin == 2 ->
          with true <- target == request.resource,
               {:ok, response} <- response_value(response) do
            {:ok, [Values.removal_write(target)], response}
          else
            _ -> :domain_failure
          end

        {:ok, writes, response} ->
          with {:ok, writes} <- Values.normalize_writes(writes, request.resource, origin),
               {:ok, response} <- response_value(response) do
            {:ok, writes, response}
          else
            _ -> :domain_failure
          end

        {:refused, code} ->
          if Values.valid_code(code) == :ok, do: {:refused, code}, else: :domain_failure

        _ ->
          :domain_failure
      end
    rescue
      _ -> :domain_failure
    catch
      _, _ -> :domain_failure
    end
  end

  defp response_value(response) do
    with {:ok, response} <- Values.portable_value(response),
         true <-
           byte_size(Codec.encode_term(response)) <= @max_response_bytes do
      {:ok, response}
    else
      _ -> {:error, :response}
    end
  end

  defp proposal(context, descriptor, request, portable_payload, writes) do
    %{
      tenant: context.tenant,
      resource: request.resource,
      action_id: request.operation_id,
      payload: portable_payload,
      writes: writes,
      proposer: context.actor,
      effect_class: descriptor.effect_class
    }
  end

  defp gate_frame(descriptor, request) do
    frame = %{
      "type" => "request",
      "version" => 1,
      "actions" => [
        %{
          "id" => request.operation_id,
          "kind" => "local_work",
          "schema_id" => descriptor.port["schema_id"],
          "schema_version" => descriptor.port["schema_version"],
          "payload" => request.payload
        }
      ]
    }

    case PatternStep.decode(frame) do
      {:ok, checked} -> {:ok, checked}
      _ -> {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  defp schema_check(descriptor, payload) do
    case PayloadSchema.check(descriptor.schema, descriptor.port, payload) do
      :ok -> :ok
      {:error, {:violations, _}} -> {:error, {:schema, :schema_mismatch}}
      {:error, reason} -> {:error, {:schema, reason}}
    end
  end

  defp canonical_request(descriptor, context, request, portable_payload, issued_at_ms) do
    Codec.canonical_request(
      context.tenant,
      context.actor,
      request.operation_id,
      descriptor_identity(descriptor),
      request.resource,
      request.expected_revision,
      portable_payload,
      context.facts,
      issued_at_ms
    )
  end

  defp outbox_destination(descriptor, delta) do
    case Map.get(descriptor, :outbox) do
      destination when is_binary(destination) and delta != :none -> destination
      _ -> nil
    end
  end

  defp outbox_items(%{outbox: destination}, %{delta: delta, identity: identity}, row)
       when is_binary(destination) and delta != :none do
    {tenant, actor, operation_id} = identity

    notification =
      case delta do
        {:remove, resource, _old_revision, absent_revision} ->
          %{
            "type" => "checked_command_removal",
            "version" => 1,
            "tenant" => tenant,
            "actor" => actor,
            "operation_id" => operation_id,
            "resource" => resource,
            "revision" => absent_revision
          }

        {resource, _old_revision, new_revision, _writes} ->
          %{
            "type" => "checked_command",
            "version" => 1,
            "tenant" => tenant,
            "actor" => actor,
            "operation_id" => operation_id,
            "resource" => resource,
            "revision" => new_revision
          }
      end

    item = %{
      stream: row.stream,
      sequence: row.sequence,
      position: 1,
      destination: destination,
      payload: Jason.encode!(notification),
      nonce: row.nonce,
      state: :pending,
      ack_nonce: nil,
      ack_digest: nil,
      idempotency_key: StoreCodec.item_key(row.stream, row.sequence, 1)
    }

    [Map.put(item, :digest, StoreCodec.hash(StoreCodec.item_bytes(item)))]
  end

  defp outbox_items(_, _, _), do: []

  defp apply_revocations(state, revoked) do
    Enum.reduce_while(revoked, {:ok, state}, fn key, {:ok, current} ->
      case Approval.revoke(current, key) do
        {:ok, next, _event} -> {:cont, {:ok, next}}
        {:error, {:invalid_input, {:bound_exceeded, :state}}} -> {:halt, :no_room}
        _ -> {:halt, {:error, :revocation}}
      end
    end)
  end

  defp descriptor_identity(descriptor),
    do: {descriptor.id, descriptor.version, descriptor.content_hash}

  # ------------------------------------------------------------------ ingress

  defp validate_context(context, descriptor, mode)
       when is_map(context) and not is_struct(context) do
    required =
      [:tenant, :actor, :policy, :own, :parent, :facts, :now] ++
        if(mode == :release, do: [:approver, :revoked], else: [])

    with true <- Values.exact_keys?(context, required, []),
         {:ok, tenant} <- Values.identity(context.tenant),
         {:ok, actor} <- Values.identity(context.actor),
         true <- Values.uint?(context.now, 0, @max_i64),
         {:ok, facts} <- Values.portable_value(context.facts),
         {:ok, policy} <- Authorization.validate_policy(context.policy),
         :ok <- command_approval_requirements(policy),
         {:ok, authority} <-
           Authorization.validate_context(
             %{
               proposer: actor,
               effect_class: descriptor.effect_class,
               own: context.own,
               parent: context.parent
             },
             policy
           ),
         :ok <- release_context(context, mode) do
      {:ok,
       Map.merge(context, %{
         tenant: tenant,
         actor: actor,
         facts: facts,
         policy: policy,
         authority: authority
       })}
    else
      _ -> {:error, :context}
    end
  end

  defp validate_context(_, _, _), do: {:error, :context}

  defp command_approval_requirements(%{rules: rules}) do
    if Enum.all?(rules, fn
         %{verdict: :ask, requirement: %{scope: :once, name: name, version: version}} ->
           match?({:ok, _}, Values.identity(name)) and Values.uint?(version, 1, 2_147_483_647)

         _ ->
           true
       end) do
      :ok
    else
      {:error, :context}
    end
  end

  defp release_context(_context, :execute), do: :ok

  defp release_context(context, :release) do
    approver = context.approver

    with true <- is_map(approver) and not is_struct(approver),
         true <- Values.exact_keys?(approver, [:identity, :authority], []),
         {:ok, _} <- Values.identity(approver.identity),
         {:ok, _} <- Authorization.validate_authority(approver.authority),
         true <- valid_revocations?(context.revoked) do
      :ok
    else
      _ -> {:error, :context}
    end
  end

  defp valid_revocations?(list) when is_list(list) do
    case Values.bounded_list_length(list, 256) do
      {:ok, count} ->
        count == length(Enum.uniq(list)) and
          Enum.all?(list, fn
            {verifier, evidence_id} ->
              match?({:ok, _}, Values.identity(verifier)) and
                match?({:ok, _}, Values.identity(evidence_id))

            _ ->
              false
          end)

      _ ->
        false
    end
  end

  defp valid_revocations?(_), do: false

  defp validate_request(request) when is_map(request) and not is_struct(request) do
    with true <-
           Values.exact_keys?(
             request,
             [:operation_id, :resource, :expected_revision, :payload, :issued_at_ms],
             []
           ),
         {:ok, operation_id} <- Values.identity(request.operation_id),
         {:ok, resource} <- Values.identity(request.resource),
         true <- Values.uint?(request.expected_revision, 0, @max_expected_revision),
         true <- Values.uint?(request.issued_at_ms, 0, @max_i64),
         {:ok, _portable} <- Values.json_payload(request.payload) do
      {:ok,
       %{
         operation_id: operation_id,
         resource: resource,
         expected_revision: request.expected_revision,
         payload: request.payload,
         issued_at_ms: request.issued_at_ms
       }}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp validate_request(_), do: {:error, :invalid_request}

  defp validate_descriptor(descriptor) when is_map(descriptor) and not is_struct(descriptor) do
    required = [
      :id,
      :version,
      :content_hash,
      :effect_class,
      :port,
      :schema,
      :prepare,
      :gate,
      :approval
    ]

    optional = [:outbox, :window_ms, :max_skew_ms, :checkpoint_rows, :stream_scope]

    with true <- Values.exact_keys?(descriptor, required, optional),
         {:ok, _} <- Values.identity(descriptor.id),
         true <- Values.uint?(descriptor.version, 1, 2_147_483_647),
         true <- is_binary(descriptor.content_hash) and byte_size(descriptor.content_hash) == 32,
         {:ok, _} <- Values.identity(descriptor.effect_class),
         {:ok, {:Descriptor, _, _, _, _}} <- Elzoo.Port.decode(descriptor.port),
         true <- is_function(descriptor.prepare, 3),
         true <- valid_gate?(descriptor.gate),
         true <- valid_approval?(descriptor.approval),
         true <- valid_outbox?(Map.get(descriptor, :outbox)),
         true <- stream_scope(descriptor) in [:tenant, :resource],
         {window_ms, max_skew_ms} = window(descriptor),
         true <- Values.uint?(window_ms, 1, @max_i64),
         true <- Values.uint?(max_skew_ms, 0, @max_i64),
         true <- Values.uint?(checkpoint_rows(descriptor), 1, @max_checkpoint_rows),
         true <- schema_boundary?(descriptor.schema, descriptor.port) do
      :ok
    else
      _ -> {:error, :invalid_descriptor}
    end
  rescue
    _ -> {:error, :invalid_descriptor}
  catch
    _, _ -> {:error, :invalid_descriptor}
  end

  defp validate_descriptor(_), do: {:error, :invalid_descriptor}

  defp schema_boundary?(schema, port) do
    case PayloadSchema.check(schema, port, nil) do
      :ok -> true
      {:error, {:violations, violations}} when is_list(violations) -> true
      _ -> false
    end
  end

  defp valid_gate?(gate) when is_map(gate) and not is_struct(gate),
    do: Values.exact_keys?(gate, [:call], []) and is_function(gate.call, 2)

  defp valid_gate?(_), do: false

  defp valid_approval?(approval) when is_map(approval) and not is_struct(approval) do
    with true <- Values.exact_keys?(approval, [:verifiers, :max_age], []),
         true <- is_list(approval.verifiers),
         {:ok, verifier_count} <- Values.bounded_list_length(approval.verifiers, 64),
         true <- verifier_count in 1..64,
         true <- Enum.all?(approval.verifiers, &match?({:ok, _}, Values.identity(&1))),
         true <- Values.uint?(approval.max_age, 1, @max_i64) do
      true
    else
      _ -> false
    end
  end

  defp valid_approval?(_), do: false

  defp valid_outbox?(nil), do: true
  defp valid_outbox?(destination), do: StoreCodec.destination?(destination)

  # The Store's configuration names its checkpoint budget; below the minimum
  # one maximal operation could not be checkpointed.
  defp validate_store({module, %{limits: %{max_checkpoint_bytes: bytes}} = config})
       when is_atom(module) and not is_struct(config) do
    if Values.uint?(bytes, @min_checkpoint_bytes, @max_i64), do: :ok, else: {:error, :store}
  end

  defp validate_store(_), do: {:error, :store}

  defp validate_handle_local(%Handle{store: store, descriptor: descriptor} = handle) do
    if Values.exact_map_keys?(Map.from_struct(handle), [:store, :descriptor]) and
         validate_store(store) == :ok and validate_descriptor(descriptor) == :ok do
      {:ok, handle}
    else
      {:error, :invalid_handle}
    end
  end

  defp validate_handle_local(_), do: {:error, :invalid_handle}

  defp validate_result_scope(scope) when is_map(scope) and not is_struct(scope) do
    with true <- Values.exact_keys?(scope, [:tenant, :actor], []),
         {:ok, tenant} <- Values.identity(scope.tenant),
         {:ok, actor} <- Values.identity(scope.actor) do
      {:ok, %{tenant: tenant, actor: actor}}
    else
      _ -> {:error, :scope}
    end
  end

  defp validate_result_scope(_), do: {:error, :scope}

  defp validate_resource_scope(scope) when is_map(scope) and not is_struct(scope) do
    with true <- Values.exact_keys?(scope, [:tenant, :actor, :resources], []),
         {:ok, tenant} <- Values.identity(scope.tenant),
         {:ok, actor} <- Values.identity(scope.actor),
         true <- is_list(scope.resources),
         {:ok, count} <- Values.bounded_list_length(scope.resources, @max_scope_resources),
         {:ok, resources} <- normalize_id_list(scope.resources),
         true <- count == length(resources) do
      {:ok, %{tenant: tenant, actor: actor, resources: resources}}
    else
      _ -> {:error, :scope}
    end
  end

  defp validate_resource_scope(_), do: {:error, :scope}

  defp normalize_id_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn value, {:ok, acc} ->
      case Values.identity(value) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        _ -> {:halt, {:error, :identity}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  defp validate_evidence_envelope(
         %{purpose: :command, tenant: tenant, evidence: evidence} = envelope,
         expected,
         verifiers
       )
       when map_size(envelope) == 3 and is_map(evidence) and not is_struct(evidence) do
    required = [
      :verifier,
      :evidence_id,
      :reviewer,
      :request,
      :decision,
      :scope,
      :issued_at,
      :expiry
    ]

    with true <- Values.exact_keys?(evidence, required, []),
         {:ok, tenant} <- Values.identity(tenant),
         true <- tenant == expected,
         {:ok, verifier} <- Values.identity(evidence.verifier),
         true <- verifier in verifiers,
         {:ok, _} <- Values.identity(evidence.evidence_id),
         {:ok, _} <- Values.identity(evidence.reviewer),
         {:ok, _} <- Values.approval_key(evidence.request),
         true <- evidence.decision in [:approve, :reject],
         true <- evidence.scope == :once,
         true <- Values.uint?(evidence.issued_at, 0, @max_i64),
         true <- Values.uint?(evidence.expiry, 0, @max_i64) and evidence.expiry > evidence.issued_at do
      {:ok, evidence}
    else
      _ -> {:error, :evidence}
    end
  end

  defp validate_evidence_envelope(_, _, _), do: {:error, :evidence}
end
