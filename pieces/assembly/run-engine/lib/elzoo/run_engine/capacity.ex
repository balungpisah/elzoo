# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunEngine.Capacity do
  @moduledoc false
  alias Elzoo.{Aggregation, Budget, PatternStep}

  @record_bytes 16_777_216
  @control_bytes 2_097_152
  @request_bytes 4_456_448
  @slot_bytes 131_072
  @stop_room 695
  @after_stop 199 + 27 + 1
  @max_time 9_223_372_036_854_775_807
  @longest_attempt String.duplicate("a", 200)
  @empty %{version: 1, control: nil, slots: %{}, requests: %{}}
  @empty_v2 %{version: 2, control: nil, slots: %{}, requests: %{}}
  @refusal_schema "elzoo.run-engine.refusal"

  def empty_state(1), do: @empty
  def empty_state(2), do: @empty_v2

  def decode_step(input, 1), do: PatternStep.decode(input)
  def decode_step(input, 2), do: PatternStep.decode(input, 2)

  def decode_request(request, 1) do
    with {:ok, {:PatternStep, map} = checked} <- PatternStep.decode(request),
         do: {:ok, checked, map}
  end

  def decode_request(request, 2) do
    with {:ok, {:PatternStepV2, map} = checked} <- PatternStep.decode(request, 2),
         do: {:ok, checked, map}
  end

  def protocol_version(s), do: Map.get(s.opts, :protocol_version, 1)

  # A pending stop belongs to the Attempt that produced it. A stop that the Run owner has
  # not recorded is stale at a change of Attempt. The drop takes the pending stop, the
  # completion and the closed generation of a finish (the charge stop keeps its own), and
  # a recorded cancel of an Attempt other than `current`, which would keep a request-cap
  # stop of the new Attempt from retaining its slots (retained?/1). The new Attempt is not
  # ended by an older stop and can generate within the Run-wide deadline, Budget and
  # request cap, none of which the drop resets; its own inputs decide them.
  def drop_stale_stop(%{control: %{stop_pending: stop} = c} = state, current)
      when not is_nil(stop),
      do:
        put_in(state.control, %{
          c
          | stop_pending: nil,
            completion: nil,
            generation_closed: c.charge_stopped,
            cancelled_attempt: if(c.cancelled_attempt == current, do: current)
        })

  def drop_stale_stop(state, _current), do: state

  # The reader also projects a step with the fold before ELZ-430 (:base, as the base
  # revision recorded it), to read a history that fold recorded: `legacy_fold` is set on
  # the projected copy only, never in a recorded state.
  def legacy_fold?(state), do: is_map_key(state, :legacy_fold)

  # The stop's mark (ELZ-430): the control key `stop_attempt` with the value {Attempt,
  # stop}. A step that leaves a stop other than the one pending before it (another stop or
  # another Attempt; under the first-stop rule, a stop set where none was pending) writes
  # the mark when the marked state passes the state bound and removes the key otherwise;
  # admission keeps the room for it (admits?/1), so only a state recorded without that room
  # leaves the stop unmarked. A step that keeps the pending stop keeps its mark as it is,
  # and a step that leaves no stop removes it, so a state with no stop pending holds none.
  # The fold before ELZ-430 never touched the key (nor does its projection, legacy_fold):
  # a stop that it set holds none, and one that it replaced or kept at a change of Attempt
  # holds a mark that names another stop or Attempt. A stop is marked only when the value
  # is exactly the recorded Attempt and the pending stop (marked?/1).
  def mark_stop(before, next) do
    c = next.control

    cond do
      legacy_fold?(next) ->
        next

      is_nil(c.stop_pending) ->
        update_in(next.control, &Map.delete(&1, :stop_attempt))

      {c.attempt_id, c.stop_pending} == {before.control.attempt_id, before.control.stop_pending} ->
        next

      true ->
        marked = put_in(next.control[:stop_attempt], {c.attempt_id, c.stop_pending})

        if fits?(marked),
          do: marked,
          else: update_in(next.control, &Map.delete(&1, :stop_attempt))
    end
  end

  def marked?(c),
    do:
      is_binary(c.attempt_id) and not is_nil(c.stop_pending) and
        Map.fetch(c, :stop_attempt) == {:ok, {c.attempt_id, c.stop_pending}}

  @doc false
  # Whether the mark that `after_state` records (its presence and value) is one that a fold
  # leaves after a step from `before`: the fold before ELZ-430 leaves the key as it was;
  # this fold leaves the mark of mark_stop/2 on the rest of the recorded state.
  def stop_mark?(before, after_state) do
    mark = Map.fetch(after_state.control, :stop_attempt)
    kept = if is_map(before.control), do: Map.fetch(before.control, :stop_attempt), else: :error

    carried =
      case kept do
        {:ok, value} -> put_in(after_state.control[:stop_attempt], value)
        :error -> update_in(after_state.control, &Map.delete(&1, :stop_attempt))
      end

    mark === kept or mark === Map.fetch(mark_stop(before, carried).control, :stop_attempt)
  rescue
    _ -> false
  end

  def settle_join(state, key, input, correlation) do
    ordinal = elem(key, 0)
    join = Map.put(state.control.trackers[ordinal].join, :now, fn -> input["at_ms"] end)
    loss = if input["outcome"] == "resource_lost", do: :unavailable, else: correlation[:loss]

    join_result =
      if loss in [:killed, :timed_out, :unavailable] do
        Aggregation.mark_lost(join, input["action_id"], loss)
      else
        {outcome, dispatch, error} =
          if input["kind"] == "outside_event",
            do: {"completed", "dispatched", nil},
            else: envelope_class(input["outcome"] || "completed", correlation)

        result = %{
          "version" => 1,
          "message_id" => occurrence_id(key),
          "correlation_id" => input["action_id"],
          "outcome" => outcome,
          "dispatch" => dispatch,
          "value" => input["payload"],
          "value_schema_id" => input["schema_id"],
          "value_schema_version" => input["schema_version"]
        }

        result =
          if error do
            result
            |> Map.drop(["value", "value_schema_id", "value_schema_version"])
            |> Map.put("error_class", error)
          else
            result
          end

        Aggregation.accept(join, result)
      end

    case join_result do
      {:ok, join} ->
        {join, _} = Aggregation.decision(join, input["at_ms"])
        put_in(state.control.trackers[ordinal].join, Map.delete(join, :now))

      _ ->
        state
    end
  end

  def envelope_class("completed", _), do: {"completed", "dispatched", nil}

  def envelope_class(value, _) when value in ["refused", "out_of_budget"],
    do: {"rejected", "not_dispatched", "permanent"}

  def envelope_class("failed", %{dispatch: "dispatched"}),
    do: {"failed", "dispatched", "unclassified"}

  def envelope_class("expired", c), do: {"timed_out", c[:dispatch] || "unknown", "unclassified"}

  def envelope_class("retries_exhausted", %{dispatch: "not_dispatched"}),
    do: {"rejected", "not_dispatched", "permanent"}

  def envelope_class("retries_exhausted", c),
    do: {"failed", c[:dispatch] || "unknown", "unclassified"}

  def envelope_class(_, c), do: {"unknown", c[:dispatch] || "unknown", "unavailable"}

  def paused_pending_input(state, record) do
    key = record.correlation.occurrence

    order =
      Enum.reduce(state.slots, 0, fn {_, slot}, n ->
        max(n, (slot[:pending_input] || %{order: 0}).order)
      end)

    case Jason.encode(record.input) do
      {:ok, encoded} ->
        pending = %{order: order + 1, record: %{record | input: encoded}}
        {:ok, put_in(state.slots[key][:pending_input], pending)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def retained?(c),
    do: c.generation_closed and c.charge_stopped and is_nil(c.cancelled_attempt)

  # The request-cap stop keeps a slot open until its deadline (a slot with no
  # deadline yet stays until it has one).
  def retains?(_c, %{kind: "wait_event"}, _at), do: false

  def retains?(c, slot, at),
    do: retained?(c) and (slot[:deadline_ms] == nil or at < slot.deadline_ms)

  # The cost of a child, from the durable state only.
  def child_cost(state, id) do
    if state.control.callables[id].closed or state.control.generation_closed do
      costs =
        for {key, slot} <- state.slots, slot.callable == id, do: cost(state, key)

      cond do
        :open in costs -> :open
        :unknown in costs -> :unknown
        true -> :known
      end
    else
      :open
    end
  end

  def cost(state, key) do
    slot = state.slots[key]
    id = occurrence_id(key)

    cond do
      slot.phase != :settled -> :open
      is_integer(slot[:actual]) -> :known
      not held?(state, slot.callable, id) -> :known
      slot.kind in ["resource_open", "resource_use", "resource_close"] -> :open
      slot.kind != "nested_callable" -> :unknown
      state.control.callables[id] == nil -> :unknown
      child_cost(state, id) == :unknown -> :unknown
      true -> :open
    end
  end

  # The Budget of the callable counts the entry of the action: Open, or Expired
  # (it left `reserved` at its deadline, and nothing was committed for it).
  def held?(state, callable, id) do
    {:BudgetState, _, _, _, _, _, _, entries} = state.control.budgets[callable].state
    ref = {:String, String.to_charlist(id)}

    Enum.any?(entries, fn
      {:EntryRow, ^ref, {:Open, _, _}} -> true
      {:EntryRow, ^ref, {:Expired, _}} -> true
      _ -> false
    end)
  end

  def internal_input(state, key, slot, class, reason, nil, at),
    do:
      outcome(
        state.version,
        slot.action_id,
        class,
        @refusal_schema,
        refusal(state, key, reason),
        at
      )

  def internal_input(state, _key, slot, class, _reason, finish, at) do
    outcome(state.version, slot.action_id, class, finish.schema_id, finish.payload, at)
    |> Map.put("schema_version", finish.schema_version)
  end

  def action_ids?(action), do: text?(action["id"], 200) and text?(action["schema_id"], 200)

  def text?(s, max),
    do:
      is_binary(s) and byte_size(s) in 1..max and String.valid?(s) and
        not String.contains?(s, <<0>>)

  def classify(state, classification), do: put_in(state.control.classification, classification)

  def active_count(state),
    do: Enum.count(state.slots, fn {_, s} -> s.phase != :settled or s[:pending_input] != nil end)

  def slot_fits?(slot), do: bytes(slot) <= @slot_bytes

  # What the continuation keeps in control for a child finish; dispatch and the
  # reserve below build it with this one function.
  def kept_finish(action) do
    %{
      schema_id: action["schema_id"],
      schema_version: action["schema_version"],
      payload: action["payload"]
    }
  end

  # The action that a root finish names: its payload's `action_id`; nil when that is
  # null or absent, or when the payload is not an object.
  def named_source(%{"payload" => %{"action_id" => id}}), do: id
  def named_source(_), do: nil

  # A non-root finish whose callable has kept no finish: the continuation will keep it.
  def keeps_first_finish?(c, slot) do
    node = c.callables[slot.callable]

    slot.kind == "finish" and slot.callable != "root" and node.closed == false and
      is_nil(node[:finish])
  end

  # The wait that the continuation of `slot` lists in control while the slot runs or
  # waits: that of a model call, a tool call or an ask; nil for any other kind.
  def slot_wait(slot) do
    kind =
      case slot.kind do
        "model_call" -> :model
        "tool_call" -> :tool
        "ask_person" -> :person
        _ -> nil
      end

    if kind, do: %{kind: kind, attempt_id: slot.attempt_id, one_shot: true}
  end

  # The control growth that admitted work adds later with no check of its own (ELZ-430):
  # the wait that each admitted, unsettled action of such a kind lists when its continuation
  # runs (slot_wait/1): the whole map entry while none is listed under its action ID, and
  # while another wait is, what the replacement adds (none for a wait no longer than the
  # listed one). A cancel records nothing for a listed wait; its own growth is part of
  # @stop_room.
  def future_waits(state) do
    waits = state.control.lifecycle.waits

    Enum.reduce(state.slots, 0, fn {_, slot}, sum ->
      wait = slot_wait(slot)

      cond do
        is_nil(wait) or
            slot.phase not in [:authorizing, :approval, :ready, :opening, :running, :reconcile] ->
          sum

        Map.has_key?(waits, slot.action_id) ->
          sum + max(0, bytes(wait) - bytes(waits[slot.action_id]))

        true ->
          sum + bytes(slot.action_id) - 1 + bytes(wait) - 1
      end
    end)
  end

  # Admission (ELZ-430): a state that admits work fits the bound with @stop_room bytes of
  # control left free while no stop is pending, and with the growth that admitted work
  # adds later (future_waits/1 and deferred_growth/1), so a later step that sets a stop
  # has room for its growth and its mark. The recorded-state invariant (fits?/1) keeps no
  # such room, so a state that an earlier revision recorded still replays. The fold before
  # ELZ-430 (its projection, legacy_fold) admitted up to the bound.
  def admits?(state), do: admits?(state, state)

  # Whether `next`, the unmarked state that a step from `before` writes, is admitted: the
  # state written fits and so does each deferred charge after it (deferred_fits?/2), with
  # no future release counted. While no stop is pending before the step:
  # - a step that sets no stop keeps the room (@stop_room and future_waits/1);
  # - a step that sets a stop (a nested start whose child's first request passes the cap,
  #   an outcome whose actual spends the Budget) from a state that keeps the room for it
  #   (stop_ready?/1) takes only its stop and mark from the part of the room kept for that
  #   step: the state with the mark fits with the growth that no check admits and that it
  #   can still take left free (unchecked_growth/1, which can still come while the stop is
  #   pending), and the rest of its growth keeps that room as any admitted growth does, so
  #   the state that a change of Attempt leaves when it drops the stop keeps the room again
  #   (unstopped/1). A state without that room is one that an earlier revision recorded
  #   near the bound: from it the stop is taken when the unmarked step fits the bound, as
  #   the earlier fold took it, and mark_stop/2 marks it when the mark fits too.
  # With a stop pending before, the state fits the bound with its deferred charges, and a
  # state whose stop, once a change of Attempt drops it, keeps the room for a step that sets
  # a stop keeps it after this step too (unstopped/1): growth admitted while a stop is
  # pending (a settlement at an actual, a Resource cursor transition) never leaves a state
  # of this fold looking like one that an earlier revision recorded.
  def admits?(before, next) do
    cond do
      legacy_fold?(next) ->
        fits?(next)

      not is_nil(before.control.stop_pending) ->
        deferred_fits?(next, 0) and
          (not stop_ready?(unstopped(before)) or stop_ready?(unstopped(next)))

      is_nil(next.control.stop_pending) ->
        deferred_fits?(next, admission_room(next))

      stop_ready?(before) ->
        marked = mark_stop(before, next)

        Map.has_key?(marked.control, :stop_attempt) and
          deferred_fits?(marked, unchecked_growth(marked)) and stop_ready?(unstopped(next))

      true ->
        fits?(next)
    end
  end

  def admission_room(state), do: @stop_room + future_waits(state)

  # Whether `state`, with no stop pending, keeps the room for a step that sets a stop
  # (ELZ-430), measured on its room basis (room_basis/1): the 468 bytes of that step and
  # its mark, and the growth that no check admits that it can still take
  # (unchecked_growth/1), after its deferred charges and the waits that its admitted work
  # lists later. Every state that this fold writes with no stop pending keeps it: admission
  # leaves @stop_room, at least that much; each growth that no check admits, a listed wait
  # or a deferred charge takes from the free bytes no more than it takes from what is kept
  # (the encodings and the Attempt ID are measured where they stand, a wait and a charge
  # where admission counted them, and the classification, which every protocol step
  # replaces with no check, is measured at its shortest); and a step that sets a stop
  # leaves the room once the stop is dropped (admits?/2). So a state without it is one that
  # an earlier revision recorded near the bound.
  def stop_ready?(state) do
    state = room_basis(state)

    deferred_fits?(
      state,
      @stop_room - @after_stop + unchecked_growth(state) + future_waits(state)
    )
  end

  # The state from which the room for a step that sets a stop is measured: its
  # classification at the shortest, `:late` (the 468 bytes are the largest growth from it,
  # and every protocol step replaces the classification, a timely wake that calls no
  # pattern included, with no check).
  def room_basis(state), do: put_in(state.control.classification, :late)

  # The state that `next` leaves when a change of Attempt drops the stop that its step set,
  # as the Run view's step leaves it: drop_stale_stop/2, and the mark removed (mark_stop/2
  # removes it from a state with no stop pending).
  def unstopped(next),
    do: update_in(drop_stale_stop(next, nil).control, &Map.delete(&1, :stop_attempt))

  # The growth that no check admits and that `state` can still take (ELZ-430), at most
  # @after_stop: a change to a longer Attempt ID, up to 200 bytes; the encodings of the
  # recorded Run revision, the pause deadline and the Run deadline, each up to @max_time's;
  # and the lifecycle phase, `:active` or `:paused` to `:waiting`. Each is measured from its
  # encoding in `state`, so what a step took of it (a longer Run revision, a longer Attempt
  # ID) is not kept again.
  def unchecked_growth(state) do
    c = state.control
    life = c.lifecycle
    widen = fn largest, value -> max(0, bytes(largest) - bytes(value)) end

    times =
      Enum.reduce([c.run_revision, life.pause_deadline, life.run_deadline], 0, fn time, sum ->
        sum + widen.(@max_time, time)
      end)

    phase = if life.phase == :terminal, do: 0, else: widen.(:waiting, life.phase)
    min(@after_stop, widen.(@longest_attempt, c.attempt_id) + times + phase)
  end

  # `state` fits the bound with `room` bytes of control left free after the growth that the
  # deferred charges add (deferred_growth/1), each slot within its bound and the slots map
  # within its own after the growth of its slots.
  def deferred_fits?(state, room) do
    {control, slots} = deferred_growth(state)

    if slots == %{} do
      fits?(state, room + control)
    else
      added = slots |> Map.values() |> Enum.sum()

      fits?(state, room + control) and
        Enum.all?(slots, fn {key, grow} -> bytes(state.slots[key]) + grow <= @slot_bytes end) and
        bytes(state.slots) + added <= 8_388_608 and
        bytes(state) + control + added + 171 <= @record_bytes
    end
  end

  # The charges that the engine records later for a nested child's cost with no check of
  # its own (ELZ-430), as an upper bound of their growth that counts no release (a freed
  # reservation or slot reserve, a dropped kept finish): once a child's cost is known, its
  # parent action settles with the child Budget's committed amount, by an internal outcome
  # while the parent is open, or by a :nested_actual record once the parent settled with no
  # actual (at a change of Attempt, an expiry, the end of the Run). The amount is stored in
  # the parent's Budget twice and once in the parent slot. In ETF (the bound's encoding):
  # the Budget's `committed` integer becomes old + amount, at most bytes(amount) - 1 + 1
  # bytes more (the encoded payload of the larger addend and one carry byte); the parent's
  # entry {:EntryRow, ref, entry} turns its held form, {:Open, estimate, expiry} or
  # {:Expired, estimate}, into {:Settled, estimate, actual, late}: the tag `Settled` is 3
  # bytes longer than `Open` (2 for `Expired`), the tuple gains 1 or 2 arity steps, the
  # actual adds bytes(amount) - 1 and the late flag (`True`/`False`, 6 bytes) is added,
  # while the dropped expiry is not counted back; so the Budget grows by at most
  # 2 * bytes(amount) + 11, bounded here by 2 * bytes(amount) + 32. The slot gains the key
  # `actual` (8 bytes) with the amount (bytes(amount) - 1), and an internal outcome's
  # settlement replaces the open slot's fields by fewer of them (settled_event_slot/4) and
  # adds `outcome` with a class of at most 9 bytes (17), not counted back: bounded by
  # bytes(amount) + 16 + 17 with the outcome counted where the parent is open; when the
  # parent settles by that outcome, the 4,096-byte reserve of its slot, which the settlement
  # frees, covers the growth of its request's tracker and join, as for any settling slot. An
  # open parent's outcome can instead be retained in its slot as its pending input (a Run
  # paused when the drain gives it, or paused by that outcome's own charge): that record,
  # built here at its largest form and times, is counted in the slot, and its settlement's
  # growth in control is counted too, since a retained slot stays active and keeps its
  # reserve (retained_outcome/6). That needs the child's cost known while its parent is
  # open, which needs the child closed (its kept finish closes it; generation closed retains
  # no input): so only a child with a finish kept or reachable (reachable_finishes/3) can
  # give a retained outcome, and a child that admits a finish later is counted then, at that
  # finish's admission. The Budget step of a charge sweeps that Budget first: each other
  # held entry whose expiry has passed turns from its open form into its expired form,
  # which is larger for an expiry that encodes shortest (sweep_growth/1); that growth is
  # counted once for each Budget that a charge lands in, as no sweep turns an entry twice.
  # Siblings and ancestors: charges are applied deepest child first and each parent's
  # amount adds to the Budget of its own callable (`extra`), so an ancestor's charge counts
  # every charge below it; each charge's bound is a sum over its own bytes and counts no
  # release, so every order in which the charges land, and every state between them, stays
  # within the sum. Returns the control growth and the growth of each slot by its key.
  def deferred_growth(state) do
    state.control.callables
    |> Enum.filter(fn {_, node} -> is_map(node) and node[:parent] != nil end)
    |> Enum.sort_by(fn {id, node} -> {-node.depth, id} end)
    |> Enum.reduce({%{}, 0, %{}, MapSet.new()}, fn {id, node}, {extra, control, slots, swept} ->
      key = node.parent
      parent = state.slots[key]
      budget = state.control.budgets[id]

      with true <- is_map(parent) and not is_integer(parent[:actual]) and is_map(budget),
           {:Transition, _, {:some, {:status, %{committed: committed}}}} <-
             Budget.step(budget.state, {1, :status}) do
        amount = committed + Map.get(extra, id, 0)
        extra = Map.update(extra, parent.callable, amount, &(&1 + amount))
        open = parent.phase != :settled

        {retained, settled} =
          if open and reachable_finishes(state, id, node) != [],
            do: retained_outcome(state, key, parent, id, node, amount),
            else: {0, 0}

        holder = parent.callable

        sweep =
          if MapSet.member?(swept, holder),
            do: 0,
            else: sweep_growth(state.control.budgets[holder])

        control = control + 2 * bytes(amount) + 32 + settled + sweep
        grow = bytes(amount) + 16 + if(open, do: 17 + retained, else: 0)
        {extra, control, Map.update(slots, key, grow, &(&1 + grow)), MapSet.put(swept, holder)}
      else
        _ -> {extra, control, slots, swept}
      end
    end)
    |> then(fn {_, control, slots, _} -> {control, slots} end)
  end

  # The growth of a Budget's sweep (ELZ-430): a step of the Budget at a later time turns
  # each held entry whose expiry has passed from {:Open, estimate, expiry} into
  # {:Expired, estimate}, which the tag makes 3 bytes longer and the dropped expiry shorter
  # by its own encoding, so it grows only for an expiry up to 255 (1 byte); its `reserved`
  # sum only shrinks. The sum over the Budget's held entries of what each one grows.
  def sweep_growth(%{state: {:BudgetState, _, _, _, _, _, _, entries}}) when is_list(entries) do
    Enum.reduce(entries, 0, fn
      {:EntryRow, _, {:Open, estimate, _} = open}, sum ->
        sum + max(0, bytes({:Expired, estimate}) - bytes(open))

      _, sum ->
        sum
    end)
  end

  def sweep_growth(_budget), do: 0

  # The outcome that an open parent's internal outcome at `amount` gives while the Run is
  # paused, at the largest of its forms (a failed or a completed refusal, and each finish
  # that the child can give its parent: reachable_finishes/3), with the largest time and
  # pause deadline. Returns the bytes of the pending input that its slot keeps and the
  # growth of control in its settlement, measured by projecting that settlement on the
  # parent's own request (its tracker and its join: settlement_growth/4) with 32 bytes for
  # the rest of the step (its classification, `:applied`, at most 3 bytes over the shortest,
  # and a pause that the step enters, its pause deadline from nil to at most 11 bytes and
  # its phase; a listed wait that it removes is not counted back).
  def retained_outcome(state, key, parent, child_id, child, amount) do
    refusal = fn class, reason ->
      outcome(
        state.version,
        parent.action_id,
        class,
        @refusal_schema,
        refusal(state, key, reason),
        @max_time
      )
    end

    inputs = [
      {refusal.("failed", "nested_result_invalid"), %{actual: amount, dispatch: "dispatched"}},
      {refusal.("completed", "nested_completed"), %{actual: amount}}
    ]

    finishes =
      for %{schema_id: id, schema_version: version, payload: payload} <-
            reachable_finishes(state, child_id, child) do
        finish =
          outcome(state.version, parent.action_id, "completed", id, payload, @max_time)
          |> Map.put("schema_version", version)

        {finish, %{actual: amount}}
      end

    sized =
      for {input, correlation} <- finishes ++ inputs do
        record = %{
          version: state.version,
          kind: :protocol,
          id: String.duplicate("0", 68),
          run_id: state.control.run_id,
          attempt_id: parent.attempt_id,
          input: Jason.encode!(input),
          correlation: Map.put(correlation, :occurrence, key),
          context: %{pause_deadline: @max_time}
        }

        {bytes({:pending_input, %{order: 2_147_483_647, record: record}}),
         settlement_growth(state, key, input, correlation) + 32}
      end

    {sized |> Enum.map(&elem(&1, 0)) |> Enum.max(), sized |> Enum.map(&elem(&1, 1)) |> Enum.max()}
  end

  # The growth of the parent's request (its tracker and its join) when the settlement of
  # `input` is applied to it, as settle_protocol/3 applies it. One that cannot be projected
  # (no tracker for the request) is bounded by the 4,096 bytes of a settling slot.
  def settlement_growth(state, {ordinal, _} = key, input, correlation) do
    request = state.control.trackers[ordinal]
    {:ok, checked} = decode_step(input, state.version)

    tracker =
      case PatternStep.accept(request.tracker, checked) do
        {:applied, tracker} -> tracker
        _ -> request.tracker
      end

    join = settle_join(state, key, input, correlation).control.trackers[ordinal].join
    max(0, bytes(%{request | tracker: tracker, join: join}) - bytes(request))
  rescue
    _ -> 4_096
  end

  # The finishes that a child callable can still give its parent (ELZ-430): the one that it
  # keeps, when it keeps one; otherwise, while it is open, the finish of each of its admitted
  # finish actions that its continuation can still keep (authorizing, waiting for Approval
  # or ready), any of which can be the first kept. The bound takes the largest.
  def reachable_finishes(state, child_id, child) do
    cond do
      is_map(child[:finish]) ->
        [child.finish]

      child.closed ->
        []

      true ->
        for {_, slot} <- state.slots,
            slot.callable == child_id and slot.kind == "finish" and
              slot.phase in [:authorizing, :approval, :ready] and is_map(slot[:action]),
            do: kept_finish(slot.action)
    end
  end

  def fits?(state, room \\ 0) do
    if plain?(state) do
      c = state.control

      {callables_skel, open_state_delta, open_reserve} =
        Enum.reduce(c.callables, {%{}, 0, 0}, fn {id, node}, {acc, delta, reserve} ->
          if node.closed do
            {Map.put(acc, id, node), delta, reserve}
          else
            ns_bytes = bytes(node.state)
            bound = Map.get(node, :state_bytes, 65_536)

            {Map.put(acc, id, %{node | state: ""}), delta + ns_bytes - 6,
             reserve + max(0, bound - ns_bytes)}
          end
        end)

      control_bytes = bytes(%{c | callables: callables_skel}) + open_state_delta

      {slots_ok?, slots_bytes, active, pending_finish} =
        Enum.reduce_while(state.slots, {true, 6, 0, 0}, fn {key, slot},
                                                           {_, map_bytes, active, pending} ->
          s_bytes = bytes(slot)

          if s_bytes <= @slot_bytes do
            k_payload = term_payload_bytes(key)

            active =
              if slot.phase != :settled or slot[:pending_input] != nil, do: active + 1, else: active

            pending =
              if slot.phase in [:authorizing, :approval, :ready] and keeps_first_finish?(c, slot),
                do: pending + bytes(kept_finish(slot.action)) + 7,
                else: pending

            {:cont, {true, map_bytes + k_payload + s_bytes - 1, active, pending}}
          else
            {:halt, {false, 0, 0, 0}}
          end
        end)

      reserved =
        (c.cap + 1 - map_size(c.receipts)) * 1_024 + active * 4_096 + pending_finish +
          open_reserve

      if slots_ok? and control_bytes + reserved + room <= @control_bytes and
           slots_bytes <= 8_388_608 do
        requests_bytes = bytes(state.requests)

        if requests_bytes <= @request_bytes do
          state_bytes =
            if map_size(state) == 4 and Map.get(state, :version) in [1, 2] and
                 Map.has_key?(state, :control) and Map.has_key?(state, :slots) and
                 Map.has_key?(state, :requests) do
              40 + control_bytes + slots_bytes + requests_bytes
            else
              bytes(%{state | control: %{}, slots: %{}, requests: %{}}) - 18 + control_bytes +
                slots_bytes + requests_bytes
            end

          state_bytes + 171 <= @record_bytes
        else
          false
        end
      else
        false
      end
    else
      false
    end
  end

  def term_payload_bytes({a, b}), do: 2 + int_payload_bytes(a) + int_payload_bytes(b)
  def term_payload_bytes(term), do: bytes(term) - 1

  def int_payload_bytes(n) when is_integer(n) and n >= 0 and n <= 255, do: 2

  def int_payload_bytes(n) when is_integer(n) and n >= -2_147_483_648 and n <= 2_147_483_647,
    do: 5

  def int_payload_bytes(term), do: bytes(term) - 1

  def ready_event_deadline?(state, %{phase: :ready, kind: "wait_event"} = slot, at),
    do:
      dispatch_allowed?(state, slot) and is_integer(at) and at <= @max_time and
        at >= slot.deadline_ms

  def ready_event_deadline?(_, _, _), do: false

  def permitted?(state, slot, at),
    do: dispatch_allowed?(state, slot) and at < slot.deadline_ms

  def dispatch_allowed?(state, slot),
    do:
      state.control.lifecycle.phase not in [:paused, :terminal] and
        state.control.stop_pending == nil and slot.attempt_id == state.control.attempt_id and
        not state.control.generation_closed

  def bytes(term), do: byte_size(binary(term))
  def plain?(x) when is_atom(x) or is_number(x) or is_binary(x), do: true
  def plain?(x) when is_list(x), do: not List.improper?(x) and Enum.all?(x, &plain?/1)
  def plain?(x) when is_tuple(x), do: x |> Tuple.to_list() |> Enum.all?(&plain?/1)

  def plain?(x) when is_map(x) and not is_struct(x),
    do: Enum.all?(x, fn {k, v} -> plain?(k) and plain?(v) end)

  def plain?(_), do: false
  def binary(term), do: :erlang.term_to_binary(term, [:deterministic, {:minor_version, 2}])
  def digest(term), do: :crypto.hash(:sha256, binary(term))
  def occurrence_id({request, index}), do: "#{request}:#{index}"
  def stable_id(prefix, value), do: prefix <> Base.encode16(digest(value), case: :lower)

  @doc false
  def event_activation_id(run_id, attempt_id, occurrence, source_id),
    do: stable_id("event-activation:", {run_id, attempt_id, occurrence, source_id})

  @doc false
  def event_ticket(tenant, principal, run_id, attempt_id, occurrence, source_id) do
    identity = {run_id, attempt_id, occurrence, source_id}
    stable_id("event-ticket-", {tenant, principal, identity})
  end

  @doc false
  def event_digest(
        event_id,
        source_id,
        ticket,
        sequence,
        source_version,
        schema_id,
        schema_version,
        payload
      ) do
    digest({
      :run_engine_event_v2,
      event_id,
      source_id,
      ticket,
      sequence,
      source_version,
      schema_id,
      schema_version,
      payload
    })
  end

  def outcome(version, id, class, schema, payload, at),
    do: %{
      "type" => "input",
      "version" => version,
      "kind" => "action_outcome",
      "action_id" => id,
      "outcome" => class,
      "schema_id" => schema,
      "schema_version" => 1,
      "payload" => payload,
      "at_ms" => at
    }

  def refusal(state, {request, index}, reason),
    do: %{
      "reason" => reason,
      "gate_id" => state.control.gate.id,
      "gate_version" => state.control.gate.version,
      "request" => request,
      "index" => index
    }
end
