# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckedCommand.Projection do
  @moduledoc false
  # The fold of one tenant stream (schema version 1 and 2 command rows and
  # maintenance markers), its load from the newest checkpoint of this Piece
  # plus the tail, the validation of that checkpoint (including the stored
  # Approval state), and the pure part of a maintenance cycle.

  alias Elzoo.{Approval, Authorization}
  alias Elzoo.CheckedCommand.{Codec, Values}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Record, Store}
  alias Elzoo.DurableLog.Codec, as: StoreCodec

  @kind "checked_command"
  @marker_kind "checked_command_maintenance"
  @fold %{kinds: %{@kind => :state_bearing, @marker_kind => :state_bearing}, versions: [1, 2]}
  @max_record_bytes 1_048_576
  @max_response_bytes 8_192
  @max_lines 65_536
  @page_size 128

  def kind, do: @kind

  def new(tenant, stream \\ nil) do
    %{
      tenant: tenant,
      stream: stream || Codec.stream(tenant),
      revision: 0,
      digest: nil,
      low_water: 0,
      anchor: 0,
      removal: 0,
      watermark: 0,
      window: nil,
      resources: %{},
      receipts: %{},
      approval: Approval.new()
    }
  end

  # ------------------------------------------------------------------ load

  @doc """
  Load the projection of `tenant` (on its tenant stream or an explicit sharded
  `stream`): the newest checkpoint of this Piece's version when it validates,
  plus the rows after its anchor; with no usable checkpoint, the whole stream
  when nothing is pruned.
  """
  def load(store, tenant, stream \\ nil) do
    stream = stream || Codec.stream(tenant)

    with %{append_visibility: :atomic} <- Store.read(store, :capabilities, []),
         {:ok, head} <- Store.read(store, :head, [stream]),
         {:ok, latest} <-
           Store.read(store, :latest_checkpoint, [stream, Codec.checkpoint_version()]),
         {:ok, seed} <- seed(latest, tenant, stream, head),
         {:ok, seed, rows} <- seeded_rows(store, stream, seed, head) do
      replay(seed, rows)
    else
      {:error, reason} when reason in [:changed, :storage, :unresolved] -> {:error, reason}
      {:error, {:pruned, _}} -> {:error, :changed}
      {:error, :unavailable} -> {:error, :storage}
      {:error, :caller_transaction} -> {:error, :storage}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  catch
    _, _ -> {:error, :storage}
  end

  defp seed(latest, tenant, stream, head) when latest in [:none, :absent],
    do: unseeded(tenant, stream, head)

  defp seed(checkpoint, tenant, stream, head) when is_map(checkpoint) do
    sequence = Map.get(checkpoint, :sequence)

    if is_integer(sequence) and sequence > head.revision do
      {:error, :changed}
    else
      case from_checkpoint(checkpoint, tenant, stream, head) do
        {:ok, projection} -> {:ok, projection}
        :invalid -> unseeded(tenant, stream, head)
      end
    end
  end

  defp seed(_, _, _, _), do: {:error, :malformed}

  defp unseeded(tenant, stream, %{low_water: 0}), do: {:ok, new(tenant, stream)}
  defp unseeded(_tenant, _stream, _head), do: {:error, :unresolved}

  # Above low_water the anchor row is read too, only to check the checkpoint's
  # witness. A checkpoint whose witness is not the stored row is not usable.
  defp seeded_rows(store, stream, %{anchor: anchor, low_water: low_water} = seed, head)
       when anchor > low_water do
    with {:ok, [row | rest]} <- read_rows(store, stream, anchor, head) do
      if witness?(seed, row) do
        {:ok, seed, rest}
      else
        with {:ok, base} <- unseeded(seed.tenant, stream, head),
             {:ok, rows} <- read_rows(store, stream, 1, head),
             do: {:ok, base, rows}
      end
    end
  end

  defp seeded_rows(store, stream, seed, head) do
    with {:ok, rows} <- read_rows(store, stream, seed.revision + 1, head), do: {:ok, seed, rows}
  end

  defp witness?(projection, row) do
    map = row_map(row)

    Map.get(map, :sequence) == projection.anchor and Map.get(map, :stream) == projection.stream and
      validate_log_row(map) == :ok and map.digest == projection.digest
  end

  defp read_rows(store, stream, from, head), do: read_rows(store, stream, from, head, [])

  defp read_rows(_store, _stream, from, head, pages) when from > head.revision,
    do: {:ok, pages |> Enum.reverse() |> Enum.concat()}

  defp read_rows(store, stream, from, head, pages) do
    limit = min(@page_size, head.revision - from + 1)

    case Log.read(store, stream, from, limit) do
      {:ok, page, page_head} ->
        with {:ok, count} <- Values.bounded_list_length(page, limit),
             true <- count > 0,
             true <- page_head.revision >= head.revision and page_head.low_water < from do
          read_rows(store, stream, from + count, head, [page | pages])
        else
          _ -> {:error, :changed}
        end

      {:error, {:pruned, _}} ->
        {:error, :changed}

      {:error, reason} when reason in [:unavailable, :caller_transaction] ->
        {:error, :storage}

      _ ->
        {:error, :malformed}
    end
  end

  defp replay(projection, rows) do
    Enum.reduce_while(rows, {:ok, projection}, fn row, {:ok, current} ->
      case apply_row(current, row) do
        {:ok, next} -> {:cont, {:ok, next}}
        _ -> {:halt, {:error, :malformed}}
      end
    end)
  end

  # ------------------------------------------------------------------ fold

  @doc "Apply the next row of the stream; `{:error, :no_room}` for a full Approval state."
  def apply_row(projection, row) do
    map = row_map(row)

    with true <- Map.get(map, :stream) == projection.stream,
         true <- Map.get(map, :sequence) == projection.revision + 1,
         :ok <- validate_log_row(map),
         {:ok, next} <- apply_payload(projection, map) do
      {:ok, %{next | revision: map.sequence, digest: map.digest}}
    else
      {:error, :no_room} -> {:error, :no_room}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp apply_payload(projection, %{kind: @marker_kind, schema_version: 1, payload: payload}) do
    with {:ok, watermark} <- Codec.decode_marker(payload),
         true <- Values.uint?(watermark, projection.watermark, Values.max_i64()),
         true <- projection.window != nil do
      {:ok, %{projection | watermark: watermark}}
    else
      _ -> {:error, :malformed}
    end
  end

  defp apply_payload(projection, %{kind: @kind, schema_version: version} = row)
       when version in [1, 2] do
    with {:ok, record} <- Codec.decode_record(row.payload),
         true <- record.version == version,
         :ok <- validate_record(record, projection.tenant) do
      apply_record(projection, record, row)
    else
      _ -> {:error, :malformed}
    end
  end

  defp apply_payload(_, _), do: {:error, :malformed}

  defp validate_log_row(row) do
    if Values.exact_map_keys?(row, [
         :stream,
         :sequence,
         :kind,
         :schema_version,
         :payload,
         :nonce,
         :digest
       ]) do
      Log.validate_row(row, @fold, %{max_record_bytes: @max_record_bytes})
    else
      {:error, :malformed_row}
    end
  rescue
    _ -> {:error, :malformed_row}
  end

  defp row_map(%Record{} = row), do: Map.from_struct(row)
  defp row_map(row) when is_map(row) and not is_struct(row), do: row
  defp row_map(_), do: %{}

  @doc "Static checks of one decoded command record of either schema version."
  def validate_record(record, tenant) do
    origin = if record.issued_at_ms == nil, do: 1, else: 2

    with :ok <- valid_time_fields(record),
         :ok <- valid_core(record, tenant, origin),
         {:ok, _event_count} <- Values.bounded_list_length(record.approval_events, 2) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp valid_time_fields(%{version: 1}), do: :ok

  defp valid_time_fields(%{version: 2} = record) do
    if (record.issued_at_ms == nil or Values.uint?(record.issued_at_ms, 0, Values.max_i64())) and
         Values.uint?(record.watermark, 0, Values.max_i64()) and valid_window?(record.window) and
         (record.outbox == nil or StoreCodec.destination?(record.outbox)),
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_window?({window_ms, max_skew_ms}),
    do:
      Values.uint?(window_ms, 1, Values.max_i64()) and
        Values.uint?(max_skew_ms, 0, Values.max_i64())

  defp valid_window?(_), do: false

  # The request, preparation, decision, outcome and delta of a record or of a
  # pending checkpoint receipt; canonical bytes follow the identity's origin.
  defp valid_core(record, tenant, origin) do
    with {:ok, identity} <- Values.validate_identity(record.identity),
         true <- elem(identity, 0) == tenant,
         {:ok, descriptor} <- Values.valid_descriptor_identity(record.descriptor),
         {:ok, resource} <- Values.identity(record.resource),
         true <- Values.uint?(record.expected_revision, 0, Values.max_i64() - 1),
         {:ok, portable_payload} <- Values.json_payload(record.payload),
         true <- portable_payload == record.portable_payload,
         {:ok, facts} <- Values.portable_value(record.facts),
         true <- facts == record.facts,
         true <- origin == 1 or Values.uint?(record.issued_at_ms, 0, Values.max_i64()),
         {:ok, canonical} <-
           Codec.canonical_request(
             elem(identity, 0),
             elem(identity, 1),
             elem(identity, 2),
             descriptor,
             resource,
             record.expected_revision,
             portable_payload,
             facts,
             record.issued_at_ms
           ),
         true <- canonical == record.canonical,
         true <- record.canonical_digest == :crypto.hash(:sha256, canonical),
         :ok <-
           valid_prepared(record.prepared, record.mutation_binding, canonical, resource, origin),
         :ok <-
           valid_decision(record.decision, record.prepared, identity, resource, portable_payload),
         :ok <- valid_outcome(record.outcome, record.prepared, record.delta, record.decision),
         :ok <-
           valid_delta(record.delta, record.prepared, resource, record.expected_revision, origin) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp apply_record(projection, record, row) do
    with {:ok, clocked} <- apply_clock(projection, record),
         {:ok, approval} <- apply_events(projection.approval, record.approval_events),
         {:ok, resources, removal} <- apply_delta(projection, record.delta, row.sequence) do
      case Map.get(projection.receipts, record.identity) do
        nil ->
          with :ok <- valid_initial_events(record, record.approval_events, projection.stream),
               :ok <- valid_issuance(record) do
            receipt = receipt(record, row, nil)

            {:ok,
             %{
               clocked
               | resources: resources,
                 removal: removal,
                 approval: approval,
                 receipts: Map.put(projection.receipts, record.identity, receipt)
             }}
          end

        %{outcome: {:approval_pending, _}} = prior ->
          if retained_equal?(prior, record) and
               valid_release_transition?(record, prior, projection) do
            receipt = receipt(record, row, prior)

            {:ok,
             %{
               clocked
               | resources: resources,
                 removal: removal,
                 approval: approval,
                 receipts: Map.put(projection.receipts, record.identity, receipt)
             }}
          else
            {:error, :malformed}
          end

        _ ->
          {:error, :malformed}
      end
    end
  end

  # A version 1 row is read only before the stream's first version 2 row (the
  # old writers stop before version 2 starts). A version 2 row keeps the
  # stream's window and never moves the watermark back.
  defp apply_clock(projection, %{version: 1}) do
    if projection.window == nil, do: {:ok, projection}, else: {:error, :malformed}
  end

  defp apply_clock(projection, %{version: 2} = record) do
    if (projection.window == nil or projection.window == record.window) and
         record.watermark >= projection.watermark,
       do: {:ok, %{projection | window: record.window, watermark: record.watermark}},
       else: {:error, :malformed}
  end

  # The admission rule of a new identity at the effective time E = watermark.
  defp valid_issuance(%{version: 1}), do: :ok

  defp valid_issuance(%{version: 2, issued_at_ms: issued, watermark: w, window: {window, skew}})
       when is_integer(issued) do
    if issued <= w + skew and issued > w - window, do: :ok, else: {:error, :malformed}
  end

  defp valid_issuance(_), do: {:error, :malformed}

  defp retained_equal?(prior, record) do
    prior.canonical == record.canonical and prior.descriptor == record.descriptor and
      prior.prepared == record.prepared and prior.mutation_binding == record.mutation_binding and
      prior.issued_at_ms == record.issued_at_ms
  end

  defp apply_events(state, events) do
    Enum.reduce_while(events, {:ok, state}, fn event, {:ok, current} ->
      case Approval.apply_event(current, event) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, {:invalid_input, {:bound_exceeded, :state}}} -> {:halt, {:error, :no_room}}
        _ -> {:halt, {:error, :malformed}}
      end
    end)
  end

  defp valid_initial_events(
         %{outcome: {:approval_pending, %{key: key, requirement: requirement} = pending}} =
           record,
         [{:requested, request}],
         stream
       )
       when is_map(request) and map_size(request) == 3 do
    with true <- map_size(pending) == 2,
         {:ok, key} <- Values.approval_key(key),
         {:ok, requirement} <- Authorization.validate_requirement(requirement),
         {tenant, actor, operation_id} <- record.identity,
         owner = Values.approval_owner(record.identity, stream),
         true <-
           key ==
             {owner, operation_id, requirement.name, requirement.version, 1},
         true <- request.key == key and request.status == :open,
         binding when is_map(binding) and not is_struct(binding) <- request.binding,
         true <- Values.exact_map_keys?(binding, [:action, :escrowed, :policy, :requirement]),
         {:ok, action} <- Authorization.validate_action(binding.action),
         {:ok, _} <- Authorization.validate_identity(binding.policy),
         decision when is_map(decision) <- record.decision,
         {writes, _response} <- record.prepared,
         true <- decision.verdict == :ask and decision.action == action,
         true <- decision.policy == binding.policy and decision.escrowed == binding.escrowed,
         true <- decision.requirement == requirement,
         true <- binding.requirement == requirement and binding.escrowed == writes,
         true <- action.proposer == actor and action.tenant == tenant,
         true <- action.resource == record.resource and action.action_id == operation_id,
         true <- action.payload == record.portable_payload and action.writes == writes,
         {:ok, _state, expected_request, expected_event} <-
           Approval.request(Approval.new(), owner, decision),
         true <- expected_request == request and expected_event == {:requested, request} do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_initial_events(%{outcome: {:approval_pending, _}}, _, _), do: {:error, :malformed}
  defp valid_initial_events(%{decision: %{verdict: :ask}}, [], _), do: {:error, :malformed}
  defp valid_initial_events(_record, [], _), do: :ok
  defp valid_initial_events(_, _, _), do: {:error, :malformed}

  defp valid_release_transition?(record, prior, projection) do
    case {record.outcome, record.delta, record.approval_events, prior.outcome} do
      {{:completed, %{revision: revision, response: response}}, delta, [{:released, release, nil}],
       {:approval_pending, %{key: key, requirement: requirement}}} ->
        owner = Values.approval_owner(prior.identity, projection.stream)
        {prepared_writes, prepared_response} = prior.prepared
        decision = prior.decision
        binding = release.binding
        evidence = release.evidence
        approval_view = Approval.inspect_state(projection.approval)

        expected_binding = decision_binding(decision)

        open_request =
          Enum.any?(approval_view.requests, fn request ->
            request.key == key and request.status == :open and request.binding == expected_binding
          end)

        release_delta?(delta, prior, revision) and record.resource == prior.resource and
          record.decision == decision and record.expected_revision == prior.expected_revision and
          response == prepared_response and release.key == key and
          release.writes == prepared_writes and binding == expected_binding and
          binding.requirement == requirement and binding.escrowed == prepared_writes and
          release.run == owner and release.root == owner and evidence.request == key and
          evidence.decision == :approve and evidence.scope == :once and
          release_time?(record, release) and open_request and
          not Enum.any?(approval_view.releases, &(&1.key == key)) and
          {evidence.verifier, evidence.evidence_id} not in approval_view.consumed

      {{:conflict, :stale_revision}, :none, [], {:approval_pending, _}} ->
        current = resource_view(projection, record.resource)

        record.decision == prior.decision and record.resource == prior.resource and
          record.expected_revision == prior.expected_revision and
          current.revision != prior.expected_revision

      _ ->
        false
    end
  rescue
    _ -> false
  end

  # A version 2 release ran at E = its watermark, before its evidence expired;
  # so a key that prune forgot (expiry <= W) can never release again.
  defp release_time?(%{version: 1}, _release), do: true

  defp release_time?(%{version: 2, watermark: watermark}, release),
    do: release.released_at == watermark and release.evidence.expiry > watermark

  defp release_delta?({:remove, resource, old_revision, absent}, prior, revision) do
    {writes, _response} = prior.prepared

    prior.origin == 2 and Values.removal?(writes, prior.resource) and resource == prior.resource and
      old_revision == prior.expected_revision and revision == absent
  end

  defp release_delta?({resource, old_revision, new_revision, writes}, prior, revision)
       when is_binary(resource) do
    {prepared_writes, _response} = prior.prepared

    resource == prior.resource and old_revision == prior.expected_revision and
      new_revision == old_revision + 1 and revision == new_revision and writes == prepared_writes
  end

  defp release_delta?(_, _, _), do: false

  defp decision_binding(decision),
    do: %{
      action: decision.action,
      escrowed: decision.escrowed,
      policy: decision.policy,
      requirement: decision.requirement
    }

  @doc "A resource as read: an absent resource is revision L with no fields."
  def resource_view(projection, resource),
    do: Map.get(projection.resources, resource, %{revision: projection.removal, fields: %{}})

  defp apply_delta(projection, :none, _sequence),
    do: {:ok, projection.resources, projection.removal}

  defp apply_delta(projection, {:remove, resource, old_revision, absent}, sequence) do
    if resource_view(projection, resource).revision == old_revision and absent == sequence,
      do: {:ok, Map.delete(projection.resources, resource), sequence},
      else: {:error, :malformed}
  end

  defp apply_delta(projection, {resource, old_revision, new_revision, writes}, sequence)
       when is_binary(resource) do
    current = resource_view(projection, resource)

    with true <- current.revision == old_revision and new_revision == old_revision + 1,
         true <- new_revision <= sequence,
         {:ok, fields} <- Values.apply_writes(current.fields, writes),
         :ok <- Values.resource_size(new_revision, fields) do
      {:ok, Map.put(projection.resources, resource, %{revision: new_revision, fields: fields}),
       projection.removal}
    else
      _ -> {:error, :malformed}
    end
  end

  defp apply_delta(_, _, _), do: {:error, :malformed}

  # The first row of an identity decides its provenance; a release keeps it.
  defp receipt(record, row, prior) do
    origin =
      cond do
        prior != nil -> prior.origin
        record.version == 2 -> 2
        true -> 1
      end

    case record.outcome do
      {:approval_pending, _} ->
        record
        |> Map.take([
          :identity,
          :descriptor,
          :canonical,
          :canonical_digest,
          :resource,
          :expected_revision,
          :payload,
          :portable_payload,
          :facts,
          :prepared,
          :mutation_binding,
          :decision,
          :outcome,
          :issued_at_ms
        ])
        |> Map.put(:origin, origin)

      outcome ->
        %{
          origin: origin,
          identity: record.identity,
          descriptor: record.descriptor,
          canonical_digest: record.canonical_digest,
          facts_digest: Values.digest(record.facts),
          outcome: outcome,
          issued_at_ms: record.issued_at_ms,
          item: if(record.outbox != nil and record.delta != :none, do: {row.sequence, row.nonce}),
          ask: ask_of(record.decision)
        }
    end
  end

  # A terminal ASK keeps its requirement (the line key) and the digest of the
  # binding its Approval request line holds.
  defp ask_of(%{verdict: :ask, requirement: requirement} = decision),
    do: {requirement, Values.digest(decision_binding(decision))}

  defp ask_of(_), do: nil

  def pending?(%{outcome: {:approval_pending, _}}), do: true
  def pending?(_), do: false

  defp valid_prepared(:none, nil, _canonical, _resource, _origin), do: :ok

  defp valid_prepared({writes, response}, binding, canonical, resource, origin) do
    with true <-
           (origin == 2 and Values.removal?(writes, resource)) or
             Values.normalize_writes(writes, resource, origin) == {:ok, writes},
         {:ok, value} <- Values.portable_value(response),
         true <- value == response,
         true <- binding == Codec.mutation_binding(canonical, writes, response),
         true <-
           byte_size(Codec.encode_term(response)) <= @max_response_bytes do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_prepared(_, _, _, _, _), do: {:error, :malformed}

  defp valid_decision(:none, _prepared, _identity, _resource, _portable_payload), do: :ok

  defp valid_decision(decision, prepared, identity, resource, portable_payload)
       when is_map(decision) and not is_struct(decision) do
    with true <-
           Values.exact_map_keys?(
             decision,
             [:verdict, :reason, :policy, :action, :permitted, :escrowed, :requirement, :rules]
           ),
         true <- decision.verdict in [:allow, :ask, :deny],
         {:ok, _} <- Authorization.validate_identity(decision.policy),
         {:ok, permitted} <- Authorization.validate_writes(decision.permitted, 0),
         true <- permitted == decision.permitted,
         {:ok, escrowed} <- Authorization.validate_writes(decision.escrowed, 0),
         true <- escrowed == decision.escrowed,
         :ok <- valid_decision_requirement(decision.requirement),
         {:ok, _rule_count} <-
           Values.bounded_list_length(decision.rules, Authorization.bounds().rules),
         true <-
           Enum.all?(decision.rules, fn rule ->
             match?({:ok, _}, Authorization.identity_field(rule, :rule_id, :invalid_input))
           end),
         :ok <- valid_decision_action(decision, prepared, identity, resource, portable_payload),
         :ok <- valid_decision_shape(decision) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp valid_decision(_, _, _, _, _), do: {:error, :malformed}

  defp valid_decision_requirement(nil), do: :ok

  defp valid_decision_requirement(requirement) do
    case Authorization.validate_requirement(requirement) do
      {:ok, ^requirement} -> :ok
      _ -> {:error, :malformed}
    end
  end

  defp valid_decision_action(%{action: nil} = decision, _prepared, _identity, _resource, _payload) do
    if decision.verdict == :deny and match?({:control_field, _}, decision.reason) and
         decision.permitted == [] and decision.escrowed == [] and decision.requirement == nil and
         decision.rules == [],
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_decision_action(decision, prepared, identity, resource, portable_payload) do
    with {:ok, action} <- Authorization.validate_action(decision.action),
         {writes, _response} <- prepared,
         true <- action.tenant == elem(identity, 0),
         true <- action.proposer == elem(identity, 1),
         true <- action.action_id == elem(identity, 2),
         true <- action.resource == resource,
         true <- action.payload == portable_payload,
         true <- action.writes == writes do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_decision_shape(%{verdict: :allow} = decision) do
    if decision.reason == :allowed and decision.requirement == nil and decision.escrowed == [] and
         is_map(decision.action) and decision.permitted == decision.action.writes,
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_decision_shape(%{verdict: :ask} = decision) do
    if decision.reason == {:ask, decision.requirement} and
         match?(%{scope: :once}, decision.requirement) and is_map(decision.action) and
         decision.permitted == [] and decision.escrowed == decision.action.writes,
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_decision_shape(%{verdict: :deny} = decision) do
    with :ok <- valid_authorization_reason(decision.reason),
         true <-
           decision.permitted == [] and decision.escrowed == [] and decision.requirement == nil,
         true <- decision.action != nil or match?({:control_field, _}, decision.reason) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_authorization_reason(:no_matching_rule), do: :ok
  defp valid_authorization_reason(:authority_exceeded), do: :ok

  defp valid_authorization_reason({:rule, rule}) do
    case Authorization.identity_field(rule, :rule_id, :invalid_input) do
      {:ok, _} -> :ok
      _ -> {:error, :malformed}
    end
  end

  defp valid_authorization_reason({:control_field, key}) do
    if key in Authorization.control_keys(), do: :ok, else: {:error, :malformed}
  end

  defp valid_authorization_reason(_), do: {:error, :malformed}

  defp valid_outcome(
         {:completed, %{revision: revision, response: response} = result},
         prepared,
         delta,
         decision
       ) do
    with true <- map_size(result) == 2,
         true <- Values.uint?(revision, 1, Values.max_i64()),
         true <- prepared != :none,
         true <- match?({_, ^response}, prepared),
         true <- delta_revision(delta) == revision,
         true <- decision_verdict?(decision, [:allow, :ask]),
         {:ok, portable_response} <- Values.portable_value(response),
         true <- portable_response == response do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_outcome(
         {:approval_pending, %{key: key, requirement: req} = pending},
         prepared,
         :none,
         %{verdict: :ask, requirement: req}
       ) do
    with true <- prepared != :none,
         true <- map_size(pending) == 2,
         {:ok, _} <- Values.approval_key(key),
         {:ok, req} <- Authorization.validate_requirement(req),
         true <- req.scope == :once do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_outcome({:denied, {:gate, code}}, _prepared, :none, :none),
    do: Values.valid_code(code)

  defp valid_outcome(
         {:denied, {:authorization, reason}},
         prepared,
         :none,
         %{verdict: :deny, reason: reason}
       )
       when prepared != :none,
       do: valid_authorization_reason(reason)

  defp valid_outcome({:conflict, :stale_revision}, _prepared, :none, decision),
    do:
      if(decision == :none or decision_verdict?(decision, [:ask]),
        do: :ok,
        else: {:error, :malformed}
      )

  defp valid_outcome({:conflict, {:domain, code}}, :none, :none, :none),
    do: Values.valid_code(code)

  defp valid_outcome({:refused, :domain_failure}, _prepared, :none, :none), do: :ok
  defp valid_outcome(_, _, _, _), do: {:error, :malformed}

  defp delta_revision({:remove, _resource, _old, absent}), do: absent

  defp delta_revision({resource, _old, new_revision, _writes}) when is_binary(resource),
    do: new_revision

  defp delta_revision(_), do: nil

  defp decision_verdict?(%{verdict: verdict}, allowed), do: verdict in allowed
  defp decision_verdict?(_, _), do: false

  defp valid_delta(:none, _prepared, _resource, _expected, _origin), do: :ok

  defp valid_delta(
         {:remove, delta_resource, old_revision, absent},
         {prepared_writes, _response},
         resource,
         expected,
         origin
       ) do
    if origin == 2 and Values.removal?(prepared_writes, resource) and delta_resource == resource and
         old_revision == expected and Values.uint?(absent, 1, Values.max_i64()),
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_delta(
         {delta_resource, old_revision, new_revision, delta_writes},
         {prepared_writes, _response},
         resource,
         expected,
         origin
       )
       when is_binary(delta_resource) do
    if delta_resource == resource and delta_writes == prepared_writes and old_revision == expected and
         new_revision == old_revision + 1 and new_revision <= Values.max_i64() and
         not (origin == 2 and Values.removal?(prepared_writes, resource)),
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_delta(_, _, _, _, _), do: {:error, :malformed}

  # ------------------------------------------------------------------ checkpoint

  @doc "Deterministic checkpoint model of the projection."
  def model(projection) do
    resources =
      projection.resources
      |> Enum.sort()
      |> Enum.map(fn {id, value} -> {id, value.revision, value.fields} end)

    receipts = projection.receipts |> Enum.sort() |> Enum.map(&elem(&1, 1))

    Codec.encode_model(
      projection.tenant,
      projection.removal,
      projection.watermark,
      projection.window,
      resources,
      receipts,
      projection.approval
    )
  end

  @doc "Bytes the Store counts against `max_checkpoint_bytes`, framing included."
  def checkpoint_size(projection, model) do
    frame = %{
      stream: projection.stream,
      sequence: 1,
      fold_version: Codec.checkpoint_version(),
      model: <<>>,
      cursor: {1, false, []},
      seen: %{1 => <<0::256>>},
      nonce: <<0::128>>
    }

    byte_size(StoreCodec.checkpoint_bytes(frame)) + byte_size(model) + 32
  end

  @doc "The Store checkpoint of the projection at its head, with one witness."
  def checkpoint(projection, model) do
    checkpoint = %{
      stream: projection.stream,
      sequence: projection.revision,
      fold_version: Codec.checkpoint_version(),
      model: model,
      cursor: {projection.revision, false, []},
      seen: %{projection.revision => projection.digest},
      nonce: :crypto.strong_rand_bytes(16)
    }

    Map.put(checkpoint, :digest, StoreCodec.hash(StoreCodec.checkpoint_bytes(checkpoint)))
  end

  @doc "True when `model` decodes and passes the loader's model checks at `projection`'s anchor."
  def valid_model?(model, projection) do
    with {:ok, decoded} <- Codec.decode_model(model),
         {:ok, _} <- from_model(decoded, projection.tenant, projection.stream, projection.revision) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc "True when `checkpoint` is a valid checkpoint of exactly this projection at its head."
  def represents?(checkpoint, projection, model) do
    is_map(checkpoint) and StoreCodec.checkpoint_valid?(checkpoint) and
      checkpoint.stream == projection.stream and checkpoint.sequence == projection.revision and
      checkpoint.fold_version == Codec.checkpoint_version() and
      checkpoint.cursor == {projection.revision, false, []} and
      checkpoint.seen == %{projection.revision => projection.digest} and
      checkpoint.model == model
  rescue
    _ -> false
  end

  defp from_checkpoint(checkpoint, tenant, stream, head) do
    with true <- StoreCodec.checkpoint_valid?(checkpoint),
         true <- checkpoint.stream == stream,
         true <- checkpoint.fold_version == Codec.checkpoint_version(),
         anchor = checkpoint.sequence,
         true <- anchor >= 1 and anchor >= head.low_water and anchor <= head.revision,
         true <- checkpoint.cursor == {anchor, false, []},
         [{^anchor, digest}] <- Map.to_list(checkpoint.seen),
         {:ok, model} <- Codec.decode_model(checkpoint.model),
         {:ok, projection} <- from_model(model, tenant, stream, anchor) do
      {:ok,
       %{projection | revision: anchor, digest: digest, anchor: anchor, low_water: head.low_water}}
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  catch
    _, _ -> :invalid
  end

  defp from_model(model, tenant, stream, anchor) do
    with true <- model.tenant == tenant,
         true <- Values.uint?(model.removal, 0, anchor),
         true <- Values.uint?(model.watermark, 0, Values.max_i64()),
         true <- model.window == nil or valid_window?(model.window),
         {:ok, resources} <- model_resources(model.resources, anchor),
         {:ok, receipts} <- model_receipts(model.receipts, tenant, stream, model, anchor),
         :ok <- valid_approval(model.approval, receipts, model.watermark, stream) do
      {:ok,
       %{
         new(tenant, stream)
         | removal: model.removal,
           watermark: model.watermark,
           window: model.window,
           resources: resources,
           receipts: receipts,
           approval: model.approval
       }}
    else
      _ -> :invalid
    end
  end

  defp model_resources(list, anchor) do
    if Values.proper_list?(list) do
      list
      |> Enum.reduce_while({:ok, %{}, nil}, fn
        {id, revision, fields}, {:ok, acc, last} ->
          if (last == nil or id > last) and valid_resource?(id, revision, fields, anchor),
            do: {:cont, {:ok, Map.put(acc, id, %{revision: revision, fields: fields}), id}},
            else: {:halt, :error}

        _, _ ->
          {:halt, :error}
      end)
      |> case do
        {:ok, resources, _last} -> {:ok, resources}
        _ -> :error
      end
    else
      :error
    end
  end

  defp valid_resource?(id, revision, fields, anchor) do
    match?({:ok, _}, Values.identity(id)) and Values.uint?(revision, 1, anchor) and
      is_map(fields) and not is_struct(fields) and map_size(fields) <= 64 and
      Enum.all?(fields, fn {name, value} ->
        match?({:ok, _}, Values.field_name(name)) and Values.portable_value(value) == {:ok, value}
      end) and Values.resource_size(revision, fields) == :ok
  end

  defp model_receipts(list, tenant, stream, model, anchor) do
    if Values.proper_list?(list) do
      list
      |> Enum.reduce_while({:ok, %{}, nil}, fn receipt, {:ok, acc, last} ->
        identity = is_map(receipt) and Map.get(receipt, :identity)

        if is_tuple(identity) and (last == nil or identity > last) and
             valid_receipt(receipt, tenant, stream, model, anchor) == :ok,
           do: {:cont, {:ok, Map.put(acc, identity, receipt), identity}},
           else: {:halt, :error}
      end)
      |> case do
        {:ok, receipts, _last} -> {:ok, receipts}
        _ -> :error
      end
    else
      :error
    end
  end

  @pending_keys [
    :origin,
    :identity,
    :descriptor,
    :canonical,
    :canonical_digest,
    :resource,
    :expected_revision,
    :payload,
    :portable_payload,
    :facts,
    :prepared,
    :mutation_binding,
    :decision,
    :outcome,
    :issued_at_ms
  ]
  @terminal_keys [
    :origin,
    :identity,
    :descriptor,
    :canonical_digest,
    :facts_digest,
    :outcome,
    :issued_at_ms,
    :item,
    :ask
  ]

  defp valid_receipt(
         %{outcome: {:approval_pending, pending}} = receipt,
         tenant,
         stream,
         model,
         _anchor
       ) do
    {_tenant, _actor, operation_id} = receipt.identity
    requirement = receipt.decision.requirement

    key =
      {Values.approval_owner(receipt.identity, stream), operation_id, requirement.name,
       requirement.version, 1}

    with true <- Values.exact_map_keys?(receipt, @pending_keys),
         :ok <- valid_origin(receipt, model),
         :ok <- valid_core(Map.put(receipt, :delta, :none), tenant, receipt.origin),
         true <- pending.key == key do
      :ok
    else
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp valid_receipt(receipt, tenant, _stream, model, anchor) when is_map(receipt) do
    with true <- Values.exact_map_keys?(receipt, @terminal_keys),
         :ok <- valid_origin(receipt, model),
         {:ok, {^tenant, _actor, _operation_id}} <- Values.validate_identity(receipt.identity),
         {:ok, _} <- Values.valid_descriptor_identity(receipt.descriptor),
         true <- digest?(receipt.canonical_digest) and digest?(receipt.facts_digest),
         :ok <- valid_terminal_outcome(receipt.outcome, anchor),
         :ok <- valid_item(receipt.item, anchor),
         true <- receipt.item == nil or match?({:completed, _}, receipt.outcome),
         :ok <- valid_ask(receipt.ask, receipt.outcome) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp valid_receipt(_, _, _, _, _), do: {:error, :malformed}

  defp valid_origin(%{origin: 1, issued_at_ms: nil}, _model), do: :ok

  defp valid_origin(%{origin: 2, issued_at_ms: issued}, %{watermark: w, window: {_window, skew}}) do
    if Values.uint?(issued, 0, Values.max_i64()) and issued <= w + skew,
      do: :ok,
      else: {:error, :malformed}
  end

  defp valid_origin(_, _), do: {:error, :malformed}

  defp digest?(value), do: is_binary(value) and byte_size(value) == 32

  defp valid_terminal_outcome(
         {:completed, %{revision: revision, response: response} = result},
         anchor
       ) do
    if map_size(result) == 2 and Values.uint?(revision, 1, anchor) and
         Values.portable_value(response) == {:ok, response} and
         byte_size(Codec.encode_term(response)) <= @max_response_bytes,
       do: :ok,
       else: {:error, :malformed}
  end

  defp valid_terminal_outcome({:denied, {:gate, code}}, _anchor), do: Values.valid_code(code)

  defp valid_terminal_outcome({:denied, {:authorization, reason}}, _anchor),
    do: valid_authorization_reason(reason)

  defp valid_terminal_outcome({:conflict, :stale_revision}, _anchor), do: :ok

  defp valid_terminal_outcome({:conflict, {:domain, code}}, _anchor),
    do: Values.valid_code(code)

  defp valid_terminal_outcome({:refused, :domain_failure}, _anchor), do: :ok
  defp valid_terminal_outcome(_, _), do: {:error, :malformed}

  defp valid_item(nil, _anchor), do: :ok

  defp valid_item({sequence, nonce}, anchor) do
    if Values.uint?(sequence, 1, anchor) and StoreCodec.nonce?(nonce),
      do: :ok,
      else: {:error, :malformed}
  end

  defp valid_item(_, _), do: {:error, :malformed}

  defp valid_ask(nil, _outcome), do: :ok

  defp valid_ask({requirement, binding_digest}, outcome) do
    with {:ok, ^requirement} <- Authorization.validate_requirement(requirement),
         true <- requirement.scope == :once,
         {:ok, _} <- Values.identity(requirement.name),
         true <- Values.uint?(requirement.version, 1, 2_147_483_647),
         true <- digest?(binding_digest),
         true <- match?({:completed, _}, outcome) or outcome == {:conflict, :stale_revision} do
      :ok
    else
      _ -> {:error, :malformed}
    end
  end

  defp valid_ask(_, _), do: {:error, :malformed}

  # The stored Approval state has no validator of its own (workflow/approval),
  # so it is checked here. It must be a state that this Piece's transitions,
  # retirement and prune at the watermark leave: one request line per retained
  # ASK receipt with that receipt's status and binding, the live release
  # records of released lines, their consumed keys in release order, and no
  # consent or revocation. Every entry must equal its canonical encoding, which
  # the public `Approval.apply_event/2` rebuilds on a one-line state, so the
  # decoded view determines the stored term exactly.
  defp valid_approval(%Approval.State{cure: cure} = state, receipts, watermark, stream) do
    with true <- map_size(state) == 2,
         {:ApprState, requests, [], releases, consumed, []} <- cure,
         true <- Enum.all?([requests, releases, consumed], &Values.proper_list?/1),
         true <- length(Enum.uniq(consumed)) == length(consumed),
         {:ok, view} <- approval_view(state),
         lines = expected_lines(receipts, stream),
         {:ok, released} <-
           valid_releases(
             Enum.reverse(releases),
             view.releases,
             Enum.reverse(consumed),
             lines,
             watermark
           ),
         {:ok, seen} <- valid_requests(Enum.reverse(requests), view.requests, lines, released),
         true <- map_size(seen) == map_size(lines) do
      :ok
    else
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp valid_approval(_, _, _, _), do: {:error, :malformed}

  defp approval_view(state) do
    {:ok, Approval.inspect_state(state)}
  rescue
    _ -> {:error, :malformed}
  end

  defp expected_lines(receipts, stream) do
    Enum.reduce(receipts, %{}, fn {identity, receipt}, lines ->
      case ask_requirement(receipt) do
        nil ->
          lines

        requirement ->
          key =
            {Values.approval_owner(identity, stream), elem(identity, 2), requirement.name,
             requirement.version, 1}

          Map.put(lines, key, {receipt, line_status(receipt)})
      end
    end)
  end

  defp ask_requirement(%{outcome: {:approval_pending, _}, decision: decision}),
    do: decision.requirement

  defp ask_requirement(%{ask: {requirement, _digest}}), do: requirement
  defp ask_requirement(_), do: nil

  defp line_status(%{outcome: {:approval_pending, _}}), do: :open
  defp line_status(%{outcome: {:completed, _}}), do: :released
  defp line_status(_), do: :open

  defp line_binding?(binding, %{outcome: {:approval_pending, _}} = receipt),
    do: binding == decision_binding(receipt.decision)

  defp line_binding?(binding, %{ask: {_requirement, digest}}),
    do: Values.digest(binding) == digest

  # Each release record (with its consumed key) is rebuilt by applying its own
  # request and release events to an empty state.
  defp valid_releases(entries, decoded, consumed, lines, watermark) do
    if length(entries) == length(decoded) and length(entries) == length(consumed) do
      Enum.zip([entries, decoded, consumed])
      |> Enum.reduce_while({:ok, %{}}, fn {entry, release, consumed_entry}, {:ok, acc} ->
        with {receipt, :released} <- Map.get(lines, release.key),
             false <- Map.has_key?(acc, release.key),
             true <- line_binding?(release.binding, receipt),
             {run, _action_id, _name, _version, _revision} = release.key,
             true <- release.run == run and release.root == run,
             true <- release_times?(release, receipt.origin, watermark),
             {:ok, open} <- apply_line(Approval.new(), {:requested, open_request(release)}),
             {:ok, done} <- apply_line(open, {:released, release, nil}),
             {:ApprState, [request_entry], [], [^entry], [^consumed_entry], []} <- done.cure do
          {:cont, {:ok, Map.put(acc, release.key, request_entry)}}
        else
          _ -> {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp open_request(release), do: %{key: release.key, binding: release.binding, status: :open}

  defp release_times?(release, origin, watermark) do
    evidence = release.evidence
    max_released = if origin == 2, do: watermark, else: Values.max_i64()

    evidence.scope == :once and evidence.decision == :approve and
      Values.uint?(release.released_at, 0, max_released) and
      evidence.issued_at <= release.released_at and evidence.expiry > watermark
  end

  # A request entry of a released line equals the entry its release produced;
  # when prune dropped that release record, a stand-in release rebuilds it (the
  # request entry holds no evidence).
  defp valid_requests(entries, decoded, lines, released) do
    if length(entries) == length(decoded) do
      Enum.zip(entries, decoded)
      |> Enum.reduce_while({:ok, %{}}, fn {entry, request}, {:ok, acc} ->
        with {receipt, status} <- Map.get(lines, request.key),
             false <- Map.has_key?(acc, request.key),
             true <- request.status == status,
             true <- line_binding?(request.binding, receipt),
             {:ok, ^entry} <- canonical_request(request, Map.get(released, request.key)) do
          {:cont, {:ok, Map.put(acc, request.key, true)}}
        else
          _ -> {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp canonical_request(%{status: :open} = request, nil) do
    with {:ok, open} <- apply_line(Approval.new(), {:requested, request}),
         {:ApprState, [entry], [], [], [], []} <- open.cure do
      {:ok, entry}
    end
  end

  defp canonical_request(%{status: :released}, entry) when entry != nil, do: {:ok, entry}

  defp canonical_request(%{status: :released} = request, nil) do
    {run, _action_id, _name, _version, _revision} = request.key

    evidence = %{
      verifier: "checkpoint",
      evidence_id: "checkpoint",
      reviewer: "checkpoint",
      request: request.key,
      decision: :approve,
      scope: :once,
      issued_at: 0,
      expiry: 1
    }

    release = %{
      key: request.key,
      binding: request.binding,
      writes: request.binding.escrowed,
      evidence: evidence,
      run: run,
      root: run,
      released_at: 0
    }

    with {:ok, open} <- apply_line(Approval.new(), {:requested, %{request | status: :open}}),
         {:ok, done} <- apply_line(open, {:released, release, nil}),
         {:ApprState, [entry], _, _, _, _} <- done.cure do
      {:ok, entry}
    end
  end

  defp canonical_request(_, _), do: :error

  defp apply_line(state, event) do
    case Approval.apply_event(state, event) do
      {:ok, next} -> {:ok, next}
      _ -> :error
    end
  end

  # ------------------------------------------------------------------ maintenance

  @doc "Terminal version 2 receipts whose issuance is outside the window at `watermark`."
  def time_evictable(projection, watermark) do
    case projection.window do
      {window_ms, _skew} ->
        for {identity, receipt} <- projection.receipts,
            receipt.origin == 2 and not pending?(receipt) and
              receipt.issued_at_ms <= watermark - window_ms,
            do: {identity, receipt}

      nil ->
        []
    end
  end

  @doc """
  Drop the evicted receipts, retire the Approval lines of the evicted ASK
  operations, then prune the Approval state at the committed watermark.
  """
  def compact(projection, evicted) do
    lines =
      for identity <- evicted,
          ask_requirement(Map.fetch!(projection.receipts, identity)) != nil,
          do: {Values.approval_owner(identity, projection.stream), elem(identity, 2)}

    with {:ok, approval} <- retire(projection.approval, lines),
         {:ok, approval} <- Approval.prune(approval, projection.watermark) do
      {:ok, %{projection | receipts: Map.drop(projection.receipts, evicted), approval: approval}}
    else
      _ -> {:error, :malformed}
    end
  end

  defp retire(state, []), do: {:ok, state}

  defp retire(state, lines) do
    lines
    |> Enum.chunk_every(@max_lines)
    |> Enum.reduce_while({:ok, state}, fn chunk, {:ok, current} ->
      case Approval.retire(current, chunk) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "A version 1 maintenance marker row at the next sequence."
  def marker_row(projection, watermark) do
    row = %Record{
      stream: projection.stream,
      sequence: projection.revision + 1,
      kind: @marker_kind,
      schema_version: 1,
      payload: Codec.encode_marker(watermark),
      nonce: :crypto.strong_rand_bytes(16)
    }

    %{row | digest: Log.digest(row)}
  end
end
