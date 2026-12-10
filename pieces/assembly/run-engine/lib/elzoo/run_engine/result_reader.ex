# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunEngine.ResultReader do
  alias Elzoo.{DurableLog, DurableUnit}

  @record_bytes 16_777_216
  @completion_keys [:action_id, :attempt_id, :operation_id, :run_id]
  @initial_state %{version: 1, control: nil, slots: %{}, requests: %{}}
  # The folds that can have recorded a step (ELZ-430): this one and the fold before it.
  # The state's shape does not show which one did, so a replayed step is accepted when it
  # equals the projection of one of them exactly.
  @folds [:current, :base]
  @event_wait_protected_fields [
    :action_id,
    :kind,
    :attempt_id,
    :callable,
    :phase,
    :outcome,
    :close_reason,
    :event_source_id,
    :event_source_version,
    :event_cursor,
    :event_ticket,
    :activation_id,
    :activation_at_ms,
    :deadline_ms,
    :event_receipt
  ]

  # The prefix keeps only verified Unit history and the identity of the Store
  # that attested it. Ordinary replay is never a source of this state. A budget
  # marker is separate: it suppresses repeated optional builds, never a reader.
  def advance_prefix(
        store,
        stream,
        run_id,
        retention,
        bindings,
        audit,
        operator,
        previous,
        exhausted,
        limits
      ) do
    fold = DurableUnit.fold(operator: operator, retention_count: retention)

    if exhausted do
      refresh_exhaustion(exhausted, store, stream, run_id, limits, fold)
    else
      build_prefix(store, stream, run_id, bindings, audit, operator, previous, limits, fold)
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp build_prefix(store, stream, run_id, bindings, audit, operator, previous, limits, fold) do
    version = elem(operator, 2).version

    initial =
      previous ||
        %{
          head: %{revision: 0},
          model: fold.initial,
          candidates: %{},
          counters: %{records: 0, bytes: 0},
          transcript: %{run_id: run_id, entries: []}
        }

    sequence = initial.head.revision + 1
    first_limit = page_limit(limits, initial.counters)

    with {:ok, rows, head, identity} <- attested_page(store, stream, sequence, first_limit),
         :ok <- unit_head(head),
         true <- reusable_prefix?(previous, store, stream, run_id, head, identity),
         page <- fn read_store, read_stream, from, limit ->
           if from == sequence do
             {:ok, rows, head}
           else
             case attested_page(read_store, read_stream, from, limit) do
               {:ok, page_rows, page_head, ^identity} -> {:ok, page_rows, page_head}
               _ -> {:error, :prefix_changed}
             end
           end
         end do
      snapshot = %{store: store, stream: stream, head: head, identity: identity}

      case read_unit_history(
             store,
             stream,
             sequence,
             head,
             fold,
             version,
             bindings,
             audit,
             limits,
             initial.counters,
             initial.model,
             initial.candidates,
             initial.transcript,
             page,
             true
           ) do
        {:ok, model, candidates, counters, ^head, transcript} ->
          if is_nil(model.pending) and valid_model_version?(model, version) and
               prefix_stable?(snapshot) do
            Map.merge(snapshot, %{
              model: model,
              candidates: candidates,
              counters: counters,
              transcript: transcript
            })
          end

        {:prefix_budget, charged} ->
          if prefix_stable?(snapshot) do
            {:budget_exhausted,
             Map.merge(snapshot, %{run_id: run_id, limits: limits, charged: charged})}
          end

        _ ->
          nil
      end
    else
      {:error, :prefix_identity_unsupported} -> :unsupported
      _ -> nil
    end
  end

  # The original budget failure was on a validated row of the stable attested
  # history. An unchanged identity, zero low-water and a nondecreasing head
  # preserve that lower bound. Observe the new head and recheck its empty tail;
  # a failed observation drops the marker, not just the reusable fold.
  defp refresh_exhaustion(
         %{
           store: store,
           stream: stream,
           run_id: run_id,
           limits: limits,
           charged: charged,
           head: before,
           identity: identity
         } = marker,
         store,
         stream,
         run_id,
         limits,
         fold
       ) do
    with :ok <- unit_head(before),
         true <- valid_exhaustion?(charged, limits, before, stream),
         from = before.revision + 1,
         {:ok, rows, head, ^identity} <- attested_page(store, stream, from, 1),
         :ok <- unit_head(head),
         true <- head.revision >= before.revision and head.capabilities == before.capabilities,
         :ok <- exhaustion_page(rows, head, stream, from, fold),
         current = %{marker | head: head},
         true <- prefix_stable?(current) do
      {:budget_exhausted, current}
    else
      {:error, :prefix_identity_unsupported} -> :unsupported
      _ -> nil
    end
  end

  defp refresh_exhaustion(_, _, _, _, _, _), do: nil

  defp valid_exhaustion?(%{records: records, bytes: bytes}, limits, head, stream)
       when is_integer(records) and records > 0 and is_integer(bytes) and bytes > 0 do
    # The charge that crossed the budget contains exactly one more valid row
    # than the preceding, within-budget charge. Use the ordinary canonical
    # framing and the Unit's two row kinds and payload bound, rather than a
    # claimed byte total that this many rows could never hold.
    frame = %{
      stream: stream,
      sequence: 1,
      kind: "input",
      schema_version: 1,
      nonce: <<0::128>>,
      payload: <<>>
    }

    least = byte_size(DurableLog.canonical_bytes(frame))
    most = byte_size(DurableLog.canonical_bytes(%{frame | kind: "result"})) + @record_bytes
    prior_least = (records - 1) * least
    prior_most = min((records - 1) * most, limits.max_bytes)

    records <= head.revision and records <= limits.max_records + 1 and
      prior_least <= prior_most and bytes >= prior_least + least and
      bytes <= prior_most + most and
      (records > limits.max_records or bytes > limits.max_bytes)
  end

  defp valid_exhaustion?(_, _, _, _), do: false

  defp exhaustion_page([], head, _, from, _) when from > head.revision, do: :ok

  defp exhaustion_page([row], head, stream, from, fold) when from <= head.revision,
    do: valid_row(row, stream, from, fold)

  defp exhaustion_page(_, _, _, _, _), do: {:error, :history}

  defp reusable_prefix?(nil, _, _, _, _, _), do: true

  defp reusable_prefix?(previous, store, stream, run_id, head, identity) do
    previous.store == store and previous.stream == stream and
      previous.transcript.run_id == run_id and previous.identity == identity and
      previous.head.revision <= head.revision and
      previous.head.capabilities == head.capabilities
  end

  def prefix_stable?(%{store: store, stream: stream, head: expected, identity: identity}) do
    case attested_page(store, stream, expected.revision + 1, 1) do
      {:ok, [], head, ^identity} -> stable_head(expected, head) == :ok
      _ -> false
    end
  end

  defp page_limit(limits, counters),
    do: min(64, max(1, limits.max_records - counters.records + 1))

  defp attested_page(store, stream, sequence, limit) do
    case DurableLog.read_with_prefix_identity(store, stream, sequence, limit) do
      {:ok, rows, head, identity} when is_list(rows) and is_map(head) ->
        {:ok, rows, head, identity}

      {:error, :prefix_identity_unsupported} = unsupported ->
        unsupported

      _ ->
        {:error, :prefix_changed}
    end
  rescue
    _ -> {:error, :prefix_changed}
  catch
    _, _ -> {:error, :prefix_changed}
  end

  def event_waits(unit_store, unit_stream, owner, retention, limits, bindings, audit, operator) do
    with {:ok, waits, nil} <-
           read_retained(
             unit_store,
             unit_stream,
             owner,
             retention,
             limits,
             bindings,
             audit,
             operator,
             nil,
             nil
           ) do
      {:ok, %{run_id: owner.id, attempt_id: owner.current_attempt, waits: waits}}
    end
  end

  def transcript(
        unit_store,
        unit_stream,
        owner,
        retention,
        limits,
        bindings,
        audit,
        operator,
        prefix \\ nil
      ) do
    transcript = %{run_id: owner.id, entries: []}

    with {:ok, _waits, transcript} <-
           read_retained(
             unit_store,
             unit_stream,
             owner,
             retention,
             limits,
             bindings,
             audit,
             operator,
             transcript,
             prefix
           ) do
      {:ok, %{run_id: owner.id, entries: Enum.reverse(transcript.entries)}}
    end
  end

  # `transcript` is nil for event_waits; for transcript/8 it collects the entries
  # of each committed record of the scoped Run during the same fold.
  defp read_retained(
         unit_store,
         unit_stream,
         owner,
         retention,
         limits,
         bindings,
         audit,
         operator,
         transcript,
         prefix
       ) do
    fold = DurableUnit.fold(operator: operator, retention_count: retention)
    version = elem(operator, 2).version

    with {:ok, model, provenance, counters, unit_head, transcript} <-
           load_unit_history(
             unit_store,
             unit_stream,
             fold,
             version,
             bindings,
             audit,
             limits,
             transcript,
             prefix
           ),
         :ok <- if(is_nil(model.pending), do: :ok, else: {:error, :history}),
         :ok <-
           if(valid_model_version?(model, version),
             do: :ok,
             else: {:error, :history}
           ),
         true <- model.state.control.run_id == owner.id,
         true <- model.state.control.operation_id == owner.operation_id,
         true <- model.state.control.attempt_id == owner.current_attempt,
         {:ok, waits} <- project_event_waits(model.state, provenance, owner, bindings, audit),
         {:ok, _counters} <-
           recheck_unit_head(
             unit_store,
             unit_stream,
             unit_head,
             limits,
             counters
           ) do
      {:ok, waits, transcript}
    else
      false -> {:error, :unavailable}
      {:error, _} = error -> error
      _ -> {:error, :history}
    end
  rescue
    _ -> {:error, :history}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :history}
  end

  defp project_event_waits(state, provenance, owner, bindings, audit) do
    control = state.control

    with :ok <- valid_audit_control(control, owner, audit),
         {:ok, waits} <-
           state.slots
           |> Enum.filter(fn {_, slot} ->
             slot.kind == "wait_event" and
               (slot.phase == :waiting or not is_nil(slot[:activation_id])) and
               slot.attempt_id == owner.current_attempt
           end)
           |> Enum.sort_by(&elem(&1, 0))
           |> Enum.reduce_while({:ok, []}, fn {key, slot}, {:ok, acc} ->
             case project_event_wait(state, provenance, owner, key, slot, bindings, audit) do
               {:ok, wait} -> {:cont, {:ok, [wait | acc]}}
               {:error, _} = error -> {:halt, error}
             end
           end),
         true <- length(waits) <= 64 * control.cap do
      {:ok, Enum.reverse(waits)}
    else
      false -> {:error, :read_limit}
      {:error, _} = error -> error
      _ -> {:error, :history}
    end
  rescue
    _ -> {:error, :history}
  end

  defp project_event_wait(state, provenance, owner, key, slot, _bindings, audit) do
    control = state.control
    activation = Map.get(provenance, {:activation, owner.id, slot.attempt_id, key})
    settlement = Map.get(provenance, {owner.id, slot.attempt_id, key})

    with %{
           source_id: source_id,
           source_version: source_version,
           ticket: ticket,
           cursor: cursor,
           deadline_ms: deadline,
           activation_id: activation_id,
           activation_at_ms: activation_at
         } <- activation,
         true <- slot.phase in [:waiting, :settled],
         true <- slot.activation_id == activation_id and slot.activation_at_ms == activation_at,
         true <- slot.event_source_id == source_id and slot.event_source_version == source_version,
         true <- slot.event_ticket == ticket and slot.event_cursor == cursor,
         true <- slot.deadline_ms == deadline,
         :ok <- valid_activation_projection(activation, control, slot, owner, audit, key),
         {:ok, accepted_event} <- accepted_event_projection(slot, settlement),
         {:ok, status, outcome} <- projected_wait_state(control, owner, slot) do
      {:ok,
       %{
         occurrence: key,
         action_id: slot.action_id,
         source_id: source_id,
         correlation_id: ticket,
         cursor: cursor,
         deadline_ms: deadline,
         status: status,
         outcome: outcome,
         accepted_event: accepted_event
       }}
    else
      _ -> {:error, :history}
    end
  end

  defp accepted_event_projection(slot, settlement) when is_map(slot) do
    receipt = Map.get(slot, :event_receipt)

    cond do
      slot.phase == :waiting and is_nil(slot[:outcome]) and is_nil(receipt) and is_nil(settlement) ->
        {:ok, nil}

      slot.phase == :settled and slot.outcome == "completed" and
        is_map(receipt) and not is_struct(receipt) and map_size(receipt) == 2 and
        Enum.sort(Map.keys(receipt)) == [:input_id, :sequence] and
        is_map(settlement) and is_map(settlement[:accepted_event]) ->
        event = settlement.accepted_event

        if Map.keys(event) |> Enum.sort() == [:event_id, :input_id, :sequence] and
             is_binary(event.event_id) and is_binary(event.input_id) and
             receipt.input_id == event.input_id and receipt.sequence == event.sequence and
             is_integer(event.sequence) and event.sequence > 0 do
          {:ok, event}
        else
          {:error, :history}
        end

      slot.phase == :settled and is_binary(slot.outcome) and slot.outcome != "completed" and
        is_nil(receipt) and
          (is_nil(settlement) or settlement[:accepted_event] == nil) ->
        {:ok, nil}

      true ->
        {:error, :history}
    end
  end

  def read(
        unit_store,
        unit_stream,
        evidence_store,
        evidence_stream,
        owner,
        retention,
        limits,
        bindings,
        audit,
        operator,
        prefix \\ nil
      ) do
    with {:ok, model, candidates, counters, unit_head} <-
           read_history(
             unit_store,
             unit_stream,
             owner,
             retention,
             limits,
             bindings,
             audit,
             operator,
             prefix
           ),
         {:ok, source} <- completed_source(model.state, candidates, owner, bindings) do
      read_evidence(
        {unit_store, unit_stream, unit_head},
        {evidence_store, evidence_stream},
        owner,
        source,
        limits,
        counters
      )
    end
  rescue
    _ -> {:error, :history}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :history}
  end

  # An owner `:failed`: `{:ok, :plain}` when the verified history holds no root failure
  # of the Run, else that failure once it and the owner's evidence row agree.
  # `owner_valid?` is the owner's evidence check of the completed reader.
  def read_failed(
        unit_store,
        unit_stream,
        evidence_store,
        evidence_stream,
        owner,
        owner_valid?,
        retention,
        limits,
        bindings,
        audit,
        operator,
        prefix \\ nil
      ) do
    with {:ok, model, candidates, counters, unit_head} <-
           read_history(
             unit_store,
             unit_stream,
             owner,
             retention,
             limits,
             bindings,
             audit,
             operator,
             prefix
           ),
         {:ok, failure} <- failed_source(model.state, candidates, owner, owner_valid?) do
      if is_nil(failure) do
        with {:ok, _counters} <-
               recheck_unit_head(
                 unit_store,
                 unit_stream,
                 unit_head,
                 limits,
                 counters
               ),
             do: {:ok, :plain}
      else
        read_evidence(
          {unit_store, unit_stream, unit_head},
          {evidence_store, evidence_stream},
          owner,
          failure,
          limits,
          counters
        )
      end
    end
  rescue
    _ -> {:error, :history}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :history}
  end

  # The whole retained Unit history, folded, paired and verified against the owner.
  defp read_history(
         unit_store,
         unit_stream,
         owner,
         retention,
         limits,
         bindings,
         audit,
         operator,
         prefix
       ) do
    fold = DurableUnit.fold(operator: operator, retention_count: retention)
    version = elem(operator, 2).version

    with {:ok, model, candidates, counters, unit_head, nil} <-
           load_unit_history(
             unit_store,
             unit_stream,
             fold,
             version,
             bindings,
             audit,
             limits,
             nil,
             prefix
           ),
         :ok <- if(is_nil(model.pending), do: :ok, else: {:error, :history}),
         :ok <- if(valid_model_version?(model, version), do: :ok, else: {:error, :history}),
         {:ok, _waits} <- project_event_waits(model.state, candidates, owner, bindings, audit) do
      {:ok, model, candidates, counters, unit_head}
    else
      {:error, _} = error -> error
      _ -> {:error, :history}
    end
  end

  # The canonical evidence row that the owner names, then both stream heads again.
  defp read_evidence(
         {unit_store, unit_stream, unit_head},
         {evidence_store, evidence_stream},
         owner,
         source,
         limits,
         counters
       ) do
    with {:ok, completion, counters, evidence_head} <-
           read_completion(
             evidence_store,
             evidence_stream,
             owner.evidence_ref.sequence,
             owner,
             source,
             limits,
             counters
           ),
         {:ok, counters} <-
           recheck_unit_head(
             unit_store,
             unit_stream,
             unit_head,
             limits,
             counters
           ),
         {:ok, _counters} <-
           recheck_head(
             evidence_store,
             evidence_stream,
             evidence_head.revision + 1,
             evidence_head,
             limits,
             counters
           ),
         true <- completion.action_id == source.action_id do
      {:ok, source}
    else
      false -> {:error, :completion_mismatch}
      {:error, _} = error -> error
    end
  end

  defp load_unit_history(store, stream, fold, version, bindings, audit, limits, transcript, nil) do
    read_unit_history(
      store,
      stream,
      1,
      nil,
      fold,
      version,
      bindings,
      audit,
      limits,
      %{records: 0, bytes: 0},
      fold.initial,
      %{},
      transcript
    )
  end

  defp load_unit_history(store, stream, _, _, _, _, limits, transcript, prefix) do
    cond do
      prefix.store != store or prefix.stream != stream or
          (transcript != nil and prefix.transcript.run_id != transcript.run_id) ->
        {:error, :prefix_changed}

      prefix.counters.records > limits.max_records or prefix.counters.bytes > limits.max_bytes ->
        {:error, :read_limit}

      true ->
        transcript = if transcript, do: prefix.transcript

        {:ok, prefix.model, prefix.candidates, prefix.counters,
         {:attested, prefix.head, prefix.identity}, transcript}
    end
  end

  defp recheck_unit_head(store, stream, {:attested, head, identity}, _limits, counters) do
    prefix = %{store: store, stream: stream, head: head, identity: identity}
    if prefix_stable?(prefix), do: {:ok, counters}, else: {:error, :prefix_changed}
  end

  defp recheck_unit_head(store, stream, head, limits, counters),
    do: recheck_head(store, stream, head.revision + 1, head, limits, counters)

  defp read_unit_history(
         store,
         stream,
         sequence,
         head,
         fold,
         version,
         bindings,
         audit,
         limits,
         counters,
         model,
         candidates,
         transcript,
         page_reader \\ &read_page/4,
         mark_budget? \\ false
       ) do
    limit = page_limit(limits, counters)

    with {:ok, rows, current_head} <- page_reader.(store, stream, sequence, limit),
         :ok <- unit_head(current_head),
         :ok <- stable_head(head, current_head),
         :ok <- if(valid_model_version?(model, version), do: :ok, else: {:error, :history}) do
      head = head || current_head

      cond do
        sequence > head.revision ->
          if rows == [],
            do: {:ok, model, candidates, counters, head, transcript},
            else: {:error, :history}

        rows == [] or length(rows) > min(limit, head.revision - sequence + 1) ->
          {:error, :history}

        true ->
          case fold_unit_page(
                 rows,
                 stream,
                 sequence,
                 fold,
                 version,
                 bindings,
                 audit,
                 limits,
                 counters,
                 model,
                 candidates,
                 transcript,
                 mark_budget?
               ) do
            {:ok, next_seq, counters, next, candidates, transcript} ->
              read_unit_history(
                store,
                stream,
                next_seq,
                head,
                fold,
                version,
                bindings,
                audit,
                limits,
                counters,
                next,
                candidates,
                transcript,
                page_reader,
                mark_budget?
              )

            other ->
              other
          end
      end
    end
  end

  defp fold_unit_page(
         rows,
         stream,
         sequence,
         fold,
         version,
         bindings,
         audit,
         limits,
         counters,
         model,
         candidates,
         transcript,
         mark_budget?
       ) do
    Enum.reduce_while(
      rows,
      {:ok, sequence, counters, model, candidates, transcript},
      fn row, {:ok, seq, acc_counters, acc_model, acc_candidates, acc_transcript} ->
        with {:ok, next_counters} <- charge(row, acc_counters, limits),
             :ok <- valid_row(row, stream, seq, fold),
             {:ok, next_model, next_candidates} <-
               reduce_row(row, acc_model, acc_candidates, fold, version, bindings, audit),
             {:ok, next_transcript} <- transcript_step(acc_transcript, row, acc_model, next_model) do
          {:cont, {:ok, seq + 1, next_counters, next_model, next_candidates, next_transcript}}
        else
          {:error, :read_limit} = error ->
            if mark_budget? and valid_row(row, stream, seq, fold) == :ok do
              {:halt,
               {:prefix_budget,
                %{
                  records: acc_counters.records + 1,
                  bytes: acc_counters.bytes + :erlang.iolist_size(DurableLog.canonical_bytes(row))
                }}}
            else
              {:halt, error}
            end

          error ->
            {:halt, error}
        end
      end
    )
  end

  defp reduce_row(
         %{kind: "input", payload: payload} = row,
         model,
         candidates,
         fold,
         version,
         _bindings,
         _audit
       ) do
    true = valid_input_wire_version?(payload, version)
    next = fold.reduce.(model, row.kind, row.schema_version, row.payload)
    if valid_model_version?(next, version), do: {:ok, next, candidates}, else: {:error, :history}
  rescue
    _ -> {:error, :history}
  catch
    _, _ -> {:error, :history}
  end

  defp reduce_row(
         %{kind: "result"} = row,
         model,
         candidates,
         fold,
         version,
         bindings,
         audit
       ) do
    before = model
    true = valid_result_wire_version?(row.payload, version)
    next = fold.reduce.(model, row.kind, row.schema_version, row.payload)

    with true <- valid_model_version?(next, version),
         {:ok, candidates} <- accepted_activation(before, next, candidates, version, audit),
         :ok <- validate_event_wait_transition(before, next, candidates, version),
         :ok <- validate_stop_mark(before, next),
         :ok <- validate_new_mark(before, next, version),
         {:ok, candidates} <- accepted_failure(before, next, candidates) do
      candidates =
        case accepted_settlement(before, next, candidates, version, bindings, audit) do
          {:ok, key, candidate} ->
            Map.put_new(candidates, {candidate.run_id, candidate.attempt_id, key}, candidate)

          :none ->
            candidates
        end

      {:ok, next, candidates}
    else
      _ -> {:error, :history}
    end
  rescue
    _ -> {:error, :history}
  catch
    _, _ -> {:error, :history}
  end

  defp reduce_row(_, _, _, _, _, _, _), do: {:error, :history}

  # A root failure: a :finish record with no source whose pure fold, replayed on the
  # state before it, gives exactly the recorded state under a fold that can have recorded
  # it (replays_exactly?/3) and settles a root finish that names no action. Such a record
  # that changed nothing (not permitted at its time) is not one. Every other step into a
  # pending `:failed` stop, and such a record whose replay differs, is damaged history.
  # While a stop is pending, a record that changes the pending stop, its mark, its
  # completion or the Attempt, and a Run view that ends the Run or changes the Attempt,
  # are replayed the same way, in v1 too; so is every terminal Run view, with or without
  # a pending stop.
  defp accepted_failure(
         %{pending: {_input_id, record}, state: before},
         %{state: after_state},
         candidates
       )
       when is_map(record) do
    case record do
      %{kind: :finish, source: nil, occurrence: key} ->
        if replays_exactly?(before, record, after_state) do
          if after_state === before,
            do: {:ok, candidates},
            else: failure_candidate(before, after_state, key, candidates)
        else
          {:error, :history}
        end

      _ ->
        cond do
          failure_pending?(after_state) and not failure_pending?(before) ->
            {:error, :history}

          terminal_view?(record) or
              (stop_pending(before) != nil and
                 (stop_facts(before) != stop_facts(after_state) or
                    ends_or_changes?(record, before))) ->
            if replays_exactly?(before, record, after_state),
              do: {:ok, candidates},
              else: {:error, :history}

          true ->
            {:ok, candidates}
        end
    end
  rescue
    _ -> {:error, :history}
  end

  defp accepted_failure(_, _, candidates), do: {:ok, candidates}

  defp failure_pending?(state), do: stop_pending(state) == :failed
  defp stop_pending(state), do: get_in(state, [:control, :stop_pending])
  defp attempt(state), do: get_in(state, [:control, :attempt_id])

  # A Run view that ends the Run or changes the Attempt ends or drops a pending stop.
  defp ends_or_changes?(%{kind: :run_view, view: view}, before) when is_map(view),
    do: not is_nil(Map.get(view, :outcome)) or Map.get(view, :current_attempt) != attempt(before)

  defp ends_or_changes?(_record, _before), do: false

  # A terminal Run view: each one is replayed, with or without a pending stop.
  defp terminal_view?(%{kind: :run_view, view: view}) when is_map(view),
    do: not is_nil(Map.get(view, :outcome))

  defp terminal_view?(_record), do: false

  # The stop, its mark (its presence and value), its completion and the Attempt: a step
  # that changes them while a stop is pending is replayed.
  defp stop_facts(state),
    do:
      {stop_pending(state), Map.fetch(state.control, :stop_attempt),
       get_in(state, [:control, :completion]), attempt(state)}

  # The recorded step equals (===) the projection of the step under one of @folds.
  defp replays_exactly?(before, record, after_state) do
    Enum.any?(@folds, fn fold ->
      case Elzoo.RunEngine.project_event_wait_transition(before, record, fold) do
        {:ok, projected} -> projected === after_state
        _ -> false
      end
    end)
  end

  # The stop's mark of every recorded step, in v1 and v2: its presence and value are the
  # ones that a fold leaves after that step (stop_mark?/2), so a mark that neither fold
  # wrote is damaged history, also while its stop stays pending.
  defp validate_stop_mark(%{state: before}, %{state: after_state})
       when is_map(before) and is_map(after_state) do
    if Elzoo.RunEngine.stop_mark?(before, after_state), do: :ok, else: {:error, :history}
  end

  defp validate_stop_mark(_, _), do: {:error, :history}

  # A mark that a step adds or changes is checked against the step's own record, not only
  # against its result (ELZ-430): in v1, which replays no step that sets a stop, the close
  # markers of the record's projection under one of @folds (the pending stop and the mark
  # among them; valid_event_wait_close_transition?/4) must be the recorded ones. A v2 step
  # passes the same check at every record (validate_event_wait_transition/4).
  defp validate_new_mark(%{pending: {_input_id, record}, state: before}, %{state: after_state}, 1)
       when is_map(record) and is_map(before) and is_map(after_state) do
    mark = Map.fetch(after_state.control, :stop_attempt)
    kept = if is_map(before.control), do: Map.fetch(before.control, :stop_attempt), else: :error

    cond do
      mark == :error or mark === kept ->
        :ok

      Enum.any?(
        @folds,
        &(Elzoo.RunEngine.valid_event_wait_close_transition?(before, record, after_state, &1) ==
              :ok)
      ) ->
        :ok

      true ->
        {:error, :history}
    end
  end

  defp validate_new_mark(_, _, _), do: :ok

  # The checks of one root failure against the state before and after it: a root finish
  # of the current Attempt, admitted as the pattern asked for it, naming no action, now
  # settled completed as the Run's completion with the :failed stop pending.
  defp failure_candidate(before, after_state, key, candidates) do
    slot = Map.get(before.slots, key)
    after_slot = Map.get(after_state.slots, key)
    control = after_state.control

    with %{kind: "finish", callable: "root", phase: :ready} <- slot,
         true <- slot.attempt_id == before.control.attempt_id,
         {:ok, action} <- original_action(before, key),
         true <- action === slot[:action] and action["id"] === slot.action_id,
         true <- action["kind"] == "finish",
         false <- match?(%{"payload" => %{"action_id" => id}} when not is_nil(id), action),
         %{phase: :settled, outcome: "completed"} <- after_slot,
         true <- after_slot.action_id == slot.action_id and after_slot.kind == slot.kind,
         true <- after_slot.attempt_id == slot.attempt_id,
         true <- control.completion == key and control.stop_pending == :failed,
         true <- control.generation_closed do
      failure = %{
        key: key,
        run_id: before.control.run_id,
        attempt_id: slot.attempt_id,
        operation_id: before.control.operation_id,
        action_id: slot.action_id,
        schema_id: action["schema_id"],
        schema_version: action["schema_version"],
        payload: action["payload"]
      }

      {:ok, Map.put(candidates, {:failure, failure.run_id, failure.attempt_id, key}, failure)}
    else
      _ -> {:error, :history}
    end
  end

  # The action at its index of the request frame: the request cache keeps the frame
  # while a slot of that request is not yet under way, as a finish in `ready` is not.
  defp original_action(state, {request, index}) do
    with encoded when is_binary(encoded) <- Map.get(state.requests, request),
         {:ok, frame} <- Jason.decode(encoded),
         true <- Elzoo.RunEngine.HistoryVersion.valid_request_frame?(frame, state.version),
         actions when is_list(actions) <- Map.get(frame, "actions"),
         action when is_map(action) <- Enum.at(actions, index) do
      {:ok, action}
    else
      _ -> :error
    end
  end

  # Transcript entries of one committed record: the change of the folded state that
  # the record makes, read together with the record. Nothing is called or stepped.
  # Only the scoped Run's records give entries: an earlier Run on the Unit is
  # folded, and a protocol record of another Run (a late input) gives none.
  defp transcript_step(nil, _row, _before, _next), do: {:ok, nil}
  defp transcript_step(transcript, %{kind: "input"}, _before, _next), do: {:ok, transcript}

  defp transcript_step(
         transcript,
         %{kind: "result", sequence: sequence},
         %{pending: {input_id, record}, state: before},
         %{state: after_state}
       ) do
    run_id = transcript.run_id

    if get_in(after_state, [:control, :run_id]) == run_id and
         (record.kind != :protocol or record.run_id == run_id) do
      before = if get_in(before, [:control, :run_id]) == run_id, do: before, else: nil
      entries = transcript_entries(sequence - 1, input_id, record, before, after_state)
      {:ok, %{transcript | entries: Enum.reverse(entries, transcript.entries)}}
    else
      {:ok, transcript}
    end
  end

  defp transcript_entries(sequence, input_id, record, before, after_state) do
    base = %{sequence: sequence, at_ms: transcript_at(record)}
    before_slots = if before, do: before.slots, else: %{}
    before_callables = if before, do: before.control.callables, else: %{}
    slots = Enum.sort(after_state.slots)
    changed = fn key -> Map.get(before_slots, key) end
    input = if record.kind == :protocol, do: transcript_input(record.input)

    inputs =
      if record.kind == :protocol,
        do: [%{type: :input, input_id: input_id, kind: input["kind"]}],
        else: []

    gates =
      for {key, slot} <- slots,
          record.kind == :gate,
          was = changed.(key),
          is_map(was) and is_nil(was.verdict) and is_map(slot.verdict),
          do: Map.merge(%{type: :gate, occurrence: key}, slot.verdict)

    actions =
      for {key, slot} <- slots,
          record.kind == :admission and key == record.occurrence,
          match?(%{phase: :allowed}, changed.(key)) and slot.phase == :authorizing do
        action = record.facts.action

        %{
          type: :action,
          occurrence: key,
          path: transcript_path(after_state, slot.callable),
          attempt_id: slot.attempt_id,
          kind: slot.kind,
          action_id: slot.action_id,
          schema_id: action["schema_id"],
          schema_version: action["schema_version"],
          payload: action["payload"]
        }
      end

    authorizations =
      for {key, slot} <- slots,
          record.kind == :authorization and key == record.occurrence,
          match?(%{phase: :authorizing}, changed.(key)) and slot.phase != :authorizing do
        {verdict, policy} =
          case record.decision do
            %{verdict: verdict, policy: policy} when verdict in [:allow, :ask, :deny] ->
              {verdict, Map.take(policy, [:id, :version, :content_hash])}

            _ ->
              {:refused, nil}
          end

        %{type: :authorization, occurrence: key, verdict: verdict, policy: policy}
      end

    starts =
      for {key, _slot} <- slots,
          record.kind == :nested and key == record.occurrence,
          callable = transcript_callable(key),
          Map.has_key?(after_state.control.callables, callable),
          not Map.has_key?(before_callables, callable),
          do: %{
            type: :nested_start,
            occurrence: key,
            schema_id: record.facts.schema_id,
            schema_version: record.facts.schema_version,
            payload: record.facts.payload
          }

    finishes =
      after_state.control.callables
      |> Enum.filter(fn {id, node} ->
        is_map(node[:finish]) and is_nil(get_in(before_callables, [id, :finish]))
      end)
      |> Enum.map(fn {_id, node} ->
        %{
          type: :nested_finish,
          occurrence: node.parent,
          schema_id: node.finish.schema_id,
          schema_version: node.finish.schema_version,
          payload: node.finish.payload
        }
      end)
      |> Enum.sort_by(& &1.occurrence)

    settlements =
      for {key, slot} <- slots,
          slot.phase == :settled and not match?(%{phase: :settled}, changed.(key)),
          do: %{
            type: :settlement,
            occurrence: key,
            path: transcript_path(after_state, slot.callable),
            action_id: slot.action_id,
            outcome: slot[:outcome],
            by: record.kind,
            reason: transcript_reason(record, input, key, slot, before),
            actual: transcript_actual(record, key, slot)
          }

    actuals =
      for {key, slot} <- slots,
          was = changed.(key),
          match?(%{phase: :settled}, was) and not is_integer(was[:actual]),
          slot.phase == :settled and is_integer(slot[:actual]),
          do: %{type: :actual, occurrence: key, actual: slot.actual}

    terminal =
      if after_state.control.lifecycle.phase == :terminal and
           get_in(before || %{}, [:control, :lifecycle, :phase]) != :terminal,
         do: [%{type: :terminal, outcome: after_state.control.lifecycle.outcome}],
         else: []

    Enum.map(
      inputs ++
        gates ++
        actions ++
        authorizations ++ starts ++ finishes ++ settlements ++ actuals ++ terminal,
      &Map.merge(base, &1)
    )
  end

  defp transcript_input(input) do
    {:ok, input} = decode_input(input)
    input
  end

  defp transcript_at(%{kind: :protocol, input: input}), do: transcript_input(input)["at_ms"]
  defp transcript_at(%{kind: :run_view, view: view}), do: view.at_ms
  defp transcript_at(%{kind: :lifecycle, command: command}), do: command.at_ms

  defp transcript_at(%{kind: kind, at_ms: at})
       when kind in [
              :gate,
              :admission,
              :authorization,
              :nested,
              :finish,
              :nested_actual,
              :resource_cursor,
              :event_activation
            ],
       do: at

  defp transcript_at(_), do: nil

  # The occurrences of the enclosing nested_callable actions, from the root down:
  # each child callable's parent is the slot of the action that started it.
  defp transcript_path(_state, "root"), do: []

  defp transcript_path(state, callable) do
    parent = state.control.callables[callable].parent
    transcript_path(state, state.slots[parent].callable) ++ [parent]
  end

  defp transcript_callable({request, index}), do: "#{request}:#{index}"

  # Only a refusal outcome for this very slot gives its reason, and only when its own
  # effect settled the slot: one record can also settle slots in its fold step by
  # expiry or run_closed, the named slot included (it expired first, or its late
  # outcome left it to the end of the Run), and those settlements get none.
  defp transcript_reason(%{kind: :protocol} = record, input, key, slot, before) do
    if input["schema_id"] == "elzoo.run-engine.refusal" and
         record.correlation[:occurrence] == key and input["action_id"] == slot.action_id and
         is_map(input["payload"]) and is_map(before) and
         Elzoo.RunEngine.own_settlement?(before, %{record | input: input}, key),
       do: input["payload"]["reason"],
       else: nil
  end

  defp transcript_reason(_record, _input, _key, _slot, _before), do: nil

  # A finish action settled by its :finish record settles its Budget entry at 0.
  defp transcript_actual(%{kind: :finish, occurrence: key}, key, _slot), do: 0

  defp transcript_actual(_record, _key, slot),
    do: if(is_integer(slot[:actual]), do: slot.actual, else: :unknown)

  # A v2 step is valid when the projection of one of @folds passes every check: the exact
  # pure result, the close markers (the stop's mark included) and the activated waits.
  defp validate_event_wait_transition(
         %{pending: {_input_id, record}, state: before_state},
         %{state: after_state},
         provenance,
         2
       )
       when is_map(record) and is_map(before_state) and is_map(after_state) do
    if Enum.any?(
         @folds,
         &valid_wait_step?(before_state, record, after_state, provenance, &1)
       ),
       do: :ok,
       else: {:error, :history}
  end

  defp validate_event_wait_transition(_, _, _, 1), do: :ok
  defp validate_event_wait_transition(_, _, _, _), do: {:error, :history}

  defp valid_wait_step?(before_state, record, after_state, provenance, fold) do
    with {:ok, expected_state} <-
           Elzoo.RunEngine.project_event_wait_transition(before_state, record, fold),
         :ok <- validate_pure_wait_transition_result(record, expected_state, after_state),
         :ok <-
           Elzoo.RunEngine.valid_event_wait_close_transition?(
             before_state,
             record,
             after_state,
             fold
           ),
         :ok <- validate_activated_waits(expected_state, after_state, provenance) do
      true
    else
      _ -> false
    end
  end

  defp validate_pure_wait_transition_result(
         %{kind: kind},
         expected_state,
         actual_state
       )
       when kind in [
              :configure,
              :event_activation,
              :continuation,
              :lifecycle,
              :run_view,
              :finish
            ],
       do: if(expected_state === actual_state, do: :ok, else: {:error, :history})

  defp validate_pure_wait_transition_result(_, _, _), do: :ok

  defp validate_activated_waits(
         %{control: %{run_id: run_id}, slots: expected_slots} = expected,
         %{control: %{run_id: run_id} = control, slots: actual_slots},
         provenance
       ) do
    activations =
      Enum.flat_map(provenance, fn
        {{:activation, ^run_id, _attempt_id, key}, activation} -> [{key, activation}]
        _ -> []
      end)

    activation_keys = activations |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    with {:ok, expected_keys} <- activated_wait_keys(expected_slots),
         {:ok, actual_keys} <- activated_wait_keys(actual_slots),
         true <- expected_keys == activation_keys and actual_keys == activation_keys,
         true <-
           Enum.all?(activations, fn {key, activation} ->
             expected_slot = Map.get(expected_slots, key)
             actual_slot = Map.get(actual_slots, key)

             same_event_wait?(expected_slot, actual_slot) and
               activation_matches_wait?(activation, expected, expected_slot) and
               activation_matches_wait?(activation, %{expected | control: control}, actual_slot)
           end) do
      :ok
    else
      _ -> {:error, :history}
    end
  end

  defp validate_activated_waits(_, _, _), do: {:error, :history}

  defp activated_wait_keys(slots) do
    slots
    |> Enum.reduce_while({:ok, MapSet.new()}, fn {key, slot}, {:ok, acc} ->
      cond do
        is_map(slot) and slot.kind == "wait_event" and slot.phase == :waiting and
            is_nil(slot[:activation_id]) ->
          {:halt, {:error, :history}}

        is_map(slot) and not is_nil(slot[:activation_id]) ->
          {:cont, {:ok, MapSet.put(acc, key)}}

        true ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp same_event_wait?(expected, actual)
       when is_map(expected) and is_map(actual),
       do:
         Map.take(expected, @event_wait_protected_fields) ==
           Map.take(actual, @event_wait_protected_fields)

  defp same_event_wait?(_, _), do: false

  defp activation_matches_wait?(activation, %{control: control}, slot)
       when is_map(activation) and is_map(control) and is_map(slot) do
    activation.run_id == control.run_id and activation.operation_id == control.operation_id and
      activation.tenant == control.tenant and activation.principal == control.principal and
      activation.source_id == get_in(control, [:event_source, :id]) and
      activation.source_version == get_in(control, [:event_source, :version]) and
      activation.attempt_id == slot.attempt_id and activation.action_id == slot.action_id and
      activation.callable == slot.callable and slot.kind == "wait_event" and
      activation.activation_id == slot.activation_id and
      activation.activation_at_ms == slot.activation_at_ms and
      activation.ticket == slot.event_ticket and activation.cursor == slot.event_cursor and
      activation.deadline_ms == slot.deadline_ms and activation.version == 2
  rescue
    _ -> false
  end

  defp activation_matches_wait?(_, _, _), do: false

  defp accepted_activation(
         %{pending: {_input_id, %{kind: kind}}},
         _next,
         provenance,
         _version,
         _audit
       )
       when kind != :event_activation,
       do: {:ok, provenance}

  defp accepted_activation(
         %{pending: {input_id, record}, state: before},
         %{state: after_state},
         provenance,
         _version,
         audit
       )
       when is_map(record) and is_map(before) and is_map(after_state) do
    key = record[:occurrence]

    with %{kind: :event_activation, version: 2} <- record,
         true <- before.version == 2 and after_state.version == 2,
         true <- input_id == record.id,
         true <- valid_activation_pair?(record, input_id, before, after_state, audit),
         %{kind: "wait_event", phase: :ready} <- before.slots[key],
         %{kind: "wait_event", phase: :waiting} = slot <- after_state.slots[key],
         true <- slot.activation_id == record.id,
         true <- slot.event_source_id == record.source_id,
         true <- slot.event_source_version == record.source_version,
         true <- slot.event_ticket == record.ticket,
         true <- slot.event_cursor == record.cursor,
         true <- slot.deadline_ms == record.deadline_ms,
         true <- slot.activation_at_ms == record.at_ms do
      activation = %{
        run_id: before.control.run_id,
        attempt_id: record.attempt_id,
        operation_id: before.control.operation_id,
        tenant: before.control.tenant,
        principal: before.control.principal,
        source_id: record.source_id,
        source_version: record.source_version,
        version: 2,
        ticket: record.ticket,
        cursor: record.cursor,
        deadline_ms: record.deadline_ms,
        activation_id: record.id,
        activation_at_ms: record.at_ms
      }

      activation =
        Map.merge(activation, %{
          action_id: slot.action_id,
          callable: slot.callable
        })

      activation_key = {:activation, activation.run_id, activation.attempt_id, key}

      if Map.has_key?(provenance, activation_key),
        do: {:error, :history},
        else: {:ok, Map.put(provenance, activation_key, activation)}
    else
      _ -> {:error, :history}
    end
  rescue
    _ -> {:error, :history}
  catch
    _, _ -> {:error, :history}
  end

  defp accepted_activation(_, _, provenance, _, _), do: {:ok, provenance}

  defp valid_model_version?(%{state: %{version: version}, pending: pending} = model, version) do
    valid_model?(model) and Elzoo.RunEngine.HistoryVersion.valid_state?(model.state, version) and
      case pending do
        nil -> true
        {id, record} -> Elzoo.RunEngine.HistoryVersion.valid_record?(record, id, version)
        _ -> false
      end
  end

  defp valid_model_version?(_, _), do: false

  defp valid_input_wire_version?(payload, version) do
    case :erlang.binary_to_term(payload, [:safe]) do
      {1, {id, record}} -> Elzoo.RunEngine.HistoryVersion.valid_record?(record, id, version)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp valid_result_wire_version?(payload, version) do
    case :erlang.binary_to_term(payload, [:safe]) do
      {1, {id, %{version: ^version}}} when is_binary(id) -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp valid_audit_control(control, owner, %{version: 1}) when is_map(control) do
    if control.run_id == owner.id and control.operation_id == owner.operation_id and
         control.attempt_id == owner.current_attempt,
       do: :ok,
       else: {:error, :history}
  end

  defp valid_audit_control(%{protocol_version: 2} = control, owner, %{version: 2} = audit) do
    if audit.version == 2 and control.protocol_version == 2 and
         control.run_id == owner.id and control.operation_id == owner.operation_id and
         control.attempt_id == owner.current_attempt and control.tenant == audit.tenant and
         control.principal == audit.principal and
         control.event_source == %{id: audit.source_id, version: audit.source_version},
       do: :ok,
       else: {:error, :history}
  end

  defp valid_audit_control(_, _, _), do: {:error, :history}

  defp valid_activation_pair?(record, input_id, before, after_state, audit) do
    control = before.control
    source = control[:event_source]
    slot = before.slots[record.occurrence]
    after_slot = after_state.slots[record.occurrence]
    wait = get_in(after_state, [:control, :lifecycle, :waits, slot.action_id])

    activation_keys = [
      :version,
      :kind,
      :id,
      :occurrence,
      :attempt_id,
      :source_id,
      :source_version,
      :ticket,
      :cursor,
      :deadline_ms,
      :at_ms
    ]

    audit.version == 2 and record.id == input_id and record.version == 2 and
      record.kind == :event_activation and control.protocol_version == 2 and
      Enum.sort(Map.keys(record)) == Enum.sort(activation_keys) and
      historical_text?(control.tenant, 200) and historical_text?(control.principal, 200) and
      historical_event_source?(source) and
      control.lifecycle.phase not in [:paused, :terminal] and is_nil(control.stop_pending) and
      not control.generation_closed and slot.attempt_id == control.attempt_id and
      control.attempt_id == record.attempt_id and
      record.source_id == source.id and record.source_version == source.version and
      slot.kind == "wait_event" and slot.phase == :ready and
      slot.attempt_id == record.attempt_id and slot.deadline_ms == record.deadline_ms and
      is_integer(record.cursor) and record.cursor >= 0 and is_integer(record.at_ms) and
      record.at_ms > 0 and record.at_ms < record.deadline_ms and
      record.id ==
        Elzoo.RunEngine.event_activation_id(
          control.run_id,
          record.attempt_id,
          record.occurrence,
          source.id
        ) and
      record.ticket ==
        Elzoo.RunEngine.event_ticket(
          control.tenant,
          control.principal,
          control.run_id,
          record.attempt_id,
          record.occurrence,
          source.id
        ) and after_state.control.event_source == control.event_source and
      is_map(wait) and
      wait == %{
        kind: :outside_event,
        attempt_id: record.attempt_id,
        one_shot: true,
        source_id: record.source_id,
        correlation_id: record.ticket
      } and
      after_slot.phase == :waiting and after_slot.activation_id == record.id and
      after_slot.activation_at_ms == record.at_ms and after_slot.event_ticket == record.ticket and
      after_slot.event_cursor == record.cursor and after_slot.deadline_ms == record.deadline_ms
  rescue
    _ -> false
  end

  defp historical_event_source?(%{id: id, version: version} = source) do
    not is_struct(source) and map_size(source) == 2 and historical_text?(id, 200) and
      is_integer(version) and version > 0
  end

  defp historical_event_source?(_), do: false

  defp historical_text?(value, limit) do
    is_binary(value) and byte_size(value) in 1..limit and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp valid_activation_projection(activation, control, slot, owner, audit, key) do
    if audit.version == 2 and activation.run_id == owner.id and
         activation.attempt_id == owner.current_attempt and
         activation.operation_id == owner.operation_id and activation.tenant == audit.tenant and
         activation.principal == audit.principal and activation.source_id == audit.source_id and
         activation.source_version == audit.source_version and
         activation.activation_id == slot.activation_id and
         control.tenant == audit.tenant and control.principal == audit.principal and
         control.event_source == %{id: audit.source_id, version: audit.source_version} and
         activation.activation_id ==
           Elzoo.RunEngine.event_activation_id(
             owner.id,
             owner.current_attempt,
             key,
             audit.source_id
           ) and
         activation.ticket ==
           Elzoo.RunEngine.event_ticket(
             audit.tenant,
             audit.principal,
             owner.id,
             owner.current_attempt,
             key,
             audit.source_id
           ),
       do: :ok,
       else: {:error, :history}
  rescue
    _ -> {:error, :history}
  end

  defp projected_wait_state(_control, _owner, %{phase: :settled, outcome: outcome})
       when is_binary(outcome),
       do: {:ok, :settled, outcome}

  defp projected_wait_state(control, owner, %{phase: :waiting} = slot) do
    if is_nil(slot[:outcome]) and is_nil(slot[:event_receipt]) do
      closed =
        not is_nil(slot[:close_reason]) or not is_nil(control.stop_pending) or
          control.lifecycle.phase == :terminal or not is_nil(owner.outcome)

      {:ok, if(closed, do: :closed, else: :waiting), nil}
    else
      {:error, :history}
    end
  end

  defp projected_wait_state(_, _, _), do: {:error, :history}

  defp accepted_settlement(
         %{pending: {outer_id, record}, state: before},
         %{state: after_state},
         provenance,
         version,
         bindings,
         audit
       )
       when is_map(record) and is_map(before) and is_map(after_state) do
    with {:ok, effective, key} <- effective_protocol(record, before),
         {:ok, input} <- decode_input(effective.input),
         true <- version != 2 or record.kind != :protocol or outer_id == record.id,
         activation <-
           Map.get(provenance, {:activation, effective.run_id, effective.attempt_id, key}),
         before_control when is_map(before_control) <- Map.get(before, :control),
         after_control when is_map(after_control) <- Map.get(after_state, :control),
         before_slot when is_map(before_slot) <- Map.get(before.slots, key),
         after_slot when is_map(after_slot) <- Map.get(after_state.slots, key),
         {:ok, before_action} <- recorded_action(before, key),
         {:ok, accepted_event} <-
           accepted_settlement_event(
             before,
             after_state,
             effective,
             input,
             key,
             activation,
             bindings,
             audit
           ),
         true <- before_control.run_id == effective.run_id,
         true <- after_control.run_id == effective.run_id,
         true <- before_control.attempt_id == effective.attempt_id,
         true <- after_control.attempt_id == effective.attempt_id,
         true <- is_binary(before_control.operation_id),
         true <- before_control.operation_id == after_control.operation_id,
         true <- before_slot.phase != :settled and after_slot.phase == :settled,
         true <- after_slot.outcome == "completed",
         true <- input["action_id"] == before_slot.action_id,
         true <- input["action_id"] == after_slot.action_id,
         true <- before_slot.action_id == after_slot.action_id,
         true <- before_slot.kind == after_slot.kind,
         true <- before_slot.attempt_id == effective.attempt_id,
         true <- after_slot.attempt_id == effective.attempt_id,
         true <- before_action["id"] == before_slot.action_id,
         true <- before_action["kind"] == before_slot.kind do
      {:ok, key,
       %{
         run_id: effective.run_id,
         attempt_id: effective.attempt_id,
         operation_id: before_control.operation_id,
         action_id: after_slot.action_id,
         action_kind: before_action["kind"],
         action_schema_id: before_action["schema_id"],
         schema_id: input["schema_id"],
         schema_version: input["schema_version"],
         payload: input["payload"],
         input_id: effective.id,
         accepted_event: accepted_event
       }}
    else
      _ -> :none
    end
  rescue
    _ -> :none
  end

  defp accepted_settlement(_, _, _, _, _, _), do: :none

  defp accepted_settlement_event(
         before,
         after_state,
         record,
         input,
         key,
         activation,
         bindings,
         audit
       ) do
    slot = before.slots[key]

    if slot.kind == "wait_event" do
      accepted_outside_event(before, after_state, record, input, key, activation, bindings, audit)
    else
      if input["kind"] in ["action_outcome", "person_answer"] and accepted_completion?(input),
        do: {:ok, nil},
        else: :error
    end
  end

  defp accepted_outside_event(before, after_state, record, input, key, activation, bindings, audit) do
    slot = before.slots[key]
    after_slot = after_state.slots[key]
    correlation = record.correlation

    with true <- before.version == 2,
         true <- audit.version == 2,
         %{
           run_id: run_id,
           attempt_id: attempt,
           source_id: source_id,
           source_version: source_version,
           ticket: ticket,
           cursor: cursor,
           activation_id: activation_id
         } <- activation,
         true <- record.kind == :protocol and record.version == 2,
         true <-
           Map.keys(record) |> Enum.sort() == [
             :attempt_id,
             :context,
             :correlation,
             :id,
             :input,
             :kind,
             :run_id,
             :version
           ],
         true <-
           is_map(record.context) and Enum.all?(Map.keys(record.context), &(&1 == :pause_deadline)),
         true <- record.run_id == run_id and record.attempt_id == attempt,
         wait <- get_in(before, [:control, :lifecycle, :waits, slot.action_id]),
         true <-
           is_map(wait) and wait.kind == :outside_event and wait.attempt_id == attempt and
             wait.one_shot == true and wait.source_id == source_id and wait.correlation_id == ticket,
         true <- slot.attempt_id == attempt and slot.phase == :waiting,
         true <- slot.activation_id == activation_id,
         true <- slot.event_source_id == source_id and slot.event_source_version == source_version,
         true <- slot.event_ticket == ticket and slot.event_cursor == cursor,
         true <- input["at_ms"] > 0 and input["at_ms"] < slot.deadline_ms,
         {:ok, _checked_input} <- Elzoo.PatternStep.decode(input, 2),
         true <- input["kind"] == "outside_event" and input["action_id"] == slot.action_id,
         true <- input["source_id"] == source_id and input["correlation_id"] == ticket,
         true <-
           Map.keys(correlation) |> Enum.sort() ==
             Enum.sort([
               :occurrence,
               :actual,
               :source_version,
               :source_sequence,
               :source_head_revision,
               :activation_id,
               :event_digest
             ]),
         true <- correlation.occurrence == key and correlation.actual == 0,
         true <- correlation.source_version == source_version,
         true <- source_id == audit.source_id and source_version == audit.source_version,
         true <-
           before.control.tenant == audit.tenant and before.control.principal == audit.principal,
         true <- before.control.event_source == %{id: source_id, version: source_version},
         true <- correlation.activation_id == activation_id,
         true <- is_integer(correlation.source_sequence) and correlation.source_sequence > cursor,
         true <-
           is_integer(correlation.source_head_revision) and
             correlation.source_head_revision >= correlation.source_sequence,
         true <- correlation.source_head_revision >= cursor,
         true <- is_binary(input["event_id"]),
         true <-
           correlation.event_digest ==
             Elzoo.RunEngine.event_digest(
               input["event_id"],
               source_id,
               ticket,
               correlation.source_sequence,
               source_version,
               input["schema_id"],
               input["schema_version"],
               input["payload"]
             ),
         {:ok, before_action} <- recorded_action(before, key),
         {:ok, {expected_schema, expected_schema_version}} <-
           result_schema(bindings, "wait_event", before_action),
         true <-
           {input["schema_id"], input["schema_version"]} ==
             {expected_schema, expected_schema_version},
         true <- before.control.run_id == run_id and after_state.control.run_id == run_id,
         true <- before.control.attempt_id == attempt and after_state.control.attempt_id == attempt,
         true <- before.control.operation_id == after_state.control.operation_id,
         true <-
           before.control.tenant == audit.tenant and before.control.principal == audit.principal,
         true <-
           after_state.control.tenant == audit.tenant and
             after_state.control.principal == audit.principal,
         true <- after_slot.phase == :settled and after_slot.outcome == "completed",
         true <- is_nil(slot[:event_receipt]),
         true <-
           after_slot.event_receipt ==
             %{input_id: record.id, sequence: correlation.source_sequence} do
      {:ok,
       %{
         event_id: input["event_id"],
         input_id: record.id,
         sequence: correlation.source_sequence
       }}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp accepted_completion?(%{"kind" => "action_outcome", "outcome" => "completed"}), do: true

  defp accepted_completion?(%{"kind" => "person_answer"} = input),
    do: not Map.has_key?(input, "outcome")

  defp accepted_completion?(_), do: false

  defp effective_protocol(%{kind: :protocol, correlation: correlation} = record, _state)
       when is_map(correlation),
       do:
         if(is_tuple(correlation[:occurrence]),
           do: {:ok, record, correlation.occurrence},
           else: :none
         )

  defp effective_protocol(%{kind: :resume_input, occurrence: key}, state) when is_tuple(key) do
    case get_in(state, [:slots, key, :pending_input, :record]) do
      %{kind: :protocol, correlation: %{occurrence: ^key}} = record -> {:ok, record, key}
      _ -> :none
    end
  end

  defp effective_protocol(_, _), do: :none

  defp decode_input(input) when is_map(input), do: {:ok, input}

  defp decode_input(input) when is_binary(input) do
    case Jason.decode(input) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> :error
    end
  end

  defp decode_input(_), do: :error

  defp recorded_action(state, {request, index} = key) do
    case get_in(state, [:slots, key, :action]) do
      %{"id" => _} = action ->
        {:ok, action}

      nil ->
        with encoded when is_binary(encoded) <- Map.get(state.requests, request),
             {:ok, request} <- Jason.decode(encoded),
             true <- Elzoo.RunEngine.HistoryVersion.valid_request_frame?(request, state.version),
             actions when is_list(actions) <- Map.get(request, "actions"),
             action when is_map(action) <- Enum.at(actions, index) do
          {:ok, action}
        else
          _ -> {:error, :completion_mismatch}
        end

      _ ->
        {:error, :completion_mismatch}
    end
  rescue
    _ -> {:error, :completion_mismatch}
  end

  defp result_schema(bindings, kind, action) do
    case Map.get(bindings, kind) do
      %{result: {schema_id, version}} when is_binary(schema_id) and is_integer(version) ->
        {:ok, {schema_id, version}}

      by_schema when is_map(by_schema) and not is_struct(by_schema) ->
        case Map.get(by_schema, action["schema_id"]) do
          %{result: {schema_id, version}} when is_binary(schema_id) and is_integer(version) ->
            {:ok, {schema_id, version}}

          _ ->
            {:error, :completion_mismatch}
        end

      _ ->
        {:error, :completion_mismatch}
    end
  rescue
    _ -> {:error, :completion_mismatch}
  end

  defp completed_source(state, candidates, owner, bindings) do
    control = state.control
    key = control.completion

    with true <- control.run_id == owner.id and control.attempt_id == owner.current_attempt,
         true <- control.operation_id == owner.operation_id,
         true <- control.lifecycle.phase == :terminal and control.lifecycle.outcome == :completed,
         true <- is_nil(control.stop_pending) and is_tuple(key),
         {:ok, source} <- Map.fetch(candidates, {owner.id, owner.current_attempt, key}),
         slot when is_map(slot) <- Map.get(state.slots, key),
         true <-
           source.run_id == owner.id and source.attempt_id == owner.current_attempt and
             source.operation_id == owner.operation_id,
         true <-
           source.action_id == slot.action_id and slot.outcome == "completed" and
             slot.phase == :settled and slot.attempt_id == owner.current_attempt and
             slot.attempt_id == source.attempt_id and slot.kind == source.action_kind,
         true <- accepted_completion_pair?(source, slot),
         {:ok, {schema_id, schema_version}} <-
           result_schema(bindings, source.action_kind, %{"schema_id" => source.action_schema_id}),
         true <- {source.schema_id, source.schema_version} == {schema_id, schema_version},
         true <-
           is_binary(source.schema_id) and is_integer(source.schema_version) and
             source.schema_version > 0 and Map.has_key?(source, :payload) do
      {:ok, source}
    else
      _ -> {:error, :completion_mismatch}
    end
  rescue
    _ -> {:error, :completion_mismatch}
  end

  # The root failure of the owner's current Attempt: nil when the history holds none (a
  # failure of an older Attempt was dropped at the change of Attempt). One that it holds
  # must be this owner's operation, the Run's completion, settled, with the Run terminal
  # `:failed`, and the owner must name evidence; else a mismatch.
  defp failed_source(state, candidates, owner, owner_valid?) do
    control = state.control

    failures =
      for {{:failure, run_id, attempt_id, _}, failure} <- candidates,
          run_id == owner.id and attempt_id == owner.current_attempt,
          do: failure

    case failures do
      [] ->
        {:ok, nil}

      [failure] ->
        slot = Map.get(state.slots, failure.key)

        if owner_valid? and failure.attempt_id == owner.current_attempt and
             failure.operation_id == owner.operation_id and
             control.lifecycle.phase == :terminal and control.lifecycle.outcome == :failed and
             is_nil(control.stop_pending) and control.completion == failure.key and
             is_map(slot) and slot.phase == :settled and slot.outcome == "completed" and
             slot.kind == "finish" and slot.action_id == failure.action_id and
             slot.attempt_id == owner.current_attempt,
           do: {:ok, failure},
           else: {:error, :completion_mismatch}

      _ ->
        {:error, :completion_mismatch}
    end
  rescue
    _ -> {:error, :completion_mismatch}
  end

  defp accepted_completion_pair?(%{action_kind: "wait_event", accepted_event: event} = source, slot)
       when is_map(event) and not is_struct(event) and map_size(event) == 3 do
    Enum.sort(Map.keys(event)) == [:event_id, :input_id, :sequence] and
      is_binary(event.event_id) and is_binary(event.input_id) and event.input_id == source.input_id and
      is_integer(event.sequence) and event.sequence > 0 and
      slot.event_receipt == %{input_id: event.input_id, sequence: event.sequence}
  end

  defp accepted_completion_pair?(%{action_kind: kind, accepted_event: nil}, _slot),
    do: kind != "wait_event"

  defp accepted_completion_pair?(_, _), do: false

  defp read_completion(store, stream, sequence, owner, source, limits, counters) do
    fold = %{
      kinds: %{"completion" => :state_bearing},
      versions: [1]
    }

    with {:ok, [row], head} <- read_page(store, stream, sequence),
         :ok <- evidence_head(head, sequence),
         {:ok, counters} <- charge(row, counters, limits),
         :ok <- valid_row(row, stream, sequence, fold),
         {:ok, event} <- decode_completion(row.payload),
         true <- row.kind == "completion" and row.schema_version == 1,
         true <- event.run_id == owner.id and event.attempt_id == owner.current_attempt,
         true <- event.operation_id == owner.operation_id and event.action_id == source.action_id do
      {:ok, event, counters, head}
    else
      {:error, _} = error -> error
      _ -> {:error, :completion_mismatch}
    end
  end

  defp decode_completion(bytes) do
    case Elzoo.EffectIntent.Model.decode_term(bytes, @record_bytes) do
      {:ok, event} when is_map(event) and not is_struct(event) and map_size(event) == 4 ->
        if Enum.sort(Map.keys(event)) == @completion_keys and
             Enum.all?(@completion_keys, &is_binary(Map.get(event, &1))),
           do: {:ok, event},
           else: {:error, :completion_mismatch}

      _ ->
        {:error, :completion_mismatch}
    end
  end

  defp read_page(store, stream, sequence, limit \\ 1) do
    case DurableLog.read(store, stream, sequence, limit) do
      {:ok, rows, head} when is_list(rows) and is_map(head) ->
        {:ok, rows, head}

      {:error, {:pruned, _}} ->
        {:error, :history}

      _ ->
        {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp unit_head(head) do
    cond do
      not is_integer(Map.get(head, :revision)) or head.revision < 1 -> {:error, :history}
      Map.get(head, :low_water) != 0 -> {:error, :history}
      not valid_capability?(head) -> {:error, :unavailable}
      not is_nil(Map.get(head, :staged_tail)) -> {:error, :history}
      true -> :ok
    end
  end

  defp evidence_head(head, sequence) do
    cond do
      not is_integer(Map.get(head, :revision)) or head.revision < sequence ->
        {:error, :history}

      not is_integer(Map.get(head, :low_water)) or head.low_water < 0 or
          head.low_water >= sequence ->
        {:error, :history}

      not valid_capability?(head) ->
        {:error, :unavailable}

      not is_nil(Map.get(head, :staged_tail)) ->
        {:error, :history}

      true ->
        :ok
    end
  end

  defp valid_capability?(head) do
    get_in(head, [:capabilities, :append_visibility]) in [:atomic, :staged_uncommitted_tail]
  end

  defp stable_head(nil, _), do: :ok

  defp stable_head(first, current) do
    if head_identity(first) == head_identity(current), do: :ok, else: {:error, :history}
  end

  defp head_identity(head),
    do: Map.take(head, [:revision, :low_water, :capabilities, :staged_tail])

  defp recheck_head(store, stream, sequence, expected, limits, counters) do
    with {:ok, rows, current} <- read_page(store, stream, sequence),
         {:ok, counters} <- charge_rows(rows, counters, limits),
         :ok <- if(rows == [], do: :ok, else: {:error, :history}),
         :ok <- stable_head(expected, current),
         :ok <- if(is_nil(Map.get(current, :staged_tail)), do: :ok, else: {:error, :history}) do
      {:ok, counters}
    else
      {:error, _} = error -> error
    end
  end

  defp charge_rows(rows, counters, limits) do
    Enum.reduce_while(rows, {:ok, counters}, fn row, {:ok, current} ->
      case charge(row, current, limits) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp valid_row(row, stream, sequence, fold) do
    if Map.get(row, :stream) == stream and Map.get(row, :sequence) == sequence and
         DurableLog.validate_row(row, fold, %{max_record_bytes: @record_bytes}) == :ok,
       do: :ok,
       else: {:error, :history}
  rescue
    _ -> {:error, :history}
  end

  defp charge(row, counters, limits) do
    size = :erlang.iolist_size(DurableLog.canonical_bytes(row))

    if size > 0 and counters.records < limits.max_records and
         counters.bytes + size <= limits.max_bytes do
      {:ok, %{records: counters.records + 1, bytes: counters.bytes + size}}
    else
      {:error, :read_limit}
    end
  rescue
    _ -> {:error, :history}
  end

  defp valid_model?(%{state: state, pending: pending, completed: completed})
       when is_list(completed) and (is_nil(pending) or is_tuple(pending)),
       do:
         (state == @initial_state and completed == []) or
           (empty_initial_state?(state) and completed == []) or valid_state?(state)

  defp valid_model?(_), do: false

  defp valid_state?(%{version: version, control: control, slots: slots, requests: requests} = state)
       when version in [1, 2] do
    map_size(state) == 4 and is_map(control) and not is_struct(control) and
      is_map(slots) and not is_struct(slots) and is_map(requests) and not is_struct(requests)
  end

  defp valid_state?(_), do: false

  defp empty_initial_state?(
         %{version: version, control: nil, slots: slots, requests: requests} = state
       )
       when version in [1, 2],
       do: map_size(state) == 4 and map_size(slots) == 0 and map_size(requests) == 0

  defp empty_initial_state?(_), do: false
end
