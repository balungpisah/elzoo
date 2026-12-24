# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunEngine.Coordinator do
  @moduledoc false
  import Elzoo.RunEngine.Capacity

  import Elzoo.RunEngine.Transition,
    only: [
      actual_admits?: 2,
      configure_admits?: 2,
      cursor_admits?: 2,
      finalize_step_state: 1,
      life_context: 5,
      lifecycle: 2,
      lifecycle_decide: 4,
      project_event_activation: 2,
      protocol_transition: 2,
      restore_waiting: 1,
      settlement_admits?: 3,
      tracker: 2,
      valid_activation?: 4
    ]

  alias Elzoo.{Aggregation, AsyncWork, Authorization, BotRunLifecycle, Budget, DurableUnit}
  alias Elzoo.{DynamicUnits, EffectIntent, Outbox, PatternStep, PayloadSchema, RunResource}
  alias Elzoo.RunApprovalRelease, as: Run
  alias Elzoo.EffectIntent.Binding
  alias Elzoo.RunEngine.ResultReader

  @record_bytes 16_777_216
  @prefix_limits %{max_records: 65_536, max_bytes: 536_870_912}
  @ingress_bytes 262_144
  @max_time 9_223_372_036_854_775_807
  @refusal_schema "elzoo.run-engine.refusal"
  @call_limit 60_000

  @init_allowed_opts [
    :name,
    :identity,
    :directory,
    :store,
    :run_owner,
    :run_id,
    :tenant,
    :principal,
    :pattern,
    :schemas,
    :gate,
    :clock,
    :bindings,
    :context,
    :async_work,
    :resources,
    :effect_intent,
    :request_cap,
    :budget,
    :budget_rule,
    :run_deadline,
    :evidence,
    :result_reader,
    :protocol_version,
    :event_source,
    :expiry_reports,
    :messages
  ]

  def read_result(opts, scope, limits) do
    case cold_reader_state(opts) do
      {:ok, s} -> do_read_result(s, scope, limits)
      {:error, _} = error -> error
    end
  end

  def read_transcript(opts, scope, limits) do
    case cold_reader_state(opts) do
      {:ok, s} -> read_retained(s, scope, limits, :transcript)
      {:error, _} = error -> error
    end
  end

  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, opts_map} <- parse_unique_opts(opts, @init_allowed_opts),
         true <- valid_server_name_value?(Map.get(opts_map, :name)),
         true <- valid_result_reader_map?(opts_map),
         true <- valid_evidence_map?(opts_map),
         true <- valid_expiry_reports_map?(opts_map),
         true <- valid_messages_map?(opts_map),
         protocol_version when protocol_version in [1, 2] <-
           Map.get(opts_map, :protocol_version, 1),
         event_source = Map.get(opts_map, :event_source),
         true <-
           (protocol_version == 1 and is_nil(event_source)) or
             (protocol_version == 2 and valid_event_source?(event_source)),
         true <- text?(opts_map[:identity], 160) and text?(opts_map[:run_id], 200),
         cap when is_integer(cap) and cap in 1..256 <- opts_map[:request_cap],
         {module, function, initial} <- opts_map[:pattern],
         true <-
           is_atom(module) and module not in [nil, true, false] and is_atom(function) and
             bytes(initial) <= 65_536 and plain?(initial),
         %{id: gate_id, version: version, call: call} = gate
         when is_map(gate) and not is_struct(gate) <- opts_map[:gate],
         true <- text?(gate_id, 128) and is_integer(version) and version in 1..2_147_483_647,
         true <- is_function(call, 2) and is_function(opts_map[:clock], 0),
         true <- is_function(opts_map[:context], 0),
         bindings when is_map(bindings) and not is_struct(bindings) <- opts_map[:bindings],
         true <- bindings?(bindings),
         schemas when is_map(schemas) and not is_struct(schemas) <- opts_map[:schemas],
         true <- valid_schemas?(schemas),
         resources when is_map(resources) and not is_struct(resources) <- opts_map[:resources],
         effect_intent when is_map(effect_intent) and not is_struct(effect_intent) <-
           opts_map[:effect_intent],
         true <- text?(opts_map[:tenant], 200) and text?(opts_map[:principal], 200),
         %{cap: budget_cap, unit: unit, id: budget_id, incarnation: incarnation} = budget_opt
         when is_map(budget_opt) and not is_struct(budget_opt) <- opts_map[:budget],
         {:ok, budget} <- Budget.initial(budget_id, incarnation, budget_cap, unit),
         rule when rule in [:pause, :finish] <- opts_map[:budget_rule],
         deadline when is_integer(deadline) and deadline > 0 and deadline <= @max_time <-
           opts_map[:run_deadline],
         schema_ids = schema_identities(schemas),
         binding_ids = binding_identities(bindings),
         {:ok, view} <- Run.status(opts_map[:run_owner], opts_map[:run_id]),
         true <-
           is_binary(view.current_attempt) and is_integer(view.revision) and
             view.revision <= @max_time,
         {:ok, pid} <- start_unit(opts_map[:directory], opts_map[:identity]) do
      reports? = Map.get(opts_map, :expiry_reports) == :owner
      messages? = Map.get(opts_map, :messages) == :while_active

      identity =
        {{module, function}, schema_ids, binding_ids, %{id: gate_id, version: version},
         opts_map[:tenant], opts_map[:principal], cap, budget_cap, unit, rule, deadline}

      fingerprint =
        if protocol_version == 1,
          do: digest(identity),
          else: digest({:run_engine_v2, identity, Map.take(event_source, [:id, :version])})

      # The option is recorded in control and in the fingerprint; absent, both are
      # unchanged.
      fingerprint =
        if reports?,
          do: digest({:expiry_reports, :owner, fingerprint}),
          else: fingerprint

      # `messages` wraps after `expiry_reports`, in the same way.
      fingerprint =
        if messages?,
          do: digest({:messages, :while_active, fingerprint}),
          else: fingerprint

      control = %{
        fingerprint: fingerprint,
        run_id: opts_map[:run_id],
        operation_id: view.operation_id,
        attempt_id: view.current_attempt,
        run_revision: view.revision,
        gate: %{id: gate_id, version: version},
        cap: cap,
        count: 0,
        lifetime: 0,
        generation_closed: false,
        charge_stopped: false,
        stop_pending: nil,
        completion: nil,
        cancelled_attempt: nil,
        receipts: %{},
        invocations: %{},
        used_ids: %{},
        trackers: %{},
        cursors: %{},
        budget_rule: rule,
        budgets: %{"root" => %{state: budget, cap: budget_cap, unit: unit}},
        callables: %{
          "root" => %{
            mfa: {module, function},
            state: initial,
            closed: false,
            parent: nil,
            authority: :none,
            depth: 0,
            state_bytes: 65_536
          }
        },
        lifecycle: %{
          phase: if(view.outcome, do: :terminal, else: :active),
          waits: %{},
          tracker: tracker(protocol_version, %{}),
          outcome: view.outcome,
          run_deadline: deadline,
          pause_deadline: nil
        },
        classification: :configured
      }

      control =
        if protocol_version == 2,
          do:
            Map.merge(control, %{
              protocol_version: 2,
              event_source: Map.take(event_source, [:id, :version]),
              tenant: opts_map[:tenant],
              principal: opts_map[:principal]
            }),
          else: control

      control =
        if reports?, do: Map.put(control, :expiry_reports, :owner), else: control

      control =
        if messages?,
          do: Map.put(control, :messages, :while_active),
          else: control

      s = %{
        opts: opts_map,
        unit: pid,
        halted: nil,
        work: %{},
        lost: %{},
        lost_tried: MapSet.new(),
        intents: %{},
        intent_monitors: %{},
        state: nil,
        appended: false,
        decoded: %{},
        verified_prefix: nil,
        prefix_exhausted: nil,
        prefix_limits: @prefix_limits,
        prefix_ready: false,
        prefix_unsupported: false,
        recovering: nil,
        released: MapSet.new(),
        pending_local: []
      }

      snapshot = DurableUnit.snapshot(pid, @call_limit)
      configure = %{version: protocol_version, kind: :configure, control: control}

      # A fresh or rollover configuration is admitted only with the room for a stop, like
      # any other admitted growth (ELZ-430): when its state leaves less, the start fails
      # with record_size and writes nothing. A Unit that an earlier revision configured is
      # taken as recorded.
      result =
        cond do
          snapshot == empty_state(protocol_version) or
              (snapshot.version == protocol_version and is_map(snapshot.control) and
                 snapshot.control.run_id != opts_map[:run_id] and
                 snapshot.control.lifecycle.phase == :terminal and active_count(snapshot) == 0) ->
            if configure_admits?(snapshot, configure),
              do: commit(s, stable_id("configure:", opts_map[:run_id]), configure),
              else: {:error, :record_size, s}

          snapshot.version == protocol_version and snapshot.control.fingerprint == fingerprint and
              snapshot.control.run_id == opts_map[:run_id] ->
            {:ok, :unchanged, %{s | state: snapshot}}

          true ->
            {:error, :incompatible_recovery, s}
        end

      with {:ok, _, s} <- result,
           {:ok, s} <- recover_stop(s),
           {:ok, s} <- sync_run(s),
           {:ok, s} <- recover_local(s),
           {:ok, s} <- recover_intents(s),
           {:ok, s} <- release_waiting(s, "startup", %{}),
           {:ok, s} <- consume_resources(s),
           {:ok, s} <- drain(s) do
        {:ok, advance_verified_prefix(%{s | prefix_ready: true})}
      else
        {:error, reason, failed_s} ->
          stop_all_intents(failed_s, force_kill?: true)
          {:stop, reason}
      end
    else
      _ -> {:stop, :invalid_options_or_recovery}
    end
  rescue
    _ -> {:stop, :invalid_options_or_recovery}
  catch
    :exit, _ -> {:stop, :indeterminate_startup}
  end

  def terminate(_reason, s) do
    stop_all_intents(s, force_kill?: true)
    :ok
  end

  def handle_call(:status, _, s) do
    case read_state_safe(s) do
      {:ok, state, s} ->
        c = state.control

        slots =
          Map.new(state.slots, fn {k, v} ->
            {k, Map.take(v, [:action_id, :kind, :phase, :outcome, :verdict, :reconciliation])}
          end)

        joins =
          Map.new(c.trackers, fn {k, v} ->
            {k, %{closed: v.join.closed, outcome: v.join.outcome}}
          end)

        {:reply,
         {:ok,
          %{
            run_id: c.run_id,
            attempt_id: c.attempt_id,
            phase: c.lifecycle.phase,
            outcome: c.lifecycle.outcome,
            request_cap: c.cap,
            request_count: c.count,
            generation_closed: c.generation_closed,
            stop_pending: c.stop_pending,
            classification: c.classification,
            slots: slots,
            joins: joins,
            reconciliation: s.halted
          }}, s}

      {:error, :unavailable, s} ->
        {:reply, {:error, :unavailable}, s}
    end
  end

  # The committed lifecycle deadlines, from the same state that status/1 reads: the
  # Run deadline in every phase, the pause deadline only while paused.
  def handle_call(:deadlines, _, s) do
    case read_state_safe(s) do
      {:ok, state, s} ->
        life = state.control.lifecycle
        pause = if life.phase == :paused, do: life.pause_deadline

        {:reply,
         {:ok, %{phase: life.phase, run_deadline: life.run_deadline, pause_deadline: pause}}, s}

      {:error, :unavailable, s} ->
        {:reply, {:error, :unavailable}, s}
    end
  end

  def handle_call({:result, scope, limits}, _, s) do
    {reply, s} = live_read(s, scope, limits, :result)
    {:reply, reply, s}
  end

  def handle_call({:event_waits, scope, limits}, _, s) do
    {:reply, read_retained(s, scope, limits, :event_waits), s}
  end

  def handle_call({:transcript, scope, limits}, _, s) do
    {reply, s} = live_read(s, scope, limits, :transcript)
    {:reply, reply, s}
  end

  def handle_call({:input, id, input, context}, _, s) do
    {reply, s} = ingest(s, id, input, context)

    if Map.get(s, :fence_after_reply),
      do: {:stop, :normal, reply, Map.delete(s, :fence_after_reply)},
      else: {:reply, reply, s}
  end

  # A halted engine answers every control with its stored halt, before the control's own
  # checks (ELZ-430): neither writes. Otherwise the control's times are checked before
  # current/1 (control_time/3).
  def handle_call({:control, id, command, context}, _, s) do
    result =
      with :ok <- if(s.halted, do: {:error, s.halted, s}, else: :ok),
           :ok <- if(text?(id, 160), do: :ok, else: {:error, :invalid_control, s}),
           {:ok, at} <- control_time(s, command, context),
           {:ok, s} <- current(s),
           do: apply_control(s, id, command, context, at)

    case result do
      {:ok, s} -> {:reply, {:ok, :applied}, s}
      {:error, reason, s} -> {:reply, {:error, reason}, s}
    end
  end

  def handle_info(
        {:durable_unit_input, id, %{version: 2, kind: :protocol} = record},
        %{opts: %{protocol_version: 2}} = s
      ) do
    try do
      case find_input_fenced(s, id) do
        {:ok, ^record, pairing} ->
          if record.input["kind"] == "outside_event" and pairing in [:paired, :unpaired],
            do: {:noreply, s},
            else: commit_and_drain_input(s, id, record)

        :absent ->
          if local_work_protocol_record?(id, record),
            do: accept_local_work_input(s, id, record),
            else: {:noreply, s}

        # The lookup could not read the journal. A local-work task reports its outcome
        # once, so the outcome is kept (once per ID, as every kept outcome) and the next
        # current/1 looks it up again (flush_pending_local/1). A halted engine keeps its
        # halt and takes nothing.
        {:error, _} ->
          if is_nil(s.halted) and local_work_protocol_record?(id, record),
            do: {:noreply, queue_local_work(s, id, record)},
            else: {:noreply, s}

        _ ->
          {:noreply, s}
      end
    rescue
      _ -> {:noreply, s}
    catch
      _, _ -> {:noreply, s}
    end
  end

  def handle_info({:durable_unit_input, _, %{version: 2, kind: :protocol}}, s), do: {:noreply, s}

  def handle_info(
        {:durable_unit_input, _, %{version: 1, kind: :protocol}},
        %{opts: %{protocol_version: 2}} = s
      ),
      do: {:noreply, s}

  def handle_info({:durable_unit_input, id, %{version: 1, kind: :protocol} = record}, s) do
    case current(s) do
      {:ok, s} ->
        deliver_local_work_input(s, id, record)

      {:error, _, %{halted: reason} = halted} when not is_nil(reason) ->
        {:noreply, halted}

      {:error, _, recovered_s} ->
        if local_work_protocol_record?(id, record),
          do: {:noreply, queue_local_work(recovered_s, id, record)},
          else: {:noreply, recovered_s}
    end
  end

  # An outbox offer can come after the engine's Unit stopped: the Unit check of current/1
  # runs before the drain (with_current_unit/2).
  def handle_info(%Outbox.Item{} = item, s) do
    if s.halted do
      {:noreply, s}
    else
      with_current_unit(s, fn s ->
        case drain(s) do
          {:ok, s} ->
            case ack(s, item) do
              {:ok, s} -> {:noreply, s}
              {reason, s} -> {:noreply, %{s | halted: reason, state: nil, decoded: %{}}}
            end

          {:error, _, s} ->
            {:noreply, s}
        end
      end)
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, s) do
    flush_exit(pid)

    case Map.pop(Map.get(s, :intent_monitors, %{}), ref) do
      {nil, _} ->
        {:noreply, s}

      {key, monitors} ->
        intents =
          if Map.get(s.intents, key) == pid,
            do: Map.delete(s.intents, key),
            else: s.intents

        {:noreply, %{s | intents: intents, intent_monitors: monitors}}
    end
  end

  def handle_info({:EXIT, pid, _reason}, s) do
    {:noreply, drop_intent_pid(s, pid)}
  end

  def handle_info(_, s), do: {:noreply, s}

  # The commit of a v2 input that the engine takes from its mailbox, after the Unit check
  # (and its recovery) of current_unit/1. Everything after that check runs at the
  # reconciled-state boundary (commit_fenced_input/3): an exit there halts the engine with
  # its cache cleared, never returns the state from before the check.
  defp commit_and_drain_input(s, id, record) do
    with_current_unit(s, fn s ->
      case commit_fenced_input(s, id, record) do
        {:ok, s} ->
          {:noreply, s}

        {:error, :pre_write_unavailable, %{halted: nil} = s} ->
          if local_work_protocol_record?(id, record),
            do: {:noreply, queue_local_work(s, id, record)},
            else: {:noreply, s}

        {:error, _, s} ->
          {:noreply, s}
      end
    end)
  end

  defp commit_fenced_input(s, id, record) do
    do_commit_fenced_input = fn s ->
      case read_state_safe(s) do
        {:ok, before, s} ->
          with :ok <- actual_room(before, record),
               {:ok, _, s} <- commit(s, id, record),
               {:ok, s} <- drain(s) do
            {:ok, s}
          else
            {:error, :record_size} ->
              s = serve_committed(s)
              if s.halted, do: {:error, s.halted, s}, else: {:ok, s}

            {:error, reason, s} ->
              {:error, reason, s}
          end

        {:error, :unavailable, s} ->
          {:error, :pre_write_unavailable, s}
      end
    end

    if protocol_version(s) == 2 do
      try do
        do_commit_fenced_input.(s)
      catch
        _, _ ->
          {:error, :delivery_unknown, %{s | halted: :delivery_unknown, state: nil, decoded: %{}}}
      end
    else
      do_commit_fenced_input.(s)
    end
  end

  # After an ingress refusal that follows current/1 (the refused record wrote nothing),
  # the work that current/1 committed (a Resource outcome's step that set a stop, for one)
  # is served by a drain all the same. A drain that ends in a halt keeps it (status/1 shows
  # it: an evidence append that the Writer did not report committed, for one, halts
  # `:delivery_unknown`); one that exits or raises halts the engine `:delivery_unknown`
  # with its cache cleared. The caller's reply is the refusal (refused/2): the input is
  # known not to be written.
  defp serve_committed(s) do
    case drain(s) do
      {:ok, s} -> s
      {:error, _, s} -> s
    end
  catch
    _, _ -> %{s | halted: :delivery_unknown, state: nil, decoded: %{}}
  end

  defp refused(s, reason), do: {{:error, reason}, serve_committed(s)}

  # A drain that no public call starts runs the Unit check of current/1 first
  # (current_unit/1). Any returned error state (a halt, or a live replacement with
  # unfinished recovery) is kept.
  defp with_current_unit(s, fun) do
    case current_unit(s) do
      {:ok, checked} -> fun.(checked)
      {:error, _, error_s} -> {:noreply, error_s}
    end
  end

  defp accept_local_work_input(s, id, record) do
    case current(s) do
      {:ok, s} ->
        deliver_local_work_input(s, id, record)

      # A halt of current/1 (a failed winner read included) stays: status/1 shows it.
      {:error, _, %{halted: reason} = halted} when not is_nil(reason) ->
        {:noreply, halted}

      # Without a halt, keep the returned state (live replacement PID, committed recovery
      # records, unfinished-recovery marker) and keep the local-work outcome for delivery
      # once recovery finishes.
      {:error, _, recovered_s} ->
        {:noreply, queue_local_work(recovered_s, id, record)}
    end
  end

  defp deliver_local_work_input(s, id, record) do
    case commit_local_work(s, id, record) do
      {:ok, s} ->
        {:noreply, s}

      {:error, :pre_write_unavailable, %{halted: nil} = s} ->
        if local_work_protocol_record?(id, record),
          do: {:noreply, queue_local_work(s, id, record)},
          else: {:noreply, s}

      {:error, _, s} ->
        {:noreply, s}
    end
  end

  defp commit_local_work(s, id, record) do
    do_commit_local_work = fn s ->
      record = local_outcome_context(s, record)

      case checked_ingress(s, record.input, Map.merge(record.context, record.correlation)) do
        {:ok, input, correlation, s} ->
          record = %{record | input: input, correlation: correlation}
          commit_fenced_input(s, id, record)

        {:error, :unavailable, s} ->
          {:error, :pre_write_unavailable, s}

        {:error, _} ->
          s = serve_committed(s)
          if s.halted, do: {:error, s.halted, s}, else: {:ok, s}
      end
    end

    if protocol_version(s) == 2 do
      try do
        do_commit_local_work.(s)
      catch
        _, _ ->
          {:error, :delivery_unknown, %{s | halted: :delivery_unknown, state: nil, decoded: %{}}}
      end
    else
      do_commit_local_work.(s)
    end
  end

  defp queue_local_work(s, id, record) do
    if Enum.any?(s.pending_local, fn {existing_id, _} -> existing_id == id end),
      do: s,
      else: %{s | pending_local: s.pending_local ++ [{id, record}]}
  end

  defp prepend_local_work(s, id, record) do
    if Enum.any?(s.pending_local, fn {existing_id, _} -> existing_id == id end),
      do: s,
      else: %{s | pending_local: [{id, record} | s.pending_local]}
  end

  defp flush_pending_local(%{pending_local: []} = s), do: {:ok, s}

  defp flush_pending_local(%{halted: reason} = s) when not is_nil(reason),
    do: {:error, reason, s}

  defp flush_pending_local(%{pending_local: [{id, record} | rest]} = s) do
    result =
      if protocol_version(s) == 2 do
        try do
          case find_input_fenced(s, id) do
            {:ok, ^record, pairing} ->
              popped = %{s | pending_local: rest}

              if record.input["kind"] == "outside_event" and pairing in [:paired, :unpaired],
                do: {:ok, popped},
                else: commit_fenced_input(popped, id, record)

            {:ok, _other, _pairing} ->
              {:ok, %{s | pending_local: rest}}

            :absent ->
              commit_local_work(%{s | pending_local: rest}, id, record)

            {:error, reason} ->
              {:error, reason, s}
          end
        rescue
          _ -> {:error, :source_unavailable, s}
        catch
          _, _ -> {:error, :source_unavailable, s}
        end
      else
        commit_local_work(%{s | pending_local: rest}, id, record)
      end

    case result do
      {:ok, s} ->
        flush_pending_local(s)

      {:error, :pre_write_unavailable, %{halted: nil} = s} ->
        {:error, :unavailable, prepend_local_work(s, id, record)}

      {:error, :pre_write_unavailable, s} ->
        {:error, :unavailable, s}

      {:error, reason, s} ->
        {:error, reason, s}
    end
  end

  defp local_work_protocol_record?(id, %{
         version: version,
         kind: :protocol,
         id: id,
         input: %{"kind" => "action_outcome"},
         context: context,
         correlation: correlation
       })
       when version in [1, 2] do
    is_binary(id) and String.starts_with?(id, "local:") and is_map(context) and
      is_map(correlation) and is_tuple(Map.get(correlation, :occurrence))
  end

  defp local_work_protocol_record?(_, _), do: false

  # A local-work outcome takes the host's pause deadline when its delivery is handled for
  # commit, as every other engine-made record does, never the one of its dispatch.
  defp local_outcome_context(s, record),
    do: %{record | context: Map.take(s.opts.context.(), [:pause_deadline])}

  # An input reads the clock once, before current/1 (input_time/3). The input of a cancel
  # control takes the control's sample instead (`cancel_at`, which comes from the cancel
  # control only, apply_control/5, never from a caller's context). The tasks of the local
  # work that its step closes are cancelled by the rule of every commit (closed_work/3).
  defp ingest(s, id, neutral, context, cancel_at \\ nil)

  defp ingest(
         %{halted: reason, opts: %{protocol_version: 2}} = s,
         id,
         neutral,
         context,
         _cancel_at
       )
       when not is_nil(reason) do
    with true <-
           text?(id, 160) and is_map(neutral) and not is_struct(neutral) and is_map(context) and
             not is_struct(context),
         true <- text?(context[:run_id], 200) and text?(context[:attempt_id], 200),
         false <- Map.has_key?(neutral, "at_ms"),
         "outside_event" <- neutral["kind"],
         :ok <- outside_context(context) do
      case recorded_outside_event(s, id, neutral, context) do
        {:ok, _, :paired} -> {{:ok, :unchanged}, s}
        {:ok, _, :unpaired} -> fence_unpaired(s, reason)
        :absent -> {{:error, reason}, s}
        {:error, lookup_reason} -> {{:error, lookup_reason}, s}
      end
    else
      {:error, validation_reason} -> {{:error, validation_reason}, s}
      _ -> {{:error, reason}, s}
    end
  end

  defp ingest(%{halted: reason} = s, _, _, _, _) when not is_nil(reason),
    do: {{:error, reason}, s}

  defp ingest(s, id, neutral, context, cancel_at) do
    with true <-
           text?(id, 160) and is_map(neutral) and not is_struct(neutral) and is_map(context) and
             not is_struct(context),
         true <- text?(context[:run_id], 200) and text?(context[:attempt_id], 200),
         false <- Map.has_key?(neutral, "at_ms") do
      if protocol_version(s) == 2 and neutral["kind"] == "outside_event" do
        ingest_outside_event(s, id, neutral, context)
      else
        with {:ok, at} <- input_time(s, context, cancel_at),
             {:ok, s} <- current(s) do
          ingest_current(s, id, neutral, context, at)
        else
          {:error, reason, s} -> {{:error, reason}, s}
        end
      end
    else
      _ -> {{:error, :invalid_input}, s}
    end
  catch
    :exit, _ ->
      {{:indeterminate, :delivery}, %{s | halted: :delivery_unknown, state: nil, decoded: %{}}}
  end

  defp ingest_outside_event(s, id, neutral, context) do
    with :ok <- outside_context(context) do
      case recorded_outside_event(s, id, neutral, context) do
        {:ok, _record, :paired} -> {{:ok, :unchanged}, s}
        {:ok, _record, :unpaired} -> fence_unpaired(s)
        :absent -> fresh_outside_event(s, id, neutral, context)
        {:error, reason} -> {{:error, reason}, s}
      end
    else
      {:error, reason} -> {{:error, reason}, s}
    end
  end

  defp outside_context(context) do
    allowed = [:run_id, :attempt_id, :occurrence, :actual, :dispatch, :pause_deadline]

    if Enum.all?(Map.keys(context), &(&1 in allowed)) and context[:actual] in [nil, 0] and
         context[:dispatch] in [nil, "not_dispatched"] and is_tuple(context[:occurrence]),
       do: :ok,
       else: {:error, :invalid_correlation}
  end

  defp fence_unpaired(s, reply_reason \\ :delivery_unknown) do
    unit_stop =
      try do
        DynamicUnits.stop(s.opts.directory, s.opts.identity)
      rescue
        _ -> {:error, :unavailable}
      catch
        _, _ -> {:error, :unavailable}
      end

    work_stop =
      try do
        case GenServer.whereis(s.opts.async_work) do
          pid when is_pid(pid) -> GenServer.stop(pid, :normal, @call_limit)
          _ -> {:error, :unavailable}
        end
      rescue
        _ -> {:error, :unavailable}
      catch
        _, _ -> {:error, :unavailable}
      end

    {intents_stop, s} =
      case stop_all_intents(s, timeout: @call_limit) do
        {:ok, cleared} -> {:ok, cleared}
        {:error, :unavailable, remaining} -> {{:error, :unavailable}, remaining}
      end

    if unit_stop == :ok and work_stop == :ok and intents_stop == :ok do
      s = %{
        s
        | unit: nil,
          halted: reply_reason,
          state: nil,
          decoded: %{},
          work: %{},
          lost: %{}
      }

      {{:error, reply_reason}, Map.put(s, :fence_after_reply, true)}
    else
      {{:error, :stop_unknown}, %{s | halted: :stop_unknown, state: nil, decoded: %{}}}
    end
  end

  defp recorded_outside_event(s, id, neutral, context) do
    case find_input_fenced(s, id) do
      :absent ->
        :absent

      {:ok,
       %{kind: :protocol, input: input, correlation: correlation, context: original_context} =
           record, pairing} ->
        if Map.delete(input, "at_ms") === neutral and record.run_id === context.run_id and
             record.attempt_id === context.attempt_id and
             correlation[:occurrence] === context[:occurrence] and
             Map.take(original_context, [:pause_deadline]) === Map.take(context, [:pause_deadline]),
           do: {:ok, record, pairing},
           else: {:error, :input_id_conflict}

      {:ok, _, _} ->
        {:error, :input_id_conflict}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :source_unavailable}
  catch
    _, _ -> {:error, :source_unavailable}
  end

  defp fresh_outside_event(s, id, neutral, context) do
    # A context pause deadline above @max_time is refused before the source read and
    # current/1 (ELZ-430); recheck_fresh_event/4 refuses a clock sample above it.
    with :ok <- bounded_pause(context),
         :ok <- decode_outside_event(neutral),
         :ok <- valid_fresh_event_ingress_size(id, neutral),
         {:ok, state, s} <- read_state_safe(s),
         key = context[:occurrence],
         slot = state.slots[key],
         source = s.opts.event_source,
         :ok <- valid_fresh_event_correlation(s, state, slot, source, neutral, context),
         {:ok, action} <- action_for(s, state, key),
         %{result: result_schema} <- choose(s, "wait_event", fn -> action end),
         :ok <- valid_requested_event_payload(s, neutral, result_schema),
         {:ok, %{head: head, event: event} = response} <-
           source_read(source, event_scope(s), neutral["event_id"]),
         true <- map_size(response) == 2,
         :ok <- valid_event_head(head, slot.event_cursor),
         :ok <-
           valid_source_event(
             event,
             neutral,
             source.id,
             slot.event_ticket,
             result_schema,
             slot.event_cursor,
             head
           ),
         :ok <- check_event_payload(s, event) do
      # The event's one clock sample is read here, after the source read and before
      # current/1 can journal the owner's Run view; the recheck after current/1 takes the same
      # time (ELZ-430), so a sample that fails its bound writes nothing.
      case recheck_fresh_event(s, context, slot, s.opts.clock) do
        {:ok, checked_s, _wait, at} ->
          case current(checked_s) do
            {:ok, recovered_s} ->
              deliver_fresh_outside_event(recovered_s, id, neutral, context, slot, event, head, at)

            {:error, reason, recovered_s} ->
              {{:error, reason}, recovered_s}
          end

        {:error, reason, checked_s} ->
          {{:error, reason}, checked_s}
      end
    else
      {:error, :unavailable, s} -> {{:error, :unavailable}, s}
      {:error, :pause_deadline_required} -> {{:error, :pause_deadline_required}, s}
      {:error, {:source_read, :not_found}} -> {{:error, :source_not_found}, s}
      {:error, {:source_read, :gap}} -> {{:error, :source_gap}, s}
      {:error, {:source_read, :unavailable}} -> {{:error, :source_unavailable}, s}
      {:error, :not_found} -> {{:error, :source_not_found}, s}
      {:error, :gap} -> {{:error, :source_gap}, s}
      {:error, :unavailable} -> {{:error, :source_unavailable}, s}
      {:error, :invalid_payload} -> {{:error, :invalid_payload}, s}
      {:error, :invalid_correlation} -> {{:error, :invalid_correlation}, s}
      _ -> {{:error, :source_unavailable}, s}
    end
  end

  # The wait and the owner are checked as they are now; `sample` gives the event's time.
  defp recheck_fresh_event(s, context, original_slot, sample) do
    attempt = context[:attempt_id]
    key = context[:occurrence]
    source = s.opts.event_source

    with {:ok, owner} <- Run.status(s.opts.run_owner, s.opts.run_id),
         true <- is_nil(owner.outcome) and owner.current_attempt == attempt,
         {:ok, state, s} <- read_state_safe(s),
         true <- state.control.attempt_id == attempt,
         wait when is_map(wait) <- state.slots[key],
         true <-
           Map.get(wait, :kind) == "wait_event" and Map.get(wait, :phase) == :waiting and
             Map.get(wait, :attempt_id) == attempt and
             Map.get(wait, :activation_id) == original_slot.activation_id and
             Map.get(wait, :deadline_ms) == original_slot.deadline_ms and
             Map.get(wait, :event_ticket) == original_slot.event_ticket and
             Map.get(wait, :event_cursor) == original_slot.event_cursor and
             Map.get(wait, :event_source_id) == original_slot.event_source_id and
             Map.get(wait, :event_source_version) == original_slot.event_source_version and
             source.id == original_slot.event_source_id and
             source.version == original_slot.event_source_version,
         {:ok, at} <- valid_sample(sample.()),
         true <- is_integer(Map.get(wait, :deadline_ms)) and at < Map.get(wait, :deadline_ms) do
      {:ok, s, wait, at}
    else
      {:error, :unavailable, s} -> {:error, :unavailable, s}
      false -> {:error, :invalid_correlation, s}
      nil -> {:error, :invalid_correlation, s}
      {:error, :invalid_correlation} -> {:error, :invalid_correlation, s}
      # Any clock sample that is not a time from 1 to @max_time (nil, 0, above it).
      {:error, :invalid_sample} -> {:error, :invalid_input, s}
      _ -> {:error, :source_unavailable, s}
    end
  end

  defp valid_sample(at) when is_integer(at) and at > 0 and at <= @max_time, do: {:ok, at}
  defp valid_sample(_), do: {:error, :invalid_sample}

  defp deliver_fresh_outside_event(s, id, neutral, context, original_slot, event, head, at) do
    case recheck_fresh_event(s, context, original_slot, fn -> at end) do
      {:ok, checked_s, slot, at} ->
        input = Map.put(neutral, "at_ms", at)

        case PatternStep.decode(input, 2) do
          {:ok, _} ->
            source = checked_s.opts.event_source

            correlation = %{
              occurrence: context[:occurrence],
              actual: 0,
              source_version: source.version,
              source_sequence: event.sequence,
              source_head_revision: head.revision,
              activation_id: slot.activation_id,
              event_digest:
                event_digest(
                  event.id,
                  event.source_id,
                  event.correlation_id,
                  event.sequence,
                  source.version,
                  event.schema_id,
                  event.schema_version,
                  event.payload
                )
            }

            case submit_ingress(checked_s, id, input, input, correlation, context) do
              {{:error, :input_too_large}, current_s} -> {{:error, :invalid_payload}, current_s}
              result -> result
            end

          _ ->
            refused(checked_s, :source_unavailable)
        end

      {:error, reason, checked_s} ->
        refused(checked_s, reason)
    end
  catch
    :exit, _ ->
      {{:indeterminate, :delivery}, %{s | halted: :delivery_unknown, state: nil, decoded: %{}}}
  end

  defp source_read(source, scope, event_id) do
    result =
      try do
        source.read.(scope, event_id)
      rescue
        _ -> {:error, :unavailable}
      catch
        _, _ -> {:error, :unavailable}
      end

    case result do
      {:ok, _} = result ->
        result

      {:error, reason} when reason in [:not_found, :unavailable, :gap] ->
        {:error, {:source_read, reason}}

      _ ->
        {:error, {:source_read, :unavailable}}
    end
  end

  defp decode_outside_event(neutral) do
    case PatternStep.decode(Map.put(neutral, "at_ms", 1), 2) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_payload}
    end
  end

  defp valid_fresh_event_ingress_size(id, neutral) do
    if bytes({1, {id, neutral}}) <= @ingress_bytes,
      do: :ok,
      else: {:error, :invalid_payload}
  rescue
    _ -> {:error, :invalid_payload}
  end

  defp valid_fresh_event_correlation(s, state, slot, source, input, context) do
    attempt = context[:attempt_id]

    with %{kind: "wait_event", phase: :waiting, attempt_id: ^attempt} <- slot,
         true <- context.run_id == s.opts.run_id and state.control.attempt_id == attempt,
         true <- input["action_id"] == slot.action_id,
         true <- input["source_id"] == slot.event_source_id and input["source_id"] == source.id,
         true <- input["correlation_id"] == slot.event_ticket,
         {:ok, owner} <- Run.status(s.opts.run_owner, s.opts.run_id),
         true <- is_nil(owner.outcome) and owner.current_attempt == attempt do
      :ok
    else
      _ -> {:error, :invalid_correlation}
    end
  rescue
    _ -> {:error, :invalid_correlation}
  catch
    _, _ -> {:error, :invalid_correlation}
  end

  defp valid_requested_event_payload(s, input, {schema_id, schema_version}) do
    if {input["schema_id"], input["schema_version"]} == {schema_id, schema_version} and
         check_payload(s, input) == :ok,
       do: :ok,
       else: {:error, :invalid_payload}
  rescue
    _ -> {:error, :invalid_payload}
  end

  defp valid_requested_event_payload(_, _, _), do: {:error, :invalid_payload}

  defp action_for(s, state, key) do
    {action, _s} = read_action(s, state, key)
    if is_map(action), do: {:ok, action}, else: {:error, :invalid_correlation}
  end

  defp event_scope(s),
    do: %{tenant: s.opts.tenant, principal: s.opts.principal, run_id: s.opts.run_id}

  defp valid_event_head(%{revision: revision, low_water: low_water} = head, cursor)
       when map_size(head) == 2 and is_integer(revision) and revision >= 0 and
              is_integer(low_water) and low_water >= 0 do
    cond do
      low_water > revision -> {:error, :unavailable}
      low_water > 0 -> {:error, :gap}
      cursor > revision -> {:error, :gap}
      true -> :ok
    end
  end

  defp valid_event_head(_, _), do: {:error, :unavailable}

  defp valid_activation_head(head), do: valid_event_head(head, 0)

  defp valid_source_event(
         event,
         input,
         source_id,
         ticket,
         {schema_id, schema_version},
         cursor,
         head
       )
       when is_map(event) and map_size(event) == 7 do
    keys = [:id, :source_id, :correlation_id, :sequence, :schema_id, :schema_version, :payload]

    cond do
      Enum.sort(Map.keys(event)) != Enum.sort(keys) ->
        {:error, :unavailable}

      event.id != input["event_id"] or event.source_id != source_id or
          event.correlation_id != ticket ->
        {:error, :invalid_correlation}

      not is_integer(event.sequence) or event.sequence <= 0 ->
        {:error, :unavailable}

      event.sequence <= cursor ->
        {:error, :invalid_correlation}

      event.sequence > head.revision ->
        {:error, :unavailable}

      {event.schema_id, event.schema_version} != {schema_id, schema_version} ->
        {:error, :invalid_payload}

      not same_payload?(event.payload, input["payload"]) ->
        {:error, :invalid_payload}

      true ->
        :ok
    end
  end

  defp valid_source_event(_, _, _, _, _, _, _), do: {:error, :unavailable}

  defp same_payload?(left, right) do
    binary(left) == binary(right)
  rescue
    _ -> false
  end

  defp check_event_payload(s, event) do
    case check_payload(s, %{
           "schema_id" => event.schema_id,
           "schema_version" => event.schema_version,
           "payload" => event.payload
         }) do
      :ok -> :ok
      _ -> {:error, :invalid_payload}
    end
  end

  # The input is recorded at `at`, its one clock sample, which input_time/3 (for the input
  # of a cancel control, control_time/3) took and checked before current/1. Every refusal
  # after current/1 serves the work that current/1 committed (refused/2).
  defp ingest_current(s, id, neutral, context, at) do
    input = Map.put(neutral, "at_ms", at)

    with {:ok, _} <- decode_step(input, protocol_version(s)),
         {:ok, checked, correlation, s} <- checked_ingress(s, input, context) do
      submit_ingress(s, id, input, checked, correlation, context)
    else
      {:error, :unavailable, s} -> {{:error, :unavailable}, s}
      {:error, reason} -> refused(s, reason)
    end
  end

  defp submit_ingress(s, id, input, checked, correlation, context) do
    record = %{
      version: protocol_version(s),
      kind: :protocol,
      id: id,
      input: checked,
      run_id: context.run_id,
      attempt_id: context.attempt_id,
      correlation: correlation,
      context: Map.take(context, [:verified_person, :pause_deadline])
    }

    with true <- plain?(record),
         :ok <-
           if(bytes({1, {id, record}}) <= @ingress_bytes, do: :ok, else: {:error, :input_too_large}),
         {:ok, record} <-
           original_record(s, id, record, &recheck_settled(s, input, context, record, &1)),
         :ok <- preflight_paused_event(s, record),
         :ok <- pause_operand(s, record.context, record.input["at_ms"]),
         {:ok, before, s} <- read_state_safe(s),
         :ok <- actual_room(before, record),
         held = s.work,
         result = DurableUnit.step(s.unit, id, record, @call_limit) do
      s = %{s | state: nil}

      case result do
        {:ok, disposition} ->
          # The closed work's tasks are cancelled before the drain dispatches anything.
          s = closed_work(s, held, id)
          s = if disposition == :applied, do: advance_verified_prefix(s), else: s

          case drain(s) do
            {:ok, s} ->
              {{:ok, disposition}, s}

            {:error, reason, s} ->
              {{:error, reason}, s}
          end

        other ->
          {:error, reason, s} = storage_failure(s, other)
          {{:error, reason}, s}
      end
    else
      # A refusal before the write (its size, its ID, its time, its room): nothing of the
      # input is written, and the reply is that refusal (refused/2).
      {:error, :unavailable, s} -> {{:error, :unavailable}, s}
      {:error, reason} -> refused(s, reason)
      _ -> refused(s, :invalid_input)
    end
  end

  # ELZ-496: after each record that the engine commits, the held task of every local work
  # that the record closed is cancelled at once, before anything else is dispatched: a
  # cancel control, a change of Attempt, the end of the Run or an expiry pass. `held` is
  # the engine's work (the tasks of running local work) taken before the step; the read
  # after it drops the keys of the slots that the record settled. A slot settled by its own
  # task's outcome needs no cancel. A cancel that loses to a pending stop, a slot that a
  # request-cap stop retains, a duplicate and a refusal close nothing, so they cancel
  # nothing. The cancel adds no record: the closing record is the slot's only record, a
  # late offer of the task is refused as for any settled slot, and the kill does not undo
  # an effect that the task had started (local work has none: AsyncWork's Need).
  defp closed_work(%{intents: intents} = s, held, _id)
       when map_size(held) == 0 and map_size(intents) == 0,
       do: s

  defp closed_work(s, held, id) do
    case read_state_safe(s) do
      {:ok, state, s} ->
        for {key, ref} <- held,
            not Map.has_key?(s.work, key),
            id != stable_id("local:", {1, s.opts.run_id, key}),
            do: cancel_task(s, ref)

        stop_settled_intents(s, state)

      {:error, :unavailable, s} ->
        s
    end
  end

  # A cancel is best effort for work that is already closed: the closing record has
  # committed, so a cancel call that exits neither halts nor fails the engine. With
  # AsyncWork gone the task runs to its own deadline; a call that exits on its limit can
  # still take effect when AsyncWork answers later. A late offer is classified late.
  defp cancel_task(s, ref) do
    AsyncWork.cancel(s.opts.async_work, ref)
  catch
    :exit, _ -> :ok
  end

  defp preflight_paused_event(s, %{version: 2, input: %{"kind" => "outside_event"}} = record) do
    case read_state_safe(s) do
      {:error, :unavailable, s} ->
        {:error, :unavailable, s}

      {:ok, state, _s} ->
        key = record.correlation.occurrence
        slot = state.slots[key]

        if state.control.lifecycle.phase == :paused and is_map(slot) and slot.phase == :waiting and
             slot.kind == "wait_event" do
          case protocol_transition(state, record) do
            {:continue, candidate, true, callable} ->
              paused? = candidate.control.lifecycle.phase == :paused

              retain? =
                not candidate.control.generation_closed and is_nil(candidate.control.stop_pending) and
                  not candidate.control.callables[callable].closed and key != nil

              cond do
                paused? and retain? ->
                  with {:ok, pending} <- paused_pending_input(candidate, record),
                       true <- admits?(pending),
                       final = finalize_step_state(pending),
                       true <- admits?(final) do
                    :ok
                  else
                    _ -> {:error, :invalid_payload}
                  end

                candidate.control.lifecycle.phase == :terminal or not retain? ->
                  if admits?(finalize_step_state(candidate)),
                    do: :ok,
                    else: {:error, :invalid_payload}

                true ->
                  {:error, :invalid_payload}
              end

            _ ->
              {:error, :invalid_payload}
          end
        else
          :ok
        end
    end
  rescue
    _ -> {:error, :invalid_payload}
  catch
    _, _ -> {:error, :invalid_payload}
  end

  defp preflight_paused_event(_, _), do: :ok

  # `admitted` gives the action of an occurrence whose slot no longer holds it, or
  # {:error, :unavailable} when its journal read fails; that error is then the result.
  defp checked_ingress(s, input, context, admitted \\ fn -> nil end) do
    correlation = Map.take(context, [:occurrence, :actual, :dispatch, :loss, :resource])
    key = context[:occurrence]

    with {:ok, state, s} <- read_state_safe(s) do
      slot = state.slots[key]

      expected =
        cond do
          slot && slot.kind == "local_work" &&
              correlation[:loss] in [:killed, :timed_out, :unavailable] ->
            {:ok, {@refusal_schema, 1}, s}

          slot ->
            choose_expected(s, state, key, slot, admitted)

          true ->
            {:ok, nil, s}
        end

      with {:ok, expected, s} <- expected,
           do: checked_against(s, input, context, correlation, slot, expected)
    end
  end

  defp checked_against(s, input, context, correlation, slot, expected) do
    cond do
      input["kind"] in ["action_outcome", "person_answer"] and slot != nil and
          (input["action_id"] != slot.action_id or input["outcome"] == "late" or
             (slot.kind == "ask_person" and input["kind"] == "action_outcome" and
                input["outcome"] == "completed") or
             (input["kind"] == "person_answer" and
                (slot.kind != "ask_person" or slot[:person_id] != input["person_id"] or
                   context[:verified_person] != input["person_id"]))) ->
        if check_payload(s, input) == :ok and
             {input["schema_id"], input["schema_version"]} == expected,
           do: {:ok, input, correlation, s},
           else: {:error, :invalid_correlation}

      input["kind"] in ["wake", "cancel"] ->
        {:ok, input, correlation, s}

      input["kind"] in ["action_outcome", "person_answer"] and is_nil(slot) ->
        {:ok, input, correlation, s}

      expected != nil and {input["schema_id"], input["schema_version"]} != expected ->
        {:ok, invalid_outcome(s, slot, input, "invalid_outcome"),
         Map.put(correlation, :loss, :unavailable), s}

      true ->
        case check_payload(s, input) do
          :ok ->
            {:ok, input, correlation, s}

          {:error, reason} when not is_nil(slot) ->
            reason =
              if reason in [:too_large, :too_deep], do: "outcome_too_large", else: "invalid_outcome"

            {:ok, invalid_outcome(s, slot, input, reason),
             Map.put(correlation, :loss, :unavailable), s}

          _ ->
            {:error, :invalid_payload}
        end
    end
  end

  defp choose_expected(s, state, key, slot, admitted) do
    case s.opts.bindings[slot.kind] do
      %{result: result} ->
        {:ok, result, s}

      by_schema when is_map(by_schema) ->
        {act, s} =
          if slot[:action] || Map.has_key?(state.requests, elem(key, 0)),
            do: read_action(s, state, key),
            else: {admitted.(), s}

        case act do
          {:error, :unavailable} = error -> error
          %{"schema_id" => schema_id} -> {:ok, by_schema[schema_id][:result], s}
          _ -> {:ok, nil, s}
        end

      nil ->
        {:ok, nil, s}
    end
  end

  defp invalid_outcome(s, slot, input, reason) do
    class = if slot.kind == "local_work", do: "failed", else: "unknown"

    outcome(
      protocol_version(s),
      slot.action_id,
      class,
      @refusal_schema,
      %{
        "reason" => reason,
        "gate_id" => s.opts.gate.id,
        "gate_version" => s.opts.gate.version,
        "request" => 0,
        "index" => 0
      },
      input["at_ms"]
    )
  end

  # Find the original committed or unresolved input without asking the pattern.
  # The host retains full history; a changed same-ID retry is not a fresh call.
  # `again` may give a second candidate for a recorded protocol input that differs.
  # A failed journal read is {:error, :unavailable}: nothing is known about the ID.
  defp original_record(s, id, candidate, again) do
    with {origin, record} when origin in [:new, :recorded] <-
           lookup_record(s, id, candidate, again),
         do: {:ok, record}
  end

  # The lookup's own answer on whether the journal holds the ID: {:new, candidate} when it
  # holds no input of the ID, {:recorded, original} when it holds one that the candidate
  # equals.
  defp lookup_record(s, id, candidate, again \\ fn _ -> nil end) do
    case find_input(s.opts.store, s.opts.identity, id, 1) do
      nil ->
        {:new, candidate}

      {:error, :unavailable} = error ->
        error

      # A candidate of another kind is a conflict: it falls to the last clause.
      %{kind: :protocol} = original when candidate.kind == :protocol ->
        comparable = fn r -> r |> put_in([:input, "at_ms"], 0) end

        if comparable.(original) === comparable.(candidate) do
          {:recorded, original}
        else
          case again.(original) do
            {:error, :unavailable} = error ->
              error

            second ->
              if second && comparable.(original) === comparable.(second),
                do: {:recorded, original},
                else: {:error, :input_id_conflict}
          end
        end

      %{kind: :lifecycle} = original when candidate.kind == :lifecycle ->
        comparable = fn r -> put_in(r.command.at_ms, 0) end

        if comparable.(original) === comparable.(candidate),
          do: {:recorded, original},
          else: {:error, :input_id_conflict}

      _ ->
        {:error, :input_id_conflict}
    end
  end

  # The slot of a settled occurrence keeps no action, so a retry of a recorded refusal is
  # checked again with the action of its admission, as at the first time. Nothing is written.
  defp recheck_settled(s, input, context, record, %{input: %{"kind" => "action_outcome"}}) do
    key = context[:occurrence]

    with {:ok, state, s} <- read_state_safe(s),
         %{phase: :settled} = slot <- state.slots[key],
         nil <- slot[:action],
         false <- Map.has_key?(state.requests, elem(key, 0)),
         {:ok, checked, correlation, _} <-
           checked_ingress(s, input, context, fn -> admitted_action(s, key) end) do
      %{record | input: checked, correlation: correlation}
    else
      # The admission or state could not be read: the retry is unanswered, not a conflict.
      {:error, :unavailable} = error -> error
      {:error, :unavailable, _} -> {:error, :unavailable}
      _ -> nil
    end
  end

  defp recheck_settled(_, _, _, _, _), do: nil

  defp admitted_action(s, key) do
    id = stable_id("admit:", {s.opts.run_id, key})

    case find_input(s.opts.store, s.opts.identity, id, 1) do
      %{kind: :admission, facts: facts} -> facts[:action]
      {:error, :unavailable} = error -> error
      _ -> nil
    end
  end

  # Uses O(1) lookup_key indexing when the Store exports lookup/3 and the stream is keyed;
  # falls back to a complete scan for legacy unkeyed streams or custom wrappers without lookup/3.
  # A failed read or pruned history (low_water > 0) gives {:error, :unavailable}.
  defp find_input(store, stream, id, 1) do
    if keeps_keys?(store) do
      case Elzoo.DurableLog.Store.read(store, :head, [stream]) do
        {:ok, %{low_water: 0, revision: 0}} ->
          nil

        {:ok, %{low_water: 0}} ->
          case Elzoo.DurableLog.Store.read(store, :lookup, [
                 stream,
                 DurableUnit.input_lookup_key(id)
               ]) do
            {:ok, %{kind: "input", payload: payload}} ->
              case decode_input_payload(payload) do
                {:ok, ^id, record} -> record
                _ -> {:error, :unavailable}
              end

            {:ok, :absent} ->
              case keyed_stream?(store, stream) do
                true -> nil
                false -> find_input_scan(store, stream, id, 1)
                :error -> {:error, :unavailable}
              end

            {:error, :lookup_unsupported} ->
              find_input_scan(store, stream, id, 1)

            _ ->
              {:error, :unavailable}
          end

        _ ->
          {:error, :unavailable}
      end
    else
      find_input_scan(store, stream, id, 1)
    end
  end

  defp find_input(store, stream, id, from), do: find_input_scan(store, stream, id, from)

  defp keyed_stream?(store, stream) do
    with {:ok, %{kind: "input", payload: payload}, _head} <-
           Elzoo.DurableLog.Store.read(store, :read_at, [stream, 1]),
         {1, {first_id, _}} when is_binary(first_id) <- :erlang.binary_to_term(payload, [:safe]),
         {:ok, found} <-
           Elzoo.DurableLog.Store.read(store, :lookup, [
             stream,
             DurableUnit.input_lookup_key(first_id)
           ]) do
      match?(%{sequence: 1}, found)
    else
      {:ok, :absent, _head} -> true
      {:error, :lookup_unsupported} -> false
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp keeps_keys?({module, _}),
    do: Code.ensure_loaded?(module) and function_exported?(module, :lookup, 3)

  # Matches Elzoo.Checkpoint's @max_tail_pages (pieces/state/checkpoint/lib/elzoo/checkpoint.ex).
  @max_tail_pages 10_000

  defp find_input_scan(store, stream, id, from, page \\ 0)

  defp find_input_scan(_store, _stream, _id, _from, page) when page >= @max_tail_pages,
    do: {:error, :unavailable}

  defp find_input_scan(store, stream, id, from, page) do
    case Elzoo.DurableLog.read(store, stream, from, 1_000) do
      {:ok, rows, %{low_water: 0}} ->
        case scan_input_rows(rows, id) do
          {:ok, record} ->
            record

          {:error, :unavailable} = error ->
            error

          :not_found ->
            if length(rows) < 1_000 do
              nil
            else
              case List.last(rows) do
                %{sequence: last} when is_integer(last) and last >= from ->
                  find_input_scan(store, stream, id, last + 1, page + 1)

                _ ->
                  {:error, :unavailable}
              end
            end
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp scan_input_rows(rows, id) do
    Enum.reduce_while(rows, :not_found, fn row, :not_found ->
      if row.kind == "input" do
        case decode_input_payload(row.payload) do
          {:ok, ^id, record} -> {:halt, {:ok, record}}
          {:ok, _, _} -> {:cont, :not_found}
          :error -> {:halt, {:error, :unavailable}}
        end
      else
        {:cont, :not_found}
      end
    end)
  end

  defp decode_input_payload(payload) when is_binary(payload) do
    case :erlang.binary_to_term(payload, [:safe]) do
      {1, {input_id, record}} when is_binary(input_id) and is_map(record) ->
        {:ok, input_id, record}

      _ ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  defp decode_input_payload(_), do: :error

  defp decode_request_payload(payload) when is_binary(payload) do
    case :erlang.binary_to_term(payload, [:safe]) do
      {1, {:request, request}} -> {:ok, request}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp decode_request_payload(_), do: :error

  defp find_input_fenced(s, id) do
    version = protocol_version(s)

    fold =
      DurableUnit.fold(
        operator: {Elzoo.RunEngine.Transition, :step, empty_state(version)},
        retention_count: 1
      )

    with {:ok, record, model, paired, head} <-
           fenced_input_pages(
             s.opts.store,
             s.opts.identity,
             id,
             1,
             nil,
             nil,
             fold.initial,
             false,
             fold,
             version
           ),
         {:ok, [], current_head} <-
           Elzoo.DurableLog.read(s.opts.store, s.opts.identity, head.revision + 1, 1),
         :ok <- fenced_unit_head(current_head),
         true <- fenced_head_identity(head) == fenced_head_identity(current_head) do
      cond do
        not is_nil(record) -> {:ok, record, if(paired, do: :paired, else: :unpaired)}
        is_nil(model.pending) -> :absent
        true -> {:error, :source_unavailable}
      end
    else
      {:error, :input_id_conflict} -> {:error, :input_id_conflict}
      {:error, {:pruned, _}} -> {:error, :source_gap}
      {:error, :source_gap} -> {:error, :source_gap}
      {:error, _} -> {:error, :source_unavailable}
      false -> {:error, :source_unavailable}
      _ -> {:error, :source_unavailable}
    end
  rescue
    _ -> {:error, :source_unavailable}
  catch
    :exit, _ -> {:error, :source_unavailable}
    _, _ -> {:error, :source_unavailable}
  end

  defp fenced_input_pages(store, stream, id, from, head, found, model, paired, fold, version) do
    case Elzoo.DurableLog.read(store, stream, from, 1_000) do
      {:ok, rows, current_head} when is_list(rows) and is_map(current_head) ->
        head = head || current_head

        with :ok <- fenced_unit_head(current_head),
             true <- fenced_head_identity(head) == fenced_head_identity(current_head),
             :ok <-
               if(from > head.revision or length(rows) == min(1_000, head.revision - from + 1),
                 do: :ok,
                 else: {:error, :source_gap}
               ),
             {:ok, found, model, paired} <-
               fenced_input_rows(rows, stream, from, id, found, model, paired, fold, version) do
          if from > head.revision do
            if rows == [], do: {:ok, found, model, paired, head}, else: {:error, :source_gap}
          else
            last = List.last(rows)

            fenced_input_pages(
              store,
              stream,
              id,
              last.sequence + 1,
              head,
              found,
              model,
              paired,
              fold,
              version
            )
          end
        else
          {:error, _} = error -> error
          false -> {:error, :source_unavailable}
          _ -> {:error, :source_unavailable}
        end

      {:error, {:pruned, _}} ->
        {:error, :source_gap}

      _ ->
        {:error, :source_unavailable}
    end
  rescue
    _ -> {:error, :source_unavailable}
  catch
    _, _ -> {:error, :source_unavailable}
  end

  defp fenced_input_rows(rows, stream, first, id, found, model, paired, fold, version) do
    Enum.reduce_while(Enum.with_index(rows), {:ok, found, model, paired}, fn
      {row, index}, {:ok, current, current_model, current_paired} ->
        sequence = first + index

        if row.stream == stream and row.sequence == sequence and
             Elzoo.DurableLog.validate_row(row, fold, %{max_record_bytes: @record_bytes}) == :ok do
          with {:ok, next_found} <- fenced_input_record(row, id, current, version),
               {:ok, next_model} <- reduce_fenced_input_row(fold, current_model, row, version) do
            completed_target = row.kind == "result" and match?({^id, _}, current_model.pending)
            {:cont, {:ok, next_found, next_model, current_paired or completed_target}}
          else
            {:error, _} = error -> {:halt, error}
          end
        else
          {:halt, {:error, :source_gap}}
        end
    end)
  rescue
    _ -> {:error, :source_gap}
  catch
    _, _ -> {:error, :source_gap}
  end

  defp fenced_input_record(%{kind: "input", payload: payload}, id, current, version) do
    case :erlang.binary_to_term(payload, [:safe]) do
      {1, {input_id, record}}
      when is_binary(input_id) and byte_size(input_id) in 1..160 and is_map(record) ->
        cond do
          not Elzoo.RunEngine.HistoryVersion.valid_record?(record, input_id, version) ->
            {:error, :source_unavailable}

          input_id != id ->
            {:ok, current}

          is_nil(current) ->
            {:ok, record}

          current == record ->
            {:ok, current}

          true ->
            {:error, :input_id_conflict}
        end

      _ ->
        {:error, :source_gap}
    end
  end

  defp fenced_input_record(%{kind: "result"}, _, current, _), do: {:ok, current}
  defp fenced_input_record(_, _, _, _), do: {:error, :source_gap}

  defp reduce_fenced_input_row(fold, model, row, version) do
    next = fold.reduce.(model, row.kind, row.schema_version, row.payload)

    if is_map(next.state) and Elzoo.RunEngine.HistoryVersion.valid_state?(next.state, version),
      do: {:ok, next},
      else: {:error, :source_unavailable}
  rescue
    _ -> {:error, :source_unavailable}
  catch
    _, _ -> {:error, :source_unavailable}
  end

  defp fenced_unit_head(head) when is_map(head) do
    revision = Map.get(head, :revision)
    low_water = Map.get(head, :low_water)
    capabilities = get_in(head, [:capabilities, :append_visibility])

    cond do
      not is_integer(revision) or revision < 0 or not is_integer(low_water) or low_water < 0 ->
        {:error, :source_unavailable}

      low_water > revision ->
        {:error, :source_unavailable}

      low_water > 0 ->
        {:error, :source_gap}

      capabilities not in [:atomic, :staged_uncommitted_tail] or
          not is_nil(Map.get(head, :staged_tail)) ->
        {:error, :source_unavailable}

      true ->
        :ok
    end
  end

  defp fenced_unit_head(_), do: {:error, :source_gap}

  defp fenced_head_identity(head),
    do: Map.take(head, [:revision, :low_water, :capabilities, :staged_tail])

  # The Unit safely decodes whole committed states, not just protocol inputs.
  # Budget.initial/4 already loads the Budget representation before the first open.
  defp start_unit(directory, identity) do
    with :ok <- ensure_runtime_modules_loaded() do
      DynamicUnits.start(directory, identity)
    end
  end

  defp ensure_runtime_modules_loaded do
    modules = [
      Aggregation,
      Authorization,
      BotRunLifecycle,
      PatternStep,
      Elzoo.RunEngine.HistoryVersion,
      Elzoo.RunEngine.Capacity,
      Elzoo.RunEngine.Transition,
      Elzoo.RunEngine.ResultReader,
      __MODULE__
    ]

    Enum.reduce_while(modules, :ok, fn mod, :ok ->
      case Code.ensure_loaded(mod) do
        {:module, ^mod} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp current(%{halted: reason} = s) when not is_nil(reason), do: {:error, reason, s}

  defp current(s) do
    case checked_unit(s) do
      {:same, s} ->
        with {:ok, s} <- sync_run(s),
             {:ok, s} <- consume_resources(s),
             do: flush_pending_local(s)

      replaced ->
        replaced
    end
  catch
    :exit, _ ->
      {:error, :ownership_unknown, %{s | halted: :ownership_unknown, state: nil, decoded: %{}}}
  end

  # The Unit check of current/1 alone, for a drain that no public call starts (an outbox
  # offer, an input that the Unit delivers).
  defp current_unit(%{halted: reason} = s) when not is_nil(reason), do: {:error, reason, s}

  defp current_unit(s) do
    case checked_unit(s) do
      {:same, s} -> flush_kept_local(s)
      replaced -> replaced
    end
  catch
    :exit, _ ->
      {:error, :ownership_unknown, %{s | halted: :ownership_unknown, state: nil, decoded: %{}}}
  end

  # The flush of current_unit/1 on the same Unit. A kept v2 outcome is committed only
  # after the owner's Run view is reconciled (sync_run/1), as current/1 and a replacement's
  # recovery do before their flush: an Attempt that the owner began meanwhile closes the
  # old work first, so the kept outcome commits as a late one. When the owner cannot be
  # read, sync_run/1 halts `:run_unavailable`, as it does in current/1: the outcome is
  # not committed. Protocol version 1 flushes as before.
  defp flush_kept_local(%{pending_local: []} = s), do: {:ok, s}

  defp flush_kept_local(%{opts: %{protocol_version: 2}} = s) do
    with {:ok, s} <- sync_run(s), do: flush_pending_local(s)
  end

  defp flush_kept_local(s), do: flush_pending_local(s)

  # Every path that can drain checks the engine's Unit first. A replacement Unit (one that
  # started after the engine's Unit stopped) is recovered in the order of a start: the
  # decision on a pending stop (recover_stop/1), the owner's Run view (sync_run/1), then
  # the loss of running local work (recover_local/1), before anything is delivered. When a
  # recovery step fails without a halt, the returned state keeps the live replacement PID,
  # committed recovery records and the unfinished stage (`recovering`), so the next call
  # resumes from that stage without re-running `recover_local/1` or `recover_intents/1`
  # against the live replacement (a task that the replacement started is also held in
  # `work`, which keeps it from `local_restart` by itself). The engine's own tasks (`work`) and the local-work
  # outcomes it keeps for delivery (`pending_local`) belong to the engine, not to the
  # Unit: they are kept across the replacement, so a task that this engine holds settles
  # its slot by its own outcome (recover_local/1).
  defp checked_unit(s) do
    case start_unit(s.opts.directory, s.opts.identity) do
      {:ok, pid} when pid == s.unit ->
        if s.recovering != nil,
          do: resume_recovery(s),
          else: {:same, s}

      {:ok, pid} ->
        %{
          s
          | unit: pid,
            lost: %{},
            state: nil,
            decoded: %{},
            recovering: :stop,
            released: MapSet.new()
        }
        |> resume_recovery()

      other ->
        storage_failure(s, other)
    end
  end

  defp resume_recovery(s), do: do_resume_recovery(s, false)

  defp do_resume_recovery(%{recovering: :stop} = s, _synced) do
    with {:ok, s} <- recover_stop(s),
         do: do_resume_recovery(%{s | recovering: :sync}, false)
  end

  defp do_resume_recovery(%{recovering: :sync} = s, _synced) do
    with {:ok, s} <- sync_run(s),
         do: do_resume_recovery(%{s | recovering: :local}, true)
  end

  defp do_resume_recovery(%{recovering: :local} = s, synced) do
    with {:ok, s} <- recover_local(s),
         do: do_resume_recovery(%{s | recovering: :intents}, synced)
  end

  defp do_resume_recovery(%{recovering: :intents} = s, synced) do
    with {:ok, s} <- recover_intents(s),
         do: do_resume_recovery(%{s | recovering: :release}, synced)
  end

  defp do_resume_recovery(%{recovering: :release} = s, false) do
    with {:ok, s} <- sync_run(s),
         do: do_resume_recovery(s, true)
  end

  defp do_resume_recovery(%{recovering: :release} = s, true) do
    with {:ok, s} <- release_waiting(s, "replacement", %{}),
         do: do_resume_recovery(%{s | recovering: :resources}, true)
  end

  defp do_resume_recovery(%{recovering: :resources} = s, false) do
    with {:ok, s} <- sync_run(s),
         do: do_resume_recovery(s, true)
  end

  defp do_resume_recovery(%{recovering: :resources} = s, true) do
    with {:ok, s} <- consume_resources(s),
         do: do_resume_recovery(%{s | recovering: :drain}, true)
  end

  defp do_resume_recovery(%{recovering: :drain} = s, false) do
    with {:ok, s} <- sync_run(s),
         {:ok, s} <- consume_resources(s),
         do: do_resume_recovery(s, true)
  end

  defp do_resume_recovery(%{recovering: :drain} = s, true) do
    with {:ok, s} <- drain(s) do
      s = advance_verified_prefix(%{s | recovering: nil, released: MapSet.new()})
      flush_pending_local(s)
    end
  end

  # A view whose revision differs from the recorded one is a Run transition and is
  # journaled as a `:run_view` record, unless the owner proves that it holds only
  # lease renewals after the recorded revision (see renewals_only?/2).
  defp sync_run(s) do
    with {:ok, view} <- Run.status(s.opts.run_owner, s.opts.run_id),
         {:ok, state, s} <- read_state_or_halt(s) do
      c = state.control

      cond do
        not (is_integer(view.revision) and view.revision <= @max_time) ->
          halt(s, :integrity_failure)

        c.run_revision == view.revision or renewals_only?(c.run_revision, view) ->
          if view.outcome, do: end_resources(s, view.outcome), else: {:ok, s}

        true ->
          with {:ok, _, s} <-
                 commit(s, "run:" <> Integer.to_string(view.revision), %{
                   version: protocol_version(s),
                   kind: :run_view,
                   view:
                     Map.put(
                       Map.take(
                         view,
                         [:id, :operation_id, :current_attempt, :revision, :outcome]
                       ),
                       :at_ms,
                       s.opts.clock.()
                     )
                 }) do
            if view.outcome, do: end_resources(s, view.outcome), else: {:ok, s}
          end
      end
    else
      {:error, :storage_unknown, _} = error ->
        error

      _ ->
        {:error, :run_unavailable, %{s | halted: :run_unavailable, state: nil, decoded: %{}}}
    end
  end

  # The owner's `renewed_since` is the revision of its latest committed record that
  # is not a lease renewal. When it is at or below the recorded revision, every
  # revision after the recorded one up to the view's is a renewal: no Run fact moved,
  # so nothing is journaled. A view without it is no proof and keeps the record.
  defp renewals_only?(recorded, %{renewed_since: since, revision: revision})
       when is_integer(since) and is_integer(recorded) and is_integer(revision),
       do: since <= recorded and recorded < revision

  defp renewals_only?(_, _), do: false

  # The loss of running local work whose task this engine does not hold, `local_restart`,
  # at a start (no task is held) and at a replacement Unit (recover_loss/5). A slot whose
  # task this engine holds (`work`) stays running: the task's own outcome settles it.
  defp recover_local(s) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      Enum.reduce_while(state.slots, {:ok, s}, fn {key, slot}, {:ok, acc} ->
        if slot.kind == "local_work" and slot.phase == :running and
             not Map.has_key?(acc.work, key) do
          case recover_loss(acc, key, "failed", "local_restart", %{loss: :unavailable}) do
            {:ok, acc} -> {:cont, {:ok, acc}}
            other -> {:halt, other}
          end
        else
          {:cont, {:ok, acc}}
        end
      end)
    end
  end

  # A loss that recovery finds (at a start or a replacement Unit) is recorded at once
  # (lost_outcome/5), unless the drain gives something before it: a retained input or held
  # report that the Run can be given now, with no stop pending (the input of a continue
  # that committed before a crash resumed it). Then it is kept in `lost` for drain_round/1,
  # which gives it after them.
  defp recover_loss(s, key, class, reason, correlation) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      if retained_first?(state),
        do: {:ok, %{s | lost: Map.put(s.lost, key, {class, reason, correlation})}},
        else: lost_outcome(s, key, class, reason, correlation)
    end
  end

  # Whether the drain gives a retained input or held report before any other work.
  defp retained_first?(state) do
    c = state.control

    is_nil(c.stop_pending) and c.lifecycle.phase not in [:paused, :terminal] and
      not c.generation_closed and
      Enum.any?(state.slots, fn {_, slot} -> slot[:pending_input] != nil end)
  end

  # An outcome that the engine gives itself for a slot that no drain selects again: the
  # `local_restart` loss of running local work, and the `lost_outcome` of a dispatched
  # model or tool call whose intent was tried, found active (at a start, a replacement
  # Unit, or a dispatch that finds the intent tried). When the retained-input rule refuses
  # it (internal_outcome/6 writes nothing: a paused Run without the room to keep it for
  # continue), the slot stays open and the outcome is kept in `lost`, by slot, so that
  # drain_round/2 gives it again by the same rule, one loss per round, after a pending stop
  # and after the retained inputs that the drain gives first; the provider is not asked
  # again and no new intent attempt is made. A slot that settles otherwise (its deadline,
  # a change of Attempt, the end of the Run) leaves `lost`.
  defp lost_outcome(s, key, class, reason, correlation) do
    with {:ok, s} <- internal_outcome(s, key, class, reason, correlation),
         {:ok, state, s} <- read_state_or_halt(s) do
      lost =
        if state.slots[key].phase == :settled,
          do: Map.delete(s.lost, key),
          else: Map.put(s.lost, key, {class, reason, correlation})

      {:ok, %{s | lost: lost}}
    end
  end

  # One kept loss per round, in key order: the first whose step appends ends the round, so
  # drain_round/2 selects again (a stop or a report that the append set comes first, and a
  # slot that its expiry pass settled leaves `lost`); one that is refused again is skipped
  # for the rest of this drain (`lost_tried`), so it neither blocks the others nor loops.
  defp retry_lost(s, [], skipped), do: drain_progress(s, skipped)

  defp retry_lost(s, [key | rest], skipped) do
    {class, reason, correlation} = s.lost[key]

    with {:ok, s} <- lost_outcome(s, key, class, reason, correlation) do
      if s.appended,
        do: continue_drain(s),
        else: retry_lost(%{s | lost_tried: MapSet.put(s.lost_tried, key)}, rest, skipped)
    end
  end

  # At a start and at a replacement Unit the engine decides a pending stop before it writes
  # anything (before sync_run/1 and recover_local/1; the Unit has already finished an input
  # committed before, as at every open). The owner's committed Run view comes first: one
  # that is terminal or has begun an Attempt after the recorded one (decided?/2) is taken
  # by sync_run/1, whose fold ends the Run or drops the stop. Else a stop whose mark is the
  # recorded Attempt and the stop (marked?/1) is delivered as committed: no journal, clock,
  # Budget or cap is read. A stop with no such mark was set by the fold before ELZ-430, or
  # replaced or kept at a change of Attempt by it (a state recorded without the room for
  # the mark also leaves this fold's stop unmarked): it is delivered as committed when the
  # owner has only ever had the recorded Attempt (which then produced it, also when it took
  # the place of another stop of that Attempt); otherwise its Attempt is unknown, and the
  # engine halts with :stop_origin_unknown, with no write and no owner command, until the
  # host ends the Run or begins a new Attempt on the owner. A stop that the drain cannot
  # deliver (a completion or failure without its completion slot) halts with
  # :integrity_failure, also with no write.
  defp recover_stop(s) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      c = state.control

      if is_nil(c.stop_pending) do
        {:ok, s}
      else
        case Run.status(s.opts.run_owner, s.opts.run_id) do
          {:ok, view} ->
            cond do
              decided?(view, c) -> {:ok, s}
              not deliverable?(state) -> halt(s, :integrity_failure)
              marked?(c) or Map.get(view, :attempts) == [c.attempt_id] -> {:ok, s}
              true -> halt(s, :stop_origin_unknown)
            end

          _ ->
            halt(s, :run_unavailable)
        end
      end
    end
  end

  defp halt(s, reason), do: {:error, reason, %{s | halted: reason, state: nil, decoded: %{}}}

  # The owner's committed Run view leaves no delivery decision for a pending stop when the
  # Run is terminal there, or when the owner has begun an Attempt after the engine's
  # recorded one: it lists the recorded Attempt and names another as current. The owner
  # begins an Attempt ID once only and makes the Attempt it begins current, so that one is
  # newer than every Attempt that the stop can belong to. No other change of the owner's
  # revision (a lease renewal, another Run's command, a fact of this Run) decides it.
  defp decided?(view, c),
    do:
      not is_nil(view.outcome) or
        (view.current_attempt != c.attempt_id and c.attempt_id in Map.get(view, :attempts, []))

  # The drain delivers a completion or a failure with the evidence row of its completion
  # slot's action; a lifecycle stop needs no slot.
  defp deliverable?(%{control: c, slots: slots}) do
    case c.stop_pending do
      stop when stop in [:completed, :failed] ->
        match?(%{action_id: _}, Map.get(slots, c.completion))

      stop ->
        stop in [:cancelled, :out_of_time, :out_of_budget]
    end
  end

  defp drain(%{halted: reason} = s) when not is_nil(reason),
    do: {:error, reason, %{s | state: nil, decoded: %{}}}

  defp drain(s) do
    drain_round(%{s | appended: false, lost_tried: MapSet.new()}, MapSet.new())
  end

  # One round of the drain, in priority order: a pending stop; a retained input or held
  # report that the Run can be given; one outcome that the engine gives itself and that the
  # retained-input rule refused before (retry_lost/3); then the progress of a finished
  # child or of a slot (drain_progress/2). After each append the next round selects again.
  defp drain_round(s, skipped) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      lost = Map.filter(s.lost, fn {key, _} -> state.slots[key][:phase] not in [nil, :settled] end)
      s = %{s | lost: lost}

      pending =
        state.slots
        |> Enum.filter(fn {_, slot} -> slot[:pending_input] != nil end)
        |> Enum.min_by(fn {_, slot} -> slot.pending_input.order end, fn -> nil end)

      untried = lost |> Map.keys() |> Enum.reject(&MapSet.member?(s.lost_tried, &1)) |> Enum.sort()

      cond do
        state.control.stop_pending != nil ->
          with {:ok, s} <- finish_run(s, state.control.stop_pending, state.control.completion),
               do: continue_drain(s)

        pending != nil and state.control.lifecycle.phase not in [:paused, :terminal] and
            not state.control.generation_closed ->
          {key, _} = pending

          with {:ok, _, s} <-
                 commit(s, stable_id("resume:", {s.opts.run_id, key}), %{
                   version: protocol_version(s),
                   kind: :resume_input,
                   occurrence: key
                 }),
               do: continue_drain(s)

        untried != [] ->
          retry_lost(s, untried, skipped)

        true ->
          drain_progress(s, skipped)
      end
    end
  end

  defp drain_progress(s, skipped) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      finished_child =
        Enum.find_value(state.control.callables, fn {id, child} ->
          due_child(s, state, id, child)
        end)

      next =
        Enum.find(Enum.sort(state.slots), fn {key, slot} ->
          not MapSet.member?(skipped, key) and
            (slot.phase in [:checking, :refusing, :allowed, :authorizing, :ready] or
               (slot.phase == :approval and
                  (slot[:request_key] == nil or state.control.lifecycle.phase == :terminal))) and
            (state.control.lifecycle.phase != :paused or slot.phase in [:checking, :refusing])
        end)

      cond do
        finished_child != nil ->
          {child, class, status} = finished_child

          result =
            cond do
              class == :unknown ->
                nested_outcome(s, state, child, %{actual: nil})

              state.slots[child.parent].phase == :settled ->
                with {:ok, _, s} <-
                       commit(s, stable_id("nested-actual:", {s.opts.run_id, child.parent}), %{
                         version: protocol_version(s),
                         kind: :nested_actual,
                         occurrence: child.parent,
                         actual: status.committed,
                         at_ms: s.opts.clock.()
                       }),
                     do: {:ok, s}

              true ->
                nested_outcome(s, state, child, %{actual: status.committed})
            end

          with {:ok, s} <- result,
               do: continue_drain(s)

        next == nil ->
          {:ok, %{s | appended: false, decoded: %{}}}

        true ->
          {key, slot} = next

          case progress(s, key, slot) do
            {:defer_activation, %{appended: true} = s} ->
              # The owner view changed before this projection. Keep only the refusal
              # against the new state and run its priority work before taking another slot.
              drain_round(%{s | appended: false}, MapSet.new([key]))

            {:defer_activation, s} ->
              drain_progress(s, MapSet.put(skipped, key))

            {:ok, s} ->
              continue_drain(s)

            error ->
              error
          end
      end
    end
  end

  # An append starts a round with fresh activation selection.
  defp continue_drain(%{appended: true} = s), do: drain_round(%{s | appended: false}, MapSet.new())
  defp continue_drain(s), do: {:ok, %{s | appended: false, decoded: %{}}}

  # A closed child whose every slot cost is known or final unknown gives its parent
  # an outcome, once. Unknown is not zero: the parent gets no actual and the
  # reservations stay held. A parent that cannot take the outcome is skipped: in a
  # terminal Run that is any parent the request-cap stop does not retain, and a
  # retained one at or after its deadline (the fold would classify the record late).
  defp due_child(s, state, id, child) do
    parent = child.parent
    class = parent && child_cost(state, id)

    if class in [:known, :unknown] do
      slot = state.slots[parent]

      running? =
        slot.phase == :running and slot.attempt_id == state.control.attempt_id and
          (state.control.lifecycle.phase != :terminal or
             (retained?(state.control) and
                (slot[:deadline_ms] == nil or s.opts.clock.() < slot.deadline_ms)))

      cond do
        not running? and not (slot.phase == :settled and is_nil(slot[:actual]) and class == :known) ->
          nil

        class == :unknown ->
          {child, :unknown, nil}

        true ->
          {:Transition, _, {:some, {:status, status}}} =
            Budget.step(state.control.budgets[id].state, {s.opts.clock.(), :status})

          if status.reserved == 0, do: {child, :known, status}
      end
    end
  end

  defp progress(s, {request, _}, %{phase: :checking}) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      keys =
        for {{^request, _} = key, slot} <- Enum.sort(state.slots),
            slot.phase == :checking,
            do: key

      {candidates, s} =
        Enum.map_reduce(keys, s, fn key, acc ->
          {act, acc} = read_action(acc, state, key)
          {{key, act}, acc}
        end)

      rejected =
        Enum.find_value(candidates, fn {key, action} ->
          cond do
            check_payload(s, action) != :ok -> {key, "payload_schema"}
            not action_ids?(action) -> {key, "invalid_identity"}
            choose(s, action["kind"], fn -> action end) == nil -> {key, "missing_binding"}
            true -> nil
          end
        end)

      case rejected do
        {key, reason} ->
          with {:ok, _, s} <-
                 commit(s, stable_id("precheck:", {s.opts.run_id, key}), %{
                   version: protocol_version(s),
                   kind: :precheck,
                   occurrence: key,
                   reason: reason
                 }),
               do: {:ok, s}

        nil ->
          entries =
            for {{_, index}, action} <- candidates do
              {verdict, reason} =
                case sample_gate(s, action) do
                  :allow -> {:allow, nil}
                  {:deny, reason} -> {:deny, reason}
                end

              %{
                index: index,
                verdict: verdict,
                reason: reason,
                gate_id: s.opts.gate.id,
                gate_version: s.opts.gate.version
              }
            end

          record = %{
            version: protocol_version(s),
            kind: :gate,
            schema_id: "elzoo.run-engine.gate-verdict",
            schema_version: 1,
            request: request,
            entries: entries,
            at_ms: s.opts.clock.()
          }

          with {:ok, _, s} <-
                 commit(
                   s,
                   stable_id("gate:", {1, {s.opts.identity, s.opts.run_id}, request}),
                   record
                 ),
               do: {:ok, s}
      end
    end
  end

  defp progress(s, key, %{phase: :refusing} = slot) do
    reason = slot[:refusal] || slot.verdict.reason
    class = if reason == "out_of_budget", do: "out_of_budget", else: "refused"

    with {:ok, state, s} <- read_state_or_halt(s) do
      child = state.control.budgets[occurrence_id(key)]

      actual =
        if slot.kind == "nested_callable" and child do
          {:Transition, _, {:some, {:status, status}}} =
            Budget.step(child.state, {s.opts.clock.(), :status})

          if status.reserved == 0, do: status.committed, else: nil
        else
          0
        end

      internal_outcome(s, key, class, reason, %{actual: actual, dispatch: "not_dispatched"})
    end
  end

  defp progress(s, key, %{phase: :allowed} = slot) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      {action, s} = read_action(s, state, key)
      binding = choose(s, slot.kind, fn -> action end)
      facts = binding.facts.(action)

      facts =
        Map.merge(facts, %{binding_id: binding.id, binding_version: binding.version, action: action})

      # A binding whose facts give a deadline above @max_time (its deadline_ms, or that of
      # its effect intent) halts the engine before the admission commits, as a Run view
      # revision above it does (ELZ-430): no larger time is recorded.
      intent = facts[:intent]
      deadlines = [facts[:deadline_ms], if(is_map(intent), do: Map.get(intent, :deadline_ms))]

      if Enum.any?(deadlines, &(is_integer(&1) and &1 > @max_time)) do
        halt(s, :integrity_failure)
      else
        with {:ok, _, s} <-
               commit(s, stable_id("admit:", {s.opts.run_id, key}), %{
                 version: protocol_version(s),
                 kind: :admission,
                 occurrence: key,
                 facts: facts,
                 at_ms: s.opts.clock.()
               }),
             do: {:ok, s}
      end
    end
  end

  defp progress(s, key, %{phase: :authorizing}) do
    with {:ok, context, s} <- action_context(s, key, %{}) do
      decision =
        case Authorization.decide(context.policy, context.proposal, context.authority) do
          {:ok, decision} -> decision
          _ -> :refused
        end

      with {:ok, _, s} <-
             commit(s, stable_id("auth:", {s.opts.run_id, key}), %{
               version: protocol_version(s),
               kind: :authorization,
               occurrence: key,
               decision: decision,
               at_ms: s.opts.clock.()
             }),
           do: {:ok, s}
    end
  end

  defp progress(s, key, %{phase: :approval} = slot) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      if state.control.lifecycle.phase == :terminal do
        case Run.status(s.opts.run_owner, s.opts.run_id) do
          {:ok, run} ->
            effect = run.effects[slot.action_id]

            if effect && effect.classification in [:unknown, :settled, :reconciliation_required] do
              with {:ok, s} <- continuation(s, key, :running, %{}),
                   do: internal_outcome(s, key, "unknown", "lost_outcome", %{dispatch: "unknown"})
            else
              internal_outcome(s, key, "refused", "run_terminal", %{
                actual: 0,
                dispatch: "not_dispatched"
              })
            end

          {:error, reason} ->
            {:error, reason, s}
        end
      else
        case run_command(s, :approval_request, %{decision: slot.decision}) do
          {:ok, _, request_key} when is_tuple(request_key) ->
            hold_request(s, key, request_key)

          # Any other reply: (1) the Run already lists this request, so hold its
          # key; (2) the Run did not decide, so write nothing and ask at the next
          # drain; (3) the Run refused, so settle the slot as refused.
          reply ->
            case listed_request(s, slot) do
              {:ok, request_key} ->
                hold_request(s, key, request_key)

              :none ->
                if match?({:refused, :conflict}, reply) or match?({:error, :unavailable}, reply) or
                     match?({:indeterminate, _}, reply),
                   do: {:ok, s},
                   else: internal_outcome(s, key, "refused", "approval_refused", %{actual: 0})
            end
        end
      end
    end
  end

  defp progress(s, key, %{phase: :ready} = slot) do
    with {:ok, s} <- sync_run(s),
         {:ok, state, s} <- read_state_or_halt(s),
         {:ok, context, s} <- action_context(s, key, %{}) do
      {act, s} = read_action(s, state, key)
      decision = Authorization.decide(context.policy, context.proposal, context.authority)

      at = s.opts.clock.()
      ready = state.slots[key]

      cond do
        protocol_version(s) == 2 and ready_event_deadline?(state, ready, at) ->
          # An approved wait retains its request key when activation is deferred.
          # At its ready-slot deadline, refuse it before ASK can call release_waiting
          # (which cannot release an expired slot, and would end this drain without progress).
          internal_outcome(s, key, "refused", "run_or_authority", %{actual: 0})

        permitted?(state, slot, at) and check_payload(s, act) == :ok and
            match?({:ok, %{verdict: :allow}}, decision) ->
          dispatch(s, key, slot)

        match?({:ok, %{verdict: :ask}}, decision) and slot[:request_key] ->
          # An approved event wait still takes its activation turn in the drain.
          event_key = if protocol_version(s) == 2 and slot.kind == "wait_event", do: key
          release_waiting(s, "dispatch", %{}, event_key)

        true ->
          internal_outcome(s, key, "refused", "run_or_authority", %{actual: 0})
      end
    end
  end

  defp dispatch(%{opts: %{protocol_version: 2}} = s, key, %{kind: "wait_event"} = slot),
    do: activate_event_wait(s, key, slot)

  defp dispatch(s, key, %{kind: "local_work"} = slot) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      {action, s} = read_action(s, state, key)
      binding = choose(s, slot.kind, fn -> action end)
      {module, function, args} = binding.work.(action)
      at = s.opts.clock.()
      clock = s.opts.clock
      c = state.control
      {schema_id, schema_version} = binding.result

      wrap = fn _work_ref, result ->
        {input, correlation} =
          case result do
            {:completed, value} ->
              {outcome(
                 protocol_version(s),
                 slot.action_id,
                 "completed",
                 schema_id,
                 value,
                 clock.()
               )
               |> Map.put("schema_version", schema_version),
               %{occurrence: key, actual: slot.estimate}}

            {:lost, reason} ->
              {outcome(
                 protocol_version(s),
                 slot.action_id,
                 "failed",
                 @refusal_schema,
                 refusal(snapshot_value(c), key, "local_lost"),
                 clock.()
               ), %{occurrence: key, loss: reason}}
          end

        id = stable_id("local:", {1, c.run_id, key})

        {:durable_unit_input, id,
         %{
           version: protocol_version(s),
           kind: :protocol,
           id: id,
           run_id: c.run_id,
           attempt_id: slot.attempt_id,
           input: input,
           correlation: correlation,
           context: %{}
         }}
      end

      with {:ok, s} <- continuation(s, key, :running, %{}) do
        case AsyncWork.start(
               s.opts.async_work,
               fn -> apply(module, function, args) end,
               max(1, min(slot.deadline_ms - at, 4_294_967_295)),
               wrap
             ) do
          {:ok, ref} ->
            {:ok, put_in(s.work[key], ref)}

          {:error, _reason} ->
            internal_outcome(s, key, "failed", "local_unavailable", %{
              loss: :unavailable,
              actual: 0
            })
        end
      end
    end
  end

  defp dispatch(s, key, %{kind: "ask_person"} = slot) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      {action, s} = read_action(s, state, key)
      binding = choose(s, slot.kind, fn -> action end)
      continuation(s, key, :waiting, %{person_id: binding.person.(action)})
    end
  end

  defp dispatch(s, key, %{kind: "nested_callable"} = slot) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      {action, s} = read_action(s, state, key)
      facts = choose(s, slot.kind, fn -> action end).nested.(action)

      bound = if is_map(facts), do: Map.get(facts, :state_bytes, 65_536), else: nil

      valid_nested? =
        is_map(facts) and
          match?({mod, fun} when is_atom(mod) and is_atom(fun), Map.get(facts, :mfa)) and
          Map.has_key?(facts, :initial_state) and
          is_integer(bound) and bound >= 1 and bound <= 65_536 and
          bytes(facts.initial_state) <= bound and
          match?(
            {:ok, _},
            Budget.initial(
              Map.get(facts, :budget_id),
              Map.get(facts, :incarnation),
              slot.estimate,
              slot.unit
            )
          ) and
          check_payload(
            s,
            %{
              "schema_id" => Map.get(facts, :schema_id),
              "schema_version" => Map.get(facts, :schema_version),
              "payload" => Map.get(facts, :payload)
            }
          ) == :ok

      if valid_nested? do
        id = stable_id("nested:", {s.opts.run_id, key})

        with {:ok, _, s} <-
               commit(s, id, %{
                 version: state.version,
                 id: id,
                 kind: :nested,
                 occurrence: key,
                 facts: facts,
                 at_ms: s.opts.clock.(),
                 context: Map.take(s.opts.context.(), [:pause_deadline])
               }),
             do: {:ok, s}
      else
        internal_outcome(s, key, "refused", "nested_input", %{actual: 0})
      end
    end
  end

  defp dispatch(s, key, %{kind: "finish"} = slot) do
    if slot.callable == "root" do
      with {:ok, state, s} <- read_state_or_halt(s) do
        {finish_action, s} = read_action(s, state, key)
        target_id = named_source(finish_action)

        source =
          target_id &&
            Enum.find_value(state.slots, fn {k, original} ->
              if original.action_id == target_id and
                   original.phase == :settled and original.outcome == "completed" and
                   original.attempt_id == slot.attempt_id,
                 do: k
            end)

        # A finish that names no action fails the Run: its :finish record has no source.
        # One that names an action needs that action settled completed in this Attempt.
        if source || is_nil(target_id) do
          with {:ok, _, s} <-
                 commit(s, stable_id("finish:", {s.opts.run_id, key}), %{
                   version: state.version,
                   kind: :finish,
                   occurrence: key,
                   source: source,
                   at_ms: s.opts.clock.()
                 }),
               do: {:ok, s}
        else
          with {:ok, s} <- continuation(s, key, :refusing, %{refusal: "completion_evidence"}),
               do: internal_outcome(s, key, "refused", "completion_evidence", %{actual: 0})
        end
      end
    else
      with {:ok, state, s} <- read_state_or_halt(s) do
        {action, s} = read_action(s, state, key)

        with {:ok, s} <-
               continuation(s, key, :running, %{
                 finish_callable: slot.callable,
                 finish: kept_finish(action)
               }),
             do: internal_outcome(s, key, "completed", "finished", %{actual: 0})
      end
    end
  end

  defp dispatch(s, key, %{kind: kind} = slot)
       when kind in ["resource_open", "resource_use", "resource_close"] do
    with {:ok, resource, command, s} <- resource_action_command(s, key, slot) do
      case RunResource.command(resource, command) do
        {:ok, _} ->
          with {:ok, s} <- continuation(s, key, :running, %{}) do
            dispatch_resource(s, key, slot)
          end

        {:refused, reason} when reason != :id_conflict ->
          internal_outcome(s, key, "refused", "resource_refused", %{actual: 0})

        _unknown_or_conflict ->
          case continuation(s, key, :reconcile, %{reconciliation: :resource_action_unknown}) do
            {:ok, s} ->
              {:error, :resource_dispatch_unknown,
               %{s | halted: :resource_dispatch_unknown, state: nil, decoded: %{}}}

            error ->
              error
          end
      end
    end
  end

  defp dispatch(s, key, slot) do
    with {:ok, s, owner} <- intent(s, key, slot) do
      view = EffectIntent.status(owner)

      cond do
        view.active != true ->
          continuation(s, key, :reconcile, %{reconciliation: :read_only})

        view.attempts > 0 ->
          with {:ok, s} <- continuation(s, key, :running, %{}),
               do: lost_outcome(s, key, "unknown", "lost_outcome", %{dispatch: "unknown"})

        true ->
          facts = if slot[:reconciliation] == :active, do: %{reconciliation: :active}, else: %{}

          with {:ok, s} <- continuation(s, key, :running, facts) do
            case EffectIntent.advance(owner, :dispatch) do
              {:ok, :dispatched} ->
                {:ok, s}

              {:error, reason} ->
                current = EffectIntent.status(owner)

                if current.active and current.attempts == 0 and
                     (reason == :schema or s.opts.clock.() >= slot.deadline_ms) do
                  internal_outcome(s, key, "refused", "not_sent", %{
                    actual: 0,
                    dispatch: "not_dispatched"
                  })
                else
                  internal_outcome(s, key, "unknown", "dispatch_unknown", %{dispatch: "unknown"})
                end
            end
          end
      end
    end
  end

  defp resource_action_command(s, key, slot) do
    resource = s.opts.resources[slot.resource_name]

    with {:ok, state, s} <- read_state_or_halt(s) do
      {action, s} = read_action(s, state, key)
      at_ms = slot[:admitted_at] || s.opts.clock.()

      command = %{
        id: slot.action_id,
        at_ms: at_ms,
        body:
          {:action, action,
           %{
             run_id: s.opts.run_id,
             scope: if(slot.callable == "root", do: :owner, else: :nested),
             resource_names: s.opts.context.().resource_names
           }, slot[:intent]}
      }

      {:ok, resource, command, s}
    end
  end

  defp activate_event_wait(s, key, slot) do
    source = s.opts.event_source

    with {:ok, state, s} <- read_state_or_halt(s) do
      activation_id =
        event_activation_id(
          s.opts.run_id,
          state.control.attempt_id,
          key,
          source.id
        )

      ticket =
        event_ticket(
          s.opts.tenant,
          s.opts.principal,
          s.opts.run_id,
          state.control.attempt_id,
          key,
          source.id
        )

      case find_input_fenced(s, activation_id) do
        {:ok, %{kind: :event_activation} = original, _pairing} ->
          if valid_activation?(state, original, key, state.slots[key]) do
            case commit(s, activation_id, original) do
              {:ok, _, s} -> {:ok, s}
              {:error, reason, s} -> {:error, reason, s}
            end
          else
            {:error, :input_id_conflict, s}
          end

        :absent ->
          head =
            try do
              source.head.(event_scope(s))
            rescue
              _ -> {:error, :unavailable}
            catch
              _, _ -> {:error, :unavailable}
            end

          with {:ok, %{revision: revision} = head} <- head,
               :ok <- valid_activation_head(head),
               at when is_integer(at) and at > 0 and at <= @max_time <- s.opts.clock.(),
               {:ok, owner} <- Run.status(s.opts.run_owner, s.opts.run_id),
               true <- is_nil(owner.outcome) and owner.current_attempt == state.control.attempt_id,
               {:ok, current, s} <- read_state_or_halt(s),
               %{phase: :ready, kind: "wait_event", attempt_id: attempt, deadline_ms: deadline} =
                 ready <- current.slots[key],
               true <-
                 attempt == state.control.attempt_id and deadline == slot.deadline_ms and
                   dispatch_allowed?(current, ready) do
            if at >= deadline do
              internal_outcome(s, key, "refused", "run_or_authority", %{actual: 0})
            else
              record = %{
                version: 2,
                kind: :event_activation,
                id: activation_id,
                occurrence: key,
                attempt_id: attempt,
                source_id: source.id,
                source_version: source.version,
                ticket: ticket,
                cursor: revision,
                deadline_ms: deadline,
                at_ms: at
              }

              with {:ok, candidate} <- project_event_activation(current, record) do
                if fits?(candidate) and admits?(restore_waiting(candidate)) do
                  with {:ok, _, s} <- commit(s, activation_id, record), do: {:ok, s}
                else
                  {:defer_activation, s}
                end
              else
                :invalid -> {:error, :source_unavailable, s}
              end
            end
          else
            {:error, :storage_unknown, _} = error -> error
            {:error, :gap} -> {:error, :source_gap, s}
            {:error, _} -> {:error, :source_unavailable, s}
            _ -> {:error, :source_unavailable, s}
          end

        {:ok, _, _} ->
          {:error, :input_id_conflict, s}

        {:error, :source_gap} ->
          {:error, :source_gap, s}

        {:error, _} ->
          {:error, :source_unavailable, s}
      end
    end
  rescue
    _ -> {:error, :source_unavailable, s}
  catch
    _, _ -> {:error, :source_unavailable, s}
  end

  defp dispatch_resource(s, key, slot) do
    if slot.kind == "resource_close" do
      {:ok, s}
    else
      with {:ok, s, owner} <- intent(s, key, slot) do
        resource = s.opts.resources[slot.resource_name]
        status = EffectIntent.status(owner)

        cond do
          status.attempts > 0 ->
            {:ok, s}

          not status.active ->
            continuation(s, key, :reconcile, %{reconciliation: :read_only})

          true ->
            result =
              RunResource.command(resource, %{
                id: stable_id("dispatch:", {s.opts.run_id, key}),
                at_ms: slot[:admitted_at] || s.opts.clock.(),
                body: {:dispatch, slot.intent.identity, owner}
              })

            case result do
              {:ok, _} ->
                {:ok, s}

              {:refused, reason} when reason in [:not_open, :paused, :closing, :closed] ->
                {:ok, s}

              _ ->
                {:error, :resource_dispatch_unknown,
                 %{s | halted: :resource_dispatch_unknown, state: nil, decoded: %{}}}
            end
        end
      end
    end
  end

  defp intent(s, key, slot) do
    descriptor = slot.intent

    if check_binding(s, descriptor) != :ok do
      {:error, :changed_binding, %{s | halted: :changed_binding, state: nil, decoded: %{}}}
    else
      startup = Map.fetch!(s.opts.effect_intent, descriptor.binding)

      case s.intents[key] do
        pid when is_pid(pid) ->
          if Process.alive?(pid) do
            {:ok, s, pid}
          else
            monitors = drop_intent_monitors(Map.get(s, :intent_monitors, %{}), key)
            flush_exit(pid)

            start_intent(
              %{s | intents: Map.delete(s.intents, key), intent_monitors: monitors},
              key,
              startup,
              descriptor
            )
          end

        nil ->
          start_intent(s, key, startup, descriptor)
      end
    end
  end

  defp start_intent(s, key, startup, descriptor) do
    opts =
      Keyword.merge(startup,
        identity: descriptor.identity,
        arguments: descriptor.arguments,
        deadline: descriptor.deadline_ms
      )

    # Coordinator traps exits (init/1), so keeping the link avoids the
    # start_link->unlink crash window and guarantees killed-engine teardown.
    case EffectIntent.start_link(opts) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        monitors = Map.put(Map.get(s, :intent_monitors, %{}), ref, key)
        {:ok, %{s | intents: Map.put(s.intents, key, pid), intent_monitors: monitors}, pid}

      _ ->
        {:error, :intent_recovery, %{s | halted: :intent_recovery, state: nil, decoded: %{}}}
    end
  end

  defp stop_settled_intents(%{intents: intents} = s, _state) when map_size(intents) == 0, do: s

  defp stop_settled_intents(s, state) do
    Enum.reduce(Map.to_list(s.intents), s, fn
      {{req, idx} = key, pid}, acc when is_integer(req) and is_integer(idx) ->
        case Map.get(state.slots, key) do
          nil -> maybe_stop_terminal_intent(acc, key, pid)
          %{phase: :settled} -> maybe_stop_terminal_intent(acc, key, pid)
          _ -> acc
        end

      _, acc ->
        acc
    end)
  end

  defp stop_resource_intents(%{intents: intents} = s, _name) when map_size(intents) == 0, do: s

  defp stop_resource_intents(s, name) do
    Enum.reduce(Map.to_list(s.intents), s, fn
      {{:resource, ^name, _} = key, pid}, acc -> maybe_stop_terminal_intent(acc, key, pid)
      _, acc -> acc
    end)
  end

  defp maybe_stop_terminal_intent(s, key, pid) do
    if intent_terminal?(pid), do: stop_intent_entry(s, key, pid), else: s
  end

  defp intent_terminal?(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        terminal_intent_status?(EffectIntent.status(pid))
      rescue
        _ -> false
      catch
        :exit, :noproc -> true
        :exit, {:noproc, _} -> true
        :exit, _ -> false
      end
    else
      true
    end
  end

  defp terminal_intent_status?(%{phase: phase, flags: flags}) do
    match?({:Definite, _, _}, phase) or
      match?({:Confirmed, _}, phase) or
      match?({:Stranded, _}, phase) or
      (is_map(flags) and Map.get(flags, :disarmed) == true)
  end

  defp terminal_intent_status?(_), do: false

  defp stop_intent_entry(s, key, pid) do
    case stop_intent_pid(pid, 5_000) do
      :ok ->
        monitors = drop_intent_monitors(Map.get(s, :intent_monitors, %{}), key)
        %{s | intents: Map.delete(s.intents, key), intent_monitors: monitors}

      {:error, :unavailable} ->
        s
    end
  end

  defp stop_all_intents(s, opts) do
    force_kill? = Keyword.get(opts, :force_kill?, false)
    timeout = Keyword.get(opts, :timeout, 5_000)

    {remaining_intents, all_stopped?} =
      Enum.reduce(Map.get(s, :intents, %{}), {%{}, true}, fn {key, pid}, {rem_acc, ok?} ->
        case stop_intent_pid(pid, timeout) do
          :ok ->
            {rem_acc, ok?}

          {:error, :unavailable} when force_kill? ->
            Process.exit(pid, :kill)
            flush_exit(pid)
            {rem_acc, ok?}

          {:error, :unavailable} ->
            {Map.put(rem_acc, key, pid), false}
        end
      end)

    remaining_monitors =
      Enum.reduce(Map.get(s, :intent_monitors, %{}), %{}, fn {ref, key}, acc ->
        if Map.has_key?(remaining_intents, key) do
          Map.put(acc, ref, key)
        else
          Process.demonitor(ref, [:flush])
          acc
        end
      end)

    next = %{s | intents: remaining_intents, intent_monitors: remaining_monitors}
    if all_stopped?, do: {:ok, next}, else: {:error, :unavailable, next}
  end

  defp stop_intent_pid(pid, timeout) when is_pid(pid) do
    result =
      try do
        if Process.alive?(pid) do
          GenServer.stop(pid, :normal, timeout)
        else
          :ok
        end
      rescue
        _ -> if(Process.alive?(pid), do: {:error, :unavailable}, else: :ok)
      catch
        :exit, :noproc -> :ok
        :exit, {:noproc, _} -> :ok
        :exit, :normal -> :ok
        :exit, {:normal, _} -> :ok
        :exit, _ -> if(Process.alive?(pid), do: {:error, :unavailable}, else: :ok)
      end

    flush_exit(pid)
    result
  end

  defp drop_intent_pid(s, pid) do
    {removed_keys, intents} =
      Enum.reduce(Map.get(s, :intents, %{}), {[], %{}}, fn
        {key, ^pid}, {keys, acc} -> {[key | keys], acc}
        {key, other_pid}, {keys, acc} -> {keys, Map.put(acc, key, other_pid)}
      end)

    monitors =
      Enum.reduce(removed_keys, Map.get(s, :intent_monitors, %{}), fn key, acc ->
        drop_intent_monitors(acc, key)
      end)

    %{s | intents: intents, intent_monitors: monitors}
  end

  defp drop_intent_monitors(monitors, key) do
    Enum.reduce(monitors, %{}, fn
      {ref, ^key}, acc ->
        Process.demonitor(ref, [:flush])
        acc

      {ref, other_key}, acc ->
        Map.put(acc, ref, other_key)
    end)
  end

  defp flush_exit(pid) do
    receive do
      {:EXIT, ^pid, _} -> flush_exit(pid)
    after
      0 -> :ok
    end
  end

  defp check_binding(s, descriptor) do
    with startup when is_list(startup) <- s.opts.effect_intent[descriptor.binding],
         {:ok, binding} <- Binding.load(startup[:binding]),
         true <-
           descriptor.binding_digest == binding.digest and hd(descriptor.identity) == s.opts.tenant do
      :ok
    else
      _ -> {:error, :changed_binding}
    end
  end

  defp continuation(s, key, phase, facts) do
    with {:ok, _, s} <-
           commit(s, stable_id("continue:", {s.opts.run_id, key, phase, facts}), %{
             version: protocol_version(s),
             kind: :continuation,
             occurrence: key,
             phase: phase,
             facts: facts
           }),
         do: {:ok, s}
  end

  # The parent of a finished child gets the child's kept finish when its schema
  # is the declared result of the parent's binding.
  defp nested_outcome(s, state, child, correlation) do
    parent = child.parent

    case child[:finish] do
      nil ->
        internal_outcome(s, parent, "completed", "nested_completed", correlation)

      %{schema_id: id, schema_version: version} = finish ->
        {binding, s} = choose_for(s, state, parent)

        if {id, version} == binding.result,
          do: internal_outcome(s, parent, "completed", nil, correlation, finish),
          else:
            internal_outcome(s, parent, "failed", "nested_result_invalid", %{
              actual: correlation.actual,
              dispatch: "dispatched"
            })
    end
  end

  defp internal_outcome(s, key, class, reason, correlation, result \\ nil) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      slot = Map.fetch!(state.slots, key)

      if class in ["refused", "out_of_budget"] and
           slot.phase in [:ready, :approval, :running, :opening, :reconcile] do
        with {:ok, s} <- continuation(s, key, :refusing, %{refusal: reason}),
             do: internal_outcome(s, key, class, reason, correlation, result)
      else
        id =
          stable_id(
            "out:",
            {protocol_version(s), {s.opts.identity, s.opts.run_id}, elem(key, 0), elem(key, 1),
             :gate_refusal}
          )

        record = %{
          version: protocol_version(s),
          kind: :protocol,
          id: id,
          run_id: state.control.run_id,
          attempt_id: slot.attempt_id,
          input: internal_input(state, key, slot, class, reason, result, s.opts.clock.()),
          correlation: Map.put(correlation, :occurrence, key),
          context: Map.take(s.opts.context.(), [:pause_deadline])
        }

        # The retained-input rule (settlement_admits?/3), with the actual that the engine
        # charges here counted by admission before (deferred_growth/1): an outcome whose
        # step must keep it for continue and cannot is not written, and the slot stays as it
        # is for a later drain or recovery to give it again.
        if settlement_admits?(state, record, false),
          do: with({:ok, _, s} <- commit(s, id, record), do: {:ok, s}),
          else: {:ok, s}
      end
    end
  end

  # A pending stop belongs to the engine's recorded Attempt: a finish or a lifecycle step
  # asks for one only there, a change of Attempt drops it (drop_stale_stop/2), and a start
  # decides one before any write (recover_stop/1). The evidence row of a
  # :completed or :failed stop and the owner command carry that Attempt, so an owner whose
  # current Attempt is newer answers `stale`, and the new Run view that the engine then
  # takes drops the stop. The pending stop is the one that its :finish record or lifecycle
  # step set (the kind of a source slot is never read): `:failed` comes only from a root
  # finish that names no action, and its reason says the pattern ended the Run.
  defp finish_run(s, result, key) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      attempt = state.control.attempt_id

      evidence =
        if result in [:completed, :failed],
          do: completion_evidence(s, state, key, attempt),
          else: {:ok, nil}

      case evidence do
        {:ok, evidence} ->
          complete_run(s, state, result, evidence, attempt)

        # The evidence Writer did not report a commit (an indeterminate append, a rejection
        # or conflict): the row may or may not exist, so the engine sends no owner command
        # and does not append again; it halts with its cache cleared, and a restart (which
        # decides the pending stop again, recover_stop/1) is the explicit recovery.
        :uncommitted ->
          {:error, :delivery_unknown, %{s | halted: :delivery_unknown, state: nil, decoded: %{}}}
      end
    end
  end

  defp complete_run(s, state, result, evidence, attempt) do
    reason =
      cond do
        result == :failed -> "pattern"
        state.control.charge_stopped -> "request_cap"
        true -> "engine"
      end

    fields = %{outcome: result, reason: reason, evidence_ref: evidence, attempt_id: attempt}

    case run_command(s, :complete, fields) do
      {:ok, _, _} ->
        sync_run(s)

      {:unchanged, :duplicate, _} ->
        sync_run(s)

      {:unchanged, :stale, _} ->
        sync_run(s)

      _ ->
        case Run.status(s.opts.run_owner, s.opts.run_id) do
          {:ok, %{outcome: outcome}} when not is_nil(outcome) ->
            sync_run(s)

          _ ->
            {:error, :terminal_commit_pending,
             %{s | halted: :terminal_commit_pending, state: nil, decoded: %{}}}
        end
    end
  end

  defp completion_evidence(s, state, key, attempt) do
    c = state.control
    slot = state.slots[key]
    # The caller's existing Writer/Store is the evidence authority. No invented
    # DU sequence or tuple is passed to Run as a completion reference.
    %{writer: writer, stream: stream} = s.opts.evidence

    event = %{
      run_id: c.run_id,
      attempt_id: attempt,
      operation_id: c.operation_id,
      action_id: slot.action_id
    }

    case Elzoo.DurableLog.Writer.append(writer, [
           {"completion", 1, Elzoo.EffectIntent.Model.binary(event)}
         ]) do
      {:committed, sequence} -> {:ok, %{stream: stream, sequence: sequence}}
      _ -> :uncommitted
    end
  end

  defp end_resources(s, outcome) do
    Enum.reduce_while(s.opts.resources, {:ok, s}, fn {name, resource}, {:ok, acc} ->
      at = acc.opts.clock.()

      {:ok, input} =
        PatternStep.decode(%{
          "type" => "input",
          "version" => 1,
          "kind" => "run_ended",
          "at_ms" => at,
          "schema_id" => "elzoo.run-resource.run-ended",
          "schema_version" => 1,
          "payload" => %{"run_id" => s.opts.run_id, "outcome" => Atom.to_string(outcome)}
        })

      result =
        if match?({:ok, %{state: %{run_ended: true}}}, RunResource.read(resource, 0)) do
          {:ok, :already_ended}
        else
          RunResource.command(resource, %{
            id: "ended:" <> s.opts.run_id,
            at_ms: at,
            body: {:input, input}
          })
        end

      case result do
        {:ok, _} ->
          case consume_resource(acc, name, resource) do
            {:ok, acc} -> {:cont, {:ok, acc}}
            error -> {:halt, error}
          end

        _ ->
          {:halt,
           {:error, :cleanup_pending, %{acc | halted: :cleanup_pending, state: nil, decoded: %{}}}}
      end
    end)
  end

  defp consume_resource(s, name, resource) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      cursor = Map.get(state.control.cursors, name, 0)

      case RunResource.read(resource, cursor) do
        {:ok, %{entries: entries, state: %{phase: :closed}}} ->
          consume_resource_entries(stop_resource_intents(s, name), name, resource, entries)

        {:ok, %{entries: entries}} ->
          consume_resource_entries(s, name, resource, entries)

        {:error, reason} ->
          {:error, reason, %{s | state: nil, decoded: %{}}}
      end
    end
  end

  defp consume_resource_entries(s, name, resource, entries) do
    Enum.reduce_while(entries, {:ok, s}, fn entry, {:ok, acc} ->
      # The entry's cursor transition is checked for the room before the entry's first
      # commit and again before its cursor record (cursor_room/2), and each input of it by
      # the retained-input rule before its commit (settlement_admits?/3). A refusal at the
      # first check commits nothing of the entry. One at a later check leaves the inputs
      # that the entry committed, and their effects, in place, and commits neither the
      # refused input, nor its cursor record, nor its Budget command; a later pass reads
      # the entry again.
      result =
        Enum.reduce_while(Enum.with_index(entry.inputs), entry_room(acc, name, entry), fn
          _, {:no_room, _} = no_room ->
            {:halt, no_room}

          _, {:error, _, _} = error ->
            {:halt, error}

          {input, index}, {:ok, acc} ->
            with {:ok, acc_state, acc} <- read_state_or_halt(acc) do
              key =
                Enum.find_value(acc_state.slots, fn {key, slot} ->
                  if slot.action_id == input["action_id"] and slot[:resource_name] == name,
                    do: key
                end)

              id = stable_id("resource:", {s.opts.run_id, name, entry.seq, index})

              correlation = %{occurrence: key, resource: name}
              context = Map.take(acc.opts.context.(), [:pause_deadline])

              with {:ok, _} <- PatternStep.decode(input),
                   native_input = Map.put(input, "version", protocol_version(acc)),
                   {:ok, _} <- decode_step(native_input, protocol_version(acc)),
                   {:ok, checked, correlation, acc} <-
                     checked_ingress(acc, native_input, correlation),
                   :ok <- pause_operand(acc, context, input["at_ms"]) do
                record = %{
                  version: protocol_version(acc),
                  kind: :protocol,
                  id: id,
                  run_id: s.opts.run_id,
                  attempt_id:
                    if(key,
                      do: acc_state.slots[key].attempt_id,
                      else: acc_state.control.attempt_id
                    ),
                  input: checked,
                  correlation: correlation,
                  context: context
                }

                if settlement_admits?(acc_state, record, true) do
                  case commit(acc, id, record) do
                    {:ok, _, acc} -> {:cont, {:ok, acc}}
                    error -> {:halt, error}
                  end
                else
                  {:halt, {:no_room, acc}}
                end
              else
                {:error, :unavailable, acc} -> {:halt, halt(acc, :storage_unknown)}
                {:error, reason} -> {:halt, {:error, reason, acc}}
              end
            else
              error -> {:halt, error}
            end
        end)

      with {:ok, acc} <- result,
           {:ok, acc_state, acc} <- read_state_or_halt(acc) do
        budget_owner = budget_owner(acc_state, name, entry.budget_command)

        with :ok <-
               if(entry.budget_command == nil or budget_owner != nil,
                 do: :ok,
                 else: {:error, :resource_budget, acc}
               ),
             {:ok, acc} <- resource_effects(acc, name, resource, entry.effects),
             record = cursor_record(acc, name, entry, budget_owner),
             {:ok, acc} <- cursor_room(acc, record),
             {:ok, _, acc} <-
               commit(acc, stable_id("cursor:", {s.opts.run_id, name, entry.seq}), record) do
          {:cont, {:ok, acc}}
        else
          {:no_room, acc} -> {:halt, {:ok, acc}}
          error -> {:halt, error}
        end
      else
        {:no_room, acc} -> {:halt, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  # A Resource cursor transition grows control with no other check (the Resource's key,
  # the encoding of its sequence and the Budget settlement of its entry) and the slot whose
  # actual it records, so it is admitted as other growth is (cursor_admits?/2): before the
  # entry's first commit, on the state then, and again before the cursor record, with the
  # record that is committed. When it is refused, the Resource's consumption stops at that
  # entry for the pass; a later pass reads it again.
  defp entry_room(s, name, entry) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      cursor_room(s, cursor_record(s, name, entry, budget_owner(state, name, entry.budget_command)))
    end
  end

  defp cursor_room(s, record) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      if cursor_admits?(state, record), do: {:ok, s}, else: {:no_room, s}
    end
  end

  # The :resource_cursor record of a Resource entry, for its check and for its commit.
  defp cursor_record(s, name, entry, budget_owner),
    do: %{
      version: protocol_version(s),
      kind: :resource_cursor,
      resource: name,
      sequence: entry.seq,
      budget_owner: budget_owner,
      budget_command: entry.budget_command,
      at_ms: s.opts.clock.()
    }

  # The callable of the slot of Resource `name` that holds the reservation that an entry's
  # Budget command settles or releases.
  defp budget_owner(_state, _name, nil), do: nil

  defp budget_owner(state, name, {_, command}) do
    Enum.find_value(state.slots, fn {_, slot} ->
      if (slot[:resource_name] == name and slot[:reservation]) &&
           Map.take(slot.reservation, [:cost_ref, :generation]) ==
             Map.take(command, [:cost_ref, :generation]),
         do: slot.callable
    end)
  end

  # The check of actual_admits?/2 before an input's write: input/4 replies
  # `{:error, :record_size}`; an input that the engine takes from its mailbox (a local
  # work's outcome) is dropped with no write, and its slot stays open.
  defp actual_room(state, record),
    do: if(actual_admits?(state, record), do: :ok, else: {:error, :record_size})

  defp resource_effects(s, name, owner, effects) do
    Enum.reduce_while(effects, {:ok, s}, fn descriptor, {:ok, acc} ->
      key = {:resource, name, descriptor.identity}

      with {:ok, acc_state, acc} <- read_state_or_halt(acc) do
        origin =
          Enum.find(acc_state.slots, fn {_, slot} ->
            slot[:resource_name] == name and
              (slot[:intent] == descriptor or slot[:intent_digest] == digest(descriptor))
          end)

        # Keep ordinary provenance even after settlement. The ready Resource only
        # exposes its immutable close descriptor without an action in :closing.
        result =
          if origin do
            {occurrence, slot} = origin

            if slot.phase == :settled do
              {:ok, acc}
            else
              with {:ok, acc, owner} <- intent(acc, occurrence, slot) do
                if EffectIntent.status(owner).attempts > 0 do
                  # The action command was already sent to the Resource: recovery
                  # never resends it and never re-authorizes it. The slot stays
                  # open for its cursor, which settles it from the Resource log.
                  {:ok, acc}
                else
                  if slot[:request_key] do
                    release_waiting(acc, "replacement", %{})
                  else
                    state = acc_state

                    with {:ok, context, acc} <- action_context(acc, occurrence, %{}) do
                      {act, acc} = read_action(acc, state, occurrence)

                      cond do
                        state.control.lifecycle.phase == :paused ->
                          {:ok, acc}

                        permitted?(state, slot, acc.opts.clock.()) and
                          check_payload(acc, act) == :ok and
                            match?(
                              {:ok, %{verdict: :allow}},
                              Authorization.decide(
                                context.policy,
                                context.proposal,
                                context.authority
                              )
                            ) ->
                          dispatch_resource(acc, occurrence, slot)

                        true ->
                          internal_outcome(acc, occurrence, "refused", "resource_authority", %{
                            actual: 0,
                            dispatch: "not_dispatched"
                          })
                      end
                    end
                  end
                end
              end
            end
          else
            cleanup(acc, owner, key, descriptor)
          end

        case result do
          {:ok, acc} -> {:cont, {:ok, acc}}
          other -> {:halt, other}
        end
      else
        other -> {:halt, other}
      end
    end)
  end

  # The Resource's cleanup (a descriptor with no originating slot), read with its entry.
  # The Resource's phase is read again: in :closing the cleanup is dispatched once; in
  # :closed it needs none (a confirmed close ran it, or a release closed a Resource that
  # was never opened, which makes it obsolete; ELZ-494), so the entry is consumed with no
  # intent owner and no dispatch; any other answer halts :unknown_resource_intent.
  defp cleanup(acc, owner, {:resource, name, _} = key, descriptor) do
    case RunResource.read(owner, 0) do
      {:ok, %{state: %{phase: :closed}}} ->
        {:ok, stop_resource_intents(acc, name)}

      {:ok, %{state: %{phase: :closing}}} ->
        closing_cleanup(acc, owner, key, descriptor)

      _ ->
        {:error, :unknown_resource_intent,
         %{acc | halted: :unknown_resource_intent, state: nil, decoded: %{}}}
    end
  end

  defp closing_cleanup(acc, owner, key, descriptor) do
    with {:ok, acc, effect} <- intent(acc, key, %{intent: descriptor}) do
      status = EffectIntent.status(effect)

      if status.active and status.attempts == 0 do
        result =
          RunResource.command(owner, %{
            id: stable_id("resource-dispatch:", key),
            at_ms: acc.opts.clock.(),
            body: {:dispatch, descriptor.identity, effect}
          })

        if match?({:ok, _}, result),
          do: {:ok, acc},
          else:
            {:error, :cleanup_pending, %{acc | halted: :cleanup_pending, state: nil, decoded: %{}}}
      else
        {:error, :cleanup_pending, %{acc | halted: :cleanup_pending, state: nil, decoded: %{}}}
      end
    end
  end

  defp apply_control(s, id, %{kind: kind} = command, context, _at)
       when kind in [:begin_attempt, :approval_evidence] and not is_struct(command) and
              is_map(context) and not is_struct(context) do
    case run_command(s, kind, Map.delete(command, :kind)) do
      # An accepted control ends like an input, at the end of a drain, and replies after it.
      {:ok, _, _} ->
        with {:ok, s} <- sync_run(s),
             {:ok, s} <- release_waiting(s, id, context),
             do: drain(s)

      other ->
        {:error, {:run_control, other}, s}
    end
  end

  # A pause or a continue is recorded at `at`, the clock sample that control_time/3 took and
  # checked before current/1, as it checked the command's and the context's deadlines.
  #
  # Its command to each RunResource is a function of its record alone: the body is the
  # control's own kind and the time is the `at_ms` of the record, so every call of one
  # control names one command ID. The command is sent only while the Run's phase is that
  # kind's (control_agrees?/2). So a control that comes again gives the Resource the same
  # command, which the Resource answers from its receipt or, when it never arrived,
  # applies; and a control whose step left another phase, or whose phase a later record
  # replaced, gives it nothing.
  #
  # Whether the journal already holds the control is the lookup's own answer
  # (lookup_record/4); record_control/5 decides and commits every control but one that
  # the fold lists as accepted.
  defp apply_control(s, id, %{kind: kind} = command, context, at)
       when kind in [:pause, :continue] and not is_struct(command) and is_map(context) and
              not is_struct(context) do
    with {:ok, state, s} <- read_state_safe(s) do
      event =
        command
        |> Map.delete(:kind)
        |> Map.put(:control, kind)
        |> Map.put(:at_ms, at)
        |> Map.put(:attempt_id, state.control.attempt_id)

      context = Map.take(context, [:verified_person, :pause_deadline])

      with {origin, record} when origin in [:new, :recorded] <-
             lookup_record(s, id, %{
               version: protocol_version(s),
               id: id,
               kind: :lifecycle,
               command: event,
               context: context
             }),
           {:ok, s} <- record_control(s, id, origin, record, state),
           {:ok, state_after, s} <- read_state_or_halt(s),
           {:ok, s} <-
             if(control_agrees?(kind, state_after.control.lifecycle.phase),
               do: resource_control(s, id, kind, record.command.at_ms),
               else: {:ok, s}
             ),
           {:ok, s} <- consume_resources(s) do
        drain(s)
      else
        {:error, _, _} = error -> error
        {:error, :input_id_conflict} -> {:error, :input_id_conflict, s}
        # The lookup of the ID could not read the journal: nothing is committed.
        {:error, :unavailable} -> {:error, :unavailable, s}
        _ -> {:error, :invalid_control, s}
      end
    end
  end

  defp apply_control(s, id, %{kind: :cancel, attempt_id: attempt} = command, context, at)
       when not is_struct(command) and is_map(context) and not is_struct(context) do
    with {:ok, state, s} <- read_state_safe(s) do
      c = state.control

      if attempt != c.attempt_id do
        {:ok, s}
      else
        input = %{
          "type" => "input",
          "version" => protocol_version(s),
          "kind" => "cancel",
          "attempt_id" => attempt
        }

        context = Map.merge(context, %{run_id: c.run_id, attempt_id: attempt})

        # The cancel's input is recorded at the control's clock sample, `at`. The AsyncWork
        # tasks of the local work that the cancel closed are cancelled right after its commit
        # (closed_work/3); a cancel that loses to a pending stop closes and cancels none.
        case ingest(s, id, input, context, at) do
          {{:ok, _}, s} ->
            {:ok, s}

          # The lookup of the ID could not read the journal: nothing is committed and the
          # engine goes on (a halt keeps :cancel_unknown).
          {{:error, :unavailable}, %{halted: nil} = s} ->
            {:error, :unavailable, s}

          {_, s} ->
            {:error, :cancel_unknown, s}
        end
      end
    end
  end

  defp apply_control(s, _, _, _, _), do: {:error, :invalid_control, s}

  # A control is decided and committed once. One that the journal holds and whose ID the
  # fold lists as an accepted lifecycle step (`lifecycle_ids` of the state) was decided and
  # stepped by its first call: it is neither decided again, on facts that have changed
  # since (a Budget used up meanwhile would refuse an accepted continue), nor given to the
  # Unit again, which would append and step it a second time once the Unit no longer
  # retains its ID. It goes on to the delivery of its command, after the sweep of settled
  # intents that a commit runs.
  #
  # An input row alone is not an accepted step: a Unit that quarantines can hold a rejected
  # one, and the fold lists no ID that had no room or that an older engine recorded. Such a
  # recorded control is decided and given to the Unit as a new one, so the Unit answers a
  # retained rejection with its own error.
  defp record_control(s, id, origin, record, state) do
    if origin == :recorded and is_map_key(Map.get(state.control, :lifecycle_ids, %{}), id) do
      {:ok, closed_work(s, %{}, id)}
    else
      context =
        life_context(state, record.context, state.control.attempt_id, false, record.command.at_ms)

      case lifecycle_decide(lifecycle(state, nil), record.command, context, state.version) do
        {:ok, _, _} -> with({:ok, _, s} <- commit(s, id, record), do: {:ok, s})
        _ -> {:error, :invalid_control, s}
      end
    end
  end

  # Whether the phase of the Run is the one that a pause or a continue asks for. A terminal
  # Run agrees with neither: its Resources are ended, not paused or resumed.
  defp control_agrees?(:pause, phase), do: phase == :paused
  defp control_agrees?(:continue, phase), do: phase in [:active, :waiting]

  defp release_waiting(s, id, context, event_key \\ nil) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      slots = if is_nil(event_key), do: state.slots, else: Map.take(state.slots, [event_key])

      Enum.reduce_while(slots, {:ok, s}, fn {key, slot}, {:ok, acc} ->
        # A running slot whose loss recovery holds in `lost` (queued behind a retained input
        # or report, or refused for room) is owned by that loss: its approval is not
        # released again, so its work is not dispatched a second time. Nor is running local
        # work whose task this engine holds (`work`, kept across a replacement Unit,
        # ELZ-482): that task is still running and its own outcome settles the slot.
        recovering =
          slot.phase in [:running, :reconcile] and not Map.has_key?(acc.lost, key) and
            not MapSet.member?(acc.released, key) and
            not (slot.kind == "local_work" and Map.has_key?(acc.work, key)) and
            (id in ["startup", "replacement"] or
               slot.kind in ["resource_open", "resource_use", "resource_close"])

        with {:ok, acc_state, acc} <- read_state_or_halt(acc) do
          if (slot.phase in [:approval, :ready] or recovering) and not is_nil(slot[:request_key]) and
               permitted?(acc_state, slot, acc.opts.clock.()) do
            {act, acc} = read_action(acc, acc_state, key)

            if check_payload(acc, act) == :ok do
              with {:ok, ctx, acc} <- action_context(acc, key, context) do
                fresh =
                  Map.take(ctx, [
                    :now,
                    :max_age,
                    :verifiers,
                    :run,
                    :policy,
                    :proposal,
                    :authority,
                    :approver
                  ])

                if slot.kind not in ["tool_call", "model_call"] do
                  fields = %{request_key: slot.request_key, context: fresh}

                  # The targeted event belongs to the selected Attempt, not whatever
                  # Attempt the owner's next status read might see. An owner rollover
                  # must return stale so its Run view closes the old slot, not an
                  # unknown_request refusal in the old Attempt.
                  fields =
                    if is_nil(event_key),
                      do: fields,
                      else: Map.put(fields, :attempt_id, slot.attempt_id)

                  result = run_command(acc, :release_approved, fields)

                  case result do
                    {:ok, _, %{approval: :released}} ->
                      result =
                        if slot.phase in [:running, :reconcile] and
                             slot.kind in ["resource_open", "resource_use", "resource_close"],
                           do: dispatch_resource(acc, key, slot),
                           else: dispatch_released(acc, key, slot, event_key)

                      case result do
                        {:ok, acc} ->
                          {:cont, {:ok, mark_released(acc, id, slot, key)}}

                        other ->
                          {:halt, other}
                      end

                    reply when not is_nil(event_key) ->
                      {:halt, targeted_event_release(acc, key, reply)}

                    {:ok, _, %{approval: :waiting}} ->
                      {:cont, {:ok, acc}}

                    _ ->
                      {:cont, {:ok, acc}}
                  end
                else
                  result =
                    if check_binding(acc, slot.intent) == :ok do
                      run_command(acc, :dispatch_approved, %{
                        request_key: slot.request_key,
                        context: fresh,
                        intent: %{
                          identity: slot.intent.identity,
                          arguments: slot.intent.arguments,
                          binding_ref: slot.intent.binding,
                          deadline: slot.intent.deadline_ms
                        }
                      })
                    else
                      {:error, :changed_binding}
                    end

                  case result do
                    {:ok, _, %{classification: classification}} ->
                      result =
                        case classification do
                          :dispatched ->
                            continuation(acc, key, :running, %{})

                          value when value in [:settled, :unknown] ->
                            with {:ok, acc} <- continuation(acc, key, :running, %{}),
                                 do:
                                   internal_outcome(acc, key, "unknown", "lost_outcome", %{
                                     dispatch: "unknown"
                                   })

                          :reconciliation_required ->
                            continuation(acc, key, :reconcile, %{reconciliation: :read_only})

                          :not_sent ->
                            internal_outcome(acc, key, "refused", "not_sent", %{
                              actual: 0,
                              dispatch: "not_dispatched"
                            })

                          :waiting_approval ->
                            {:ok, acc}
                        end

                      case result do
                        {:ok, acc} ->
                          {:cont, {:ok, mark_released(acc, id, slot, key)}}

                        error ->
                          {:halt, error}
                      end

                    {:error, :changed_binding} ->
                      {:halt,
                       {:error, :changed_binding,
                        %{acc | halted: :changed_binding, state: nil, decoded: %{}}}}

                    _ ->
                      {:cont, {:ok, acc}}
                  end
                end
              else
                error -> {:halt, error}
              end
            else
              {:cont, {:ok, acc}}
            end
          else
            {:cont, {:ok, acc}}
          end
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  # Only the selected native ready event is affected. A definitive approval
  # refusal must not stop its drain with an unchanged, still-ready slot. A
  # conflict, owner failure or unknown write is not an approval refusal.
  defp targeted_event_release(s, key, {:refused, reason})
       when reason in [
              :run_mismatch,
              :unknown_request,
              :already_released,
              :superseded,
              :stale_revision,
              :request_mismatch,
              :verifier_not_allowed,
              :revoked,
              :consumed,
              :evidence_reused,
              :rejected_by_reviewer,
              :issued_in_future,
              :evidence_too_old,
              :expired,
              :scope_mismatch,
              :approver_mismatch,
              :self_approval,
              :policy_changed,
              :payload_changed,
              :requirement_changed,
              :approver_not_authorized,
              :no_retained_consent,
              :not_released
            ],
       do: targeted_event_refusal(s, key)

  defp targeted_event_release(s, key, {:refused, {:deny_at_release, _}}),
    do: targeted_event_refusal(s, key)

  defp targeted_event_release(s, _, {:ok, _, %{approval: :waiting}}),
    do: {:defer_activation, s}

  defp targeted_event_release(s, _, {:unchanged, reason, _}) when reason in [:stale, :terminal],
    do: sync_run(s)

  defp targeted_event_release(s, _, {:refused, reason}), do: {:error, reason, s}
  defp targeted_event_release(s, _, {:error, reason}), do: {:error, reason, s}
  defp targeted_event_release(s, _, {:indeterminate, _}), do: halt(s, :delivery_unknown)
  defp targeted_event_release(s, _, _), do: {:error, :run_unavailable, s}

  # Revalidation is a synchronous owner call. A definitive refusal that
  # returns at the ready wait's deadline takes the deadline refusal, not
  # the earlier approval reason. Genuine owner errors still follow their
  # own clauses above.
  defp targeted_event_refusal(s, key) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      at = s.opts.clock.()

      reason =
        if ready_event_deadline?(state, state.slots[key], at),
          do: "run_or_authority",
          else: "approval_refused"

      internal_outcome(s, key, "refused", reason, %{actual: 0})
    end
  end

  defp dispatch_released(s, key, slot, event_key) do
    with {:ok, s} <- continuation(s, key, :ready, %{}) do
      if protocol_version(s) == 2 and slot.kind == "wait_event" and is_nil(event_key),
        do: {:ok, s},
        else: dispatch(s, key, %{slot | phase: :ready})
    end
  end

  defp mark_released(%{recovering: recovering} = s, "replacement", %{kind: kind}, key)
       when not is_nil(recovering) and
              kind not in ["resource_open", "resource_use", "resource_close"],
       do: %{s | released: MapSet.put(s.released, key)}

  defp mark_released(s, _id, _slot, _key), do: s

  # A :reconcile Resource slot that carried reconciliation :read_only while its
  # intent was inactive carries :active once the intent is active again, so the
  # view does not report a stale read-only reconciliation.
  defp reactivate_reconcile(acc, key, %{phase: :reconcile, reconciliation: :read_only}) do
    continuation(acc, key, :reconcile, %{reconciliation: :active})
  end

  defp reactivate_reconcile(acc, _key, _slot), do: {:ok, acc}

  defp action_context(s, key, overrides) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      slot = state.slots[key]
      {action, s} = read_action(s, state, key)
      binding = choose(s, slot.kind, fn -> action end)
      context = Map.merge(s.opts.context.(), overrides)

      {:ok,
       Map.merge(context, %{
         now: s.opts.clock.(),
         proposal: Map.put(binding.proposal.(action), :tenant, s.opts.tenant),
         authority: %{
           proposer: s.opts.principal,
           effect_class: binding.effect_class,
           own: context.authority,
           parent: state.control.callables[slot.callable].authority
         }
       }), s}
    end
  end

  defp recover_intents(s) do
    with {:ok, state, s} <- read_state_or_halt(s) do
      Enum.reduce_while(state.slots, {:ok, s}, fn {key, slot}, {:ok, acc} ->
        if slot.phase in [:running, :reconcile] and
             slot.kind in [
               "model_call",
               "tool_call",
               "resource_open",
               "resource_use",
               "resource_close"
             ] and
             is_nil(slot[:request_key]) do
          cond do
            slot.phase == :reconcile and slot[:reconciliation] == :resource_action_unknown and
                slot.kind in ["resource_open", "resource_use", "resource_close"] ->
              # The initial {:action, ...} command returned unknown/conflict before
              # confirming admission; replay the exact idempotent command (preserving
              # slot.action_id and slot[:admitted_at]) before dispatching any intent.
              result =
                with {:ok, resource, command, acc} <- resource_action_command(acc, key, slot) do
                  case RunResource.command(resource, command) do
                    {:ok, _} ->
                      with {:ok, acc} <-
                             continuation(acc, key, :running, %{reconciliation: :active}) do
                        dispatch_resource(acc, key, slot)
                      end

                    {:refused, reason} when reason != :id_conflict ->
                      internal_outcome(acc, key, "refused", "resource_refused", %{actual: 0})

                    _unknown_or_conflict ->
                      {:error, :resource_dispatch_unknown,
                       %{acc | halted: :resource_dispatch_unknown, state: nil, decoded: %{}}}
                  end
                end

              case result do
                {:ok, acc} -> {:cont, {:ok, acc}}
                other -> {:halt, other}
              end

            slot.kind == "resource_close" ->
              {:cont, {:ok, acc}}

            true ->
              with {:ok, acc, owner} <- intent(acc, key, slot) do
                view = EffectIntent.status(owner)

                result =
                  cond do
                    not view.active ->
                      continuation(acc, key, :reconcile, %{reconciliation: :read_only})

                    slot.kind in ["resource_open", "resource_use"] ->
                      # A durable running or non-action-unknown reconcile Resource slot proves
                      # the Resource accepted the action command, which is never sent again.
                      # dispatch_resource/3 takes the first-dispatch decision on the intent alone.
                      with {:ok, acc} <- dispatch_resource(acc, key, slot),
                           {:ok, acc} <- reactivate_reconcile(acc, key, slot) do
                        {:ok, acc}
                      end

                    view.attempts > 0 ->
                      recover_loss(acc, key, "unknown", "lost_outcome", %{dispatch: "unknown"})

                    true ->
                      facts = %{reconciliation: :active}

                      with {:ok, acc} <- continuation(acc, key, :ready, facts),
                           {:ok, acc_state, acc} <- read_state_or_halt(acc) do
                        if acc_state.control.lifecycle.phase == :paused do
                          {:ok, acc}
                        else
                          progress(acc, key, Map.merge(slot, Map.put(facts, :phase, :ready)))
                        end
                      end
                  end

                case result do
                  {:ok, acc} -> {:cont, {:ok, acc}}
                  other -> {:halt, other}
                end
              else
                other -> {:halt, other}
              end
          end
        else
          {:cont, {:ok, acc}}
        end
      end)
    end
  end

  defp consume_resources(s) do
    Enum.reduce_while(s.opts.resources, {:ok, s}, fn {name, owner}, {:ok, acc} ->
      case consume_resource(acc, name, owner) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        other -> {:halt, other}
      end
    end)
  end

  defp resource_control(s, id, kind, at) do
    Enum.reduce_while(s.opts.resources, {:ok, s}, fn {name, owner}, {:ok, acc} ->
      result =
        RunResource.command(owner, %{
          id: stable_id("control:", {s.opts.run_id, name, id, kind, at}),
          at_ms: at,
          body: kind
        })

      if match?({:ok, _}, result),
        do: {:cont, {:ok, acc}},
        else: {:halt, {:error, :resource_control_unknown, acc}}
    end)
  end

  defp hold_request(s, key, request_key) do
    with {:ok, s} <- continuation(s, key, :approval, %{request_key: request_key}),
         do: release_waiting(s, "retained", %{})
  end

  defp listed_request(s, slot) do
    %{action: %{action_id: action_id}, requirement: %{name: name, version: version}} = slot.decision

    with {:ok, view} <- Run.status(s.opts.run_owner, s.opts.run_id),
         %{request_key: request_key} <-
           Enum.find(view.approvals, fn
             %{request_key: {run_id, ^action_id, ^name, ^version, _}, status: status} ->
               run_id == s.opts.run_id and status != :superseded

             _ ->
               false
           end) do
      {:ok, request_key}
    else
      _ -> :none
    end
  end

  defp run_command(s, kind, fields) do
    case Run.status(s.opts.run_owner, s.opts.run_id) do
      {:ok, view} ->
        command =
          Map.merge(
            %{
              kind: kind,
              run_id: s.opts.run_id,
              attempt_id: view.current_attempt,
              expected_revision: view.revision
            },
            fields
          )

        Run.command(s.opts.run_owner, command)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp commit(s, id, record) do
    if Map.get(record, :version) == protocol_version(s),
      do: do_commit(s, id, record),
      else: {:error, :protocol_version_mismatch, s}
  end

  defp do_commit(s, id, record) do
    held = s.work

    case DurableUnit.step(s.unit, id, record, @call_limit) do
      {:ok, :applied} ->
        s = closed_work(%{s | state: nil, appended: true}, held, id)
        {:ok, :applied, advance_verified_prefix(s)}

      {:ok, :duplicate} ->
        {:ok, :unchanged, closed_work(%{s | state: nil}, %{}, id)}

      {:error, :input_id_conflict} ->
        # Internal logical IDs do not depend on sampled answer/time. Read the
        # winner, never invent a new ID to evade an uncertain append. A failed read
        # says nothing about the winner: it is the storage halt :unavailable.
        case find_input(s.opts.store, s.opts.identity, id, 1) do
          {:error, :unavailable} = error ->
            storage_failure(%{s | state: nil}, error)

          winner ->
            if winner &&
                 Map.take(winner, [:kind, :request, :occurrence]) ==
                   Map.take(record, [:kind, :request, :occurrence]),
               do: {:ok, :unchanged, %{s | state: nil}},
               else: storage_failure(%{s | state: nil}, {:error, :integrity_failure})
        end

      other ->
        storage_failure(%{s | state: nil}, other)
    end
  catch
    :exit, _ ->
      {:error, :delivery_unknown, %{s | halted: :delivery_unknown, state: nil, decoded: %{}}}
  end

  defp storage_failure(s, {:error, {:rejected, _}}) do
    case DynamicUnits.stop(s.opts.directory, s.opts.identity) do
      :ok ->
        {:error, :storage_rejected, %{s | halted: :storage_rejected, state: nil, decoded: %{}}}

      _ ->
        {:error, :stop_unknown, %{s | halted: :stop_unknown, state: nil, decoded: %{}}}
    end
  end

  defp storage_failure(s, {:error, reason}),
    do: {:error, reason, %{s | halted: reason, state: nil, decoded: %{}}}

  defp storage_failure(s, _),
    do: {:error, :storage_unknown, %{s | halted: :storage_unknown, state: nil, decoded: %{}}}

  defp ack(s, item) do
    with {:ok, request} <- decode_request_payload(item.payload),
         {:ok, state, s} <- read_state_safe(s) do
      pending =
        Enum.any?(state.slots, fn {{ordinal, _}, slot} ->
          ordinal == request and
            slot.phase in [:checking, :refusing, :allowed, :authorizing, :ready]
        end)

      if pending do
        {:ok, s}
      else
        ack_nonce = :crypto.strong_rand_bytes(16)

        case Outbox.ack(s.opts.store, item.idempotency_key, ack_nonce) do
          {:committed, _} ->
            {:ok, s}

          {:indeterminate, _receipt} ->
            request = Elzoo.DurableLog.Codec.ack_receipt(item.idempotency_key, ack_nonce)

            case Elzoo.DurableLog.confirm_ack(s.opts.store, request) do
              {:committed, _} -> {:ok, s}
              _ -> {:ack_unknown, s}
            end

          {:conflict, _} ->
            case Elzoo.DurableLog.Store.read(s.opts.store, :read_ack, [item.idempotency_key]) do
              {:ok, %{state: :acked, idempotency_key: key}} when key == item.idempotency_key ->
                {:ok, s}

              _ ->
                {:ack_unknown, s}
            end

          _ ->
            {:ack_unknown, s}
        end
      end
    else
      :error -> {:storage_unknown, s}
      {:error, :unavailable, s} -> {:ack_unknown, s}
    end
  end

  defp sample_gate(s, action) do
    binding = choose(s, action["kind"], fn -> action end)

    try do
      {:ok, checked} =
        decode_step(
          %{"type" => "request", "version" => protocol_version(s), "actions" => [action]},
          protocol_version(s)
        )

      case s.opts.gate.call.(checked, %{
             proposer: s.opts.principal,
             effect_class: binding.effect_class,
             tenant: s.opts.tenant
           }) do
        :allow ->
          :allow

        {:deny, reason} when is_binary(reason) ->
          if byte_size(reason) in 1..64 and Regex.match?(~r/\A[a-z0-9_]+\z/, reason),
            do: {:deny, reason},
            else: {:deny, "gate_failure"}

        _ ->
          {:deny, "gate_failure"}
      end
    catch
      _, _ -> {:deny, "gate_failure"}
    end
  end

  defp check_payload(s, map) do
    case s.opts.schemas[{map["schema_id"], map["schema_version"]}] do
      %{compiled: compiled, port: port} -> PayloadSchema.check(compiled, port, map["payload"])
      _ -> {:error, :unknown_schema}
    end
  end

  defp read_action(s, state, {request, index} = key) do
    case state.slots[key][:action] do
      nil ->
        cache_key = {state.control.run_id, request}

        case s.decoded do
          %{^cache_key => actions} ->
            {Enum.at(actions, index), s}

          _ ->
            {:ok, _, map} =
              state.requests[request]
              |> Jason.decode!()
              |> decode_request(state.version)

            actions = map["actions"]
            {Enum.at(actions, index), put_in(s.decoded[cache_key], actions)}
        end

      action ->
        {action, s}
    end
  end

  defp schema_identities(schemas),
    do: Map.new(schemas, fn {key, value} -> {key, {value.port, value.digest}} end)

  defp binding_identities(bindings),
    do: Map.new(bindings, fn {key, value} -> {key, binding_identity(value)} end)

  defp binding_identity(%{id: id} = binding), do: {id, binding.version}

  defp binding_identity(by_schema),
    do: Map.new(by_schema, fn {schema_id, b} -> {schema_id, {b.id, b.version}} end)

  # An entry of `bindings` is a binding or a schema map from schema_id to binding.
  defp bindings?(bindings) when is_map(bindings) and not is_struct(bindings),
    do: Enum.all?(bindings, fn {_kind, entry} -> entry?(entry) end)

  defp bindings?(_), do: false

  defp entry?(entry),
    do:
      binding?(entry) or
        (is_map(entry) and not is_struct(entry) and map_size(entry) > 0 and
           Enum.all?(entry, fn {schema_id, b} -> text?(schema_id, 200) and binding?(b) end))

  defp binding?(entry),
    do:
      is_map(entry) and not is_struct(entry) and Map.has_key?(entry, :id) and
        not Enum.any?(Map.keys(entry), &is_binary/1)

  # The binding of an action: the entry of its kind, or, for a schema map, the
  # binding of its schema_id. The action is read only for a schema map.
  defp choose(s, kind, action_fun) do
    case s.opts.bindings[kind] do
      %{id: _} = binding ->
        binding

      by_schema when is_map(by_schema) ->
        case action_fun.() do
          %{"schema_id" => schema_id} -> Map.get(by_schema, schema_id)
          _ -> nil
        end

      nil ->
        nil
    end
  end

  defp choose_for(s, state, key) do
    case s.opts.bindings[state.slots[key].kind] do
      %{id: _} = binding ->
        {binding, s}

      by_schema when is_map(by_schema) ->
        {act, s} = read_action(s, state, key)

        binding =
          case act do
            %{"schema_id" => schema_id} -> Map.get(by_schema, schema_id)
            _ -> nil
          end

        {binding, s}

      nil ->
        {nil, s}
    end
  end

  defp read_state_or_halt(s) do
    case read_state_safe(s) do
      {:ok, state, s} -> {:ok, state, s}
      {:error, :unavailable, s} -> halt(s, :storage_unknown)
    end
  end

  defp read_state_safe(%{halted: nil, state: state} = s) when not is_nil(state) do
    if Process.alive?(s.unit),
      do: {:ok, state, held_work(s, state)},
      else: read_state_safe(%{s | state: nil})
  end

  defp read_state_safe(s) do
    case read_unit_state_safe(s) do
      {:ok, state, s} -> {:ok, state, held_work(s, state)}
      {:error, :unavailable, s} -> {:error, :unavailable, s}
    end
  end

  defp read_unit_state_safe(s) do
    if Process.alive?(s.unit) do
      try do
        state = DurableUnit.snapshot(s.unit)
        {:ok, state, if(is_nil(s.halted), do: %{s | state: state}, else: s)}
      catch
        # The Unit died between the liveness check and the call (for example
        # DynamicUnits.stop): answer the last committed durable state, the same
        # read a restarted Unit replays. A read never halts the engine; only an
        # uncertain write does (commit/3, current/1). Never cache the fallback.
        :exit, _ -> recover_snapshot_safe(s)
      end
    else
      recover_snapshot_safe(s)
    end
  end

  defp recover_snapshot_safe(s) do
    case recover_snapshot(s) do
      {:ok, state} -> {:ok, state, %{s | state: nil}}
      {:error, _} -> {:error, :unavailable, %{s | state: nil}}
    end
  end

  # `work` names only the tasks of local work that is still running: a key leaves it once
  # its slot settles, by any path (its task's outcome, a cancel, an expiry pass, a change
  # of Attempt or the end of the Run), at the next read of the state.
  defp held_work(%{work: work} = s, state) when map_size(work) > 0 do
    %{
      s
      | work:
          Map.filter(work, fn {key, _ref} ->
            match?(%{kind: "local_work", phase: :running}, state.slots[key])
          end)
    }
  end

  defp held_work(s, _state), do: s

  defp recover_snapshot(s) do
    {_, %{fold: fold}} = s.opts.store

    # The Unit writes its checkpoint model under its version tag, `{1, model}`: the read
    # takes the model out as the Unit's own recovery does.
    case Elzoo.Checkpoint.recover(s.opts.store, s.opts.identity, fold, 1, fn bytes ->
           try do
             case :erlang.binary_to_term(bytes, [:safe]) do
               {1, model} -> {:ok, model}
               _ -> {:error, :corrupt}
             end
           rescue
             ArgumentError -> {:error, :corrupt}
           end
         end) do
      %{model: %{state: state}} when is_map(state) -> {:ok, state}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp snapshot_value(control), do: %{control: control}

  defp valid_event_source?(%{id: id, version: version, head: head, read: read} = source)
       when not is_struct(source) do
    map_size(source) == 4 and text?(id, 200) and is_integer(version) and
      version > 0 and is_function(head, 1) and is_function(read, 2)
  end

  defp valid_event_source?(_), do: false

  defp pause_operand(s, context, at) do
    with :ok <- bounded_pause(context) do
      if s.opts.budget_rule == :finish or
           (is_integer(context[:pause_deadline]) and context.pause_deadline > at),
         do: :ok,
         else: {:error, :pause_deadline_required}
    end
  end

  # A context pause deadline above @max_time is refused as one that is not in the future.
  defp bounded_pause(context) do
    if is_integer(context[:pause_deadline]) and context.pause_deadline > @max_time,
      do: {:error, :pause_deadline_required},
      else: :ok
  end

  # The times of a control (ELZ-430), checked before current/1 can journal the owner's Run
  # view, so that a control with a time above @max_time writes nothing: its `pause_deadline`
  # and `run_deadline` and its context's pause deadline. A pause, a continue and a cancel are
  # recorded at a clock sample, which is read here, once, and must be a time from 1 to
  # @max_time (apply_control/5 records it), so a sample that is nil or not an integer is
  # `invalid_control` as one above that bound is; a begin_attempt and an approval_evidence
  # record none, and no sample is read for them (their `at` is nil, which is never a sample).
  defp control_time(s, command, context) do
    if not is_map(command) or is_struct(command) or not is_map(context) or is_struct(context) or
         command[:kind] not in [:begin_attempt, :approval_evidence, :pause, :continue, :cancel] do
      {:error, :invalid_control, s}
    else
      deadlines = [command[:pause_deadline], command[:run_deadline]]

      with true <- Enum.all?(deadlines, &(not is_integer(&1) or &1 <= @max_time)),
           :ok <- bounded_pause(context) do
        if command[:kind] in [:pause, :continue, :cancel] do
          case s.opts.clock.() do
            at when is_integer(at) and at > 0 and at <= @max_time -> {:ok, at}
            _ -> {:error, :invalid_control, s}
          end
        else
          {:ok, nil}
        end
      else
        _ -> {:error, :invalid_control, s}
      end
    end
  end

  # The time of an input (ELZ-430): its one clock sample, read and checked with its context's
  # pause deadline before current/1 can journal the owner's Run view, so that an input with a
  # time above @max_time writes nothing. The input of a cancel control takes the control's
  # sample, which control_time/3 checked with the context.
  defp input_time(s, context, nil) do
    at = s.opts.clock.()

    cond do
      not (is_integer(at) and at > 0 and at <= @max_time) -> {:error, :invalid_input, s}
      bounded_pause(context) != :ok -> {:error, :pause_deadline_required, s}
      true -> {:ok, at}
    end
  end

  defp input_time(_s, _context, at), do: {:ok, at}

  defp parse_unique_opts(opts, allowed) do
    if Keyword.keyword?(opts) do
      Enum.reduce_while(opts, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
        if key in allowed and not Map.has_key?(acc, key) do
          {:cont, {:ok, Map.put(acc, key, value)}}
        else
          {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp valid_server_name_value?(nil), do: true
  defp valid_server_name_value?(name) when is_atom(name) and name not in [true, false], do: true
  defp valid_server_name_value?({:global, _}), do: true

  defp valid_server_name_value?({:via, mod, _})
       when is_atom(mod) and mod not in [nil, true, false],
       do: true

  defp valid_server_name_value?(_), do: false

  defp valid_schemas?(schemas) when is_map(schemas) and not is_struct(schemas) do
    Enum.all?(schemas, fn {_key, value} ->
      is_map(value) and not is_struct(value) and Map.has_key?(value, :port) and
        Map.has_key?(value, :digest)
    end)
  end

  defp valid_schemas?(_), do: false

  defp valid_expiry_reports_map?(opts_map) do
    case Map.fetch(opts_map, :expiry_reports) do
      :error -> true
      {:ok, :owner} -> true
      _ -> false
    end
  end

  defp valid_messages_map?(opts_map) do
    case Map.fetch(opts_map, :messages) do
      :error -> true
      {:ok, :while_active} -> true
      _ -> false
    end
  end

  defp valid_result_reader_map?(opts_map) do
    case Map.fetch(opts_map, :result_reader) do
      :error ->
        true

      {:ok, %{evidence_store: store, retention_count: retention} = reader} ->
        not is_struct(reader) and map_size(reader) == 2 and
          valid_store_ref?(store) and is_integer(retention) and retention > 0

      _ ->
        false
    end
  end

  # Required: a completion stop appends its evidence row through this Writer and stream
  # (completion_evidence/4), so an engine without them could not deliver one.
  defp valid_evidence_map?(opts_map) do
    case Map.fetch(opts_map, :evidence) do
      {:ok, %{writer: _, stream: stream} = ev} when is_map(ev) and not is_struct(ev) ->
        map_size(ev) == 2 and is_binary(stream)

      _ ->
        false
    end
  end

  @cold_unique_opts [
    :store,
    :identity,
    :run_store,
    :run_stream,
    :run_id,
    :tenant,
    :principal,
    :bindings,
    :result_reader,
    :evidence,
    :protocol_version,
    :event_source
  ]

  def cold_reader_state(opts) do
    with {:ok, opts_map} <- parse_unique_opts(opts, @cold_unique_opts),
         true <- valid_result_reader_map?(opts_map),
         protocol_version when protocol_version in [1, 2] <-
           Map.get(opts_map, :protocol_version, 1),
         event_source = Map.get(opts_map, :event_source),
         true <-
           (protocol_version == 1 and is_nil(event_source)) or
             (protocol_version == 2 and valid_event_source?(event_source)),
         true <- valid_store_ref?(opts_map[:store]) and text?(opts_map[:identity], 160),
         true <-
           valid_store_ref?(opts_map[:run_store]) and
             Elzoo.DurableLog.Codec.stream?(opts_map[:run_stream]),
         true <- text?(opts_map[:run_id], 200),
         true <- text?(opts_map[:tenant], 200) and text?(opts_map[:principal], 200),
         bindings when is_map(bindings) and not is_struct(bindings) <- opts_map[:bindings],
         true <- bindings?(bindings),
         true <- valid_cold_evidence_map?(opts_map),
         :ok <- ensure_runtime_modules_loaded() do
      {:ok, %{opts: opts_map, cold: true}}
    else
      _ -> {:error, :invalid_options}
    end
  rescue
    _ -> {:error, :invalid_options}
  end

  defp valid_store_ref?(store),
    do: is_tuple(store) and tuple_size(store) == 2 and is_atom(elem(store, 0))

  defp valid_cold_evidence_map?(opts_map) do
    case Map.fetch(opts_map, :evidence) do
      :error ->
        true

      {:ok, nil} ->
        true

      {:ok, %{stream: stream} = ev} when is_map(ev) and not is_struct(ev) ->
        Enum.sort(Map.keys(ev)) in [[:stream], [:stream, :writer]] and is_binary(stream)

      _ ->
        false
    end
  end

  # A verified prefix is optional. In particular, a failed optimization must not
  # turn a completed Unit append or a valid startup into an engine failure.
  # Pending-stop startup and replacement recovery must decide and deliver the
  # committed stop before any optional attested journal replay.
  defp advance_verified_prefix(%{prefix_ready: false} = s), do: s
  defp advance_verified_prefix(%{recovering: stage} = s) when not is_nil(stage), do: s
  defp advance_verified_prefix(%{prefix_unsupported: true} = s), do: s

  defp advance_verified_prefix(
         %{opts: %{result_reader: reader, store: {module, _} = store} = opts} = s
       ) do
    prefix =
      if function_exported?(module, :read_with_prefix_identity, 4) do
        ResultReader.advance_prefix(
          store,
          opts.identity,
          opts.run_id,
          reader.retention_count,
          opts.bindings,
          reader_config(s),
          {Elzoo.RunEngine.Transition, :step, empty_state(protocol_version(s))},
          s.verified_prefix,
          s.prefix_exhausted,
          s.prefix_limits
        )
      else
        :unsupported
      end

    case prefix do
      :unsupported ->
        %{s | verified_prefix: nil, prefix_exhausted: nil, prefix_unsupported: true}

      {:budget_exhausted, marker} ->
        %{s | verified_prefix: nil, prefix_exhausted: marker, prefix_unsupported: false}

      _ ->
        %{s | verified_prefix: prefix, prefix_exhausted: nil, prefix_unsupported: false}
    end
  end

  defp advance_verified_prefix(s), do: s

  # Stage the prefix for the live read. Its last observation must still agree
  # after the projection and the existing owner/evidence checks, including when
  # the projection returns an error. A failed attestation restarts the ordinary
  # answer path; ordinary replay never gives a new identity to the cache.
  defp live_read(s, scope, limits, reader) do
    ordinary = fn state ->
      case reader do
        :result -> do_read_result(state, scope, limits)
        :transcript -> read_retained(state, scope, limits, :transcript)
      end
    end

    if valid_result_scope?(s, scope) and valid_result_limits?(limits) and
         Map.has_key?(s.opts, :result_reader) do
      case result_owner(s) do
        {:ok, owner} ->
          if history_needed?(s, owner, reader) do
            # A migration can have been installed since an earlier read reported it
            # unsupported. Probe on a live read, without probing every ordinary append.
            s = advance_verified_prefix(%{s | prefix_unsupported: false})
            reply = owner_read(s, owner, limits, reader)

            if s.verified_prefix &&
                 (reply == {:error, :prefix_changed} or
                    not ResultReader.prefix_stable?(s.verified_prefix)) do
              s = %{s | verified_prefix: nil}
              {ordinary.(s), s}
            else
              {reply, s}
            end
          else
            {owner_read(%{s | verified_prefix: nil}, owner, limits, reader), s}
          end

        error ->
          {error, s}
      end
    else
      {ordinary.(%{s | verified_prefix: nil}), s}
    end
  rescue
    _ -> {{:error, :unavailable}, s}
  catch
    _, _ -> {{:error, :unavailable}, s}
  end

  defp history_needed?(s, owner, :transcript), do: valid_event_wait_owner?(owner, s.opts.run_id)

  defp history_needed?(s, %{outcome: :failed} = owner, :result),
    do: valid_event_wait_owner?(owner, s.opts.run_id)

  defp history_needed?(s, %{outcome: :completed} = owner, :result),
    do: valid_completion_owner?(owner, s.opts.run_id, Map.get(s.opts, :evidence))

  defp history_needed?(_, _, :result), do: false

  defp owner_read(s, owner, limits, :result), do: owner_result(s, owner, limits)
  defp owner_read(s, owner, limits, :transcript), do: retained_owner(s, owner, limits, :transcript)

  defp owner_result(s, owner, limits) do
    case owner do
      %{outcome: nil} ->
        {:pending, :not_completed}

      %{outcome: outcome} when outcome in [:cancelled, :out_of_budget, :out_of_time] ->
        {:terminal, outcome}

      %{outcome: :failed} ->
        failed_result(s, owner, limits)

      %{outcome: :completed} ->
        completed_result(s, owner, limits)

      _ ->
        {:error, :completion_mismatch}
    end
  end

  def do_read_result(s, scope, limits) do
    cond do
      not valid_result_scope?(s, scope) ->
        {:error, :scope}

      not valid_result_limits?(limits) ->
        {:error, :invalid_limits}

      not Map.has_key?(s.opts, :result_reader) ->
        {:error, :reader_unconfigured}

      true ->
        case result_owner(s) do
          {:ok, owner} ->
            owner_result(s, owner, limits)

          error ->
            error
        end
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :unavailable}
  end

  # event_waits/3 and transcript/3: the same scope, limits, owner and history checks;
  # `reader` is the ResultReader projection of the retained Unit history.
  def read_retained(s, scope, limits, reader) do
    cond do
      not valid_result_scope?(s, scope) ->
        {:error, :scope}

      not valid_result_limits?(limits) ->
        {:error, :invalid_limits}

      not Map.has_key?(s.opts, :result_reader) ->
        {:error, :reader_unconfigured}

      true ->
        case result_owner(s) do
          {:ok, owner} ->
            retained_owner(s, owner, limits, reader)

          error ->
            error
        end
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :unavailable}
  end

  defp retained_owner(s, owner, limits, reader) do
    with true <- valid_event_wait_owner?(owner, s.opts.run_id),
         {:ok, projection} <- retained_projection(s, owner, limits, reader),
         {:ok, current} <- result_owner(s),
         true <- owner_snapshot(owner) == owner_snapshot(current) do
      {:ok, projection}
    else
      false -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  end

  defp retained_projection(s, owner, limits, reader) do
    args = [
      s.opts.store,
      s.opts.identity,
      owner,
      s.opts.result_reader.retention_count,
      limits,
      s.opts.bindings,
      reader_config(s),
      {Elzoo.RunEngine.Transition, :step, empty_state(protocol_version(s))}
    ]

    args =
      if reader == :transcript,
        do: args ++ [Map.get(s, :verified_prefix)],
        else: args

    apply(ResultReader, reader, args)
  end

  defp valid_event_wait_owner?(owner, run_id) when is_map(owner) and not is_struct(owner) do
    is_binary(owner.id) and owner.id == run_id and text?(owner.operation_id, 200) and
      text?(owner.current_attempt, 200) and is_integer(owner.revision) and owner.revision > 0
  end

  defp valid_event_wait_owner?(_, _), do: false

  defp valid_result_scope?(s, scope) when is_map(scope) and not is_struct(scope) do
    Map.keys(scope) |> Enum.sort() == [:principal, :run_id, :tenant] and
      text?(scope.tenant, 200) and text?(scope.principal, 200) and
      text?(scope.run_id, 200) and scope.tenant == s.opts.tenant and
      scope.principal == s.opts.principal and scope.run_id == s.opts.run_id
  end

  defp valid_result_scope?(_, _), do: false

  defp valid_result_limits?(limits) when is_map(limits) and not is_struct(limits) do
    Map.keys(limits) |> Enum.sort() == [:max_bytes, :max_records] and
      is_integer(limits.max_records) and limits.max_records in 1..65_536 and
      is_integer(limits.max_bytes) and limits.max_bytes in 1..536_870_912
  end

  defp valid_result_limits?(_), do: false

  defp reader_config(s) do
    source = Map.get(s.opts, :event_source) || %{}

    %{
      version: protocol_version(s),
      tenant: s.opts.tenant,
      principal: s.opts.principal,
      source_id: Map.get(source, :id),
      source_version: Map.get(source, :version)
    }
  end

  defp result_owner(%{cold: true, opts: %{run_store: store, run_stream: stream, run_id: run_id}}) do
    cold_result_owner(store, stream, run_id)
  end

  defp result_owner(s) do
    case Run.status(s.opts.run_owner, s.opts.run_id) do
      {:ok, owner} when is_map(owner) -> {:ok, owner}
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :unavailable}
  end

  defp cold_result_owner(store, stream, run_id) do
    fold = Run.fold()
    run_limits = Run.limits()

    with :ok <- ensure_journal_vocabulary(),
         {:ok, model, head} <-
           read_run_stream(store, stream, 1, nil, fold, run_limits, fold.initial) do
      if head.revision == 0 do
        {:error, :not_found}
      else
        case Map.fetch(model.runs, run_id) do
          {:ok, run} -> {:ok, Map.put(run, :revision, head.revision)}
          :error -> {:error, :not_found}
        end
      end
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
    _, _ -> {:error, :unavailable}
  end

  # Cold reads may execute in a fresh BEAM VM that has never started a RunEngine
  # writer, so load the journal vocabulary modules before any `:safe` ETF decode.
  defp ensure_journal_vocabulary do
    modules = [
      Aggregation,
      Authorization,
      BotRunLifecycle,
      Budget,
      PatternStep,
      RunResource,
      Elzoo.Approval,
      Elzoo.Lease,
      Run
    ]

    if Enum.all?(modules, &match?({:module, _}, Code.ensure_loaded(&1))),
      do: :ok,
      else: {:error, :unavailable}
  end

  defp read_run_stream(store, stream, from, first_head, fold, run_limits, model) do
    case Elzoo.DurableLog.read(store, stream, from, 1_000) do
      {:ok, rows, head} when is_list(rows) and is_map(head) ->
        with :ok <- valid_run_head(head),
             :ok <- stable_run_head(first_head, head) do
          first = first_head || head

          cond do
            from > first.revision ->
              if rows == [],
                do: {:ok, model, first},
                else: {:error, :unavailable}

            rows == [] ->
              {:error, :unavailable}

            true ->
              case fold_run_page(rows, stream, from, first.revision, fold, run_limits, model) do
                {:ok, next_from, next_model} when next_from > first.revision ->
                  with {:ok, [], current} <- Elzoo.DurableLog.read(store, stream, next_from, 1),
                       :ok <- valid_run_head(current),
                       :ok <- stable_run_head(first, current) do
                    {:ok, next_model, first}
                  else
                    _ -> {:error, :unavailable}
                  end

                {:ok, next_from, next_model} ->
                  read_run_stream(store, stream, next_from, first, fold, run_limits, next_model)

                {:error, _} = error ->
                  error
              end
          end
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp fold_run_page(rows, stream, from, max_revision, fold, run_limits, model) do
    Enum.reduce_while(rows, {:ok, from, model}, fn row, {:ok, seq, acc} ->
      if Map.get(row, :stream) == stream and Map.get(row, :sequence) == seq and
           seq <= max_revision and
           Elzoo.DurableLog.validate_row(row, fold, run_limits) == :ok do
        next_acc =
          case Map.get(fold.kinds, row.kind) do
            :state_bearing -> fold.reduce.(acc, row.kind, row.schema_version, row.payload)
            _ -> acc
          end

        {:cont, {:ok, seq + 1, next_acc}}
      else
        {:halt, {:error, :unavailable}}
      end
    end)
  rescue
    _ -> {:error, :unavailable}
  end

  defp valid_run_head(head) do
    cond do
      not is_integer(Map.get(head, :revision)) or head.revision < 0 -> {:error, :unavailable}
      Map.get(head, :low_water) != 0 -> {:error, :unavailable}
      not valid_run_capability?(head) -> {:error, :unavailable}
      not is_nil(Map.get(head, :staged_tail)) -> {:error, :unavailable}
      true -> :ok
    end
  end

  defp valid_run_capability?(head) do
    get_in(head, [:capabilities, :append_visibility]) in [:atomic, :staged_uncommitted_tail]
  end

  defp stable_run_head(nil, _), do: :ok

  defp stable_run_head(first, current) do
    keys = [:revision, :low_water, :capabilities, :staged_tail]
    if Map.take(first, keys) == Map.take(current, keys), do: :ok, else: {:error, :unavailable}
  end

  defp completed_result(s, owner, limits) do
    reader = s.opts.result_reader
    evidence = Map.get(s.opts, :evidence)

    with true <- valid_completion_owner?(owner, s.opts.run_id, evidence),
         {:ok, selected} <-
           ResultReader.read(
             s.opts.store,
             s.opts.identity,
             reader.evidence_store,
             evidence.stream,
             owner,
             reader.retention_count,
             limits,
             s.opts.bindings,
             reader_config(s),
             {Elzoo.RunEngine.Transition, :step, empty_state(protocol_version(s))},
             Map.get(s, :verified_prefix)
           ),
         {:ok, current} <- result_owner(s),
         true <- owner_snapshot(owner) == owner_snapshot(current) do
      {:ok,
       %{
         run_id: owner.id,
         attempt_id: owner.current_attempt,
         operation_id: owner.operation_id,
         action_id: selected.action_id,
         schema_id: selected.schema_id,
         schema_version: selected.schema_version,
         payload: selected.payload,
         evidence_ref: owner.evidence_ref
       }}
    else
      false -> {:error, :completion_mismatch}
      {:error, _} = error -> error
    end
  end

  # An owner `:failed` is read from the history, never from its reason: this Run's
  # journaled root failure gives `{:failed, record}`, a verified history without one
  # gives `{:terminal, :failed}`, and a history that cannot show which gives an error.
  defp failed_result(s, owner, limits) do
    reader = s.opts.result_reader
    evidence = Map.get(s.opts, :evidence)

    with true <- valid_event_wait_owner?(owner, s.opts.run_id),
         {:ok, selected} <-
           ResultReader.read_failed(
             s.opts.store,
             s.opts.identity,
             reader.evidence_store,
             is_map(evidence) && Map.get(evidence, :stream),
             owner,
             valid_completion_owner?(owner, s.opts.run_id, evidence),
             reader.retention_count,
             limits,
             s.opts.bindings,
             reader_config(s),
             {Elzoo.RunEngine.Transition, :step, empty_state(protocol_version(s))},
             Map.get(s, :verified_prefix)
           ),
         {:ok, current} <- result_owner(s),
         true <- owner_snapshot(owner) == owner_snapshot(current) do
      case selected do
        :plain ->
          {:terminal, :failed}

        failure ->
          {:failed,
           %{
             run_id: owner.id,
             attempt_id: owner.current_attempt,
             operation_id: owner.operation_id,
             action_id: failure.action_id,
             schema_id: failure.schema_id,
             schema_version: failure.schema_version,
             payload: failure.payload,
             evidence_ref: owner.evidence_ref
           }}
      end
    else
      false -> {:error, :completion_mismatch}
      {:error, _} = error -> error
    end
  end

  defp valid_completion_owner?(owner, run_id, evidence) when is_map(evidence) do
    ref = Map.get(owner, :evidence_ref)

    is_binary(owner.id) and owner.id == run_id and text?(owner.operation_id, 200) and
      text?(owner.current_attempt, 200) and is_integer(owner.revision) and owner.revision > 0 and
      is_integer(owner.completion_revision) and owner.completion_revision > 0 and
      owner.completion_revision <= owner.revision and
      is_binary(evidence.stream) and is_map(ref) and not is_struct(ref) and map_size(ref) == 2 and
      Map.keys(ref) |> Enum.sort() == [:sequence, :stream] and
      ref.stream == evidence.stream and is_integer(ref.sequence) and ref.sequence > 0
  end

  defp valid_completion_owner?(_, _, _), do: false

  # The Run's own facts that the readers use. Not `:revision`: it is the revision of the
  # owner's whole stream, which a command of another Run of a shared owner moves too.
  defp owner_snapshot(owner) do
    Map.take(owner, [
      :id,
      :outcome,
      :operation_id,
      :current_attempt,
      :completion_revision,
      :evidence_ref
    ])
  end
end
