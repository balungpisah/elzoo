# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/effect_intent_test_helper.exs", __DIR__)

defmodule Elzoo.EffectIntentTest do
  use ExUnit.Case, async: false
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.{Binding, Model, Policy, StoreHost, TestBinding}
  alias Elzoo.DurableLog.{Memory, Store}

  setup do
    {:ok, binding} = Binding.load(TestBinding)
    store_pid = start_supervised!({Memory, fold: Model.fold(binding), limits: Model.limits()})
    store = Memory.store(store_pid)

    host_pid =
      start_supervised!(
        Supervisor.child_spec({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
          id: :host_store
        )
      )

    host_store = Memory.store(host_pid)
    authority = start_supervised!(Supervisor.child_spec({Agent, fn -> :fresh end}, id: :authority))
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 100 end}, id: :clock))
    supervisor = start_supervised!({Task.Supervisor, []})

    host = %{
      store: host_store,
      authorize: fn _, generation ->
        case Agent.get(authority, & &1) do
          :fresh -> :fresh
          :recover -> {:recovered, generation}
          _ -> :deny
        end
      end
    }

    context = %{
      parent: self(),
      send: fn _ -> {:error, :timeout, "timeout"} end,
      poll: fn _ -> {:pending, "trusted"} end
    }

    opts = [
      binding: TestBinding,
      identity: ["tenant", "account", "test", "refund", "request"],
      arguments: "arguments",
      deadline: 5000,
      clock: fn -> Agent.get(clock, & &1) end,
      store: store,
      host: {StoreHost, host},
      adapter_context: context,
      task_supervisor: supervisor,
      allow_volatile: true
    ]

    on_exit(fn -> Application.delete_env(:elzoo, :effect_intent_test_schema) end)

    %{
      binding: binding,
      store: store,
      host_store: host_store,
      authority: authority,
      clock: clock,
      opts: opts,
      host: host,
      context: context
    }
  end

  defp owner(opts), do: start_supervised!(Supervisor.child_spec({Intent, opts}, id: make_ref()))
  defp eventually(fun, n \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    if fun.(),
      do: :ok,
      else:
        (receive do
         after
           10 -> eventually(fun, n - 1)
         end)
  end

  defp completed(req),
    do: %{
      "version" => 1,
      "message_id" => req.key,
      "correlation_id" => req.key,
      "attempt_id" => req.attempt_id,
      "outcome" => "completed",
      "dispatch" => "dispatched",
      "value" => %{"digest" => req.arguments_digest},
      "value_schema_id" => "completion",
      "value_schema_version" => 1
    }

  defp pure(binding, events, opts \\ []) do
    {:ok, c} =
      Policy.config(binding, Keyword.get(opts, :deadline, 5000), 100, Keyword.get(opts, :now, 100))

    Enum.reduce(events, Policy.initial(), fn event, s ->
      {:Decision, next, _} = Policy.decide(s, event, Policy.count(s), c)
      next
    end)
  end

  test "first dispatch requires both intended and dispatched checkpoints; timeout does not resend",
       c do
    pid = owner(c.opts)
    assert %{phase: {:Intended, :Fresh, 0}, revision: 1, active: true} = Intent.status(pid)
    stream = Model.stream(Intent.status(pid).key)
    assert {:ok, %{sequence: 1}} = Store.read(c.store, :latest_checkpoint, [stream, 1])
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    assert req.arguments == "arguments"
    assert {:ok, %{sequence: 2}} = Store.read(c.store, :latest_checkpoint, [stream, 1])
    eventually(fn -> Intent.status(pid).revision == 3 end)
    assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
    assert {:error, :not_dispatchable} = Intent.advance(pid, :dispatch)
    refute_receive {:physical_send, _, _}, 20
  end

  test "G1 laundering regression refuses a third send after replay-safe then no-send", c do
    s = pure(c.binding, [:Admit, :Arm, :ProviderUnknown, :Rearm, :Arm, :NoSend])
    assert Policy.flags(s).replay_dependent
    {:ok, expired} = Policy.config(c.binding, 5000, 100, 1101)
    assert {:Decision, ^s, :Stop} = Policy.decide(s, :Rearm, 2, expired)
    # An already intended third attempt also refuses when the horizon expires.
    {:ok, live} = Policy.config(c.binding, 5000, 100, 200)
    {:Decision, i, :Stop} = Policy.decide(s, :Rearm, 2, live)
    assert {:Decision, ^i, :Stop} = Policy.decide(i, :Arm, 2, expired)
    assert Policy.flags(i).ever_possibly_sent
  end

  test "old completion across replay-safe history confirms, mixed no-send history freezes in Cure",
       c do
    s = pure(c.binding, [:Admit, :Arm, :ProviderUnknown, :Rearm, :Arm])
    {:ok, cfg} = Policy.config(c.binding, 5000, 100, 200)
    assert {:Decision, confirmed, :Stop} = Policy.decide(s, :Completed, 1, cfg)
    assert Policy.phase(confirmed) == {:Confirmed, 2}
    {:Decision, no_send, _} = Policy.decide(s, :NoSend, 2, cfg)
    assert {:Decision, frozen, :Stop} = Policy.decide(no_send, :Completed, 1, cfg)
    assert Policy.flags(frozen).quarantined
    assert Policy.flags(frozen).disarmed
    assert {:Decision, ^frozen, :Stop} = Policy.decide(frozen, :Rearm, 2, cfg)
  end

  test "owner settles completion once and refuses duplicate or mismatched observations", c do
    context = %{c.context | send: fn req -> completed(req) end}
    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).phase == {:Confirmed, 1} end)
    assert {:ok, :retained} = Intent.observe(pid, completed(req))
    assert Intent.status(pid).phase == {:Confirmed, 1}

    assert {:error, :invalid_observation} =
             Intent.observe(pid, Map.delete(completed(req), "attempt_id"))

    assert {:error, :invalid_observation} =
             Intent.observe(pid, %{completed(req) | "attempt_id" => "other"})

    assert {:error, :not_dispatchable} = Intent.advance(pid, :dispatch)
  end

  test "every restart is read-only; exact host recovery grants status-bound activation", c do
    pid = owner(c.opts)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    GenServer.stop(pid)
    restarted = owner(c.opts)
    assert Intent.status(restarted).active == false
    assert {:error, :read_only} = Intent.advance(restarted, :poll)
    GenServer.stop(restarted)
    Agent.update(c.authority, fn _ -> :recover end)
    active = owner(c.opts)
    assert Intent.status(active).active
    assert {:ok, :polling} = Intent.advance(active, :poll)
    assert_receive {:physical_poll, _, _}
    refute_receive {:physical_send, _, _}, 20
  end

  test "checkpoint failure after dispatched append never sends and recovered reservation only polls",
       c do
    pid = owner(c.opts)
    :ok = Memory.fault(c.store, :put_checkpoint, :unavailable)
    assert {:error, {:checkpoint, {:indeterminate, _}}} = Intent.advance(pid, :dispatch)
    refute_receive {:physical_send, _, _}, 20
    assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
    assert Intent.status(pid).active == false
    GenServer.stop(pid)
    Agent.update(c.authority, fn _ -> :recover end)
    recovered = owner(c.opts)
    assert {:error, :not_dispatchable} = Intent.advance(recovered, :dispatch)
    assert {:ok, :polling} = Intent.advance(recovered, :poll)
    assert_receive {:physical_poll, _, _}
  end

  test "uncertain append halts even when absence is observed; delayed commit does not restore ownership",
       c do
    pid = owner(c.opts)
    :ok = Memory.fault(c.store, :append, {:pause, :dispatch})
    assert {:error, {:write, {:indeterminate, _}}} = Intent.advance(pid, :dispatch)
    assert Intent.status(pid).active == false
    refute_receive {:physical_send, _, _}, 20
    assert {:committed, 2} = Memory.release(c.store, :dispatch)
    assert {:error, :read_only} = Intent.advance(pid, :dispatch)
    GenServer.stop(pid)
    recovered = owner(c.opts)
    assert Intent.status(recovered).phase == {:Dispatched, :Fresh, 1}
    refute Intent.status(recovered).active
  end

  test "schema validation before reservation creates no attempt and only permitted revision clears disarm",
       c do
    pid = owner(Keyword.put(c.opts, :arguments, "bad"))
    assert {:error, :schema} = Intent.advance(pid, :dispatch)
    assert Intent.status(pid).attempts == 0
    assert Intent.status(pid).flags.disarmed
    assert {:ok, :Stop} = Intent.revise(pid, "good")
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, %{arguments: "good"}}
  end

  test "marker exists without intent: crash before admission can recover only with explicit host grant",
       c do
    :ok = Memory.fault(c.store, :append, :unavailable)
    pid = owner(c.opts)
    refute Intent.status(pid).active
    assert Intent.status(pid).phase == :absent
    GenServer.stop(pid)
    blocked = owner(c.opts)
    refute Intent.status(blocked).active
    GenServer.stop(blocked)
    Agent.update(c.authority, fn _ -> :recover end)
    activated = owner(c.opts)
    assert Intent.status(activated).phase == {:Intended, :Fresh, 0}
    assert Intent.status(activated).active
  end

  test "nonce generation revision and digest mismatch refuse host activation", c do
    for {field, value} <- [nonce: <<0::128>>, generation: 999, revision: 999, digest: <<0::256>>] do
      identity = List.replace_at(c.opts[:identity], 4, Atom.to_string(field))

      host =
        {Elzoo.EffectIntent.TestBadHost,
         Map.put(c.host, :change, fn g -> Map.put(g, field, value) end)}

      pid = owner(c.opts |> Keyword.put(:identity, identity) |> Keyword.put(:host, host))
      refute Intent.status(pid).active
      assert {:error, :read_only} = Intent.advance(pid, :dispatch)
    end

    refute_receive {:physical_send, _, _}, 20
  end

  test "native deadlines never create a rearm ground; default none and overflow", c do
    assert {:ok, :NoRecovery} = Binding.recovery_deadline(100, :none)
    assert {:ok, {:RecoveryAt, 100}} = Binding.recovery_deadline(100, 0)
    assert {:error, :deadline_overflow} = Binding.recovery_deadline(9_223_372_036_854_775_807, 1)
    s = pure(c.binding, [:Admit, :Arm], deadline: 150)
    {:ok, expiry} = Policy.config(c.binding, 150, 100, 250)
    assert {:Decision, stranded, :Reconcile} = Policy.decide(s, :Expired, 1, expiry)
    assert Policy.phase(stranded) == {:Stranded, 1}
    assert {:Decision, ^stranded, :Stop} = Policy.decide(stranded, :Rearm, 1, expiry)
  end

  test "all eight Envelope pairs take the intended path, including permanent possibly-sent results",
       c do
    pairs = [
      {"completed", "dispatched", nil, :confirmed},
      {"rejected", "not_dispatched", "permanent", :disarmed},
      {"failed", "dispatched", "permanent", :pending},
      {"timed_out", "not_dispatched", "retryable", :no_send},
      {"timed_out", "dispatched", "permanent", :pending},
      {"timed_out", "unknown", "retryable", :pending},
      {"unknown", "dispatched", "unclassified", :pending},
      {"unknown", "unknown", "unclassified", :pending}
    ]

    for {{outcome, dispatch, error, expected}, i} <- Enum.with_index(pairs) do
      context = %{
        c.context
        | send: fn _ ->
            if dispatch == "not_dispatched" do
              tag = if outcome == "rejected", do: :permanent, else: :no_send
              {:error, tag, :attested_no_bytes}
            else
              receive do
                :release -> {:error, :timeout, "timeout"}
              end
            end
          end
      }

      opts =
        c.opts
        |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, "pair-#{i}"))
        |> Keyword.put(:adapter_context, context)

      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, req}

      row = %{
        "version" => 1,
        "message_id" => req.key,
        "correlation_id" => req.key,
        "attempt_id" => req.attempt_id,
        "outcome" => outcome,
        "dispatch" => dispatch
      }

      row =
        if error,
          do: Map.put(row, "error_class", error),
          else:
            Map.merge(
              row,
              Map.take(completed(req), ["value", "value_schema_id", "value_schema_version"])
            )

      if dispatch == "not_dispatched" do
        eventually(fn -> Intent.status(pid).phase == {:Definite, :AdapterNoSend, 1} end)
        assert {:refused, :retained} = Intent.observe(pid, row)
      else
        assert {:ok, _} = Intent.observe(pid, row)
      end

      status = Intent.status(pid)

      case expected do
        :confirmed -> assert status.phase == {:Confirmed, 1}
        :disarmed -> assert status.phase == {:Definite, :AdapterNoSend, 1} and status.flags.disarmed
        :no_send -> assert status.phase == {:Definite, :AdapterNoSend, 1}
        :pending -> assert status.phase == {:Dispatched, :Fresh, 1}
      end
    end
  end

  test "task death after dispatch is unknown and never creates a no-send ground", c do
    context = %{c.context | send: fn _ -> exit(:simulated_adapter_death) end}
    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
  end

  test "initial checkpoint uncertainty and intended restart cannot silently activate", c do
    :ok = Memory.fault(c.store, :put_checkpoint, :unavailable)
    pid = owner(c.opts)
    refute Intent.status(pid).active
    assert Intent.status(pid).phase == {:Intended, :Fresh, 0}
    refute_receive {:physical_send, _, _}, 20
    GenServer.stop(pid)
    recovered = owner(c.opts)
    refute Intent.status(recovered).active
    assert {:error, :read_only} = Intent.advance(recovered, :dispatch)
  end

  test "no-replay unknown-to-provider strands and late completion is operator evidence", c do
    opts =
      c.opts
      |> Keyword.put(:binding, Elzoo.EffectIntent.TestNoReplayBinding)
      |> Keyword.put(:adapter_context, %{
        c.context
        | poll: fn _ -> {:unknown_to_provider, "trusted"} end
      })

    # The Store fold must use the same binding as the owner.
    {:ok, b} = Binding.load(Elzoo.EffectIntent.TestNoReplayBinding)

    memory =
      start_supervised!(
        Supervisor.child_spec({Memory, fold: Model.fold(b), limits: Model.limits()}, id: :no_replay)
      )

    pid = owner(Keyword.put(opts, :store, Memory.store(memory)))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    assert {:ok, :polling} = Intent.advance(pid, :poll)
    assert_receive {:physical_poll, _, _}
    eventually(fn -> Intent.status(pid).phase == {:Stranded, 1} end)
    assert {:ok, :retained} = Intent.observe(pid, completed(req))
    assert Intent.status(pid).phase == {:Stranded, 1}
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
  end

  test "late no-effect versus completion in both owner orders obeys settlement/contradiction rules",
       c do
    for first <- [:completion, :certificate] do
      parent = self()

      context = %{
        c.context
        | send: fn _ ->
            receive do
              :finish -> {:error, :timeout, "timeout"}
            end
          end,
          poll: fn _ ->
            send(parent, {:poll_waiting, self()})

            receive do
              :finish -> {:no_effect, "trusted"}
            end
          end
      }

      opts =
        c.opts
        |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, Atom.to_string(first)))
        |> Keyword.put(:adapter_context, context)

      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, req}
      assert {:ok, :polling} = Intent.advance(pid, :poll)
      assert_receive {:physical_poll, _, _}
      assert_receive {:poll_waiting, poll_pid}

      if first == :completion do
        assert {:ok, :retained} = Intent.observe(pid, completed(req))
        send(poll_pid, :finish)
        eventually(fn -> Intent.status(pid).revision == 4 end)
        assert Intent.status(pid).phase == {:Confirmed, 1}
        refute Intent.status(pid).flags.quarantined
      else
        send(poll_pid, :finish)
        eventually(fn -> Intent.status(pid).phase == {:Definite, :ProviderNoEffect, 1} end)
        assert {:ok, :retained} = Intent.observe(pid, completed(req))
        assert Intent.status(pid).flags.quarantined
        assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
      end
    end
  end

  test "paused old task can send late only under the provider replay Need; the double deduplicates",
       c do
    provider =
      start_supervised!(
        Supervisor.child_spec({Agent, fn -> %{effects: %{}, calls: 0} end}, id: :provider)
      )

    apply_effect = fn req ->
      Agent.update(provider, fn state ->
        %{
          state
          | effects: Map.put_new(state.effects, req.key, req.arguments_digest),
            calls: state.calls + 1
        }
      end)

      completed(req)
    end

    old_context = %{
      c.context
      | send: fn req ->
          receive do
            :release -> apply_effect.(req)
          end
        end
    }

    old = owner(Keyword.put(c.opts, :adapter_context, old_context))
    assert {:ok, :dispatched} = Intent.advance(old, :dispatch)
    assert_receive {:physical_send, old_task, old_req}
    GenServer.stop(old)
    assert Process.alive?(old_task)
    Agent.update(c.authority, fn _ -> :recover end)

    new_context = %{
      c.context
      | send: apply_effect,
        poll: fn _ -> {:unknown_to_provider, "trusted"} end
    }

    newer = owner(Keyword.put(c.opts, :adapter_context, new_context))
    assert {:ok, :polling} = Intent.advance(newer, :poll)
    assert_receive {:physical_poll, _, _}
    eventually(fn -> Intent.status(newer).phase == {:Definite, :ProviderReplaySafe, 1} end)
    assert {:ok, :Stop} = Intent.advance(newer, :rearm)
    assert {:ok, :dispatched} = Intent.advance(newer, :dispatch)
    assert_receive {:physical_send, _, new_req}
    assert old_req.key == new_req.key
    eventually(fn -> Intent.status(newer).phase == {:Confirmed, 2} end)
    send(old_task, :release)
    eventually(fn -> Agent.get(provider, & &1.calls) == 2 end)
    assert map_size(Agent.get(provider, & &1.effects)) == 1
    assert {:ok, :retained} = Intent.observe(newer, completed(old_req))
  end

  test "reply_to reaches only its own send request; key, arguments digest, records and checkpoint equal a plain dispatch",
       c do
    context = %{c.context | send: fn _ -> {:error, :no_send, "not sent"} end}
    opts = Keyword.put(c.opts, :adapter_context, context)
    reply_to = {self(), make_ref()}

    run = fn opts, command ->
      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, command)
      assert_receive {:physical_send, _, req}
      eventually(fn -> :sys.get_state(pid).tasks == %{} end)
      stream = Model.stream(req.key)
      {:ok, rows, _} = Store.read(opts[:store], :read, [stream, 1, 10])
      {:ok, checkpoint} = Store.read(opts[:store], :latest_checkpoint, [stream, 1])
      {pid, req, {Enum.map(rows, &{&1.sequence, &1.kind, &1.payload}), checkpoint.model}}
    end

    {pid, carried, durable} = run.(opts, {:dispatch, reply_to})
    assert carried.reply_to == reply_to
    refute inspect(Intent.status(pid)) =~ inspect(elem(reply_to, 1))
    refute inspect(:sys.get_state(pid), limit: :infinity) =~ inspect(elem(reply_to, 1))

    # The next attempt has its own address, here none.
    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, %{attempt: 2} = next}
    refute is_map_key(next, :reply_to)

    memory =
      start_supervised!({Memory, fold: Model.fold(c.binding), limits: Model.limits()}, id: :plain)

    host =
      start_supervised!({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
        id: :plain_host
      )

    plain_opts =
      Keyword.merge(opts,
        store: Memory.store(memory),
        host: {StoreHost, %{c.host | store: Memory.store(host)}}
      )

    {_, plain, plain_durable} = run.(plain_opts, :dispatch)
    assert plain == Map.delete(carried, :reply_to)
    assert plain_durable == durable
  end

  test "an Adapter that requires the original request keys works for every command without reply_to",
       c do
    pid = strict_owner(c, %{})
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    eventually(fn -> Intent.status(pid).phase == {:Definite, :AdapterNoSend, 1} end)
    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    settle_strict(pid)
  end

  test "with reply_to only send_effect sees the new key; poll, authenticate and validate_result of the same attempt do not",
       c do
    pid = strict_owner(c, %{allow_reply: true})
    assert {:ok, :dispatched} = Intent.advance(pid, {:dispatch, :first})
    assert_receive {:physical_send, _, %{attempt: 1, reply_to: :first}}
    eventually(fn -> Intent.status(pid).phase == {:Definite, :AdapterNoSend, 1} end)
    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    # The tuple form always sets the key, also for nil.
    assert {:ok, :dispatched} = Intent.advance(pid, {:dispatch, nil})
    assert_receive {:physical_send, _, %{attempt: 2, reply_to: nil}}
    settle_strict(pid)
  end

  # Attempt 1 is an attested no-send; attempt 2 stays unknown until reconciled.
  defp strict_owner(c, extra) do
    send_fun = fn
      %{attempt: 1} -> {:error, :no_send, "not sent"}
      _ -> {:error, :timeout, "timeout"}
    end

    context = c.context |> Map.put(:send, send_fun) |> Map.merge(extra)

    c.opts
    |> Keyword.merge(binding: Elzoo.EffectIntent.TestStrictBinding, adapter_context: context)
    |> owner()
  end

  defp settle_strict(pid) do
    eventually(fn -> :sys.get_state(pid).tasks == %{} end)
    assert {:Dispatched, _, 2} = Intent.status(pid).phase
    assert_received {:strict, :send_effect}
    assert {:ok, :polling} = Intent.advance(pid, :poll)
    assert_receive {:physical_poll, _, polled}
    eventually(fn -> :sys.get_state(pid).tasks == %{} end)
    assert_received {:strict, :poll}
    assert_received {:strict, :authenticate}
    assert {:ok, :retained} = Intent.observe(pid, completed(polled))
    assert_received {:strict, :validate_result}
    assert_received {:strict, :authenticate}
    assert {:Confirmed, 2} = Intent.status(pid).phase
  end

  test "transport hidden re-send negative control violates the physical-send count despite one reservation",
       c do
    context = %{
      c.context
      | send: fn req ->
          send(req.context.parent, {:physical_send, self(), req})
          {:error, :timeout, "hidden library retry"}
        end
    }

    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req1}
    assert_receive {:physical_send, _, req2}
    assert req1.attempt_id == req2.attempt_id
    assert Intent.status(pid).attempts == 1
    # The conformance condition intentionally fails for this malicious Adapter.
    refute 2 == Intent.status(pid).attempts
  end

  test "undersized Store and silent volatile fallback are refused before activation", c do
    Process.flag(:trap_exit, true)

    assert {:error, :invalid_options_or_recovery} =
             Intent.start_link(Keyword.delete(c.opts, :allow_volatile))

    for key <- Map.keys(Model.limits()) do
      limits = Map.update!(Model.limits(), key, &(&1 - 1))

      pid =
        start_supervised!(
          Supervisor.child_spec({Memory, fold: Model.fold(c.binding), limits: limits},
            id: make_ref()
          )
        )

      assert {:error, :invalid_options_or_recovery} =
               Intent.start_link(Keyword.put(c.opts, :store, Memory.store(pid)))
    end

    assert {:ok, %{revision: 0}} =
             Store.read(c.host_store, :head, [StoreHost.stream(Model.key(c.opts[:identity]))])
  end

  test "send callback cannot mint poll-only replay or no-effect authority", c do
    for kind <- [:unknown_to_provider, :no_effect] do
      context = %{c.context | send: fn _ -> {kind, "trusted"} end}
      identity = List.replace_at(c.opts[:identity], 4, Atom.to_string(kind))

      pid =
        owner(c.opts |> Keyword.put(:adapter_context, context) |> Keyword.put(:identity, identity))

      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, _}
      eventually(fn -> Intent.status(pid).revision == 3 end)
      assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
      assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
    end
  end

  test "owner keeps replay horizon after a later no-send and refuses third physical send", c do
    context = %{
      c.context
      | send: fn req ->
          if req.attempt == 1, do: {:error, :timeout, :unknown}, else: {:error, :no_send, :none}
        end,
        poll: fn _ -> {:unknown_to_provider, "trusted"} end
    }

    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    assert {:ok, :polling} = Intent.advance(pid, :poll)
    eventually(fn -> Intent.status(pid).phase == {:Definite, :ProviderReplaySafe, 1} end)
    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(pid).phase == {:Definite, :AdapterNoSend, 2} end)
    Agent.update(c.clock, fn _ -> 1101 end)
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
    assert {:error, :not_dispatchable} = Intent.advance(pid, :dispatch)
    assert Intent.status(pid).flags.replay_dependent
    refute_receive {:physical_send, _, _}, 20
  end

  test "failed initial admission stays readable and cannot act on an absent model", c do
    Application.put_env(:elzoo, :effect_intent_test_schema, nil)
    pid = owner(c.opts)
    assert %{phase: :absent, active: false, revision: 0} = Intent.status(pid)
    assert {:error, :read_only} = Intent.advance(pid, :dispatch)
    assert {:error, :read_only} = Intent.observe(pid, %{})
    refute_receive {:physical_send, _, _}, 20
  end

  @tag timeout: 120_000
  test "known-attempt refusals fill only optional capacity and reserved settlement/contradiction still commit",
       c do
    assert Policy.initial() == {:State, :Empty, false, false, false, false, 0, []}
    context = %{c.context | poll: fn _ -> {:no_effect, "trusted"} end}
    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    invalid = put_in(completed(req), ["value", "digest"], <<0::256>>)

    for _ <- 1..257 do
      assert {:refused, :retained} = Intent.observe(pid, invalid)
    end

    assert %{phase: {:Dispatched, :Fresh, 1}, evidence: 257, active: true} = Intent.status(pid)
    assert {:not_retained, :capacity} = Intent.observe(pid, invalid)
    assert Intent.status(pid).active
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)

    assert {:ok, :polling} = Intent.advance(pid, :poll)
    assert_receive {:physical_poll, _, _}
    eventually(fn -> Intent.status(pid).phase == {:Definite, :ProviderNoEffect, 1} end)
    assert Intent.status(pid).evidence == 258
    assert {:ok, :retained} = Intent.observe(pid, completed(req))
    assert Intent.status(pid).flags.quarantined
    assert Intent.status(pid).evidence == 259
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
    GenServer.stop(pid)
    Agent.update(c.authority, fn _ -> :recover end)
    recovered = owner(c.opts)
    assert Intent.status(recovered).flags.quarantined
    assert Intent.status(recovered).evidence == 259
    assert {:error, :not_rearmable} = Intent.advance(recovered, :rearm)
  end

  test "optional refusal saturation never blocks a subsequent permitted rearm and dispatch", c do
    context = %{c.context | poll: fn _ -> {:no_effect, "trusted"} end}
    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    invalid = put_in(completed(req), ["value", "digest"], <<0::256>>)

    for _ <- 1..257, do: assert({:refused, :retained} = Intent.observe(pid, invalid))
    assert {:not_retained, :capacity} = Intent.observe(pid, invalid)

    assert {:ok, :polling} = Intent.advance(pid, :poll)
    assert_receive {:physical_poll, _, _}
    eventually(fn -> Intent.status(pid).phase == {:Definite, :ProviderNoEffect, 1} end)

    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req2}
    assert req2.attempt == 2
  end

  test "public observations cannot forge internal mapped or poll authority", c do
    pid = owner(c.opts)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).revision == 3 end)

    no_send =
      completed(req)
      |> Map.drop(["value", "value_schema_id", "value_schema_version"])
      |> Map.merge(%{
        "outcome" => "timed_out",
        "dispatch" => "not_dispatched",
        "error_class" => "retryable"
      })

    for forged <- [
          {:from_adapter, 1, {:mapped, no_send, :forged}},
          {:from_adapter, 1, {:unknown_to_provider, "trusted"}},
          {:from_adapter, 1, {:observed, {:no_effect, "trusted"}}},
          {:mapped, no_send, :forged}
        ] do
      assert {:error, :invalid_observation} = Intent.observe(pid, forged)
      assert {:error, :invalid_observation} = GenServer.call(pid, {:observe, forged})
    end

    assert Intent.status(pid).revision == 3
    assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
  end

  test "raw Adapter return cannot impersonate the owner's private mapped result", c do
    context = %{
      c.context
      | send: fn req ->
          no_send =
            completed(req)
            |> Map.drop(["value", "value_schema_id", "value_schema_version"])
            |> Map.merge(%{
              "outcome" => "timed_out",
              "dispatch" => "not_dispatched",
              "error_class" => "retryable"
            })

          {:mapped, no_send, :forged}
        end
    }

    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
  end

  test "undeclared and malformed Adapter returns retain refusal but never settlement authority",
       c do
    values = [{:error, :undeclared, :detail}, :junk, %{}, {:observed, {:no_effect, "trusted"}}]

    for {value, i} <- Enum.with_index(values) do
      context = %{c.context | send: fn _ -> value end}

      opts =
        c.opts
        |> Keyword.put(:adapter_context, context)
        |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, "invalid-#{i}"))

      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, _}
      eventually(fn -> Intent.status(pid).revision == 3 end)
      assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
      assert Intent.status(pid).evidence == 1
      assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
    end
  end

  test "F1 saturated refusals cannot starve replay grounding or no-replay stranding", c do
    for {binding_module, expected, label} <- [
          {TestBinding, {:Definite, :ProviderReplaySafe, 1}, "replay"},
          {Elzoo.EffectIntent.TestNoReplayBinding, {:Stranded, 1}, "no-replay"}
        ] do
      {:ok, binding} = Binding.load(binding_module)

      memory =
        start_supervised!(
          Supervisor.child_spec({Memory, fold: Model.fold(binding), limits: Model.limits()},
            id: make_ref()
          )
        )

      context = %{c.context | poll: fn _ -> {:unknown_to_provider, "trusted"} end}

      opts =
        c.opts
        |> Keyword.put(:binding, binding_module)
        |> Keyword.put(:store, Memory.store(memory))
        |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, label))
        |> Keyword.put(:adapter_context, context)

      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, req}
      eventually(fn -> Intent.status(pid).revision == 3 end)
      invalid = put_in(completed(req), ["value", "digest"], <<0::256>>)
      for _ <- 1..257, do: assert({:refused, :retained} = Intent.observe(pid, invalid))
      assert {:not_retained, :capacity} = Intent.observe(pid, invalid)
      assert {:ok, :polling} = Intent.advance(pid, :poll)
      eventually(fn -> Intent.status(pid).phase == expected end)
      assert Intent.status(pid).evidence == 258
      assert Intent.status(pid).active

      recovered =
        Elzoo.Checkpoint.recover(
          Memory.store(memory),
          Model.stream(req.key),
          Model.fold(binding),
          1,
          &Model.decode(&1, binding)
        )

      assert Map.has_key?(recovered.model.evidence, {1, :settlement})
      assert Policy.phase(recovered.model.policy) == expected
    end
  end

  test "F1 saturated refusals reserve a deadline strand and failed grounding halts", c do
    pid = owner(c.opts)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    invalid = put_in(completed(req), ["value", "digest"], <<0::256>>)
    for _ <- 1..257, do: assert({:refused, :retained} = Intent.observe(pid, invalid))
    Agent.update(c.clock, fn _ -> 5100 end)
    assert {:ok, :Reconcile} = Intent.advance(pid, :expire)
    assert Intent.status(pid).phase == {:Stranded, 1}
    assert Intent.status(pid).evidence == 258
    revision = Intent.status(pid).revision
    assert {:ok, _} = Intent.advance(pid, :expire)
    assert Intent.status(pid).revision == revision

    Agent.update(c.clock, fn _ -> 100 end)
    context = %{c.context | poll: fn _ -> {:unknown_to_provider, "trusted"} end}

    opts =
      c.opts
      |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, "failed-ground"))
      |> Keyword.put(:adapter_context, context)

    second = owner(opts)
    assert {:ok, :dispatched} = Intent.advance(second, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(second).revision == 3 end)
    :ok = Memory.fault(c.store, :append, :unavailable)
    assert {:ok, :polling} = Intent.advance(second, :poll)
    eventually(fn -> not Intent.status(second).active end)
    assert Intent.status(second).phase == {:Dispatched, :Fresh, 1}
    assert {:error, :read_only} = Intent.advance(second, :rearm)
  end

  defp wait_intent_tasks(pid, remaining \\ 1000)
  defp wait_intent_tasks(pid, 0), do: assert(map_size(:sys.get_state(pid).tasks) == 0)

  defp wait_intent_tasks(pid, remaining) do
    if map_size(:sys.get_state(pid).tasks) == 0 do
      :ok
    else
      Process.sleep(1)
      wait_intent_tasks(pid, remaining - 1)
    end
  end

  @tag timeout: 120_000
  test "F1 4090 pending polls preserve replay, another reservation and recovery expiry", c do
    response =
      start_supervised!(Supervisor.child_spec({Agent, fn -> :pending end}, id: :poll_response))

    context = %{c.context | poll: fn _ -> {Agent.get(response, & &1), "trusted"} end}
    pid = owner(Keyword.put(c.opts, :adapter_context, context))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, req}
    eventually(fn -> Intent.status(pid).revision == 3 end)
    for _ <- 1..100, do: assert({:ok, _} = Intent.advance(pid, :expire))
    assert Intent.status(pid).revision == 3

    for _ <- 1..4090 do
      assert {:ok, :polling} = Intent.advance(pid, :poll)
      assert_receive {:physical_poll, _, _}
      wait_intent_tasks(pid)
    end

    assert Intent.status(pid).revision < 2000

    snapshot =
      Elzoo.Checkpoint.recover(
        c.store,
        Model.stream(req.key),
        Model.fold(c.binding),
        1,
        &Model.decode(&1, c.binding)
      )

    assert snapshot.model.pending + snapshot.model.unavailable == Model.routine_budget()

    timeout =
      completed(req)
      |> Map.drop(["value", "value_schema_id", "value_schema_version"])
      |> Map.merge(%{
        "outcome" => "timed_out",
        "dispatch" => "unknown",
        "error_class" => "retryable"
      })

    assert {:not_retained, :routine_budget} = Intent.observe(pid, timeout)
    Agent.update(response, fn _ -> :unknown_to_provider end)
    assert {:ok, :polling} = Intent.advance(pid, :poll)
    eventually(fn -> Intent.status(pid).phase == {:Definite, :ProviderReplaySafe, 1} end)
    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, _, second}
    assert second.key == req.key
    wait_intent_tasks(pid)
    Agent.update(c.clock, fn _ -> 5100 end)
    assert {:ok, :Reconcile} = Intent.advance(pid, :expire)
    assert Intent.status(pid).phase == {:Stranded, 2}
    GenServer.stop(pid)
    recovered = owner(Keyword.put(c.opts, :adapter_context, context))
    assert Intent.status(recovered).phase == {:Stranded, 2}
    refute Intent.status(recovered).active
  end

  test "F2 public no-send during an in-flight no-replay send cannot settle or dispatch again", c do
    {:ok, binding} = Binding.load(Elzoo.EffectIntent.TestNoReplayBinding)

    memory =
      start_supervised!(
        Supervisor.child_spec({Memory, fold: Model.fold(binding), limits: Model.limits()},
          id: :f2_no_replay
        )
      )

    context = %{
      c.context
      | send: fn _ ->
          receive do
            :attested_no_send -> {:error, :no_send, :attested_no_bytes}
          end
        end
    }

    opts =
      c.opts
      |> Keyword.put(:binding, Elzoo.EffectIntent.TestNoReplayBinding)
      |> Keyword.put(:store, Memory.store(memory))
      |> Keyword.put(:adapter_context, context)

    pid = owner(opts)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, send_task, req}
    assert Process.alive?(send_task)

    no_send =
      completed(req)
      |> Map.drop(["value", "value_schema_id", "value_schema_version"])
      |> Map.merge(%{
        "outcome" => "timed_out",
        "dispatch" => "not_dispatched",
        "error_class" => "retryable"
      })

    # Preserve the formerly accepted public case as an explicit refusal control.
    assert {:refused, :retained} = Intent.observe(pid, no_send)
    assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
    assert Intent.status(pid).evidence == 1
    assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
    assert {:error, :not_dispatchable} = Intent.advance(pid, :dispatch)
    assert Process.alive?(send_task)
    refute_receive {:physical_send, _, _}, 20

    # Only the declared, attested typed return from that send grants no-send.
    send(send_task, :attested_no_send)
    eventually(fn -> Intent.status(pid).phase == {:Definite, :AdapterNoSend, 1} end)
    wait_intent_tasks(pid)
    refute Process.alive?(send_task)
    assert {:ok, :Stop} = Intent.advance(pid, :rearm)
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    assert_receive {:physical_send, second_task, second}
    assert second.key == req.key
    assert second.arguments_digest == req.arguments_digest
    assert second.attempt == 2
    refute second.attempt_id == req.attempt_id
    send(second_task, :attested_no_send)
    eventually(fn -> Intent.status(pid).phase == {:Definite, :AdapterNoSend, 2} end)
  end

  test "F2 raw send and poll no-send Envelopes never confer typed send authority", c do
    no_send = fn req ->
      completed(req)
      |> Map.drop(["value", "value_schema_id", "value_schema_version"])
      |> Map.merge(%{
        "outcome" => "timed_out",
        "dispatch" => "not_dispatched",
        "error_class" => "retryable"
      })
    end

    for source <- [:send, :poll] do
      context = Map.put(c.context, source, no_send)

      opts =
        c.opts
        |> Keyword.put(:adapter_context, context)
        |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, "f2-#{source}"))

      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, _}
      wait_intent_tasks(pid)

      if source == :poll do
        assert {:ok, :polling} = Intent.advance(pid, :poll)
        assert_receive {:physical_poll, _, _}
        wait_intent_tasks(pid)
      end

      assert Intent.status(pid).phase == {:Dispatched, :Fresh, 1}
      assert Intent.status(pid).evidence == 1
      assert {:error, :not_rearmable} = Intent.advance(pid, :rearm)
      assert {:error, :not_dispatchable} = Intent.advance(pid, :dispatch)
      refute_receive {:physical_send, _, _}, 20
    end
  end

  test "Wave 2: Model.evidence/4 and EffectIntent owner fingerprint opaque adapter details and correlated refusals without crashing",
       c do
    ref = make_ref()

    opaque = %{
      ref: ref,
      pid: self(),
      fun: fn x -> x end,
      bits: <<1::1, 0::2>>,
      improper: [:head | :tail]
    }

    ev = Model.evidence(:PermanentNoSend, 1, 100, opaque)
    assert is_binary(ev)
    assert byte_size(ev) <= 512
    assert ev == Model.evidence(:PermanentNoSend, 1, 100, opaque)

    # 1. Mapped permanent no-send error carrying an opaque reference/PID detail.
    ctx1 = %{c.context | send: fn _ -> {:error, :permanent, {:corr, ref, self()}} end}

    opts1 =
      c.opts
      |> Keyword.put(:adapter_context, ctx1)
      |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, "opaque-no-send"))

    pid1 = owner(opts1)
    assert {:ok, :dispatched} = Intent.advance(pid1, :dispatch)
    assert_receive {:physical_send, _, _}
    eventually(fn -> Intent.status(pid1).phase == {:Definite, :AdapterNoSend, 1} end)
    assert Intent.status(pid1).evidence == 1

    # 2. Correlated but invalid envelope carrying an opaque reference in value (retain_refusal path).
    ctx2 = %{
      c.context
      | send: fn req -> Map.put(completed(req), "value", %{"corr" => ref}) end
    }

    opts2 =
      c.opts
      |> Keyword.put(:adapter_context, ctx2)
      |> Keyword.put(:identity, List.replace_at(c.opts[:identity], 4, "opaque-refused"))

    pid2 = owner(opts2)
    assert {:ok, :dispatched} = Intent.advance(pid2, :dispatch)
    assert_receive {:physical_send, _, _}
    wait_intent_tasks(pid2)
    assert Intent.status(pid2).phase == {:Dispatched, :Fresh, 1}
    assert Intent.status(pid2).evidence == 1
  end

  test "Wave 5: reopens historical journal-only and checkpointed intents with >256 optional entries, refuses new optional admissions, and settles priority completion",
       c do
    alias Elzoo.{Checkpoint, DurableLog}

    for mode <- [:journal_only, :checkpointed] do
      store_pid =
        start_supervised!(
          Supervisor.child_spec(
            {Memory, fold: Model.fold(c.binding), limits: Model.limits()},
            id: {:hist_store, mode}
          )
        )

      store = Memory.store(store_pid)

      host_pid =
        start_supervised!(
          Supervisor.child_spec(
            {Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
            id: {:hist_host, mode}
          )
        )

      host_store = Memory.store(host_pid)

      authority =
        start_supervised!(Supervisor.child_spec({Agent, fn -> :fresh end}, id: {:hist_auth, mode}))

      host = %{
        store: host_store,
        authorize: fn _, generation ->
          case Agent.get(authority, & &1) do
            :fresh -> :fresh
            :recover -> {:recovered, generation}
            _ -> :deny
          end
        end
      }

      opts =
        c.opts
        |> Keyword.put(:store, store)
        |> Keyword.put(:host, {StoreHost, host})
        |> Keyword.put(:identity, ["tenant", "account", "test", "refund", "hist-#{mode}"])

      pid = owner(opts)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      assert_receive {:physical_send, _, req}, 5_000
      wait_intent_tasks(pid)
      stream = Model.stream(Intent.status(pid).key)
      GenServer.stop(pid)

      # Append 301 historical :Refused observations directly to the journal (1 priority +
      # 300 optional entries, exceeding the new 256 live optional cap).
      {:ok, %{revision: rev}} = Store.read(store, :head, [stream])

      {:ok, writer} =
        DurableLog.Writer.start_link(
          store: store,
          stream: stream,
          fold: Model.fold(c.binding),
          limits: Model.limits(),
          checkpoint: %{
            fold_version: 1,
            decode: &Model.decode(&1, c.binding),
            recover: &Checkpoint.recover/5,
            take: &Checkpoint.take/4
          }
        )

      final_rev =
        Enum.reduce(1..301, rev, fn i, cur_rev ->
          delta =
            Model.transition(:Refused, 1, 100, %{
              evidence: Model.evidence(:Refused, 1, 100, {:historical, i})
            })

          {:committed, next_rev} =
            DurableLog.Writer.append(writer, [{"intent", 1, Model.binary(delta)}], [])

          assert next_rev == cur_rev + 1
          next_rev
        end)

      assert final_rev == rev + 301

      if mode == :checkpointed do
        assert {:committed, ^final_rev} = Checkpoint.take(writer, stream, 1, &Model.encode/1)

        assert {:ok, %{sequence: ^final_rev}} =
                 Store.read(store, :latest_checkpoint, [stream, 1])
      end

      GenServer.stop(writer)

      # Reopen owner after restart: both journal-only and checkpointed historical intents must recover.
      Agent.update(authority, fn _ -> :recover end)
      reopened = owner(opts)

      assert %{active: true, phase: {:Dispatched, :Fresh, 1}, revision: ^final_rev} =
               Intent.status(reopened)

      # Live admission of a 301st optional refusal must be refused by the 256 optional cap.
      bad_correlated = Map.put(completed(req), "outcome", "invalid_outcome")
      assert {:not_retained, :capacity} = Intent.observe(reopened, bad_correlated)
      assert Intent.status(reopened).active

      # Priority settlement on the reopened intent must still succeed cleanly.
      assert {:ok, :retained} = Intent.observe(reopened, completed(req))
      assert %{phase: {:Confirmed, 1}, evidence: 302} = Intent.status(reopened)
      GenServer.stop(reopened)
    end
  end

  test "R9-15 struct observe does not crash owner; Model.valid? rejects floats/anchor mismatch; non-integer store limits refuse",
       ctx do
    {:ok, pid} = Intent.start_link(ctx.opts)
    assert Process.alive?(pid)

    # 1. Struct observation returns {:error, :invalid_observation} without crashing GenServer
    assert {:error, :invalid_observation} = Intent.observe(pid, %URI{})
    assert Process.alive?(pid)
    assert %{active: true} = Intent.status(pid)

    # 2. Model.valid?/1 rejects float version, float attempt index, non-nil anchor with empty attempts,
    #    improper attempts list, and struct evidence map.
    m = :sys.get_state(pid).snapshot.model
    assert Model.valid?(m)
    refute Model.valid?(%{m | version: 1.0})
    refute Model.valid?(%{m | anchor: 100})
    refute Model.valid?(%{m | evidence: %URI{}})
    refute Model.valid?(%{m | attempts: [{1, "a", <<0::256>>, m.binding, 100} | :bad]})

    # Advance once so we have a real 1-attempt model, then mutate attempt index to float 1.0
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    m1 = :sys.get_state(pid).snapshot.model
    assert Model.valid?(m1)
    [{1, s, a, b, t}] = m1.attempts
    refute Model.valid?(%{m1 | attempts: [{1.0, s, a, b, t}]})
    refute Model.valid?(%{m1 | anchor: t * 1.0})

    # 3. Non-integer (nil) store limits and struct store opts/limits must not bypass >= v
    Process.flag(:trap_exit, true)
    {mod, store_opts} = ctx.opts[:store]
    nil_limits = Map.new(Model.limits(), fn {k, _} -> {k, nil} end)

    bad_stores = [
      {mod, Map.put(store_opts, :limits, nil_limits)},
      {mod, Map.put(store_opts, :limits, %URI{})},
      {mod, %URI{}}
    ]

    for bad_store <- bad_stores do
      assert {:error, :invalid_options_or_recovery} =
               Intent.start_link(Keyword.put(ctx.opts, :store, bad_store))
    end
  end

  test "R12-4: Model.valid_identity?/1 and EffectIntent.start_link/1 reject improper identity lists without crashing",
       ctx do
    Process.flag(:trap_exit, true)

    assert {:ok, valid_pid} = Intent.start_link(ctx.opts)
    GenServer.stop(valid_pid)

    for bad <- [["a" | :bad], ["a", "b", "c", "d" | "e"], ["a", "b", "c", "d", "e" | :tail]] do
      refute Model.valid_identity?(bad)

      assert {:error, :invalid_options_or_recovery} =
               Intent.start_link(Keyword.put(ctx.opts, :identity, bad))
    end
  end

  test "start_link/1 rejects duplicate/unknown keys, invalid allow_volatile/host, and boolean module/supervisor atoms",
       ctx do
    Process.flag(:trap_exit, true)

    for bad <- [
          ctx.opts ++ [deadline: 6000],
          ctx.opts ++ [unexpected_opt: true],
          Keyword.put(ctx.opts, :allow_volatile, :yes),
          Keyword.put(ctx.opts, :binding, true),
          Keyword.put(ctx.opts, :binding, false),
          Keyword.put(ctx.opts, :binding, nil),
          Keyword.put(ctx.opts, :store, {true, elem(ctx.opts[:store], 1)}),
          Keyword.put(ctx.opts, :store, {false, elem(ctx.opts[:store], 1)}),
          Keyword.put(ctx.opts, :store, {nil, elem(ctx.opts[:store], 1)}),
          Keyword.put(ctx.opts, :host, :bogus),
          Keyword.put(ctx.opts, :host, {true, %{}}),
          Keyword.put(ctx.opts, :host, {false, %{}}),
          Keyword.put(ctx.opts, :host, {nil, %{}}),
          Keyword.put(ctx.opts, :task_supervisor, true),
          Keyword.put(ctx.opts, :task_supervisor, false),
          Keyword.put(ctx.opts, :task_supervisor, 123),
          Keyword.put(ctx.opts, :task_supervisor, {:via, true, :sup})
        ] do
      assert {:error, :invalid_options_or_recovery} = Intent.start_link(bad)
    end

    assert {:ok, read_only_pid} = Intent.start_link(Keyword.put(ctx.opts, :host, nil))
    refute Intent.status(read_only_pid).active
    GenServer.stop(read_only_pid)
  end
end

defmodule Elzoo.EffectIntent.HistoryTest do
  use ExUnit.Case, async: false

  alias Elzoo.DurableLog.{Memory, Store}
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.{Model, StoreHost, TestBinding}

  # Only the fixture uses the production fold. The oracle below works from the
  # command history and the adapter contract, without replaying production rows.
  defmodule Expected do
    defstruct phase: {:Intended, :Fresh, 0},
              active: true,
              attempts: 0,
              sends: [],
              outcomes: [],
              held: [],
              epoch: 0,
              contradicted: nil,
              now: 100,
              anchor: nil,
              dependent: false,
              frozen: false,
              revisions: 0

    def step(s, :read_only), do: %{s | active: false, epoch: s.epoch + 1}
    def step(s, :recover), do: %{s | active: true, epoch: s.epoch + 1}
    def step(s, :compete), do: s |> step(:recover) |> step(:send)
    def step(%{held: []} = s, :release), do: s

    def step(%{held: [{n, epoch} | rest]} = s, :release) do
      next = %{s | held: rest}
      if s.active and not s.frozen and epoch == s.epoch, do: complete(next, n), else: next
    end

    def step(s, {:time, t}), do: %{s | now: max(s.now, t)}
    def step(%{active: false} = s, _), do: s
    def step(%{frozen: true} = s, _), do: s

    def step(s, event) when event in [:send, :hold, :no_bytes, :parallel, :uncertain] do
      case s.phase do
        {:Intended, origin, _} ->
          if room?(s) and live?(s) do
            n = s.attempts + 1

            reserved = %{
              s
              | attempts: n,
                outcomes: s.outcomes ++ [:pending],
                anchor: s.anchor || s.now,
                phase: {:Dispatched, origin, n}
            }

            case event do
              :hold -> %{reserved | sends: s.sends ++ [n], held: s.held ++ [{n, s.epoch}]}
              :uncertain -> %{reserved | active: false}
              :no_bytes -> settle(%{reserved | sends: s.sends ++ [n]}, :AdapterNoSend)
              _ -> %{reserved | sends: s.sends ++ [n]}
            end
          else
            s
          end

        _ ->
          s
      end
    end

    def step(%{phase: {:Dispatched, _, _}} = s, :no_effect), do: settle(s, :ProviderNoEffect)

    def step(%{phase: {:Dispatched, _, n}} = s, :unknown) do
      if replay_fits?(s), do: settle(s, :ProviderReplaySafe), else: %{s | phase: {:Stranded, n}}
    end

    def step(%{phase: {:Definite, ground, n}} = s, :rearm) do
      if room?(s) and live?(s) and (ground != :ProviderReplaySafe or replay_fits?(s)) do
        %{
          s
          | phase: {:Intended, {:After, ground}, n},
            dependent: s.dependent or ground == :ProviderReplaySafe
        }
      else
        s
      end
    end

    def step(%{phase: {:Dispatched, _, n}, now: t} = s, :expire) when t >= 5100,
      do: %{s | phase: {:Stranded, n}}

    def step(s, event) when event in [:oldest, :newest] do
      target = if event == :oldest, do: List.first(s.sends), else: List.last(s.sends)

      complete(s, target)
    end

    def step(s, :revise) do
      if (match?({:Intended, _, _}, s.phase) or match?({:Definite, _, _}, s.phase)) and
           Enum.all?(s.outcomes, &(&1 == :AdapterNoSend)) and room?(s) and not s.dependent do
        %{s | revisions: s.revisions + 1}
      else
        s
      end
    end

    def step(s, _event), do: s

    defp complete(s, target) do
      cond do
        target == nil ->
          s

        Enum.any?(Enum.drop(s.outcomes, target - 1), &(&1 in [:ProviderNoEffect, :AdapterNoSend])) ->
          %{s | frozen: true, contradicted: target}

        match?({:Stranded, _}, s.phase) ->
          s

        true ->
          %{s | phase: {:Confirmed, s.attempts}}
      end
    end

    defp settle(s, ground),
      do: %{
        s
        | phase: {:Definite, ground, s.attempts},
          outcomes: List.replace_at(s.outcomes, -1, ground)
      }

    defp room?(s), do: s.attempts + s.revisions < 256
    defp live?(s), do: s.now < 5000 and (not s.dependent or replay_fits?(s))
    defp replay_fits?(s), do: s.now + 110 <= s.anchor + 1000
  end

  @alphabet [:send, :no_bytes, :rearm, :read_only]
  @events @alphabet ++
            [
              :hold,
              :release,
              :no_effect,
              :unknown,
              :oldest,
              :newest,
              :recover,
              :parallel,
              :uncertain,
              :expire,
              :revise,
              {:time, 990},
              {:time, 991},
              {:time, 4999},
              {:time, 5000},
              {:time, 5100}
            ]

  @tag :intent_history
  @tag timeout: 120_000
  test "bounded histories agree with the owner, its reservation checkpoints and physical sends" do
    seed = System.get_env("ELZOO_INTENT_SEED", "604") |> String.to_integer()
    soak = System.get_env("ELZOO_INTENT_SOAK") == "1"
    count = if soak, do: 512, else: 24
    length = if soak, do: 64, else: 12

    directed = [
      [:hold, :no_effect, :rearm, :send, :release, :read_only, :recover],
      [:hold, :unknown, :rearm, :hold, :release, :release],
      [:hold, :recover, :release],
      [:send, :read_only, :send, :recover, :parallel],
      [:uncertain, :recover, :send],
      [:no_bytes, :rearm, :send, :oldest, :read_only, :recover, :rearm],
      [:send, :unknown, :rearm, :parallel, :oldest, :oldest],
      [:send, :no_effect, :rearm, :no_bytes, :newest],
      [:send, :unknown, {:time, 990}, :rearm, {:time, 991}, :send],
      [{:time, 4999}, :send, {:time, 5100}, :expire, :recover],
      [{:time, 5000}, :send],
      [:parallel],
      [:compete, :send],
      [:send, :compete],
      List.duplicate(:revise, 255) ++ [:no_bytes, :rearm, :send]
    ]

    pairs = for a <- @events, b <- @events, do: [a, b]
    triples = for a <- @alphabet, b <- @alphabet, c <- @alphabet, do: [a, b, c]
    :rand.seed(:exsss, {seed, 604, 1})
    random = for _ <- 1..count, do: Enum.map(1..length, fn _ -> Enum.random(@events) end)

    histories = directed ++ pairs ++ triples ++ random
    started = System.monotonic_time(:millisecond)

    coverage =
      Enum.reduce(histories, MapSet.new(), fn events, seen ->
        case run_history(events) do
          {:ok, covered} ->
            MapSet.union(seen, covered)

          {:failure, invariant, history, _, _} ->
            minimal = minimize(history, invariant)
            {:failure, ^invariant, _, expected, got} = run_history(minimal)
            path = Path.relative_to_cwd(__ENV__.file)

            flunk(
              "invariant=#{inspect(invariant)} seed=#{seed} replay with ELZOO_INTENT_SEED=#{seed} ELZOO_INTENT_SOAK=#{if soak, do: 1, else: 0} mix test --only intent_history #{path}\n" <>
                "minimal failing subsequence=#{inspect(minimal, limit: :infinity)}\nexpected=#{inspect(expected)} got=#{inspect(got)}"
            )
        end
      end)

    elapsed = System.monotonic_time(:millisecond) - started

    IO.puts(
      "EffectIntent histories=#{length(histories)} commands=#{Enum.sum(Enum.map(histories, &length/1))} phase_event_transitions=#{MapSet.size(coverage)} seed=#{seed} elapsed_ms=#{elapsed}"
    )

    if System.get_env("ELZOO_INTENT_COVERAGE") == "1" do
      for {{active, phase, next_active, next_phase}, edges} <-
            coverage |> Enum.group_by(fn {a, p, _, b, q} -> {a, p, b, q} end) |> Enum.sort() do
        events = edges |> Enum.map(&elem(&1, 2)) |> Enum.sort()

        IO.puts(
          "EffectIntent edge #{inspect({active, phase})} -> #{inspect({next_active, next_phase})} on #{inspect(events)}"
        )
      end
    end
  end

  # Deletion-minimal for the same assertion, with fresh owners and stores on
  # each replay. Reduce complete chunks first, including alternate prefixes.
  defp minimize(history, invariant),
    do: reduce_chunks(history, invariant, max(div(length(history), 2), 1))

  defp reduce_chunks(history, invariant, size) do
    shorter =
      Enum.find_value(0..(length(history) - 1)//1, fn i ->
        candidate = Enum.take(history, i) ++ Enum.drop(history, i + size)

        case run_history(candidate) do
          {:failure, ^invariant, prefix, _, _} -> {:found, prefix}
          _ -> nil
        end
      end)

    case shorter do
      {:found, seq} -> reduce_chunks(seq, invariant, min(size, max(length(seq), 1)))
      nil when size == 1 -> history
      nil -> reduce_chunks(history, invariant, max(div(size, 2), 1))
    end
  end

  defp run_history(events) do
    try do
      tree =
        guarded([], fn ->
          {:ok, tree} = Supervisor.start_link([], strategy: :one_for_one)
          tree
        end)

      try do
        first =
          guarded([], fn ->
            r = fixture(tree)
            check(r, %Expected{})
            r
          end)

        {_, _, _, seen} =
          Enum.reduce(events, {first, %Expected{}, [], MapSet.new()}, fn event,
                                                                         {r, before, prefix, seen} ->
            guarded(Enum.reverse([event | prefix]), fn ->
              next = Expected.step(before, event)
              r = execute(r, before, event)
              idle(r)
              check(r, next)
              edge = {before.active, elem(before.phase, 0), event, next.active, elem(next.phase, 0)}
              {r, next, [event | prefix], MapSet.put(seen, edge)}
            end)
          end)

        {:ok, seen}
      after
        guarded(events, fn -> Supervisor.stop(tree) end)
        flush_notifications()
      end
    catch
      {:failure, _, _, _, _} = failure -> failure
    end
  end

  defp guarded(prefix, fun) do
    fun.()
  rescue
    error ->
      [{module, function, _, _} | _] = __STACKTRACE__

      throw(
        {:failure, {:exception, error.__struct__, module, function}, prefix, :ok,
         Exception.message(error)}
      )
  catch
    {:mismatch, tag, want, got} -> throw({:failure, tag, prefix, want, got})
    kind, reason -> throw({:failure, {kind, exit_class(reason)}, prefix, :ok, reason})
  end

  defp exit_class({reason, _}), do: exit_class(reason)
  defp exit_class(reason) when is_atom(reason), do: reason
  defp exit_class(_), do: :unexpected

  defp child(tree, spec) do
    {:ok, pid} =
      Supervisor.start_child(tree, Supervisor.child_spec(spec, id: make_ref(), restart: :temporary))

    pid
  end

  defp fixture(tree) do
    store =
      Memory.store(child(tree, {Memory, fold: Intent.fold(TestBinding), limits: Intent.limits()}))

    markers =
      Memory.store(child(tree, {Memory, fold: StoreHost.fold(), limits: StoreHost.limits()}))

    control = child(tree, {Agent, fn -> %{now: 100, mode: :fresh, response: :send, calls: []} end})
    pool = child(tree, {Task.Supervisor, []})

    host = %{
      store: markers,
      authorize: fn _, g ->
        case Agent.get(control, & &1.mode) do
          :recover -> {:recovered, g}
          mode -> mode
        end
      end
    }

    ctx = %{
      parent: self(),
      send: fn req ->
        stream = Model.stream(req.key)
        {:ok, checkpoint} = Store.read(store, :latest_checkpoint, [stream, 1])
        {:ok, head} = Store.read(store, :head, [stream])
        {:ok, row, _} = Store.read(store, :read_at, [stream, checkpoint.sequence])
        {:ok, reservation} = Model.decode_term(row.payload, 131_072)

        response =
          Agent.get_and_update(control, fn s ->
            {s.response,
             %{s | calls: [{req, checkpoint.sequence, head.revision, reservation} | s.calls]}}
          end)

        case response do
          :hold ->
            send(req.context.parent, {:held, req.attempt, self()})

            receive do
              :return_completion -> completion(req)
            end

          :no_bytes ->
            {:error, :no_send, "none"}

          _ ->
            {:error, :timeout, "unknown"}
        end
      end,
      poll: fn _ ->
        result = Agent.get(control, & &1.response)
        {if(result == :unknown, do: :unknown_to_provider, else: :no_effect), "trusted"}
      end
    }

    opts = [
      binding: TestBinding,
      identity: ["tenant", "account", "test", "refund", "checker"],
      arguments: "args",
      deadline: 5000,
      clock: fn -> Agent.get(control, & &1.now) end,
      store: store,
      host: {StoreHost, host},
      adapter_context: ctx,
      task_supervisor: pool,
      allow_volatile: true
    ]

    %{
      tree: tree,
      opts: opts,
      store: store,
      control: control,
      held: [],
      pid: child(tree, {Intent, opts})
    }
  end

  defp execute(r, _s, {:time, t}) do
    Agent.update(r.control, &%{&1 | now: max(t, &1.now)})
    r
  end

  defp execute(r, _s, event) when event in [:read_only, :recover] do
    ref = Process.monitor(r.pid)
    Process.exit(r.pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      2000 -> throw({:mismatch, :owner_exit, :down, :still_alive})
    end

    Agent.update(r.control, &%{&1 | mode: event})
    %{r | pid: child(r.tree, {Intent, r.opts})}
  end

  defp execute(r, _s, :compete) do
    GenServer.stop(r.pid)
    parent = self()
    gate = make_ref()
    {StoreHost, host} = r.opts[:host]

    barrier = fn _, generation ->
      send(parent, {gate, self()})

      receive do
        {^gate, :proceed} -> {:recovered, generation}
      after
        2000 -> :deny
      end
    end

    # Separate supervisors allow both real owners to run init concurrently.
    opts = Keyword.put(r.opts, :host, {StoreHost, %{host | authorize: barrier}})

    contenders =
      for _ <- 1..2 do
        pool = child(r.tree, {DynamicSupervisor, strategy: :one_for_one})

        Task.Supervisor.async_nolink(r.opts[:task_supervisor], fn ->
          DynamicSupervisor.start_child(
            pool,
            Supervisor.child_spec({Intent, opts}, restart: :temporary)
          )
        end)
      end

    waiting =
      for _ <- contenders do
        receive do
          {^gate, worker} -> worker
        after
          2000 -> throw({:mismatch, :activation_barrier, :both_waiting, :timeout})
        end
      end

    Enum.each(waiting, &send(&1, {gate, :proceed}))

    owners =
      Enum.map(contenders, fn task ->
        {:ok, pid} = Task.await(task)
        pid
      end)

    active = Enum.filter(owners, &Intent.status(&1).active)
    equal(:single_active_owner, 1, length(active))
    [winner] = active
    Agent.update(r.control, &%{&1 | response: :send})

    calls =
      for pid <- owners,
          do:
            {pid,
             Task.Supervisor.async_nolink(r.opts[:task_supervisor], fn ->
               Intent.advance(pid, :dispatch)
             end)}

    for {pid, task} <- calls do
      reply = Task.await(task)
      if pid != winner, do: equal(:competing_dispatch, {:error, :read_only}, reply)
    end

    %{r | pid: winner}
  end

  defp execute(r, before, :hold) do
    Agent.update(r.control, &%{&1 | response: :hold})
    result = Intent.advance(r.pid, :dispatch)

    if Expected.step(before, :hold).attempts > before.attempts do
      equal(:hold_dispatch, {:ok, :dispatched}, result)

      receive do
        {:held, attempt, task} -> %{r | held: r.held ++ [{attempt, task, r.pid}]}
      after
        2000 -> throw({:mismatch, :held_send, :started, :timeout})
      end
    else
      r
    end
  end

  defp execute(%{held: []} = r, _, :release), do: r

  defp execute(%{held: [{_, task, _} | rest]} = r, _, :release) do
    monitor = Process.monitor(task)
    send(task, :return_completion)

    receive do
      {:DOWN, ^monitor, :process, ^task, _} -> %{r | held: rest}
    after
      2000 -> throw({:mismatch, :held_release, :down, :timeout})
    end
  end

  defp execute(r, _s, :parallel) do
    Agent.update(r.control, &%{&1 | response: :send})

    calls =
      for _ <- 1..2,
          do:
            Task.Supervisor.async_nolink(r.opts[:task_supervisor], fn ->
              Intent.advance(r.pid, :dispatch)
            end)

    Enum.each(calls, &Task.await/1)
    r
  end

  defp execute(r, before, :uncertain) do
    if Expected.step(before, :uncertain).attempts > before.attempts do
      :ok = Memory.fault(r.store, :put_checkpoint, {:pause, :barrier})
      result = Intent.advance(r.pid, :dispatch)
      idle(r)
      equal(:send_before_confirmation, before.sends, sent_attempts(r))
      equal(:checkpoint_reply, true, match?({:error, {:checkpoint, _}}, result))
      equal(:late_checkpoint, true, match?({:committed, _}, Memory.release(r.store, :barrier)))
    else
      Intent.advance(r.pid, :dispatch)
    end

    r
  end

  defp execute(r, _, event) when event in [:send, :no_bytes, :no_effect, :unknown] do
    Agent.update(r.control, &%{&1 | response: event})
    operation = if event in [:send, :no_bytes], do: :dispatch, else: :poll
    Intent.advance(r.pid, operation)
    r
  end

  defp execute(r, _, event) when event in [:oldest, :newest] do
    calls = Agent.get(r.control, & &1.calls)
    item = if event == :oldest, do: List.last(calls), else: List.first(calls)

    if item do
      {req, _, _, _} = item

      Intent.observe(r.pid, completion(req))
    end

    r
  end

  defp execute(r, _, :revise) do
    Intent.revise(r.pid, "args")
    r
  end

  defp execute(r, _, event) when event in [:expire, :rearm] do
    Intent.advance(r.pid, event)
    r
  end

  defp completion(req),
    do: %{
      "version" => 1,
      "message_id" => req.key,
      "correlation_id" => req.key,
      "attempt_id" => req.attempt_id,
      "outcome" => "completed",
      "dispatch" => "dispatched",
      "value" => %{"digest" => req.arguments_digest},
      "value_schema_id" => "completion",
      "value_schema_version" => 1
    }

  # Synchronize on the owner's consumption of each task reply or DOWN. This
  # private field is a test barrier only. The oracle reads public status and the Store.
  defp idle(r), do: idle(r, System.monotonic_time(:millisecond) + 2000)

  defp idle(r, deadline) do
    held = for {n, _, pid} <- r.held, pid == r.pid, do: n

    busy =
      Enum.any?(:sys.get_state(r.pid).tasks, fn
        {_, {n, _, :send}} -> n not in held
        _ -> true
      end)

    if busy do
      if System.monotonic_time(:millisecond) >= deadline,
        do: throw({:mismatch, :quiescence, :idle, :busy})

      Process.sleep(1)
      idle(r, deadline)
    end
  end

  defp flush_notifications do
    receive do
      {op, _, _} when op in [:physical_send, :physical_poll] -> flush_notifications()
    after
      0 -> :ok
    end
  end

  defp equal(_tag, value, value), do: :ok
  defp equal(tag, want, got), do: throw({:mismatch, tag, want, got})

  defp sent_attempts(r),
    do: Agent.get(r.control, fn s -> Enum.reverse(Enum.map(s.calls, &elem(&1, 0).attempt)) end)

  defp check(r, s) do
    actual = Intent.status(r.pid)
    equal(:physical_sends, s.sends, sent_attempts(r))
    equal(:activation, s.active, actual.active)
    equal(:attempts, s.attempts, actual.attempts)
    equal(:phase, s.phase, actual.phase)
    equal(:quarantine, s.frozen, actual.flags.quarantined)
    equal(:replay_dependence, s.dependent, actual.flags.replay_dependent)

    binding = elem(Elzoo.EffectIntent.Binding.load(TestBinding), 1)

    %{model: record} =
      Elzoo.Checkpoint.recover(
        r.store,
        Model.stream(actual.key),
        Model.fold(binding),
        1,
        &Model.decode(&1, binding)
      )

    grounds = %{
      pending: :Awaiting,
      ProviderNoEffect: :FinalNoEffect,
      AdapterNoSend: :SentNoBytes,
      ProviderReplaySafe: :ReplayCovered
    }

    equal(
      :attempt_history,
      Enum.map(s.outcomes, &Map.fetch!(grounds, &1)),
      Enum.reverse(Elzoo.EffectIntent.Policy.history(record.policy))
    )

    identities = Enum.map(record.attempts, fn {n, _, _, _, _} -> Model.attempt_id(record, n) end)

    equal(
      :attempt_ids,
      Enum.map(1..s.attempts//1, &(actual.key <> "/attempt/" <> Integer.to_string(&1))),
      identities
    )

    Enum.each(Enum.with_index(s.outcomes, 1), fn {ground, n} ->
      unless ground == :pending do
        event =
          Map.fetch!(
            %{
              ProviderNoEffect: :NoEffect,
              AdapterNoSend: :NoSend,
              ProviderReplaySafe: :ProviderUnknown
            },
            ground
          )

        equal(:first_settlement, {event, n}, stored_evidence(record, n, :settlement))
      end
    end)

    if s.contradicted do
      equal(
        :contradiction_evidence,
        {:Completed, s.contradicted},
        stored_evidence(record, s.contradicted, :contradiction)
      )
    end

    for {req, checkpoint, head, reservation} <- Agent.get(r.control, & &1.calls) do
      equal(:checkpoint_at_send, head, checkpoint)

      equal(
        :reserved_attempt,
        {:step, 1, :Arm, req.attempt - 1},
        reservation |> Tuple.to_list() |> Enum.take(4) |> List.to_tuple()
      )
    end
  end

  defp stored_evidence(record, n, category) do
    case record.evidence[{n, category}] do
      nil ->
        nil

      bytes ->
        {:ok, {1, event, attempt, _time, _digest}} = Model.decode_term(bytes, 131_072)
        {event, attempt}
    end
  end

  test "Wave 2: EffectIntent.Model uses OTP-invariant EZC1 canonical framing and rejects ETF or non-canonical blobs" do
    sample = %{
      tuple_key: %{{1, :settlement} => <<1, 2, 3>>, {2, :contradiction} => nil},
      bools: [true, false, nil],
      ints: [0, 1, -1, 1_000_000_000_000_000_000_000],
      float: 1.5,
      nested: {:step, 1, :Arm, 0}
    }

    encoded = Model.binary(sample)
    assert <<"EZC1", _::binary>> = encoded
    assert {:ok, ^sample} = Model.decode_term(encoded, 131_072)

    # Raw ETF (magic 131) is refused.
    etf = :erlang.term_to_binary(sample, [:deterministic])
    assert {:error, :encoding} = Model.decode_term(etf, 131_072)

    # Trailing bytes are refused.
    assert {:error, :encoding} = Model.decode_term(encoded <> <<0>>, 131_072)

    # Non-canonical integers (small uint8 under tag 3, leading zero byte, non-canonical varint) are refused.
    assert {:error, :encoding} = Model.decode_term(<<"EZC1", 3, 0, 1, 42>>, 131_072)
    assert {:error, :encoding} = Model.decode_term(<<"EZC1", 3, 0, 2, 0, 1>>, 131_072)
    assert {:error, :encoding} = Model.decode_term(<<"EZC1", 5, 0x80, 0x00>>, 131_072)

    # Unknown atom is refused without interning.
    unknown = "elzoo_never_interned_wave2_atom_42"

    assert {:error, :encoding} =
             Model.decode_term(<<"EZC1", 6, byte_size(unknown), unknown::binary>>, 131_072)

    # Boolean/nil encoded under atom tag 6 instead of tags 0/1/2 is refused.
    assert {:error, :encoding} = Model.decode_term(<<"EZC1", 6, 3, "nil">>, 131_072)
    assert {:error, :encoding} = Model.decode_term(<<"EZC1", 6, 4, "true">>, 131_072)

    # Unsorted or duplicate map keys are refused.
    k_a = <<5, 1, "a">>
    k_b = <<5, 1, "b">>
    unsorted_map = <<"EZC1", 9, 2, k_b::binary, 0, k_a::binary, 0>>
    duplicate_map = <<"EZC1", 9, 2, k_a::binary, 0, k_a::binary, 1>>
    assert {:error, :encoding} = Model.decode_term(unsorted_map, 131_072)
    assert {:error, :encoding} = Model.decode_term(duplicate_map, 131_072)

    # Excessive nesting depth (> 64) is refused cleanly.
    deep = Enum.reduce(1..70, <<0>>, fn _, acc -> <<8, 1, acc::binary>> end)
    assert {:error, :encoding} = Model.decode_term(<<"EZC1", deep::binary>>, 131_072)
  end
end
