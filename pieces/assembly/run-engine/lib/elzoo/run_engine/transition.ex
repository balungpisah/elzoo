# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunEngine.Transition do
  @moduledoc false
  import Elzoo.RunEngine.Capacity
  alias Elzoo.{Aggregation, BotRunLifecycle, Budget, PatternStep}
  alias Elzoo.RunApprovalRelease, as: Run

  @request_bytes 4_456_448
  @empty %{version: 1, control: nil, slots: %{}, requests: %{}}
  @empty_v2 %{version: 2, control: nil, slots: %{}, requests: %{}}
  @refusal_schema "elzoo.run-engine.refusal"

  # The host's DynamicUnits unit_options uses {__MODULE__, :step, the literal
  # empty state above}. Configuration is itself recorded, never a process lookup
  # from inside the transition. Only MFAs and plain declarations survive replay.
  def step(@empty, %{version: 1, kind: :configure, control: control}),
    do: configure(@empty, control)

  def step(@empty_v2, %{version: 2, kind: :configure, control: control}),
    do: configure(@empty_v2, control)

  def step(%{version: version, control: control} = state, %{version: version} = record)
      when version in [1, 2] and is_map(control),
      do: step_record(state, record)

  defp configure(empty, control) do
    next = %{empty | control: control}
    true = fits?(next)
    {:Transition, next, :none}
  end

  defp step_record(state, record) do
    {next, output} = transition(state, record)

    next = mark_stop(state, finalize_step_state(next))
    true = fits?(next)
    {:Transition, next, output}
  end

  def finalize_step_state(next) do
    slots =
      Map.new(next.slots, fn {key, slot} ->
        discard =
          next.control.generation_closed or next.control.lifecycle.phase == :terminal or
            slot.attempt_id != next.control.attempt_id or
            next.control.callables[slot.callable].closed

        {key, if(discard, do: Map.delete(slot, :pending_input), else: slot)}
      end)

    next = %{next | slots: slots}

    # A kept finish is dropped once its parent action is settled: the parent
    # outcome carries it, and kept payloads must not accumulate in control.
    callables =
      Map.new(next.control.callables, fn {id, node} ->
        if node[:finish] && next.slots[node.parent].phase == :settled,
          do: {id, Map.delete(node, :finish)},
          else: {id, node}
      end)

    next = put_in(next.control.callables, callables)

    requests =
      Map.reject(next.requests, fn {ordinal, _} ->
        next.slots
        |> Enum.filter(fn {{request, _}, _} -> request == ordinal end)
        |> Enum.all?(fn {_, slot} -> slot.phase in [:running, :waiting, :settled, :reconcile] end)
      end)

    next = %{next | requests: requests}
    next
  end

  def lifecycle_step(state, input, context) do
    lifecycle_decide(lifecycle(state, nil), input, context, state.version)
  end

  # The protocol step, with `call` in place of the pattern call (invoke/3): the projection
  # of actual_admits?/2 gives one that records only the invocation entry.
  defp protocol_step(state, record, call) do
    input = record.input

    case protocol_transition(state, record) do
      {:done, result} ->
        result

      {:continue, state, accepted, callable} ->
        if accepted and not state.control.generation_closed and
             is_nil(state.control.stop_pending) and state.control.lifecycle.phase != :paused and
             not state.control.callables[callable].closed do
          if input["kind"] in ["action_outcome", "person_answer"] or
               admits?(
                 put_in(state.control.invocations[record.id], digest({input, record.correlation}))
               ) do
            call.(state, record, callable)
          else
            {classify(state, :record_size), :none}
          end
        else
          if accepted and state.control.lifecycle.phase == :paused and
               not state.control.generation_closed and is_nil(state.control.stop_pending) and
               not state.control.callables[callable].closed and
               record.correlation[:occurrence] != nil do
            key = record.correlation.occurrence

            if state.version == 2 do
              case paused_pending_input(state, record) do
                {:ok, next} ->
                  if admits?(next),
                    do: {next, :none},
                    else: {classify(state, :record_size), :none}

                {:error, _} ->
                  {classify(state, :record_size), :none}
              end
            else
              order =
                Enum.reduce(state.slots, 0, fn {_, slot}, n ->
                  max(n, (slot[:pending_input] || %{order: 0}).order)
                end)

              pending = %{order: order + 1, record: %{record | input: Jason.encode!(record.input)}}
              {put_in(state.slots[key][:pending_input], pending), :none}
            end
          else
            {state, :none}
          end
        end
    end
  end

  def lifecycle_decide(life, input, context, 1), do: BotRunLifecycle.step(life, input, context)
  def lifecycle_decide(life, input, context, 2), do: BotRunLifecycle.step(life, input, context, 2)

  defp transition(state, %{kind: :protocol} = record),
    do: protocol_step(state, record, &invoke/3)

  defp transition(state, %{kind: :nested_actual, occurrence: key, actual: actual, at_ms: at}) do
    slot = state.slots[key]

    if slot.phase == :settled and is_nil(slot[:actual]) do
      state = settle_budget(state, key, actual, at)
      {put_in(state.slots[key][:actual], actual), :none}
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :resume_input, occurrence: key}) do
    slot = state.slots[key]

    if not is_nil(slot[:pending_input]) and
         state.control.lifecycle.phase not in [:paused, :terminal] and
         not state.control.generation_closed and is_nil(state.control.stop_pending) and
         not state.control.callables[slot.callable].closed do
      record = slot.pending_input.record
      state = state |> update_in([:slots, key], &Map.delete(&1, :pending_input)) |> resume_phase()
      invoke(state, %{record | input: Jason.decode!(record.input)}, slot.callable)
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :configure, control: control}) do
    true = state.control.lifecycle.phase == :terminal and active_count(state) == 0
    true = state.control.run_id != control.run_id
    {%{empty_state(state.version) | control: %{control | lifetime: state.control.lifetime}}, :none}
  end

  defp transition(state, %{kind: :precheck, occurrence: key, reason: reason}) do
    if state.slots[key].phase == :checking,
      do: {deny(state, key, reason), :none},
      else: {state, :none}
  end

  defp transition(state, %{kind: :gate, request: request, entries: entries} = record) do
    true = length(entries) <= 64

    next =
      Enum.reduce(entries, state, fn entry, acc ->
        key = {request, entry.index}
        slot = Map.fetch!(acc.slots, key)

        true =
          entry.gate_id == acc.control.gate.id and entry.gate_version == acc.control.gate.version

        true = entry.verdict in [:allow, :deny]

        if is_nil(slot.verdict) and slot.phase == :checking do
          slot = %{
            slot
            | verdict: Map.take(entry, [:verdict, :reason, :gate_id, :gate_version]),
              phase: if(entry.verdict == :allow, do: :allowed, else: :refusing)
          }

          put_in(acc.slots[key], slot)
        else
          acc
        end
      end)

    {classify(next, {:gate, record.request}), :none}
  end

  defp transition(state, %{kind: :admission, occurrence: key, facts: facts, at_ms: at}) do
    slot = Map.fetch!(state.slots, key)

    if slot.phase == :allowed do
      true = slot.verdict.verdict == :allow
      c = state.control

      cond do
        c.lifecycle.phase == :paused ->
          {state, :none}

        c.lifecycle.phase == :terminal or c.stop_pending != nil ->
          {deny(state, key, "run_terminal"), :none}

        Run.classify_attempt(c.attempt_id, slot.attempt_id) == :stale ->
          {deny(state, key, "stale_attempt"), :none}

        at >= facts.deadline_ms ->
          {deny(state, key, "expired"), :none}

        not slot_fits?(Map.merge(slot, facts)) ->
          {deny(state, key, "record_size"), :none}

        state.version == 2 and slot.kind == "wait_event" and
          is_integer(Map.get(facts, :estimate)) and Map.get(facts, :estimate) == 0 ->
          admit_zero_estimate_wait(state, key, slot, facts, at)

        true ->
          before_budget = state
          budget_id = slot.callable
          budget = c.budgets[budget_id]

          {:Transition, next_budget, {:some, result}} =
            Budget.step(
              budget.state,
              {at,
               {:reserve,
                %{
                  cap: budget.cap,
                  unit: budget.unit,
                  estimate: facts.estimate,
                  cost_ref: occurrence_id(key),
                  expiry: facts.deadline_ms
                }}}
            )

          state = put_in(state.control.budgets[budget_id].state, next_budget)

          case result do
            {:reserved, reservation} ->
              slot = Map.merge(slot, facts)

              slot =
                if slot[:intent], do: Map.put(slot, :intent_digest, digest(slot.intent)), else: slot

              slot =
                if slot.kind in ["resource_open", "resource_use", "resource_close"],
                  do: Map.put(slot, :admitted_at, at),
                  else: slot

              slot = Map.merge(slot, %{phase: :authorizing, reservation: reservation})
              admitted = put_in(state.slots[key], slot)

              # Admission keeps the room for a stop (admits?/1, ELZ-430): the admitted state,
              # with its Budget reservation and the growth that the action adds later, is
              # admitted only when it leaves the room; otherwise the Budget step is dropped
              # with the refusal. That growth is the wait that the continuation of a model
              # call, a tool call or an ask lists (future_waits/1) and the first finish of a
              # non-root child, which is kept in control until its parent settles and which
              # the admitted state counts as pending (fits?/2); refused, its child callable
              # stays open.
              if admits?(admitted),
                do: {admitted, :none},
                else: {deny(before_budget, key, "record_size"), :none}

            {:rejected, _} ->
              {deny(state, key, "out_of_budget"), :none}
          end
      end
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :authorization, occurrence: key, decision: decision, at_ms: at}) do
    slot = Map.fetch!(state.slots, key)

    if slot.phase == :authorizing do
      case decision do
        %{verdict: verdict} when verdict in [:allow, :ask] ->
          phase = if verdict == :ask, do: :approval, else: :ready
          {put_in(state.slots[key], Map.merge(slot, %{decision: decision, phase: phase})), :none}

        _ ->
          {release_and_deny(state, key, at, "authority"), :none}
      end
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :continuation, occurrence: key, phase: phase, facts: facts}) do
    slot = Map.fetch!(state.slots, key)

    if slot.phase in [:approval, :ready, :opening, :running, :reconcile] do
      {finish, facts} = Map.pop(facts, :finish)
      state = put_in(state.slots[key], Map.merge(slot, Map.put(facts, :phase, phase)))

      state =
        if facts[:finish_callable],
          do:
            update_in(
              state.control.callables[facts.finish_callable],
              &(&1 |> Map.put(:closed, true) |> Map.delete(:state))
            ),
          else: state

      # Only the first admitted finish of a child is kept.
      state =
        if finish && is_nil(state.control.callables[facts.finish_callable][:finish]),
          do: put_in(state.control.callables[facts.finish_callable][:finish], finish),
          else: state

      wait = slot_wait(slot)

      state =
        if wait && phase in [:running, :waiting],
          do: put_in(state.control.lifecycle.waits[slot.action_id], wait),
          else: state

      state =
        if phase in [:running, :waiting] and state.control.lifecycle.phase == :active,
          do: put_in(state.control.lifecycle.phase, :waiting),
          else: state

      {state, :none}
    else
      {state, :none}
    end
  end

  defp transition(received, %{kind: :nested, occurrence: key, facts: facts, at_ms: at} = record) do
    state = received
    slot = Map.fetch!(state.slots, key)

    if slot.phase == :ready and permitted?(state, slot, at) do
      case Budget.initial(facts.budget_id, facts.incarnation, slot.estimate, slot.unit) do
        {:ok, budget} ->
          callable = occurrence_id(key)

          child = %{
            mfa: facts.mfa,
            state: facts.initial_state,
            closed: false,
            parent: key,
            authority: slot.decision.permitted,
            depth: state.control.callables[slot.callable].depth + 1,
            state_bytes: Map.get(facts, :state_bytes, 65_536)
          }

          state = put_in(state.control.callables[callable], child)

          state =
            put_in(state.control.budgets[callable], %{
              state: budget,
              cap: slot.estimate,
              unit: slot.unit
            })

          state = put_in(state.slots[key].phase, :running)

          input = %{
            "type" => "input",
            "version" => state.version,
            "kind" => "start",
            "at_ms" => at,
            "schema_id" => facts.schema_id,
            "schema_version" => facts.schema_version,
            "payload" => facts.payload
          }

          {next, output} =
            invoke(
              state,
              Map.merge(record, %{
                input: input,
                correlation: %{occurrence: key}
              }),
              callable
            )

          # The nested start is admitted from `received`, where no stop is pending (permitted?/3),
          # so with the room for a stop also when the child's first request asks for one (a
          # request past the cap): the room holds that stop's mark, which the step then writes,
          # so the stop that this step sets first stays marked as this Attempt's (ELZ-430).
          if admits?(received, next),
            do: {next, output},
            else: {release_and_deny(received, key, at, "record_size"), :none}

        _ ->
          {release_and_deny(received, key, at, "nested_input"), :none}
      end
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :run_view, view: view}) do
    c = state.control
    true = c.run_id == view.id

    state =
      if view.current_attempt != c.attempt_id do
        state
        |> close_local(view.at_ms)
        |> close_attempt(view.current_attempt, view.at_ms)
        |> drop_at_change(view.current_attempt)
      else
        state
      end

    state = put_in(state.control.attempt_id, view.current_attempt)
    state = put_in(state.control.run_revision, view.revision)
    state = put_in(state.control.operation_id, view.operation_id)

    state =
      if view.current_attempt != c.attempt_id do
        state
        |> put_in([:control, :lifecycle, :waits], %{})
        |> put_in([:control, :lifecycle, :phase], :active)
      else
        state
      end

    state =
      if view.outcome do
        state
        |> put_in([:control, :lifecycle, :phase], :terminal)
        |> put_in([:control, :lifecycle, :outcome], view.outcome)
        |> put_in([:control, :stop_pending], nil)
        |> close_run(view.at_ms)
      else
        state
      end

    {state, :none}
  end

  defp transition(before, %{kind: :lifecycle, command: command, context: context} = record) do
    id = Map.get(record, :id)
    seen_ids = Map.get(before.control, :lifecycle_ids, %{})

    if is_binary(id) and Map.has_key?(seen_ids, id) do
      {classify(before, :unchanged), :none}
    else
      case lifecycle_step(
             before,
             command,
             life_context(before, context, before.control.attempt_id, false, command.at_ms)
           ) do
        {:ok, life, decision} ->
          state = install_lifecycle(before, life, decision)
          state = restore_waiting(state)

          state =
            if is_binary(id) do
              next_ids = Map.put(seen_ids, id, true)
              candidate = put_in(state.control[:lifecycle_ids], next_ids)
              if admits?(before, classify(candidate, decision)), do: candidate, else: state
            else
              state
            end

          {classify(state, decision), :none}

        _ ->
          {classify(before, :unchanged), :none}
      end
    end
  end

  # A root finish that names no action (its payload has `"action_id": null`, no
  # `action_id` key, or is not an object) ends the Run :failed: its own schema and
  # payload settle the finish slot, and that payload is the failure record.
  defp transition(state, %{kind: :finish, occurrence: key, source: nil, at_ms: at}) do
    slot = state.slots[key]

    if slot.phase == :ready and permitted?(state, slot, at) do
      true = slot.kind == "finish" and slot.callable == "root"
      true = is_nil(named_source(slot.action))
      input = internal_input(state, key, slot, "completed", nil, kept_finish(slot.action), at)
      state = settle_finish(state, key, slot, input, at)
      state = put_in(state.control.completion, key)
      state = put_in(state.control.generation_closed, true)
      {put_in(state.control.stop_pending, :failed), :none}
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :finish, occurrence: key, source: source, at_ms: at}) do
    slot = state.slots[key]

    if slot.phase == :ready and permitted?(state, slot, at) do
      true = state.slots[source].outcome == "completed"
      true = state.slots[source].attempt_id == slot.attempt_id

      input =
        outcome(
          state.version,
          slot.action_id,
          "completed",
          @refusal_schema,
          refusal(state, key, "finished"),
          at
        )

      state = settle_finish(state, key, slot, input, at)
      state = put_in(state.control.completion, source)
      state = put_in(state.control.generation_closed, true)
      {put_in(state.control.stop_pending, :completed), :none}
    else
      {state, :none}
    end
  end

  defp transition(state, %{kind: :event_activation} = record) do
    case project_event_activation(state, record) do
      {:ok, projected} ->
        true = fits?(projected)
        {restore_waiting(projected), :none}

      :invalid ->
        {classify(state, :incompatible), :none}
    end
  end

  defp transition(state, %{
         kind: :resource_cursor,
         resource: resource,
         sequence: sequence,
         budget_owner: budget_owner,
         budget_command: command,
         at_ms: at
       }) do
    if sequence > Map.get(state.control.cursors, resource, 0) do
      state =
        if command do
          budget = state.control.budgets[budget_owner]
          {:Transition, next, {:some, result}} = Budget.step(budget.state, {at, command})
          true = elem(result, 0) in [:settled, :released]
          state = put_in(state.control.budgets[budget_owner].state, next)
          {kind, fields} = command

          key =
            Enum.find_value(state.slots, fn {key, slot} ->
              if (slot.callable == budget_owner and slot[:reservation]) &&
                   Map.take(slot.reservation, [:cost_ref, :generation]) ==
                     Map.take(fields, [:cost_ref, :generation]),
                 do: key
            end)

          put_in(state.slots[key][:actual], if(kind == :release, do: 0, else: fields.actual))
        else
          state
        end

      {put_in(state.control.cursors[resource], sequence), :none}
    else
      {state, :none}
    end
  end

  defp admit_zero_estimate_wait(state, key, slot, facts, at) do
    budget_id = slot.callable
    budget = state.control.budgets[budget_id]
    before_budget = state

    case Budget.step(budget.state, {at, :status}) do
      {:Transition, next_budget, {:some, {:status, _status}}} ->
        state = put_in(state.control.budgets[budget_id].state, next_budget)
        slot = Map.merge(slot, facts)

        slot =
          if slot[:intent], do: Map.put(slot, :intent_digest, digest(slot.intent)), else: slot

        slot = Map.merge(slot, %{phase: :authorizing, reservation: nil})
        admitted = put_in(state.slots[key], slot)

        if admits?(admitted),
          do: {admitted, :none},
          else: {deny(before_budget, key, "record_size"), :none}

      _ ->
        {deny(state, key, "out_of_budget"), :none}
    end
  end

  def project_event_activation(state, %{kind: :event_activation} = record) do
    key = record.occurrence
    slot = state.slots[key]

    if valid_activation?(state, record, key, slot) do
      wait = %{
        kind: :outside_event,
        attempt_id: slot.attempt_id,
        one_shot: true,
        source_id: record.source_id,
        correlation_id: record.ticket
      }

      life = lifecycle(state, elem(key, 0))
      life = %{life | waits: Map.put(life.waits, slot.action_id, wait)}
      state = install_lifecycle(state, life, :event_activation)

      slot =
        Map.merge(slot, %{
          phase: :waiting,
          event_source_id: record.source_id,
          event_source_version: record.source_version,
          event_cursor: record.cursor,
          event_ticket: record.ticket,
          activation_id: record.id,
          activation_at_ms: record.at_ms,
          actual: 0
        })

      {:ok, put_in(state.slots[key], slot)}
    else
      :invalid
    end
  end

  def valid_activation?(%{version: 2, control: control} = state, record, key, slot)
      when is_map(control) and is_map(record) and is_map(slot) do
    source = control[:event_source]

    keys = [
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

    is_map(source) and map_size(source) == 2 and Map.keys(record) |> Enum.sort() == Enum.sort(keys) and
      control[:protocol_version] == 2 and record.version == 2 and
      record.kind == :event_activation and record.occurrence == key and
      slot.phase == :ready and slot.attempt_id == record.attempt_id and
      control.attempt_id == record.attempt_id and slot.deadline_ms == record.deadline_ms and
      record.source_id == source.id and record.source_version == source.version and
      slot.kind == "wait_event" and
      is_integer(record.cursor) and record.cursor >= 0 and is_integer(record.at_ms) and
      record.at_ms > 0 and permitted?(state, slot, record.at_ms) and
      record.id ==
        event_activation_id(
          control.run_id,
          record.attempt_id,
          key,
          source.id
        ) and
      record.ticket ==
        event_ticket(
          control.tenant,
          control.principal,
          control.run_id,
          record.attempt_id,
          key,
          source.id
        )
  end

  def valid_activation?(_, _, _, _), do: false

  def protocol_transition(state, record) do
    c = state.control
    input = record.input

    case protocol_guard(state, record) do
      :late ->
        {:done, {classify(state, :late), :none}}

      :duplicate ->
        true = c.invocations[record.id] == digest({input, record.correlation})
        {:done, {classify(state, :duplicate), :none}}

      :continue ->
        state = expire_and_report(state, input["at_ms"], record.context)
        {state, accepted, callable} = protocol(state, record)

        state =
          if state.control.lifecycle.phase == :terminal,
            do: close_run(state, input["at_ms"]),
            else: state

        {:continue, state, accepted, callable}
    end
  end

  # The guards of a protocol record before any rule of its own: an input of another Run or
  # of a stale Attempt is late, and one whose ID has an invocation entry is a duplicate;
  # neither changes a slot, a Budget or the lifecycle.
  defp protocol_guard(state, record) do
    c = state.control

    cond do
      record.run_id != c.run_id or Run.classify_attempt(c.attempt_id, record.attempt_id) == :stale ->
        :late

      Map.has_key?(c.invocations, record.id) ->
        :duplicate

      true ->
        :continue
    end
  end

  defp protocol(state, record) do
    input = record.input
    kind = input["kind"]
    c = state.control
    key = record.correlation[:occurrence]

    cond do
      kind in ["action_outcome", "person_answer", "outside_event"] ->
        settle_protocol(state, record, key)

      kind == "wake" ->
        exhausted = c.count >= c.cap

        with {:ok, checked} <- decode_step(input, state.version),
             {:ok, life, decision} <-
               lifecycle_step(
                 state,
                 checked,
                 life_context(state, record.context, record.attempt_id, exhausted, input["at_ms"])
               ) do
          next = install_lifecycle(state, life, decision)
          # A wake at the request cap closes the generation and stops the charge, unless a
          # stop is pending: then its request loses and leaves no trace, and the pending
          # stop decides the owner's reason and what the end of the Run closes. The count
          # stays as it is. (The fold before ELZ-430 stopped the charge in both cases.)
          charge = exhausted and (is_nil(c.stop_pending) or legacy_fold?(state))
          next = if charge, do: put_in(next.control.generation_closed, true), else: next
          next = if charge, do: put_in(next.control.charge_stopped, true), else: next

          {classify(next, decision),
           decision == :permit_new_work and not exhausted and active_count(next) == 0, "root"}
        else
          _ -> {classify(state, :unchanged), false, "root"}
        end

      kind == "cancel" ->
        with {:ok, checked} <- decode_step(input, state.version),
             {:ok, life, decision} <-
               lifecycle_step(
                 state,
                 checked,
                 life_context(state, record.context, record.attempt_id, false, input["at_ms"])
               ) do
          # A cancel while a stop is pending loses: it records no cancel and closes no local
          # work, so the pending stop decides the owner's reason and what the end of the Run
          # closes. (The fold before ELZ-430 recorded the cancel and closed in both cases.)
          state =
            if is_nil(c.stop_pending) or legacy_fold?(state) do
              state
              |> put_in([:control, :cancelled_attempt], record.attempt_id)
              |> install_lifecycle(life, decision)
              |> close_local(input["at_ms"])
            else
              install_lifecycle(state, life, decision)
            end

          {classify(state, decision), false, "root"}
        else
          _ -> {classify(state, :unchanged), false, "root"}
        end

      kind == "run_ended" ->
        {classify(state, :late), false, "root"}

      kind == "resource_event" ->
        {next, allowed} = local_precedence(state, record, false)
        granted = Map.has_key?(c.cursors, record.correlation[:resource])

        {classify(next, if(granted, do: :resource_event, else: :incompatible)),
         granted and allowed and active_count(next) == 0, "root"}

      true ->
        with {:ok, checked} <- decode_step(input, state.version),
             {:ok, life, decision} <-
               lifecycle_step(
                 state,
                 checked,
                 life_context(state, record.context, record.attempt_id, false, input["at_ms"])
               ) do
          next = install_lifecycle(state, life, decision)

          # With `messages: :while_active` in control, a message reaches the root also
          # while slots are active (or a slot holds a pending input); it settles no slot.
          accepted =
            if kind == "message" and c[:messages] == :while_active,
              do: decision in [:permit_new_work, :remain_waiting],
              else: decision == :permit_new_work and active_count(next) == 0

          {classify(next, decision), accepted, "root"}
        else
          _ -> {classify(state, :unchanged), false, "root"}
        end
    end
  end

  defp settle_protocol(state, record, key) do
    slot = state.slots[key]
    input = record.input
    at = input["at_ms"]
    c = state.control

    cond do
      is_nil(slot) or slot.phase == :settled or slot.attempt_id != record.attempt_id or
        slot.action_id != input["action_id"] or input["outcome"] == "late" ->
        {classify(state, :late), false, "root"}

      input["kind"] == "person_answer" and
          (slot[:person_id] != input["person_id"] or
             record.context[:verified_person] != input["person_id"]) ->
        {classify(state, :incompatible), false, slot.callable}

      input["kind"] == "outside_event" and not valid_event_record?(state, record, key, slot) ->
        {classify(state, :incompatible), false, slot.callable}

      true ->
        case decode_step(input, state.version) do
          {:ok, checked} ->
            settle_protocol_checked(state, c, record, key, slot, input, at, checked)

          _ ->
            {classify(state, :incompatible), false, slot.callable}
        end
    end
  end

  defp settle_protocol_checked(state, c, record, key, slot, input, at, checked) do
    record =
      if input["kind"] == "outside_event" do
        %{record | context: Map.put(record.context, :verified_event, event_verification(input))}
      else
        record
      end

    request = c.trackers[elem(key, 0)]
    # Charge closure changes generation permission, not the original tracker.
    # Deadline/cancel/stale/restart rules still classify the same occurrence.
    retained = retains?(c, slot, at)

    {state, acceptance} =
      cond do
        retained or
          slot.kind in [
            "local_work",
            "nested_callable",
            "finish",
            "resource_open",
            "resource_use",
            "resource_close"
          ] or slot.phase == :refusing or
            (slot.phase == :approval and input["outcome"] == "expired") ->
          {next, allowed} = local_precedence(state, record, retained or slot.phase == :refusing)

          if allowed,
            do: {next, PatternStep.accept(request.tracker, checked)},
            else: {next, {:late, request.tracker}}

        true ->
          life = lifecycle(state, elem(key, 0))

          case lifecycle_decide(
                 life,
                 checked,
                 life_context(state, record.context, record.attempt_id, false, at),
                 state.version
               ) do
            {:ok, life, decision} ->
              next = install_lifecycle(state, life, decision)

              accepted =
                if life.tracker != request.tracker,
                  do: {:applied, life.tracker},
                  else: {:late, request.tracker}

              {next, accepted}

            _ ->
              {state, {:late, request.tracker}}
          end
      end

    case acceptance do
      {:applied, tracker} ->
        actual = if slot.kind == "wait_event", do: 0, else: record.correlation[:actual]

        join_correlation =
          if slot.kind == "wait_event",
            do: %{actual: 0, dispatch: "not_dispatched"},
            else: record.correlation

        state = put_in(state.control.trackers[elem(key, 0)].tracker, tracker)
        state = settle_join(state, key, input, join_correlation)
        state = settle_budget(state, key, actual, at)
        state = remove_slot_wait(state, slot)

        slot = settled_event_slot(slot, input, record, actual)

        state = put_in(state.slots[key], slot)

        state =
          if slot.kind == "nested_callable",
            do: close_child_callables(state, occurrence_id(key)),
            else: state

        state =
          if active_count(state) == 0 and state.control.lifecycle.phase == :waiting,
            do: put_in(state.control.lifecycle.phase, :active),
            else: state

        {state, _} = local_precedence(state, record, retained)
        {classify(restore_waiting(state), :applied), true, slot.callable}

      {:late, _} ->
        {classify(state, :late), false, slot.callable}

      {:refused, _, _} ->
        {classify(state, :incompatible), false, slot.callable}
    end
  end

  # A reused occurrence is refused at admission, before it can install a wait.
  defp remove_slot_wait(state, %{refusal: "reused_identity"}), do: state

  defp remove_slot_wait(state, slot),
    do: update_in(state.control.lifecycle.waits, &Map.delete(&1, slot.action_id))

  defp settled_event_slot(slot, input, record, actual) do
    slot =
      Map.take(slot, [
        :action_id,
        :kind,
        :attempt_id,
        :callable,
        :verdict,
        :reservation,
        :decision,
        :person_id,
        :deadline_ms,
        :resource_name,
        :intent_digest,
        :request_key,
        :event_source_id,
        :event_source_version,
        :event_cursor,
        :event_ticket,
        :activation_id,
        :activation_at_ms,
        :event_receipt
      ])

    slot =
      Map.merge(slot, %{phase: :settled, outcome: input["outcome"] || "completed", actual: actual})

    if record.version == 2 and input["kind"] == "outside_event" do
      Map.put(slot, :event_receipt, %{
        input_id: record.id,
        sequence: record.correlation[:source_sequence]
      })
    else
      slot
    end
  end

  defp valid_event_record?(%{version: 2, control: control}, record, key, slot)
       when is_map(control) and is_map(record) and is_map(slot) do
    input = record.input
    correlation = record.correlation
    wait = control.lifecycle.waits[slot.action_id]
    source = control[:event_source]

    context_keys = [:pause_deadline]

    correlation_keys = [
      :occurrence,
      :actual,
      :source_version,
      :source_sequence,
      :source_head_revision,
      :activation_id,
      :event_digest
    ]

    is_map(source) and is_map(wait) and
      Map.keys(record) |> Enum.sort() == [
        :attempt_id,
        :context,
        :correlation,
        :id,
        :input,
        :kind,
        :run_id,
        :version
      ] and
      Map.keys(correlation) |> Enum.sort() == Enum.sort(correlation_keys) and
      Enum.all?(Map.keys(record.context), &(&1 in context_keys)) and
      record.kind == :protocol and record.version == 2 and record.run_id == control.run_id and
      record.attempt_id == control.attempt_id and record.attempt_id == slot.attempt_id and
      record.correlation.occurrence == key and record.correlation.actual == 0 and
      input["kind"] == "outside_event" and input["action_id"] == slot.action_id and
      slot.kind == "wait_event" and slot.phase == :waiting and
      input["at_ms"] < slot.deadline_ms and input["at_ms"] > 0 and
      input["source_id"] == slot.event_source_id and input["source_id"] == source.id and
      input["correlation_id"] == slot.event_ticket and
      record.correlation.activation_id == slot.activation_id and
      record.correlation.source_version == slot.event_source_version and
      source.version == slot.event_source_version and
      is_integer(record.correlation.source_sequence) and
      record.correlation.source_sequence > slot.event_cursor and
      is_integer(record.correlation.source_head_revision) and
      record.correlation.source_head_revision >= record.correlation.source_sequence and
      record.correlation.source_head_revision >= slot.event_cursor and
      record.correlation.event_digest ==
        event_digest(
          input["event_id"],
          input["source_id"],
          input["correlation_id"],
          record.correlation.source_sequence,
          record.correlation.source_version,
          input["schema_id"],
          input["schema_version"],
          input["payload"]
        ) and
      wait.kind == :outside_event and wait.attempt_id == slot.attempt_id and wait.one_shot == true and
      wait.source_id == slot.event_source_id and wait.correlation_id == slot.event_ticket
  rescue
    _ -> false
  end

  defp valid_event_record?(_, _, _, _), do: false

  defp event_verification(input),
    do: %{
      source_id: input["source_id"],
      correlation_id: input["correlation_id"],
      event_id: input["event_id"]
    }

  defp local_precedence(state, _record, true), do: {state, true}

  defp local_precedence(state, record, false) do
    with {:ok, wake} <-
           decode_step(
             %{
               "type" => "input",
               "version" => state.version,
               "kind" => "wake",
               "at_ms" => record.input["at_ms"]
             },
             state.version
           ),
         {:ok, life, decision} <-
           lifecycle_step(
             state,
             wake,
             life_context(state, record.context, record.attempt_id, false, record.input["at_ms"])
           ) do
      {install_lifecycle(state, life, decision),
       decision not in [:unchanged, :late] and
         (not match?({:request_outcome, _}, decision) or
            decision == {:request_outcome, :out_of_budget})}
    else
      _ -> {state, false}
    end
  end

  # A :resume_input that gives its input (one retained while paused or a held expiry
  # report) and leaves no slot active and no wait listed makes a waiting Run active
  # again before its pattern call, as settle_protocol/3 does before the call of a
  # settling input; this holds for every Run (ELZ-351, ELZ-359). The event-wait reader
  # projects the same step through it.
  defp resume_phase(state) do
    if active_count(state) == 0 and map_size(state.control.lifecycle.waits) == 0 and
         state.control.lifecycle.phase == :waiting,
       do: put_in(state.control.lifecycle.phase, :active),
       else: state
  end

  def restore_waiting(state) do
    if active_count(state) > 0 and state.control.lifecycle.phase == :active,
      do: put_in(state.control.lifecycle.phase, :waiting),
      else: state
  end

  defp close_local(state, at, select \\ fn _ -> true end) do
    Enum.reduce(state.slots, state, fn {key, slot}, acc ->
      if slot.kind == "local_work" and slot.phase == :running and select.(slot) do
        input =
          outcome(
            acc.version,
            slot.action_id,
            "failed",
            @refusal_schema,
            refusal(acc, key, "local_closed"),
            at
          )

        {:ok, checked} = decode_step(input, acc.version)

        {:applied, tracker} =
          PatternStep.accept(acc.control.trackers[elem(key, 0)].tracker, checked)

        acc = put_in(acc.control.trackers[elem(key, 0)].tracker, tracker)
        acc = settle_join(acc, key, input, %{loss: :unavailable})
        acc = remove_slot_wait(acc, slot)

        put_in(
          acc.slots[key],
          Map.merge(
            Map.take(slot, [:action_id, :kind, :attempt_id, :callable, :verdict]),
            %{phase: :settled, outcome: "failed"}
          )
        )
      else
        acc
      end
    end)
  end

  # The end of a Run settles every open slot that the request-cap stop does not
  # retain (in any other ending: all of them), in the same fold step, at the time
  # of the record: the terminal view, and each later protocol input of the
  # current Attempt that is not a duplicate (also one whose own effect is late
  # or incompatible). Running local work is closed by the same selector.
  defp close_run(state, at) do
    select = &(not retains?(state.control, &1, at))

    state
    |> close_local(at, select)
    |> close_open(select, "run_closed", at)
  end

  defp close_attempt(state, current, at),
    do: close_open(state, &(&1.attempt_id != current), "attempt_closed", at)

  # At a change of Attempt the fold drops a pending stop; the fold before ELZ-430 dropped
  # only a root failure, and kept the cancel record.
  defp drop_at_change(state, current) do
    if legacy_fold?(state), do: drop_stale_failure(state), else: drop_stale_stop(state, current)
  end

  defp drop_stale_failure(%{control: %{stop_pending: :failed} = c} = state),
    do:
      put_in(state.control, %{
        c
        | stop_pending: nil,
          completion: nil,
          generation_closed: c.charge_stopped
      })

  defp drop_stale_failure(state), do: state

  # When a nested_callable slot settles, its child callable and every callable
  # below it close in the same fold step, the way close_open/4 closes callables:
  # closed and without state, so the reserve of each state bound leaves the
  # control state. Open slots of the closed callables are not settled here; they
  # settle by their own rules, and child_cost/2 still counts them for the parent
  # Budget. A callable below is one whose parent chain reaches the child
  # callable: each callable's parent is the slot key of the action that spawned
  # it, and that slot's callable is its parent callable.
  defp close_child_callables(state, cid) do
    update_in(state.control.callables, fn callables ->
      Map.new(callables, fn
        {"root", node} ->
          {"root", node}

        {id, node} ->
          if id == cid or descendant?(state, cid, id),
            do: {id, node |> Map.put(:closed, true) |> Map.delete(:state)},
            else: {id, node}
      end)
    end)
  end

  defp descendant?(state, cid, id) do
    with %{parent: parent_key} when is_tuple(parent_key) <- state.control.callables[id],
         %{callable: parent_id} when is_binary(parent_id) <- state.slots[parent_key] do
      parent_id == cid or descendant?(state, cid, parent_id)
    else
      _ -> false
    end
  end

  # One closer for two uses: a change of Attempt settles every open slot of an older
  # Attempt (reason `attempt_closed`), and the end of a Run settles every open slot
  # that is not retained (reason `run_closed`), in the same fold step, at the time of
  # the record. Nothing is read from a clock or a process.
  # A slot that nothing can have left is refused (its reservation is released);
  # a slot that may have been sent gets the outcome unknown and keeps its entry.
  # Callables go deepest first, so a nested parent reads its closed child.
  defp close_open(state, select, reason, at) do
    state =
      update_in(state.control.callables, fn callables ->
        Map.new(callables, fn
          {"root", node} -> {"root", node}
          {id, node} -> {id, node |> Map.put(:closed, true) |> Map.delete(:state)}
        end)
      end)

    state.slots
    |> Enum.filter(fn {_, slot} -> slot.phase != :settled and select.(slot) end)
    |> Enum.sort_by(fn {key, slot} -> {-state.control.callables[slot.callable].depth, key} end)
    |> Enum.reduce(state, fn {key, _}, acc -> close_slot(acc, key, reason, at) end)
  end

  defp close_slot(acc, key, reason, at) do
    slot = acc.slots[key]
    sent? = slot.kind != "wait_event" and may_have_sent?(acc, key, slot)
    parent? = slot.kind == "nested_callable" and sent?
    class = if sent?, do: "unknown", else: "refused"

    input =
      outcome(acc.version, slot.action_id, class, @refusal_schema, refusal(acc, key, reason), at)

    {:ok, checked} = decode_step(input, acc.version)

    case PatternStep.accept(acc.control.trackers[elem(key, 0)].tracker, checked) do
      {:applied, tracker} ->
        correlation =
          cond do
            parent? -> %{dispatch: "dispatched"}
            sent? -> %{dispatch: "unknown"}
            true -> %{}
          end

        acc = put_in(acc.control.trackers[elem(key, 0)].tracker, tracker)
        acc = settle_join(acc, key, input, correlation)

        {acc, actual} =
          cond do
            not sent? -> {settle_budget(acc, key, 0, at), 0}
            parent? -> closed_parent_actual(acc, key, at)
            true -> {acc, nil}
          end

        acc = remove_slot_wait(acc, slot)

        kept =
          Map.take(slot, [
            :action_id,
            :kind,
            :attempt_id,
            :callable,
            :verdict,
            :reservation,
            :decision,
            :person_id,
            :deadline_ms,
            :resource_name,
            :intent_digest,
            :request_key,
            :event_source_id,
            :event_source_version,
            :event_cursor,
            :event_ticket,
            :activation_id,
            :activation_at_ms,
            :event_receipt
          ])

        closed = %{phase: :settled, outcome: class, actual: actual}

        closed =
          if slot.kind == "wait_event", do: Map.put(closed, :close_reason, reason), else: closed

        put_in(acc.slots[key], Map.merge(kept, closed))

      _ ->
        # The tracker settled this action before (a slot that `deny` turned back
        # to refusing): its first settlement stands.
        put_in(acc.slots[key].phase, :settled)
    end
  end

  # The committed amount of the closed child when every child cost is known.
  defp closed_parent_actual(acc, key, at) do
    id = occurrence_id(key)

    case child_cost(acc, id) do
      :known ->
        {:Transition, _, {:some, {:status, status}}} =
          Budget.step(acc.control.budgets[id].state, {at, :status})

        {settle_budget(acc, key, status.committed, at), status.committed}

      _ ->
        {acc, nil}
    end
  end

  defp may_have_sent?(state, key, %{kind: kind, phase: phase} = slot) do
    cond do
      kind in ["model_call", "tool_call"] and phase == :approval ->
        slot[:request_key] != nil

      kind in ["resource_open", "resource_use", "resource_close"] ->
        phase in [:ready, :running, :reconcile]

      kind in ["model_call", "tool_call"] ->
        phase in [:running, :reconcile]

      kind == "ask_person" ->
        phase == :waiting

      kind == "nested_callable" ->
        phase == :running or
          (phase == :refusing and state.control.callables[occurrence_id(key)] != nil)

      true ->
        false
    end
  end

  defp invoke(state, record, callable) do
    c = state.control
    node = Map.fetch!(c.callables, callable)
    {module, function} = node.mfa
    bound = Map.get(node, :state_bytes, 65_536)

    with {:ok, _} <- decode_step(record.input, state.version),
         {:ok, {:Transition, next_pattern, output}} <-
           safe_invoke(module, function, node.state, record.input),
         true <- output == :none or match?({:some, _}, output) do
      hash = digest({record.input, record.correlation})
      state = put_in(state.control.invocations[record.id], hash)

      case output do
        :none ->
          if bytes(next_pattern) <= bound and plain?(next_pattern),
            do: {put_in(state.control.callables[callable].state, next_pattern), :none},
            else: {classify(state, :invalid_pattern_state), :none}

        {:some, value} ->
          ordinal = c.count + 1
          state = put_in(state.control.count, ordinal)

          receipt = %{
            ordinal: ordinal,
            input_id: record.id,
            digest: hash,
            callable: callable,
            disposition: if(ordinal > c.cap, do: :over_cap, else: :within_cap_invalid)
          }

          state = put_in(state.control.receipts[ordinal], receipt)
          true = bytes(receipt) <= 1_024

          cond do
            ordinal > c.cap ->
              state =
                if bytes(next_pattern) <= bound and plain?(next_pattern),
                  do: put_in(state.control.callables[callable].state, next_pattern),
                  else: state

              state = close_over_cap_generation(state, record.context, record.input["at_ms"])

              # A settled parent keeps its first settlement (first settlement wins).
              state =
                if node.parent && state.slots[node.parent].phase != :settled do
                  deny(state, node.parent, "out_of_budget")
                else
                  state
                end

              {classify(state, :over_cap), :none}

            bytes(next_pattern) > bound or not plain?(next_pattern) ->
              {classify(state, :invalid_pattern_state), :none}

            true ->
              state = put_in(state.control.callables[callable].state, next_pattern)
              admit_request(state, value, ordinal, callable, record.input["at_ms"])
          end
      end
    else
      _ -> {classify(state, :invalid_pattern_return), :none}
    end
  end

  defp safe_invoke(module, function, pattern_state, input) do
    {:ok, apply(module, function, [pattern_state, input])}
  catch
    _, _ -> :error
  end

  defp admit_request(state, value, ordinal, callable, at) do
    with {:ok, checked, %{"type" => "request", "actions" => actions}} <-
           decode_request(value, state.version),
         {:ok, json} <- Jason.encode(value),
         true <- active_count(state) + length(actions) <= 64,
         true <- state.control.lifetime + length(actions) <= 256,
         true <- Enum.all?(actions, &action_ids?/1),
         true <- bytes(Map.put(state.requests, ordinal, json)) <= @request_bytes,
         {:ok, join} <-
           Aggregation.new(Enum.map(actions, & &1["id"]),
             branch_key: {:field, ["correlation_id"]},
             max_branches: 64,
             max_result_bytes: 262_144,
             deadline_unix_ms: :unbounded,
             now: fn -> at end
           ) do
      request = %{
        tracker: PatternStep.open(checked),
        join: Map.delete(join, :now),
        callable: callable
      }

      candidate = put_in(state.control.trackers[ordinal], request)
      candidate = put_in(candidate.requests[ordinal], json)
      candidate = update_in(candidate.control.lifetime, &(&1 + length(actions)))

      candidate =
        actions
        |> Enum.with_index()
        |> Enum.reduce(candidate, fn {action, index}, acc ->
          reused = Map.has_key?(acc.control.used_ids, action["id"])

          slot = %{
            action_id: action["id"],
            kind: action["kind"],
            attempt_id: acc.control.attempt_id,
            callable: callable,
            verdict: nil,
            phase: if(reused, do: :refusing, else: :checking),
            refusal: if(reused, do: "reused_identity", else: nil)
          }

          acc = put_in(acc.slots[{ordinal, index}], slot)
          put_in(acc.control.used_ids[action["id"]], true)
        end)

      if admits?(candidate) do
        candidate = put_in(candidate.control.receipts[ordinal].disposition, :within_cap_valid)
        {classify(candidate, {:request, ordinal}), {:some, {:request, ordinal}}}
      else
        {classify(state, :record_size), :none}
      end
    else
      _ -> {classify(state, :invalid_request), :none}
    end
  end

  defp settle_budget(state, key, actual, at) when is_integer(actual) and actual >= 0 do
    slot = state.slots[key]

    if slot[:reservation] do
      budget = state.control.budgets[slot.callable]

      operation =
        if actual == 0,
          do: {:release, Map.take(slot.reservation, [:cost_ref, :generation])},
          else:
            {:settle,
             Map.put(Map.take(slot.reservation, [:cost_ref, :generation]), :actual, actual)}

      {:Transition, next, {:some, _}} = Budget.step(budget.state, {at, operation})
      put_in(state.control.budgets[slot.callable].state, next)
    else
      state
    end
  end

  defp settle_budget(state, _, _, _), do: state

  # A root finish settles `completed` by its own :finish record: the tracker and the
  # join take the outcome, and its Budget entry settles at actual 0.
  defp settle_finish(state, key, slot, input, at) do
    {:ok, checked} = decode_step(input, state.version)
    request = state.control.trackers[elem(key, 0)]
    {:applied, tracker} = PatternStep.accept(request.tracker, checked)
    state = put_in(state.control.trackers[elem(key, 0)].tracker, tracker)
    state = settle_join(state, key, input, %{}) |> settle_budget(key, 0, at)

    put_in(state.slots[key], %{
      action_id: slot.action_id,
      kind: slot.kind,
      callable: slot.callable,
      attempt_id: slot.attempt_id,
      phase: :settled,
      outcome: "completed",
      verdict: slot.verdict
    })
  end

  defp expire_waits(state, at, context) do
    wait_context = if is_map(context), do: Map.take(context, [:pause_deadline]), else: %{}

    Enum.reduce(state.slots, state, fn {key, slot}, acc ->
      if slot.kind in [
           "ask_person",
           "local_work",
           "model_call",
           "tool_call",
           "nested_callable",
           "wait_event"
         ] and
           slot.phase in [:waiting, :running, :approval] and at >= slot.deadline_ms do
        record = %{
          version: acc.version,
          kind: :protocol,
          id: "expire:" <> occurrence_id(key),
          run_id: acc.control.run_id,
          attempt_id: slot.attempt_id,
          input:
            outcome(
              acc.version,
              slot.action_id,
              "expired",
              @refusal_schema,
              refusal(acc, key, "expired"),
              at
            ),
          correlation: %{occurrence: key, loss: :timed_out},
          context: wait_context
        }

        {acc, _, _} = settle_protocol(acc, record, key)
        acc
      else
        acc
      end
    end)
  end

  # The expiry pass and, with `expiry_reports: :owner` in control, its reports
  # (ELZ-351): after the whole pass, each slot that it settled and whose callable is
  # still open holds the expiry input as its pending_input, in ascending occurrence
  # order, under the ID of the :resume_input record that will give it, when the state
  # with it placed still fits; otherwise the slot settles as without the option. A
  # report carries the pause deadline of the expiring input, so that a first excess
  # under budget_rule :pause can enter the pause; under :pause an input whose pause
  # deadline is not after its time holds no report. Without the option this is
  # expire_waits/3 alone.
  defp expire_and_report(state, at, context) do
    expired = expire_waits(state, at, context)

    if state.control[:expiry_reports] == :owner and
         (state.control.budget_rule == :finish or
            (is_integer(context[:pause_deadline]) and context.pause_deadline > at)) do
      state.slots
      |> Enum.filter(fn {key, slot} ->
        slot.phase != :settled and expired.slots[key].phase == :settled
      end)
      |> Enum.sort()
      |> Enum.reduce(expired, fn {key, slot}, acc ->
        if acc.control.callables[slot.callable].closed do
          acc
        else
          order =
            Enum.reduce(acc.slots, 0, fn {_, s}, n ->
              max(n, (s[:pending_input] || %{order: 0}).order)
            end)

          record = %{
            version: acc.version,
            kind: :protocol,
            id: stable_id("resume:", {acc.control.run_id, key}),
            run_id: acc.control.run_id,
            attempt_id: slot.attempt_id,
            input:
              Jason.encode!(
                outcome(
                  acc.version,
                  slot.action_id,
                  "expired",
                  @refusal_schema,
                  refusal(acc, key, "expired"),
                  at
                )
              ),
            correlation: %{occurrence: key, loss: :timed_out},
            context: Map.take(context, [:pause_deadline])
          }

          candidate = put_in(acc.slots[key][:pending_input], %{order: order + 1, record: record})
          if admits?(candidate), do: candidate, else: acc
        end
      end)
    else
      expired
    end
  end

  # Whether the own effect of protocol `record` settles slot `key` of `state`: the record
  # passes the guards of protocol_transition/2 (protocol_guard/2: not another Run's, not
  # a stale Attempt's, not a duplicate), the slot is still open after the expiry pass of
  # the same fold step, and settled after the record's own protocol rule, before the end
  # of a Run closes what is left. The steps of protocol_transition/2, pure; the transcript
  # reader asks it so that it reads no reason from an outcome that came too late to apply.
  @doc false
  def own_settlement?(state, record, key) do
    if protocol_guard(state, record) == :continue do
      expired = expire_and_report(state, record.input["at_ms"], record.context)

      if expired.slots[key].phase == :settled do
        false
      else
        {next, _accepted, _callable} = protocol(expired, record)
        next.slots[key].phase == :settled
      end
    else
      false
    end
  end

  def lifecycle(state, ordinal) do
    life = state.control.lifecycle

    tracker =
      if ordinal,
        do: state.control.trackers[ordinal].tracker,
        else: tracker(state.version, %{})

    %{life | tracker: tracker}
  end

  def tracker(1, state), do: {:PatternStepTracker, state}
  def tracker(2, state), do: {:PatternStepTrackerV2, state}

  def life_context(state, context, origin, exhausted, at) do
    budget = state.control.budgets["root"]
    {:Transition, _, {:some, {:status, status}}} = Budget.step(budget.state, {at, :status})

    Map.merge(context, %{
      current_attempt: state.control.attempt_id,
      originating_attempt: origin,
      budget_exhausted: exhausted or status.committed >= status.cap,
      budget_rule: state.control.budget_rule
    })
  end

  # The first pending stop wins: a lifecycle stop asked for while a stop is pending (the
  # Run deadline, a cancel or a Budget stop, also in the step of a loss that recovery
  # records past the deadline) does not replace it, as the input gate already refuses new
  # work while one is pending. The pending stop stays the one that finish_run/3 completes.
  # (The fold before ELZ-430 replaced any pending stop but a root failure.)
  defp install_lifecycle(state, life, decision) do
    state = put_in(state.control.lifecycle, %{life | tracker: tracker(state.version, %{})})
    stop = state.control.stop_pending

    case decision do
      {:request_outcome, outcome}
      when is_nil(stop) or (stop != :failed and is_map_key(state, :legacy_fold)) ->
        put_in(state.control.stop_pending, outcome)

      _ ->
        state
    end
  end

  defp deny(state, key, reason) do
    update_in(state.slots[key], &Map.merge(&1, %{phase: :refusing, refusal: reason}))
  end

  defp release_and_deny(state, key, at, reason),
    do: state |> settle_budget(key, 0, at) |> deny(key, reason)

  @doc false
  # Whether the :resource_cursor `record` may be committed on `state` (ELZ-430): its whole
  # step is projected, the cursor with the Budget settlement and the slot actual that its
  # entry carries, and admitted as other growth is (admits?/2, with the growth of the
  # charges that follow it, deferred_growth/1). A cursor-only advance (no Budget command)
  # that grows neither control nor the slots is always admitted; one with a Budget command
  # is not exempt, since its settlement can change a deferred charge though neither map
  # grows now. One whose projected step fails is not admitted (fail-closed): the entry
  # stays unconsumed, as one refused for room.
  def cursor_admits?(state, record) do
    {next, _} = transition(state, record)
    next = finalize_step_state(next)

    admits?(state, next) or
      (is_nil(record.budget_command) and bytes(next.control) <= bytes(state.control) and
         bytes(next.slots) <= bytes(state.slots))
  rescue
    _ -> false
  end

  @doc false
  # Whether the protocol `record`, an input that settles its own open slot, may be written
  # on `state` (ELZ-430), by the retained-input rule (settlement_admits?/3) with its actual
  # counted: a verified answer's, a model or tool call's, a local work's estimate, known
  # only when the input comes.
  def actual_admits?(state, record), do: settlement_admits?(state, record, true)

  # The retained-input rule (ELZ-430), for every protocol record that can settle an open
  # slot, before it is written: an input that the engine takes (input/4, its mailbox, a
  # Resource entry) and an outcome that it gives itself (internal_outcome/6, a recovered
  # loss included). The step is projected without its pattern call (with its invocation
  # entry, as the call records it, and no callback) when it can store an actual that
  # admission has not counted (`charged`, a positive actual: stored twice in the action's
  # Budget and once in the slot) or can leave the Run paused (paused before it, or
  # `budget_rule: :pause`, under which the step itself can enter the pause on an exhausted
  # Budget). When the record's own effect settles the slot (own_settlement?/3) and the
  # projected step stores such an actual or leaves the Run paused, the record is admitted
  # only when the step kept every pending input that it must keep for continue (a step
  # that settles the slot but refuses that input for room, `record_size`, is not
  # admitted, so the outcome stays unsettled rather than lost) and the state that it
  # writes is admitted (admits?/2, with the growth of the charges that follow it). An
  # outcome that the engine charges itself at its child's committed amount has that
  # amount counted by admission before (deferred_growth/1), so `charged` is false for it.
  # An input that settles no slot (late, another Run's, a duplicate, an incompatible
  # answer) is not checked here. A projection that fails is not admitted.
  def settlement_admits?(state, %{kind: :protocol, correlation: correlation} = record, charged)
      when is_map(correlation) do
    actual = correlation[:actual]
    key = correlation[:occurrence]
    slot = state.slots[key]
    c = state.control
    spends = charged and is_integer(actual) and actual > 0

    if is_map(slot) and slot.phase != :settled and
         (spends or c.lifecycle.phase == :paused or c.budget_rule == :pause) do
      entry = fn next, record, _callable ->
        {put_in(next.control.invocations[record.id], digest({record.input, record.correlation})),
         :none}
      end

      {next, _} = protocol_step(state, record, entry)
      next = finalize_step_state(next)

      if own_settlement?(state, record, key) and
           (spends or next.control.lifecycle.phase == :paused),
         do: next.control.classification != :record_size and admits?(state, next),
         else: true
    else
      true
    end
  rescue
    _ -> false
  end

  def settlement_admits?(_state, _record, _charged), do: true

  # Whether the :configure `record` on `snapshot` (the empty state, or the terminal state
  # of the Unit's previous Run) gives a state that admission takes (admits?/1); one whose
  # step fails the bound is not taken either.
  def configure_admits?(snapshot, record) do
    {:Transition, next, _} = step(snapshot, record)
    admits?(next)
  rescue
    _ -> false
  end

  @doc false
  # The step of `record` on `state` as the event-wait and history reader projects it:
  # `fold` is :current, or :base, the fold before ELZ-430, for a history that fold recorded.
  def project_event_wait_transition(state, record, fold \\ :current) do
    with {:ok, projected} <- project_step(legacy(state, fold), record),
         do: {:ok, Map.delete(projected, :legacy_fold)}
  end

  defp legacy(state, :current), do: state
  defp legacy(state, :base), do: Map.put(state, :legacy_fold, :base)

  defp project_step(state, record) do
    case record do
      %{kind: :protocol} ->
        project_protocol_wait_transition(state, record)

      %{kind: kind}
      when kind in [
             :configure,
             :event_activation,
             :continuation,
             :lifecycle,
             :run_view,
             :finish
           ] ->
        project_pure_event_wait_transition(state, record)

      # The part of a :resume_input step before its pattern call; it can switch the
      # lifecycle phase (resume_phase/1). The call itself is not projected, as for a
      # settling protocol input.
      %{kind: :resume_input, occurrence: key} ->
        case event_wait_pattern_invocation(state, record) do
          {:ok, _} ->
            {:ok,
             state
             |> update_in([:slots, key], &Map.delete(&1, :pending_input))
             |> resume_phase()}

          _ ->
            {:ok, state}
        end

      _ ->
        {:ok, state}
    end
  rescue
    _ -> {:error, :history}
  catch
    _, _ -> {:error, :history}
  end

  @doc false
  def valid_event_wait_close_transition?(state, record, actual_state, fold \\ :current) do
    state = legacy(state, fold)

    with {:ok, projected} <- project_step(state, record),
         {:ok, projected} <-
           project_recorded_over_cap_closure(state, record, projected, actual_state),
         true <- event_wait_close_markers(projected) == event_wait_close_markers(actual_state) do
      :ok
    else
      _ -> {:error, :history}
    end
  rescue
    _ -> {:error, :history}
  catch
    _, _ -> {:error, :history}
  end

  defp project_recorded_over_cap_closure(state, record, projected, actual_state) do
    ordinal = projected.control.count + 1
    receipt = get_in(actual_state, [:control, :receipts, ordinal])

    if is_map(receipt) and receipt[:disposition] == :over_cap do
      with {:ok, invocation} <- event_wait_pattern_invocation(state, record),
           true <- ordinal > projected.control.cap,
           true <- receipt == over_cap_receipt(projected, invocation),
           true <- get_in(actual_state, [:control, :count]) == ordinal,
           true <-
             get_in(actual_state, [:control, :invocations, invocation.record.id]) == receipt.digest do
        projected = put_in(projected.control.count, ordinal)
        projected = put_in(projected.control.receipts[ordinal], receipt)
        projected = put_in(projected.control.invocations[invocation.record.id], receipt.digest)

        {:ok,
         mark_stop(
           state,
           close_over_cap_generation(
             projected,
             invocation.record.context,
             invocation.record.input["at_ms"]
           )
         )}
      else
        _ -> {:error, :history}
      end
    else
      {:ok, projected}
    end
  end

  defp event_wait_pattern_invocation(state, %{kind: :protocol} = record) do
    case protocol_transition(state, record) do
      {:continue, next, true, callable} ->
        input = record.input
        hash = digest({input, record.correlation})

        if not next.control.generation_closed and is_nil(next.control.stop_pending) and
             next.control.lifecycle.phase != :paused and not next.control.callables[callable].closed and
             (input["kind"] in ["action_outcome", "person_answer"] or
                admits?(put_in(next.control.invocations[record.id], hash))) do
          {:ok, %{record: record, callable: callable}}
        else
          {:error, :history}
        end

      _ ->
        {:error, :history}
    end
  end

  defp event_wait_pattern_invocation(state, %{kind: :resume_input, occurrence: key}) do
    slot = state.slots[key]

    with %{record: %{kind: :protocol, input: encoded} = pending} <- slot[:pending_input],
         {:ok, input} when is_map(input) <- Jason.decode(encoded),
         true <- state.control.lifecycle.phase not in [:paused, :terminal],
         true <- not state.control.generation_closed and is_nil(state.control.stop_pending),
         true <- not state.control.callables[slot.callable].closed do
      {:ok, %{record: %{pending | input: input}, callable: slot.callable}}
    else
      _ -> {:error, :history}
    end
  end

  defp event_wait_pattern_invocation(
         state,
         %{kind: :nested, occurrence: key, facts: facts} = record
       ) do
    slot = state.slots[key]

    if slot.phase == :ready and permitted?(state, slot, record.at_ms) do
      input = %{
        "type" => "input",
        "version" => state.version,
        "kind" => "start",
        "at_ms" => record.at_ms,
        "schema_id" => facts.schema_id,
        "schema_version" => facts.schema_version,
        "payload" => facts.payload
      }

      {:ok,
       %{
         record: Map.merge(record, %{input: input, correlation: %{occurrence: key}}),
         callable: occurrence_id(key)
       }}
    else
      {:error, :history}
    end
  end

  defp event_wait_pattern_invocation(_, _), do: {:error, :history}

  defp over_cap_receipt(state, %{record: record, callable: callable}) do
    %{
      ordinal: state.control.count + 1,
      input_id: record.id,
      digest: digest({record.input, record.correlation}),
      callable: callable,
      disposition: :over_cap
    }
  end

  defp event_wait_close_markers(state) do
    control = state.control

    {control.stop_pending, Map.fetch(control, :stop_attempt), control.generation_closed,
     control.charge_stopped, control.lifecycle.phase, control.lifecycle.outcome}
  end

  defp close_over_cap_generation(state, context, at) do
    state = put_in(state.control.generation_closed, true)
    state = put_in(state.control.charge_stopped, true)

    with {:ok, wake} <-
           decode_step(
             %{"type" => "input", "version" => state.version, "kind" => "wake", "at_ms" => at},
             state.version
           ),
         {:ok, life, decision} <-
           lifecycle_step(
             state,
             wake,
             life_context(state, context, state.control.attempt_id, true, at)
           ) do
      install_lifecycle(state, life, decision)
    else
      _ -> state
    end
  end

  defp project_protocol_wait_transition(state, record) do
    case protocol_transition(state, record) do
      {:done, {next, _}} -> {:ok, mark_stop(state, finalize_step_state(next))}
      {:continue, next, _, _} -> {:ok, mark_stop(state, finalize_step_state(next))}
    end
  end

  defp project_pure_event_wait_transition(state, %{kind: :configure, control: control} = record) do
    if state == @empty or state == @empty_v2 do
      {:Transition, next, _} = configure(state, control)
      {:ok, next}
    else
      {next, _} = transition(state, record)
      {:ok, mark_stop(state, finalize_step_state(next))}
    end
  end

  defp project_pure_event_wait_transition(state, record) do
    {next, _} = transition(state, record)
    {:ok, mark_stop(state, finalize_step_state(next))}
  end
end
