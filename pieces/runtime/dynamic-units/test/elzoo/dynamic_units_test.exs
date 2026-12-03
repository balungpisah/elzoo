# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DynamicUnitsTest do
  use ExUnit.Case, async: false
  alias Elzoo.{DurableUnit, DynamicUnits, Outbox}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.Memory

  defmodule Operator do
    def step(state, input) do
      observer = Agent.get(Probe, & &1.observer)
      send(observer, {:evaluated, self(), state, input})

      case input do
        {:block, add} ->
          receive do: (:continue -> {:Transition, state * 3 + add, {:some, add}})

        :fail ->
          {:Transition, state, :invalid}

        :error_state ->
          {:Transition, {:error, :business_state}, :none}

        add ->
          {:Transition, state * 3 + add, {:some, add}}
      end
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    observer = self()
    # The fixtures deliberately perform I/O; the published Unit has no test hooks.
    start_supervised!(%{
      id: Probe,
      start:
        {Agent, :start_link,
         [
           fn -> %{observer: observer, block_offer: false, callback: :ok, hold: nil} end,
           [name: Probe]
         ]}
    })

    opts = [
      operator: {Operator, :step, 2},
      retention_count: 2,
      max_record_bytes: 512,
      max_checkpoint_bytes: 100_000,
      offer: fn item ->
        %{observer: observer, block_offer: block, hold: hold} = Agent.get(Probe, & &1)
        send(observer, {:offered, self(), item})
        if block, do: receive(do: (:continue -> :ok))

        # hold/4 (recovery in init): the Unit sends itself the held input while it offers a
        # pending item, so its first answer waits behind that input.
        case hold do
          {stream, input} when stream == item.stream ->
            Agent.update(Probe, &Map.put(&1, :hold, nil))
            send(self(), {:durable_unit_input, "held-input", input})

          _ ->
            :ok
        end

        :ok
      end
    ]

    memory =
      start_supervised!({Memory, fold: DurableUnit.fold(opts), limits: DurableUnit.limits(opts)})

    store = Memory.store(memory)
    %{opts: Keyword.put(opts, :store, store), store: store}
  end

  defp pool(ctx, registry \\ RegistryA, extra \\ []) do
    start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    sup =
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: 2},
        id: {registry, :children}
      )

    callback = fn identity ->
      case Agent.get(Probe, & &1.callback) do
        :raise ->
          raise "provider detail"

        :invalid ->
          Keyword.put(ctx.opts, :name, :forbidden)

        :bad_unit ->
          Keyword.put(ctx.opts, :retention_count, 0)

        :block ->
          send(ctx.observer, {:starting, identity, self()})
          receive do: (:continue -> ctx.opts)

        :ok ->
          ctx.opts
      end
    end

    options = [registry: registry, supervisor: sup, unit_options: callback, idle_ms: 60_000]
    # Keyword.merge makes the one idle override explicit, not a production default.
    options = Keyword.merge(options, extra)
    directory = start_supervised!({DynamicUnits, options}, id: {registry, :directory})
    %{directory: directory, supervisor: sup, registry: registry, options: options}
  end

  defp probe(changes), do: Agent.update(Probe, &Map.merge(&1, changes))

  defp async_call(tag, fun) do
    observer = self()
    spawn(fn -> send(observer, {tag, fun.()}) end)
  end

  defp held_call(tag, fun) do
    observer = self()

    requester =
      spawn(fn ->
        send(observer, {tag, :held, self()})

        receive do
          {^tag, :submit} -> send(observer, {tag, fun.()})
        end
      end)

    on_exit(fn ->
      try do
        Process.exit(requester, :kill)
      rescue
        ArgumentError -> :ok
      end
    end)

    requester
  end

  defp untrace(pid, flags) do
    :erlang.trace(pid, false, flags)
  rescue
    ArgumentError -> :ok
  end

  defp resume_suspended(pid) do
    :erlang.resume_process(pid)
  rescue
    ArgumentError -> :ok
  end

  defp eventually(fun, remaining \\ 200) do
    case fun.() do
      false when remaining > 0 ->
        Process.sleep(5)
        eventually(fun, remaining - 1)

      result ->
        assert result
    end
  end

  defp absent(pool, id),
    do: eventually(fn -> DynamicUnits.find(pool.directory, id) == :not_found end)

  defp rows(store, id) do
    {:ok, rows, _} = Log.read(store, id, 1, 100)
    rows
  end

  test "DY1 concurrent starts, independent identities, validation and no state reset", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    async_call(:first, fn -> DynamicUnits.start(d, "A") end)
    async_call(:second, fn -> DynamicUnits.start(d, "A") end)
    assert_receive {:first, {:ok, pid}}
    assert_receive {:second, {:ok, ^pid}}
    assert Registry.lookup(p.registry, "A") == [{pid, nil}]
    assert DynamicSupervisor.count_children(p.supervisor).active == 1
    assert {:ok, :applied} = DurableUnit.step(pid, "one", 5)
    assert {:ok, ^pid} = DynamicUnits.start(d, "A")
    assert DurableUnit.snapshot(pid) == 11
    assert {:ok, other} = DynamicUnits.start(d, "longer")
    assert DurableUnit.snapshot(other) == 2

    for id <- ["", <<0>>, <<255>>, String.duplicate("x", 161), :atom] do
      assert {:error, :invalid_identity} = DynamicUnits.start(d, id)
      assert {:error, :invalid_identity} = DynamicUnits.find(d, id)
      assert {:error, :invalid_identity} = DynamicUnits.stop(d, id)
      assert {:error, :invalid_identity} = DynamicUnits.route(d, id, {:durable_unit_input, "id", 4})
    end

    for message <- [
          :input,
          {:durable_unit_input, "", 4},
          {:durable_unit_input, <<0>>, 4},
          {:durable_unit_input, "id", 4, :extra}
        ] do
      assert {:error, :invalid_message} = DynamicUnits.route(d, "A", message)
    end

    assert length(rows(ctx.store, "A")) == 2
    assert DynamicUnits.find(d, "missing") == :not_found

    for bad <- [
          [],
          [registry: p.registry],
          Keyword.put(p.options, :idle_ms, 0),
          Keyword.put(p.options, :idle_ms, 4_294_967_296),
          Keyword.put(p.options, :unit_options, :bad)
        ] do
      assert {:error, :invalid_options} = DynamicUnits.start_link(bad)
    end

    assert {:error, :unavailable} = DynamicUnits.start_link(p.options)

    assert {:error, :unavailable} =
             DynamicUnits.start_link(Keyword.put(p.options, :registry, MissingRegistry))

    assert {:error, :capacity} = DynamicUnits.start(d, String.duplicate("i", 160))
    assert :ok = DynamicUnits.stop(d, "longer")
    assert {:ok, edge} = DynamicUnits.start(d, String.duplicate("i", 160))
    assert Process.alive?(edge)
  end

  test "DY2 route barrier, stop/expiry arbitration, opaque state and stale messages", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    # Kill before processing, after the exact tuple was sent. Bypassing the
    # real production snapshot barrier makes this report false routed success.
    {:ok, selected} = DynamicUnits.start(d, "before")
    assert :erlang.suspend_process(selected)
    # A route process, spawned by the directory, sends the tuple and runs the barrier.
    :erlang.trace(d, true, [:send, :set_on_spawn, {:tracer, self()}])
    message = {:durable_unit_input, "never", 7}
    async_call(:killed_route, fn -> DynamicUnits.route(d, "before", message) end)
    assert_receive {:trace, _route, :send, ^message, ^selected}
    Process.exit(selected, :kill)
    assert_receive {:killed_route, {:indeterminate, :delivery}}
    :erlang.trace(d, false, [:send, :set_on_spawn])
    eventually(fn -> match?({:ok, pid} when pid != selected, DynamicUnits.find(d, "before")) end)
    assert rows(ctx.store, "before") == []
    refute_receive {:evaluated, _, _, 7}
    assert :ok = DynamicUnits.stop(d, "before")

    {:ok, unit} = DynamicUnits.start(d, "race")
    old = :sys.get_state(d).entries["race"]

    async_call(:route, fn ->
      DynamicUnits.route(d, "race", {:durable_unit_input, "one", {:block, 5}})
    end)

    assert_receive {:evaluated, ^unit, 2, {:block, 5}}
    async_call(:stop, fn -> DynamicUnits.stop(d, "race") end)
    send(d, {:idle, "race", old.generation, old.token})
    refute_receive {:route, _}, 30
    refute_receive {:stop, _}, 30
    send(unit, :continue)
    assert_receive {:route, {:ok, :routed}}
    assert_receive {:stop, :ok}
    refute Process.alive?(unit)
    assert {:ok, :routed} = DynamicUnits.route(d, "race", {:durable_unit_input, "two", -1})
    {:ok, replacement} = DynamicUnits.find(d, "race")
    assert replacement != unit
    assert DurableUnit.snapshot(replacement) == 32
    send(d, {:idle, "race", old.generation, old.token})
    send(d, {:DOWN, old.ref, :process, unit, :killed})
    send(d, {:unit_started, "race", old.generation, unit})
    assert {:ok, ^replacement} = DynamicUnits.find(d, "race")

    assert {:ok, :routed} =
             DynamicUnits.route(d, "race", {:durable_unit_input, "same", :error_state})

    assert DurableUnit.snapshot(replacement) == {:error, :business_state}
    # Too large is rejected by the Unit, not by the routing boundary.
    assert {:ok, :routed} =
             DynamicUnits.route(d, "race", {:durable_unit_input, "big", String.duplicate("x", 600)})

    assert DurableUnit.snapshot(replacement) == {:error, :business_state}

    assert length(rows(ctx.store, "race")) == 6

    # Kill after evaluation but before snapshot can reply: no retry/false success.
    {:ok, live} = DynamicUnits.start(d, "after")

    async_call(:after_route, fn ->
      DynamicUnits.route(d, "after", {:durable_unit_input, "pending", {:block, 4}})
    end)

    assert_receive {:evaluated, ^live, 2, {:block, 4}}
    Process.exit(live, :kill)
    assert_receive {:after_route, {:indeterminate, :delivery}}
    assert_receive {:evaluated, recovered, 2, {:block, 4}}
    assert recovered != live
    send(recovered, :continue)
    eventually(fn -> match?({:ok, ^recovered}, DynamicUnits.find(d, "after")) end)
    assert length(rows(ctx.store, "after")) == 2
    refute_receive {:evaluated, _, _, {:block, 4}}
    assert :ok = DynamicUnits.stop(d, "race")
    assert :ok = DynamicUnits.stop(d, "after")

    # Death during wake recovery is a pre-send refusal, unlike death after send.
    {:ok, previous} = DynamicUnits.start(d, "startup")
    assert {:ok, :applied} = DurableUnit.step(previous, "recorded", 5)
    assert :ok = DynamicUnits.stop(d, "startup")
    probe(%{block_offer: true})

    async_call(:startup_route, fn ->
      DynamicUnits.route(d, "startup", {:durable_unit_input, "not-sent", 9})
    end)

    assert_receive {:offered, selected, %Outbox.Item{stream: "startup"}} when selected != previous
    Process.exit(selected, :kill)
    # Killed in recovery: inside init/1 the start fails; after runtime/durable-unit moves recovery
    # to handle_continue/2 the start has returned, and an abnormal end before the first answer
    # is busy (the supervisor restarts it).
    if recovery_after_init?(),
      do: assert_receive({:startup_route, {:error, :busy}}, 30_000),
      else: assert_receive({:startup_route, {:error, :start_failed}}, 30_000)

    probe(%{block_offer: false})
    assert length(rows(ctx.store, "startup")) == 2
    refute_receive {:evaluated, _, _, 9}
  end

  test "DY3 supervisor capacity includes starting, stopping and restarting children", ctx do
    ctx = Map.put(ctx, :observer, self())
    p = pool(ctx)
    d = p.directory

    for mode <- [:raise, :invalid, :bad_unit] do
      probe(%{callback: mode})
      assert {:error, :start_failed} = DynamicUnits.start(d, "failed")
      assert DynamicUnits.find(d, "failed") == :not_found
      assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    end

    probe(%{callback: :block})
    async_call(:starting, fn -> DynamicUnits.start(d, "one") end)
    assert_receive {:starting, "one", controller}
    async_call(:waiting, fn -> DynamicUnits.start(d, "one") end)
    refute_receive {:waiting, _}, 30
    probe(%{callback: :ok})
    send(controller, :continue)
    assert_receive {:starting, {:ok, first}}
    assert_receive {:waiting, {:ok, ^first}}
    {:ok, second} = DynamicUnits.start(d, "two")
    assert {:error, :capacity} = DynamicUnits.start(d, "three")
    assert {:error, :capacity} = DynamicUnits.route(d, "three", {:durable_unit_input, "id", 1})
    assert rows(ctx.store, "three") == []
    assert {:ok, ^first} = DynamicUnits.start(d, "one")
    assert :erlang.suspend_process(second)

    stopping = held_call(:stopping, fn -> DynamicUnits.stop(d, "two") end)
    supervisor = p.supervisor

    try do
      assert_receive {:stopping, :held, ^stopping}
      :erlang.trace(d, true, [:receive, {:tracer, self()}])
      :erlang.trace(supervisor, true, [:receive, {:tracer, self()}])
      send(stopping, {:stopping, :submit})

      assert_receive {:trace, ^d, :receive, {:"$gen_call", {^stopping, _tag}, {:stop, "two"}}}

      assert_receive {
        :trace,
        ^supervisor,
        :receive,
        {:"$gen_call", {^d, _tag}, {:terminate_child, ^second}}
      }

      third_requester = held_call(:third, fn -> DynamicUnits.start(d, "three") end)

      try do
        assert_receive {:third, :held, ^third_requester}
        :erlang.trace(third_requester, true, [:send, {:tracer, self()}])
        send(third_requester, {:third, :submit})

        assert_receive {
          :trace,
          ^third_requester,
          :send,
          {:"$gen_call", {^third_requester, _tag}, {:start, "three"}},
          ^d
        }

        :erlang.trace(third_requester, false, [:send])

        refute_receive {:stopping, _}, 30
        refute_receive {:third, _}, 30
        assert Process.alive?(second)
        assert {:status, :suspended} = Process.info(second, :status)
      after
        untrace(third_requester, [:send])
      end

      :erlang.resume_process(second)
      assert_receive {:stopping, :ok}
    after
      resume_suspended(second)
      untrace(d, [:receive])
      untrace(supervisor, [:receive])
    end

    assert_receive {:third, {:ok, third}}
    refute Process.alive?(second)
    assert DynamicSupervisor.count_children(p.supervisor).active == 2
    assert Process.alive?(third)

    assert {:ok, :applied} = DurableUnit.step(first, "state", 5)
    probe(%{block_offer: true})
    Process.exit(first, :kill)
    assert_receive {:offered, restarted, %Outbox.Item{}}
    # Skip the earlier offer made by the original live child.
    restarted =
      if restarted == first do
        receive do: ({:offered, pid, %Outbox.Item{}} -> pid)
      else
        restarted
      end

    async_call(:restart_start, fn -> DynamicUnits.start(d, "one") end)
    async_call(:restart_capacity, fn -> DynamicUnits.start(d, "four") end)

    if recovery_after_init?() do
      # ELZ-517: the restart's recovery runs after init; the restarting identity's start waits
      # for its first answer (or is busy before the restart announced itself).
      assert Registry.count(p.registry) == 2
      probe(%{block_offer: false})
      send(restarted, :continue)
      assert_receive {:restart_start, start_reply}, 30_000
      assert start_reply in [{:ok, restarted}, {:error, :busy}]
    else
      # With recovery in init/1 the restart holds the supervisor, and a call about the
      # restarting identity reads the supervisor, so it waits; the start of "four" waits in
      # its own starter.
      refute_receive {:restart_start, _}, 30
      assert Registry.count(p.registry) == 2
      probe(%{block_offer: false})
      send(restarted, :continue)
      assert_receive {:restart_start, start_reply}, 30_000
      assert start_reply in [{:ok, restarted}, {:error, :busy}]
    end

    assert_receive {:restart_capacity, {:error, :capacity}}, 30_000
    eventually(fn -> DynamicUnits.find(d, "one") == {:ok, restarted} end)
    assert DurableUnit.snapshot(restarted) == 11
    assert DynamicSupervisor.count_children(p.supervisor).active == 2
  end

  test "DY4 OTP abnormal replacement, durable recovery, named shutdown and intensity", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "recover")
    {:ok, :applied} = DurableUnit.step(unit, "first", 5)
    Process.exit(unit, :kill)
    eventually(fn -> match?({:ok, pid} when pid != unit, DynamicUnits.find(d, "recover")) end)
    {:ok, replacement} = DynamicUnits.find(d, "recover")
    assert DurableUnit.snapshot(replacement) == 11
    assert Registry.lookup(p.registry, "recover") == [{replacement, nil}]
    ref = Process.monitor(replacement)

    assert {:indeterminate, :delivery} =
             DynamicUnits.route(d, "recover", {:durable_unit_input, "fail", :fail})

    # A barrier cannot return normally after the Unit's named shutdown.
    assert_receive {:DOWN, ^ref, :process, ^replacement,
                    {:shutdown, :durable_unit_transition_failed}},
                   5000

    absent(p, "recover")
    assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    assert_receive {:evaluated, ^replacement, 11, :fail}
    refute_receive {:evaluated, _, _, :fail}

    # One restart was already used above. The fourth abnormal exit exceeds
    # the dedicated supervisor's ordinary OTP intensity (3 in 5 seconds).
    {:ok, first} = DynamicUnits.start(d, "intensity")

    last =
      Enum.reduce(1..2, first, fn _, pid ->
        Process.exit(pid, :kill)

        eventually(fn ->
          match?({:ok, next} when next != pid, DynamicUnits.find(d, "intensity"))
        end)

        {:ok, next} = DynamicUnits.find(d, "intensity")
        next
      end)

    sup_ref = Process.monitor(p.supervisor)
    Process.exit(last, :kill)
    assert_receive {:DOWN, ^sup_ref, :process, _, :shutdown}, 5000
    eventually(fn -> DynamicUnits.find(d, "intensity") == {:error, :unavailable} end)

    # Hold a real which_children reply containing an unadopted P2, then kill
    # P2 before the directory can check Registry. OTP still retains its spec.
    p = pool(Map.put(ctx, :observer, self()), RegistryB)
    d = p.directory
    sup = p.supervisor
    observer = self()

    # With recovery in init/1 a restart holds the supervisor, which opens the window below; after
    # ELZ-517 it does not, and the variant after this loop keeps the same safety claims.
    for {id, reason} <- [{"unadopted", :killed}, {"terminal", :normal}],
        not recovery_after_init?() do
      {:ok, first} = DynamicUnits.start(d, id)
      assert {:ok, :applied} = DurableUnit.step(first, "committed", 5)

      :ok =
        :sys.install(
          sup,
          {fn
             # ELZ-516: the directory's reconcile helper asks for the children.
             :armed, {:out, children, _, _}, _ when is_list(children) ->
               if Enum.any?(children, &(is_pid(elem(&1, 1)) and elem(&1, 1) != first)) do
                 send(observer, {:snapshot_held, children})
                 receive do: (:continue -> :released)
               else
                 :armed
               end

             state, _, _ ->
               state
           end, :armed}
        )

      :ok =
        :sys.install(
          d,
          {fn
             :armed, {:noreply, _}, _ ->
               send(observer, :snapshot_processed)
               :released

             state, _, _ ->
               state
           end, :armed}
        )

      assert :erlang.suspend_process(d)
      probe(%{block_offer: true})
      Process.exit(first, :kill)
      assert_receive {:offered, second, %Outbox.Item{stream: ^id}} when second != first
      assert :erlang.suspend_process(sup)
      :erlang.trace(d, true, [:send, :set_on_spawn, {:tracer, self()}])

      try do
        assert :erlang.resume_process(d)
        assert_receive {:trace, _, :send, {:"$gen_call", _, :which_children}, ^sup}
        assert :erlang.suspend_process(d)
        :erlang.trace(d, false, [:send, :set_on_spawn])
        send(second, :continue)
        assert :erlang.resume_process(sup)
        assert_receive {:snapshot_held, [{:undefined, ^second, :worker, _}]}
        second_ref = Process.monitor(second)
        if reason == :normal, do: :sys.terminate(second, :normal), else: Process.exit(second, :kill)
        assert_receive {:DOWN, ^second_ref, :process, ^second, ^reason}, 5000
        eventually(fn -> Registry.lookup(p.registry, id) == [] end)
        assert :erlang.resume_process(d)
        assert_receive :snapshot_processed

        if reason == :killed do
          async_call(:unadopted_find, fn -> DynamicUnits.find(d, id) end)
          refute_receive {:unadopted_find, :not_found}, 30
        end
      after
        :erlang.trace(d, false, [:send, :set_on_spawn])

        for pid <- [d, sup] do
          if Process.info(pid, :status) == {:status, :suspended},
            do: :erlang.resume_process(pid)
        end

        probe(%{block_offer: false})
        send(sup, :continue)
      end

      if reason == :killed do
        assert_receive {:offered, third, %Outbox.Item{stream: ^id}}
                       when third != first and third != second

        assert_receive {:unadopted_find, reply}
        assert reply in [{:ok, third}, {:error, :busy}]
        eventually(fn -> DynamicUnits.find(d, id) == {:ok, third} end)
        assert DurableUnit.snapshot(third) == 11
        assert {:ok, :routed} = DynamicUnits.route(d, id, {:durable_unit_input, "next", -1})
        assert DurableUnit.snapshot(third) == 32
        assert :ok = DynamicUnits.stop(d, id)
        refute Process.alive?(third)
      else
        assert [] = DynamicSupervisor.which_children(sup)
        :sys.get_status(d)

        for fresh <- ["fresh-one", "fresh-two"] do
          assert {:ok, pid} = DynamicUnits.start(d, fresh)
          assert {:ok, ^pid} = DynamicUnits.find(d, fresh)
        end

        assert {:error, :capacity} = DynamicUnits.start(d, "overflow")
        assert DynamicSupervisor.count_children(sup).specs == 2
        assert Enum.sort(Map.keys(:sys.get_state(d).entries)) == ["fresh-one", "fresh-two"]
        assert :not_found = DynamicUnits.find(d, id)
        for fresh <- ["fresh-one", "fresh-two"], do: assert(:ok = DynamicUnits.stop(d, fresh))
      end

      assert DynamicSupervisor.count_children(sup).specs == 0
      assert :sys.get_state(d).entries == %{}
      :sys.no_debug(d)
      :sys.no_debug(sup)
    end

    if recovery_after_init?() do
      for {id, reason} <- [{"unadopted", :killed}, {"terminal", :normal}] do
        {:ok, first} = DynamicUnits.start(d, id)
        assert {:ok, :applied} = DurableUnit.step(first, "committed", 5)
        assert_receive {:offered, ^first, %Outbox.Item{stream: ^id}}, 30_000
        probe(%{block_offer: true})

        second =
          try do
            assert :erlang.suspend_process(d)
            Process.exit(first, :kill)

            assert_receive {:offered, second, %Outbox.Item{stream: ^id}} when second != first,
                           30_000

            second_ref = Process.monitor(second)

            if reason == :normal do
              # Released from its held offer first, so it can take the system message.
              probe(%{block_offer: false})
              send(second, :continue)
              :sys.terminate(second, :normal)
            else
              Process.exit(second, :kill)
            end

            assert_receive {:DOWN, ^second_ref, :process, ^second, ^reason}, 5000
            second
          after
            resume_suspended(d)
            probe(%{block_offer: false})
          end

        if reason == :killed do
          # The supervisor restarts again: the identity is never reported absent meanwhile.
          refute DynamicUnits.find(d, id) == :not_found
          assert_receive {:offered, third, %Outbox.Item{stream: ^id}} when third != second, 30_000
          eventually(fn -> DynamicUnits.find(d, id) == {:ok, third} end)
          assert DurableUnit.snapshot(third) == 11
          assert :ok = DynamicUnits.stop(d, id)
        else
          absent(p, id)

          for fresh <- ["fresh-one", "fresh-two"] do
            assert {:ok, pid} = DynamicUnits.start(d, fresh)
            assert {:ok, ^pid} = DynamicUnits.find(d, fresh)
          end

          assert {:error, :capacity} = DynamicUnits.start(d, "overflow")
          for fresh <- ["fresh-one", "fresh-two"], do: assert(:ok = DynamicUnits.stop(d, fresh))
        end

        assert DynamicSupervisor.count_children(sup).specs == 0
        eventually(fn -> :sys.get_state(d).entries == %{} end)
      end
    end

    # A terminal child and another identity's unadopted replacement share a snapshot.
    p = pool(Map.put(ctx, :observer, self()), RegistryC)
    d = p.directory
    {:ok, a} = DynamicUnits.start(d, "A")
    {:ok, b} = DynamicUnits.start(d, "B")
    assert :erlang.suspend_process(d)

    try do
      a_ref = Process.monitor(a)
      :sys.terminate(a, :normal)
      assert_receive {:DOWN, ^a_ref, :process, ^a, :normal}, 5000
      Process.exit(b, :kill)

      eventually(fn ->
        case Registry.lookup(p.registry, "B") do
          [{pid, nil}] when pid != b -> true
          _ -> false
        end
      end)

      eventually(fn ->
        Process.info(d, :messages) |> elem(1) |> Enum.any?(&match?({:unit_started, "B", _, _}, &1))
      end)

      assert :erlang.resume_process(d)
      assert {:ok, _} = DynamicUnits.start(d, "C")
      assert Enum.sort(Map.keys(:sys.get_state(d).entries)) == ["B", "C"]
    after
      if Process.info(d, :status) == {:status, :suspended}, do: :erlang.resume_process(d)
    end
  end

  test "DY5 explicit sleep, idle expiry, refresh versus find and durable wake", ctx do
    p = pool(Map.put(ctx, :observer, self()), RegistryA, idle_ms: 300)
    d = p.directory
    assert {:ok, :routed} = DynamicUnits.route(d, "sleep", {:durable_unit_input, "one", 5})
    {:ok, first} = DynamicUnits.find(d, "sleep")
    stale = :sys.get_state(d).entries["sleep"]
    assert :ok = DynamicUnits.stop(d, "sleep")
    assert :ok = DynamicUnits.stop(d, "sleep")
    assert length(rows(ctx.store, "sleep")) == 2
    assert {:ok, :routed} = DynamicUnits.route(d, "sleep", {:durable_unit_input, "two", -1})
    {:ok, next} = DynamicUnits.find(d, "sleep")
    assert next != first
    assert DurableUnit.snapshot(next) == 32
    send(d, {:idle, "sleep", stale.generation, stale.token})
    assert {:ok, ^next} = DynamicUnits.find(d, "sleep")
    old = :sys.get_state(d).entries["sleep"]
    Process.sleep(180)
    assert {:ok, ^next} = DynamicUnits.start(d, "sleep")
    send(d, {:idle, "sleep", old.generation, old.token})
    Process.sleep(180)
    assert {:ok, ^next} = DynamicUnits.find(d, "sleep")
    old = :sys.get_state(d).entries["sleep"]
    assert {:ok, :routed} = DynamicUnits.route(d, "sleep", {:durable_unit_input, "two", -1})
    send(d, {:idle, "sleep", old.generation, old.token})
    Process.sleep(180)
    assert {:ok, ^next} = DynamicUnits.find(d, "sleep")
    absent(p, "sleep")
    assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    assert length(rows(ctx.store, "sleep")) == 4
    assert {:ok, awakened} = DynamicUnits.start(d, "sleep")
    assert DurableUnit.snapshot(awakened) == 32
    assert :ok = DynamicUnits.stop(d, "sleep")
  end

  test "DY6 independent local domains arbitrate only through Store CAS", ctx do
    ctx = Map.put(ctx, :observer, self())
    left = pool(ctx)
    right = pool(ctx, RegistryB)
    {:ok, winner} = DynamicUnits.start(left.directory, "shared")
    {:ok, loser} = DynamicUnits.start(right.directory, "shared")
    assert {:ok, :applied} = DurableUnit.step(winner, "one", 5)
    ref = Process.monitor(loser)

    assert {:indeterminate, :delivery} =
             DynamicUnits.route(right.directory, "shared", {:durable_unit_input, "losing", 9})

    assert_receive {:DOWN, ^ref, :process, ^loser, {:shutdown, :durable_unit_conflict}}, 5000
    absent(right, "shared")
    assert DynamicSupervisor.count_children(right.supervisor).specs == 0
    assert DurableUnit.snapshot(winner) == 11
    assert length(rows(ctx.store, "shared")) == 2
    assert {:ok, [item]} = Outbox.pending(ctx.store, "shared", 64)
    assert item.sequence == 2
    refute_receive {:evaluated, ^loser, _, _}
    refute_receive {:offered, ^loser, _}
  end

  test "DY7 bounded binary lifecycle and fresh infrastructure instead of orphan adoption", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory

    cycle = fn identity ->
      assert {:ok, pid} = DynamicUnits.start(d, identity)
      assert :ok = DynamicUnits.stop(d, identity)
      assert {:ok, next} = DynamicUnits.start(d, identity)
      assert next != pid
      assert :ok = DynamicUnits.stop(d, identity)
      assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    end

    cycle.("warm")
    before = :erlang.system_info(:atom_count)
    for index <- 1..20, do: cycle.("binary-#{index}")
    assert :erlang.system_info(:atom_count) == before
    eventually(fn -> Registry.count(p.registry) == 0 end)
    assert :sys.get_state(d).entries == %{}
    assert {:monitors, monitors} = Process.info(d, :monitors)
    assert length(monitors) == 2
    assert {:ok, live} = DynamicUnits.start(d, "owned")
    assert {:error, :unavailable} = DynamicUnits.start_link(p.options)
    assert Process.alive?(live)
    Process.exit(Process.whereis(p.registry), :kill)
    eventually(fn -> DynamicUnits.find(d, "owned") == {:error, :unavailable} end)
    assert {:error, :unavailable} = DynamicUnits.start(d, "new")
    # Caller resets the entire subtree, including its still-running children.
    stop_supervised!({p.registry, :directory})
    stop_supervised!({p.registry, :children})
    {:ok, test_supervisor} = ExUnit.fetch_test_supervisor()

    eventually(fn ->
      Enum.any?(Supervisor.which_children(test_supervisor), fn
        {id, pid, _, _} -> id == p.registry and is_pid(pid)
      end)
    end)

    stop_supervised!(p.registry)
    refute Process.alive?(live)
    fresh = pool(Map.put(ctx, :observer, self()))
    assert DynamicUnits.find(fresh.directory, "owned") == :not_found
    assert {:ok, _} = DynamicUnits.start(fresh.directory, "owned")
  end

  defp timed_call(name, fun) do
    observer = self()

    spawn(fn ->
      started = System.monotonic_time(:millisecond)
      result = fun.()
      send(observer, {:timed, name, result, System.monotonic_time(:millisecond) - started})
    end)
  end

  # Whether the installed Unit recovers after init/1 (runtime/durable-unit, ELZ-517).
  defp recovery_after_init? do
    true = Code.ensure_loaded?(DurableUnit)
    function_exported?(DurableUnit, :handle_continue, 2)
  end

  # Holds identity `id` before its first answer on its next start, with today's Unit
  # (recovery in init) and after runtime/durable-unit moves recovery after init. No sleep.
  defp hold(p, id, input) do
    {:ok, pid} = DynamicUnits.start(p.directory, id)
    assert {:ok, :applied} = DurableUnit.step(pid, "seed-" <> id, 5)
    # The seed Unit offers its item once; that offer is not the held start's.
    assert_receive {:offered, ^pid, %Outbox.Item{stream: ^id}}, 30_000

    if recovery_after_init?() do
      # Recovery after init: a pending input, whose replay in handle_continue/2 holds the Unit.
      observer = self()
      ref = Process.monitor(pid)
      spawn(fn -> send(observer, {:held_step, DurableUnit.step(pid, "held-input", input)}) end)
      assert_receive {:evaluated, ^pid, _, ^input}, 30_000

      if input == :fail do
        # The input is recorded before it is evaluated; :fail then ends the Unit by itself
        # (terminal, not restarted), leaving the input pending.
        assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :durable_unit_transition_failed}},
                       30_000

        eventually(fn -> DynamicUnits.find(p.directory, id) == :not_found end)
      else
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 30_000
        # The supervisor's restart replays the input and is held; stopping it keeps it pending.
        assert_receive {:evaluated, restarted, _, ^input} when restarted != pid, 30_000
        eventually(fn -> DynamicUnits.stop(p.directory, id) == :ok end)
        refute Process.alive?(restarted)
      end
    else
      # Recovery in init: the offer of the pending item sends the Unit the held input.
      assert :ok = DynamicUnits.stop(p.directory, id)
      probe(%{hold: {id, input}})
    end
  end

  defp answer(tag, bound \\ 30_000) do
    receive do
      {:timed, ^tag, result, ms} -> {result, ms}
    after
      bound -> flunk("no answer for #{inspect(tag)} within #{bound} ms")
    end
  end

  test "start_waits_for_first_answer_not_the_directory", ctx do
    p = pool(Map.put(ctx, :observer, self()), RegistryA, idle_ms: 200)
    d = p.directory
    hold(p, "held", {:block, 1})
    timed_call(:first, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:evaluated, unit, _, {:block, 1}}, 30_000
    timed_call(:second, fn -> DynamicUnits.start(d, "held") end)
    # Both starts wait as one starting entry before anything else is asked.
    eventually(fn -> length(:sys.get_state(d).entries["held"].waiters) == 2 end)
    timed_call(:other, fn -> DynamicUnits.start(d, "other") end)
    timed_call(:find, fn -> DynamicUnits.find(d, "held") end)
    msg = {:durable_unit_input, "while-starting", 7}
    timed_call(:route, fn -> DynamicUnits.route(d, "held", msg) end)
    assert {{:ok, other}, other_ms} = answer(:other)
    assert {{:error, :busy}, find_ms} = answer(:find)
    assert {{:error, :busy}, route_ms} = answer(:route)
    assert is_pid(other)
    # Longer than idle_ms: no idle timer acts on a starting identity.
    refute_receive {:timed, :first, _, _}, 300
    refute_receive {:timed, :second, _, _}, 0
    # Nothing was sent: the held Unit's mailbox holds no routed tuple.
    {:messages, queued} = Process.info(unit, :messages)
    refute Enum.any?(queued, &match?({:durable_unit_input, "while-starting", _}, &1))
    refute_receive {:evaluated, _, _, 7}, 0
    assert Process.alive?(unit)
    assert :sys.get_state(d).entries["held"].phase == :starting

    IO.puts(
      "group 1 while held: start other #{other_ms} ms, find #{find_ms} ms, route #{route_ms} ms"
    )

    send(unit, :continue)
    assert {{:ok, ^unit}, _} = answer(:first)
    assert {{:ok, ^unit}, _} = answer(:second)
    assert {:ok, ^unit} = DynamicUnits.find(d, "held")
  end

  test "stop_ends_a_starting_unit", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    hold(p, "held", {:block, 1})
    timed_call(:first, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:evaluated, unit, _, {:block, 1}}, 30_000
    timed_call(:second, fn -> DynamicUnits.start(d, "held") end)
    eventually(fn -> length(:sys.get_state(d).entries["held"].waiters) == 2 end)
    # The Writer the Unit linked (the Registry partition is linked too, and stays).
    {:links, links} = Process.info(unit, :links)

    [writer] =
      for pid <- links,
          is_pid(pid),
          {:dictionary, dictionary} = Process.info(pid, :dictionary),
          dictionary[:"$initial_call"] == {Elzoo.DurableLog.Writer, :init, 1},
          do: pid

    timed_call(:stop, fn -> DynamicUnits.stop(d, "held") end)
    assert {:ok, stop_ms} = answer(:stop)
    assert {{:error, :busy}, _} = answer(:first)
    assert {{:error, :busy}, _} = answer(:second)
    IO.puts("group 2: stop of a starting Unit #{stop_ms} ms")
    refute Process.alive?(unit)
    # The Writer ends with the Unit (a linked exit, just after the Unit's).
    eventually(fn -> not Process.alive?(writer) end)
    assert DynamicSupervisor.count_children(p.supervisor).active == 0
    eventually(fn -> Registry.lookup(p.registry, "held") == [] end)
    # The held input stays pending; its replay is released here.
    timed_call(:again, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:evaluated, next, _, {:block, 1}}, 30_000
    send(next, :continue)
    assert {{:ok, ^next}, _} = answer(:again)
  end

  test "unit_that_ends_before_its_first_answer", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    hold(p, "held", :fail)
    assert {:error, :start_failed} = DynamicUnits.start(d, "held")
    refute Map.has_key?(:sys.get_state(d).entries, "held")
    assert :sys.get_state(d).entries == %{}
    assert DynamicSupervisor.count_children(p.supervisor).active == 0
  end

  test "DY8 a held unit_options callback holds no other identity", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:first, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", controller}, 30_000
    timed_call(:second, fn -> DynamicUnits.start(d, "held") end)
    timed_call(:find, fn -> DynamicUnits.find(d, "other") end)
    timed_call(:stop, fn -> DynamicUnits.stop(d, "other") end)
    assert {:not_found, find_ms} = answer(:find)
    assert {:ok, stop_ms} = answer(:stop)
    refute_receive {:timed, :first, _, _}, 0
    IO.puts("group 4 while the callback is held: find #{find_ms} ms, stop #{stop_ms} ms")
    probe(%{callback: :ok})
    send(controller, :continue)
    assert {{:ok, pid}, _} = answer(:first)
    assert {{:ok, ^pid}, _} = answer(:second)
    assert {:ok, ^pid} = DynamicUnits.find(d, "held")
    assert DynamicSupervisor.count_children(p.supervisor).active == 1
    assert Registry.lookup(p.registry, "held") == [{pid, nil}]
  end

  test "DY9 a route's wake holds no other identity", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:route, fn -> DynamicUnits.route(d, "woken", {:durable_unit_input, "in", 4}) end)
    assert_receive {:starting, "woken", controller}, 30_000
    timed_call(:find, fn -> DynamicUnits.find(d, "other") end)
    assert {:not_found, find_ms} = answer(:find)
    refute_receive {:timed, :route, _, _}, 0
    IO.puts("group 5 while the wake's callback is held: find #{find_ms} ms")
    probe(%{callback: :ok})
    send(controller, :continue)
    assert {{:ok, :routed}, _} = answer(:route)
    {:ok, pid} = DynamicUnits.find(d, "woken")
    assert_receive {:evaluated, ^pid, _, 4}, 1_000
    refute_receive {:evaluated, _, _, _}, 100
    assert DurableUnit.snapshot(pid) == 10
  end

  test "route_barrier_does_not_hold_the_directory", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "held")
    observer = self()

    spawn(fn ->
      send(observer, {:held_step, DurableUnit.step(unit, "busy", {:block, 1}, :infinity)})
    end)

    assert_receive {:evaluated, ^unit, _, {:block, 1}}, 30_000
    timed_call(:route, fn -> DynamicUnits.route(d, "held", {:durable_unit_input, "late", 2}) end)
    # The route barrier is outstanding: its snapshot call waits in the held Unit's mailbox.
    eventually(fn ->
      {:messages, queued} = Process.info(unit, :messages)

      map_size(:sys.get_state(d).routes) == 1 and
        Enum.any?(queued, &match?({:"$gen_call", _, :snapshot}, &1))
    end)

    assert {:ok, ^unit} = DynamicUnits.find(d, "held")
    assert {:ok, ^unit} = DynamicUnits.start(d, "held")
    timed_call(:other, fn -> DynamicUnits.start(d, "other") end)
    assert {{:ok, other}, other_ms} = answer(:other)
    timed_call(:find, fn -> DynamicUnits.find(d, "other") end)
    assert {{:ok, ^other}, find_ms} = answer(:find)
    refute_receive {:timed, :route, _, _}, 0

    # The route process answers its caller itself: with the directory suspended, the answer
    # still arrives when the barrier ends.
    {route_result, route_ms} =
      try do
        assert :erlang.suspend_process(d)
        answer(:route)
      after
        resume_suspended(d)
      end

    assert route_result == {:indeterminate, :delivery}
    assert route_ms >= 5_000
    IO.puts("group 6: start other #{other_ms} ms, find #{find_ms} ms, route #{route_ms} ms")
    send(unit, :continue)
  end

  test "stop_during_callback_leaves_no_child", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:first, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", controller}, 30_000
    timed_call(:second, fn -> DynamicUnits.start(d, "held") end)
    eventually(fn -> length(:sys.get_state(d).entries["held"].waiters) == 2 end)
    timed_call(:stop, fn -> DynamicUnits.stop(d, "held") end)
    eventually(fn -> :sys.get_state(d).entries["held"].cancel != [] end)
    refute_receive {:timed, :stop, _, _}, 100
    probe(%{callback: :ok})
    send(controller, :continue)
    assert {:ok, _} = answer(:stop)
    assert {{:error, :busy}, _} = answer(:first)
    assert {{:error, :busy}, _} = answer(:second)
    eventually(fn -> DynamicSupervisor.count_children(p.supervisor).specs == 0 end)
    # Registry removes a name after its process exits, asynchronously.
    eventually(fn -> Registry.lookup(p.registry, "held") == [] end)
    assert {:ok, _} = DynamicUnits.start(d, "held")
  end

  test "orphan_of_a_dead_starter_is_stopped", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    sup = p.supervisor
    probe(%{callback: :block})
    timed_call(:first, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", starter}, 30_000

    try do
      assert :erlang.suspend_process(sup)
      probe(%{callback: :ok})
      send(starter, :continue)
      # The per-start process is now blocked in start_child/2.
      eventually(fn ->
        match?({:message_queue_len, n} when n > 0, Process.info(sup, :message_queue_len))
      end)

      Process.exit(starter, :kill)
      assert {{:error, :busy}, _} = answer(:first)
      # The stop answers only after the dead starter's start has settled (the supervisor has
      # answered once more) and the child it produced is stopped.
      timed_call(:stop, fn -> DynamicUnits.stop(d, "held") end)
      eventually(fn -> :sys.get_state(d).entries["held"].cancel != [] end)
      refute_receive {:timed, :stop, _, _}, 100
    after
      resume_suspended(sup)
    end

    assert {:ok, _} = answer(:stop)
    assert DynamicSupervisor.count_children(sup).specs == 0
    eventually(fn -> Registry.lookup(p.registry, "held") == [] end)
    assert :sys.get_state(d).entries == %{}
    assert {:ok, _} = DynamicUnits.start(d, "held")
  end

  ## Review of 0c60a34a

  test "terminal_end_before_the_monitor_is_a_failed_start", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    hold(p, "held", :fail)

    if recovery_after_init?() do
      # After runtime/durable-unit's change the Unit ends in handle_continue/2, before or after
      # the directory's monitor; either way the start fails.
      assert {:error, :start_failed} = DynamicUnits.start(d, "held")
    else
      terminal_before_monitor(d)
    end
  end

  defp terminal_before_monitor(d) do
    probe(%{block_offer: true})
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:offered, unit, %Outbox.Item{stream: "held"}}, 30_000
    ref = Process.monitor(unit)

    try do
      assert :erlang.suspend_process(d)
      send(unit, :continue)

      assert_receive {:DOWN, ^ref, :process, ^unit, {:shutdown, :durable_unit_transition_failed}},
                     30_000
    after
      resume_suspended(d)
      probe(%{block_offer: false})
    end

    assert {{:error, :start_failed}, _} = answer(:start)
    eventually(fn -> :sys.get_state(d).entries == %{} end)
  end

  test "cancellation_stops_the_replacement", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", starter}, 30_000
    timed_call(:stop, fn -> DynamicUnits.stop(d, "held") end)
    eventually(fn -> :sys.get_state(d).entries["held"].cancel != [] end)

    try do
      assert :erlang.suspend_process(d)
      probe(%{callback: :ok})
      send(starter, :continue)
      # The starter's report waits in the suspended directory; the child is then replaced.
      eventually(fn ->
        {:messages, queued} = Process.info(d, :messages)
        Enum.any?(queued, &match?({:start_child, ^starter, {:ok, _}}, &1))
      end)

      [{first, nil}] = Registry.lookup(p.registry, "held")
      Process.exit(first, :kill)

      eventually(fn ->
        {:messages, queued} = Process.info(d, :messages)
        Enum.any?(queued, &match?({:unit_started, "held", _, pid} when pid != first, &1))
      end)
    after
      resume_suspended(d)
    end

    assert {:ok, _} = answer(:stop)
    assert {{:error, :busy}, _} = answer(:start)
    assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    eventually(fn -> Registry.lookup(p.registry, "held") == [] end)
    assert :sys.get_state(d).entries == %{}
  end

  test "bookkeeping_holds_only_live_callers_and_settled_starts", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:first, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", starter}, 30_000

    # A burst of callers that give up their wait (here: they die) leaves no record, with no
    # later call needed: the directory monitors each caller.
    callers =
      for _ <- 1..12 do
        spawn(fn -> DynamicUnits.start(d, "held") end)
      end

    eventually(fn -> length(:sys.get_state(d).entries["held"].waiters) == 13 end)
    for caller <- callers, do: Process.exit(caller, :kill)
    eventually(fn -> length(:sys.get_state(d).entries["held"].waiters) == 1 end)
    timed_call(:last, fn -> DynamicUnits.start(d, "held") end)

    eventually(fn ->
      waiters = :sys.get_state(d).entries["held"].waiters
      length(waiters) == 2 and Enum.all?(waiters, fn {{pid, _}, _, _} -> Process.alive?(pid) end)
    end)

    # A dead starter's start settles once; nothing of it stays.
    starter =
      Enum.reduce(1..3, starter, fn round, starter ->
        Process.exit(starter, :kill)

        if round == 1 do
          assert {{:error, :busy}, _} = answer(:first)
          assert {{:error, :busy}, _} = answer(:last)
        else
          assert {{:error, :busy}, _} = answer(:again)
        end

        eventually(fn -> :sys.get_state(d).entries == %{} end)
        timed_call(:again, fn -> DynamicUnits.start(d, "held") end)
        assert_receive {:starting, "held", next}, 30_000
        next
      end)

    probe(%{callback: :ok})
    send(starter, :continue)
    assert {{:ok, _}, _} = answer(:again)
    assert map_size(:sys.get_state(d).entries) == 1
    assert :sys.get_state(d).routes == %{}
  end

  test "a_stale_or_lost_barrier_report_does_not_decide_the_start", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    hold(p, "held", {:block, 1})
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:evaluated, unit, _, {:block, 1}}, 30_000
    helper = :sys.get_state(d).entries["held"].helper
    # A report from a process that is not the current helper is not heard.
    send(d, {:start_barrier, spawn(fn -> :ok end), :ok})
    assert {:error, :busy} = DynamicUnits.find(d, "held")
    # The current barrier helper lost while the Unit lives: a new one takes over.
    Process.exit(helper, :kill)
    eventually(fn -> :sys.get_state(d).entries["held"].helper not in [nil, helper] end)
    # The old helper's late success is not heard either.
    send(d, {:start_barrier, helper, :ok})
    assert {:error, :busy} = DynamicUnits.find(d, "held")
    send(unit, :continue)
    assert {{:ok, ^unit}, _} = answer(:start)
    assert {:ok, ^unit} = DynamicUnits.find(d, "held")
  end

  test "a_restart_in_init_holds_no_other_identity", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "restarting")
    assert {:ok, :applied} = DurableUnit.step(unit, "seed", 5)
    probe(%{block_offer: true})
    Process.exit(unit, :kill)

    assert_receive {:offered, restarted, %Outbox.Item{stream: "restarting"}} when restarted != unit,
                   30_000

    # The restart's init holds the supervisor; an unrelated identity needs only the Registry.
    timed_call(:find, fn -> DynamicUnits.find(d, "unrelated") end)
    assert {:not_found, find_ms} = answer(:find)
    IO.puts("restart in init: find of an unrelated identity #{find_ms} ms")
    probe(%{block_offer: false})
    send(restarted, :continue)
    eventually(fn -> DynamicUnits.find(d, "restarting") == {:ok, restarted} end)
  end

  test "a_route_worker_that_dies_before_reporting", ctx do
    p = pool(Map.put(ctx, :observer, self()), RegistryA, idle_ms: 200)
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "routed")
    message = {:durable_unit_input, "lost", 3}

    try do
      assert :erlang.suspend_process(unit)
      :erlang.trace(d, true, [:send, :set_on_spawn, {:tracer, self()}])
      timed_call(:route, fn -> DynamicUnits.route(d, "routed", message) end)
      assert_receive {:trace, worker, :send, ^message, ^unit}, 30_000
      Process.exit(worker, :kill)
      assert {{:indeterminate, :delivery}, _} = answer(:route)
      eventually(fn -> :sys.get_state(d).routes == %{} end)
      assert :sys.get_state(d).entries["routed"].routes == []
    after
      untrace(d, [:send, :set_on_spawn])
      resume_suspended(unit)
    end

    # No outstanding route remains, so idle expiry acts.
    absent(p, "routed")
  end

  test "a_stale_route_report_does_not_refresh_a_replacement", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "routed")
    message = {:durable_unit_input, "old", 3}

    {worker, token} =
      try do
        assert :erlang.suspend_process(unit)
        :erlang.trace(d, true, [:send, :set_on_spawn, {:tracer, self()}])
        timed_call(:route, fn -> DynamicUnits.route(d, "routed", message) end)
        assert_receive {:trace, worker, :send, {:"$gen_call", _, :snapshot}, ^unit}, 30_000
        untrace(d, [:send, :set_on_spawn])
        assert :erlang.suspend_process(worker)
        # The old Unit answers the barrier, then ends; the replacement goes live.
        assert :erlang.resume_process(unit)

        eventually(fn ->
          match?({:message_queue_len, n} when n > 0, Process.info(worker, :message_queue_len))
        end)

        Process.exit(unit, :kill)
        eventually(fn -> match?({:ok, pid} when pid != unit, DynamicUnits.find(d, "routed")) end)
        {worker, :sys.get_state(d).entries["routed"].token}
      after
        untrace(d, [:send, :set_on_spawn])
        resume_suspended(unit)
      end

    assert :erlang.resume_process(worker)
    assert {{:ok, :routed}, _} = answer(:route)
    eventually(fn -> :sys.get_state(d).routes == %{} end)
    assert :sys.get_state(d).entries["routed"].token == token
  end

  ## Second review of the ELZ-516 batch

  # The starter is suspended inside start_child/2; the supervisor then completes the start, so
  # the directory learns the PID from the announcement while the starter's report waits.
  defp announced_before_report(p, d, id) do
    sup = p.supervisor
    probe(%{callback: :block})
    timed_call(:start, fn -> DynamicUnits.start(d, id) end)
    assert_receive {:starting, ^id, starter}, 30_000
    probe(%{callback: :ok})

    try do
      assert :erlang.suspend_process(sup)
      send(starter, :continue)

      eventually(fn ->
        match?({:message_queue_len, n} when n > 0, Process.info(sup, :message_queue_len))
      end)

      assert :erlang.suspend_process(starter)
    after
      resume_suspended(sup)
    end

    eventually(fn -> is_pid(:sys.get_state(d).entries[id].pid) end)
    {starter, :sys.get_state(d).entries[id].pid}
  end

  test "a_replacement_does_not_answer_the_first_admissions_waiters", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", starter}, 30_000
    probe(%{callback: :ok})

    try do
      assert :erlang.suspend_process(d)
      send(starter, :continue)

      # The first Unit is started and announced, ends abnormally before the directory watches
      # it, and its replacement is announced too, all before the directory reads its mailbox.
      eventually(fn ->
        {:messages, queued} = Process.info(d, :messages)
        Enum.any?(queued, &match?({:start_child, ^starter, {:ok, _}}, &1))
      end)

      [{first, nil}] = Registry.lookup(p.registry, "held")
      Process.exit(first, :kill)

      eventually(fn ->
        {:messages, queued} = Process.info(d, :messages)
        Enum.any?(queued, &match?({:unit_started, "held", _, pid} when pid != first, &1))
      end)
    after
      resume_suspended(d)
    end

    assert {{:error, :busy}, _} = answer(:start)
    eventually(fn -> match?({:ok, _}, DynamicUnits.find(d, "held")) end)
  end

  test "a_cancelled_start_that_then_fails_is_busy", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {:ok, _} = DynamicUnits.start(d, "a")
    {:ok, _} = DynamicUnits.start(d, "b")
    probe(%{callback: :block})
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", starter}, 30_000
    timed_call(:stop, fn -> DynamicUnits.stop(d, "held") end)
    eventually(fn -> :sys.get_state(d).entries["held"].cancel != [] end)
    probe(%{callback: :ok})
    # The supervisor is full, so the child start fails after the stop came.
    send(starter, :continue)
    assert {{:error, :busy}, _} = answer(:start)
    assert {:ok, _} = answer(:stop)
    refute Map.has_key?(:sys.get_state(d).entries, "held")
  end

  test "a_stop_with_a_known_pid_does_not_wait_for_the_starter", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {starter, unit} = announced_before_report(p, d, "held")

    try do
      timed_call(:stop, fn -> DynamicUnits.stop(d, "held") end)
      assert {:ok, stop_ms} = answer(:stop)
      IO.puts("stop with a known pid, starter suspended: #{stop_ms} ms")
      assert {{:error, :busy}, _} = answer(:start)
      refute Process.alive?(unit)
      assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    after
      resume_suspended(starter)
    end

    eventually(fn -> Registry.lookup(p.registry, "held") == [] end)
    assert {:ok, _} = DynamicUnits.start(d, "held")
  end

  test "a_unit_down_during_settlement_keeps_it_settling", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    sup = p.supervisor
    {starter, unit} = announced_before_report(p, d, "held")

    try do
      assert :erlang.suspend_process(sup)
      Process.exit(starter, :kill)
      assert {{:error, :busy}, _} = answer(:start)
      eventually(fn -> :sys.get_state(d).entries["held"].phase == :settling end)
      ref = Process.monitor(unit)
      Process.exit(unit, :kill)
      assert_receive {:DOWN, ^ref, :process, ^unit, :killed}
      eventually(fn -> :sys.get_state(d).entries["held"].phase == :settling end)
    after
      resume_suspended(sup)
    end

    # The supervisor restarts the Unit; settlement stops that child too.
    eventually(fn -> DynamicSupervisor.count_children(sup).specs == 0 end)
    eventually(fn -> :sys.get_state(d).entries == %{} end)
    eventually(fn -> Registry.lookup(p.registry, "held") == [] end)
  end

  test "a_waking_routes_delivery_survives_its_caller", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    router = spawn(fn -> DynamicUnits.route(d, "held", {:durable_unit_input, "kept", 4}) end)
    assert_receive {:starting, "held", starter}, 30_000
    Process.exit(router, :kill)
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    eventually(fn -> length(:sys.get_state(d).entries["held"].waiters) == 2 end)
    probe(%{callback: :ok})
    send(starter, :continue)
    assert {{:ok, unit}, _} = answer(:start)
    assert_receive {:evaluated, ^unit, _, 4}, 30_000
    eventually(fn -> :sys.get_state(d).routes == %{} end)
  end

  test "a_replacement_starts_with_no_routes_of_the_old_unit", ctx do
    p = pool(Map.put(ctx, :observer, self()), RegistryA, idle_ms: 200)
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "routed")

    worker =
      try do
        assert :erlang.suspend_process(unit)
        :erlang.trace(d, true, [:send, :set_on_spawn, {:tracer, self()}])

        timed_call(:route, fn ->
          DynamicUnits.route(d, "routed", {:durable_unit_input, "old", 3})
        end)

        assert_receive {:trace, worker, :send, {:"$gen_call", _, :snapshot}, ^unit}, 30_000
        untrace(d, [:send, :set_on_spawn])
        assert :erlang.suspend_process(worker)
        Process.exit(unit, :kill)
        worker
      after
        untrace(d, [:send, :set_on_spawn])
      end

    # The replacement goes live with no outstanding route, so its idle expiry acts while the
    # old route's worker is still suspended.
    eventually(fn ->
      match?(
        %{phase: :live, pid: pid, routes: []} when pid != unit,
        :sys.get_state(d).entries["routed"]
      )
    end)

    absent(p, "routed")
    assert :erlang.resume_process(worker)
    assert {{:indeterminate, :delivery}, _} = answer(:route)
    eventually(fn -> :sys.get_state(d).routes == %{} end)
  end

  test "an_explicit_call_about_a_restarting_identity_and_an_unrelated_call", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    {:ok, unit} = DynamicUnits.start(d, "restarting")
    assert {:ok, :applied} = DurableUnit.step(unit, "seed", 5)
    probe(%{block_offer: true})
    Process.exit(unit, :kill)

    assert_receive {:offered, restarted, %Outbox.Item{stream: "restarting"}} when restarted != unit,
                   30_000

    # A find of the restarting identity first, then an unrelated find.
    sup = p.supervisor
    :erlang.trace(d, true, [:send, {:tracer, self()}])
    timed_call(:same, fn -> DynamicUnits.find(d, "restarting") end)

    unless recovery_after_init?() do
      # The directory has asked the supervisor before the unrelated call is submitted.
      assert_receive {:trace, ^d, :send, {:"$gen_call", _, :which_children}, ^sup}, 30_000
    end

    untrace(d, [:send])
    timed_call(:other, fn -> DynamicUnits.find(d, "unrelated") end)

    if recovery_after_init?() do
      # The restart does not hold the supervisor: both answer.
      assert {{:error, :busy}, _} = answer(:same)
      assert {:not_found, _} = answer(:other)
      probe(%{block_offer: false})
      send(restarted, :continue)
    else
      # The explicit call reads the supervisor, which the restart's init holds, and the
      # directory waits with it: the unrelated call waits behind it (README).
      refute_receive {:timed, _, _, _}, 300
      probe(%{block_offer: false})
      send(restarted, :continue)
      assert {same, _} = answer(:same)
      assert same in [{:ok, restarted}, {:error, :busy}]
      assert {:not_found, _} = answer(:other)
    end

    eventually(fn -> DynamicUnits.find(d, "restarting") == {:ok, restarted} end)
  end

  ## Third review: one pending stop per living caller

  test "repeated_stops_of_one_living_caller_hold_one_record", ctx do
    p = pool(Map.put(ctx, :observer, self()))
    d = p.directory
    probe(%{callback: :block})
    timed_call(:start, fn -> DynamicUnits.start(d, "held") end)
    assert_receive {:starting, "held", starter}, 30_000
    observer = self()

    stopper =
      spawn(fn ->
        for _ <- 1..8 do
          try do
            GenServer.call(d, {:stop, "held"}, 30)
          catch
            :exit, _ -> :timeout
          end
        end

        send(observer, :stops_sent)
        receive do: (:never -> :ok)
      end)

    assert_receive :stops_sent, 30_000
    cancel = :sys.get_state(d).entries["held"].cancel
    assert [{{^stopper, _}, :stop, _}] = cancel
    probe(%{callback: :ok})
    send(starter, :continue)
    assert {{:error, :busy}, _} = answer(:start)
    eventually(fn -> :sys.get_state(d).entries == %{} end)
    assert DynamicSupervisor.count_children(p.supervisor).specs == 0
    Process.exit(stopper, :kill)
  end

  ## The directory's state table, and every ordering of its events

  # One identity's entry, as the table names it.
  defp abstract(nil), do: :absent
  defp abstract(%{phase: :starting, stage: :child, pid: nil, cancel: []}), do: :child
  defp abstract(%{phase: :starting, stage: :child, pid: nil}), do: :cancelled
  defp abstract(%{phase: :starting, stage: :child}), do: :announced
  defp abstract(%{phase: :starting, stage: :barrier}), do: :barrier
  defp abstract(%{phase: phase}), do: phase

  # The directory's state table for one identity: {state, event} => {next state, reply owed to
  # a waiting start, reply owed to a waiting stop}; nil owes nothing at that event. A reply is
  # owed once, to a caller that still waits. States: :absent (no entry); :child (the starter's
  # callback or start_child/2 may be in flight, no pid known); :cancelled (the same, with a stop
  # waiting); :announced (the supervisor announced the child, the starter has not reported);
  # :barrier (the first-answer barrier runs); :live; :reconciling (the Unit exited, a helper
  # reads the supervisor); :settling (the starter died with its start possibly in flight).
  # Events: :start and :stop calls (a stop of a :live or :reconciling entry names what the
  # supervisor holds: the Unit :alive, :gone, or :restarted); an announcement of this
  # admission, of the pid the entry knows (:announce_same) or another (:announce_new); the
  # starter's report; the barrier's report; the Unit's DOWN; a helper's abnormal end
  # (:helper_down); a waiting caller's DOWN (:caller_down); the reconcile helper's report
  # (:children_empty when neither the supervisor nor the Registry holds a child); the settle
  # helper's report (:settled). Any report or DOWN of an earlier helper, admission or Unit is
  # :stale and changes nothing.
  @table %{
    {:absent, :start} => {:child, nil, nil},
    {:absent, :stop} => {:absent, nil, :ok},
    {:child, :announce_new} => {:announced, nil, nil},
    {:child, :report_ok} => {:barrier, nil, nil},
    {:child, :stop} => {:cancelled, nil, nil},
    {:child, :caller_down} => {:child, nil, nil},
    {:child, :helper_down} => {:settling, :busy, nil},
    {:cancelled, :announce_new} => {:absent, :busy, :ok},
    {:cancelled, :report_ok} => {:absent, :busy, :ok},
    {:cancelled, :stop} => {:cancelled, nil, nil},
    {:cancelled, :caller_down} => {:cancelled, nil, nil},
    {:cancelled, :helper_down} => {:settling, :busy, nil},
    {:announced, :announce_same} => {:announced, nil, nil},
    {:announced, :announce_new} => {:barrier, :busy, nil},
    {:announced, :report_ok} => {:barrier, nil, nil},
    {:announced, :stop} => {:absent, :busy, :ok},
    {:announced, {:down, :terminal}} => {:absent, :start_failed, nil},
    {:announced, {:down, :abnormal}} => {:reconciling, :busy, nil},
    {:announced, {:down, :noproc}} => {:reconciling, nil, nil},
    {:announced, :caller_down} => {:announced, nil, nil},
    {:announced, :helper_down} => {:settling, :busy, nil},
    {:barrier, :barrier_ok} => {:live, :ok, nil},
    {:barrier, :barrier_exit} => {:barrier, nil, nil},
    {:barrier, :announce_same} => {:barrier, nil, nil},
    {:barrier, :announce_new} => {:barrier, :busy, nil},
    {:barrier, :stop} => {:absent, :busy, :ok},
    {:barrier, {:down, :terminal}} => {:absent, :start_failed, nil},
    {:barrier, {:down, :abnormal}} => {:reconciling, :busy, nil},
    {:barrier, {:down, :noproc}} => {:reconciling, nil, nil},
    {:barrier, :caller_down} => {:barrier, nil, nil},
    {:barrier, :helper_down} => {:barrier, nil, nil},
    {:live, :announce_same} => {:live, nil, nil},
    {:live, :announce_new} => {:barrier, nil, nil},
    {:live, {:down, :terminal}} => {:reconciling, nil, nil},
    {:live, {:down, :abnormal}} => {:reconciling, nil, nil},
    {:live, {:down, :noproc}} => {:reconciling, nil, nil},
    {:live, {:stop, :alive}} => {:absent, nil, :ok},
    {:live, {:stop, :gone}} => {:absent, nil, :ok},
    {:live, {:stop, :restarted}} => {:absent, nil, :ok},
    {:reconciling, :children_empty} => {:absent, :start_failed, nil},
    {:reconciling, :children_present} => {:live, :busy, nil},
    {:reconciling, :announce_same} => {:reconciling, nil, nil},
    {:reconciling, :announce_new} => {:barrier, :busy, nil},
    {:reconciling, {:stop, :gone}} => {:absent, :start_failed, :ok},
    {:reconciling, {:stop, :restarted}} => {:absent, :busy, :ok},
    {:reconciling, :caller_down} => {:reconciling, nil, nil},
    {:reconciling, :helper_down} => {:reconciling, nil, nil},
    {:settling, :announce_same} => {:settling, nil, nil},
    {:settling, :announce_new} => {:settling, nil, nil},
    {:settling, {:down, :terminal}} => {:settling, nil, nil},
    {:settling, {:down, :abnormal}} => {:settling, nil, nil},
    {:settling, {:down, :noproc}} => {:settling, nil, nil},
    {:settling, :stop} => {:settling, nil, nil},
    {:settling, :caller_down} => {:settling, nil, nil},
    {:settling, :helper_down} => {:settling, nil, nil},
    {:settling, :settled} => {:absent, nil, :ok}
  }

  # The orderings: each path's steps in every order its causal rules allow ({a, b}: a first).
  # dA delivers the first announcement, dS the starter's report, dX the dead starter's DOWN, dD
  # the Unit's DOWN, dA2 a restart's announcement (after dA: both come from the supervisor), dR the reconcile or settle helper's report;
  # C is a stop call, T the start caller's death (its DOWN delivered), K the Unit's end
  # (:terminal, :abnormal, or :slow: abnormal while the supervisor has not processed the exit
  # until the directory, or anyone, next asks it). A step whose message is not there (yet, or
  # any more, taken by the directory's own receive) does nothing. After the steps, the rest of
  # the directory's mailbox is delivered in order until nothing is pending.
  @orderings [
    {:start, :terminal, [:dA, :dS, :C, :T, :K, :dD], [{:K, :dD}]},
    {:start, :abnormal, [:dA, :dS, :C, :T, :K, :dD, :dA2], [{:K, :dD}, {:K, :dA2}, {:dA, :dA2}]},
    {:stop, :terminal, [:C, :K, :dD, :dR], [{:K, :dD}, {:dD, :dR}]},
    {:stop, :abnormal, [:C, :K, :dD, :dA2, :dR], [{:K, :dD}, {:dD, :dR}, {:K, :dA2}]},
    {:stop, :slow, [:C, :K, :dD, :dA2, :dR], [{:K, :dD}, {:dD, :dR}, {:K, :dA2}]},
    {:settle, :terminal, [:dA, :dX, :C, :K, :dD, :dR], [{:dX, :dR}, {:K, :dD}]},
    {:settle, :abnormal, [:dA, :dX, :C, :K, :dD, :dA2, :dR],
     [{:dX, :dR}, {:K, :dD}, {:K, :dA2}, {:dA, :dA2}]},
    {:settle, :slow, [:dA, :dX, :C, :K, :dD, :dA2, :dR],
     [{:dX, :dR}, {:K, :dD}, {:K, :dA2}, {:dA, :dA2}]}
  ]

  defp perms([]), do: [[]]
  defp perms(items), do: for(x <- items, rest <- perms(items -- [x]), do: [x | rest])

  defp first?(order, a, b),
    do: Enum.find_index(order, &(&1 == a)) < Enum.find_index(order, &(&1 == b))

  # Runs one ordering in a fresh process that plays the directory: it calls the directory's
  # own callbacks with real messages from a real supervisor, Registry, starter and Units, in
  # the chosen order, and checks each transition against the table.
  defp ord_run(ctx, path, variant, steps) do
    fn ->
      try do
        ord_execute(ctx, path, variant, steps)
      rescue
        e -> {:failed, Exception.message(e)}
      catch
        kind, reason -> {:failed, inspect({kind, reason})}
      end
    end
    |> Task.async()
    |> Task.await(60_000)
  end

  defp ord_execute(ctx, path, variant, steps) do
    n = System.unique_integer([:positive])
    id = "ord-#{n}"
    registry = :"ord_registry_#{n}"
    {:ok, registry_sup} = Registry.start_link(keys: :unique, name: registry)
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one, max_children: 2)
    run_pid = self()
    hold = path == :settle

    callback = fn identity ->
      if hold do
        send(run_pid, {:starting, identity, self()})
        receive do: (:continue -> :ok)
      end

      ctx.opts
    end

    options = [registry: registry, supervisor: sup, unit_options: callback, idle_ms: 60_000]
    {:ok, state} = DynamicUnits.init(options)
    callers = %{start: ord_caller(:start), stop: ord_caller(:stop)}

    run = %{
      id: id,
      state: state,
      registry: registry,
      supervisor: sup,
      variant: variant,
      killed: nil,
      unit: nil,
      starter: nil,
      callers: callers,
      waiting: %{start: false, stop: false},
      expected: [],
      trail: []
    }

    try do
      run
      |> ord_call(:start, {:start, id})
      |> ord_setup(path)
      |> then(&Enum.reduce(steps, &1, fn step, run -> ord_step(run, step) end))
      |> ord_release()
      |> ord_drain()
      |> ord_check()
    after
      if suspender = Process.get(:ord_suspender), do: ord_release_pid(suspender)
      Enum.each(Map.values(callers), &Process.exit(&1, :kill))
      DynamicSupervisor.stop(sup)
      Supervisor.stop(registry_sup)
    end
  end

  defp ord_caller(name) do
    run = self()
    spawn(fn -> ord_forward(run, name) end)
  end

  defp ord_forward(run, name) do
    receive do
      {:ping, ref} -> send(run, {:pong, ref})
      {tag, reply} when is_reference(tag) -> send(run, {:replied, name, reply})
    end

    ord_forward(run, name)
  end

  defp ord_setup(run, :settle) do
    id = run.id
    assert_receive {:starting, ^id, starter}, 30_000
    ord_suspend(run.supervisor)
    send(starter, :continue)
    ord_until(fn -> match?({_, n} when n > 0, Process.info(run.supervisor, :message_queue_len)) end)
    ref = Process.monitor(starter)
    Process.exit(starter, :kill)
    assert_receive {:DOWN, ^ref, :process, ^starter, :killed}
    ord_release_pid(Process.get(:ord_suspender))
    unit = ord_until(fn -> ord_find(&match?({:unit_started, ^id, _, _}, &1)) end)
    ord_until(fn -> ord_find(&match?({:DOWN, _, :process, ^starter, _}, &1)) end)
    %{run | unit: elem(unit, 3), starter: starter}
  end

  defp ord_setup(run, path) do
    id = run.id

    {:unit_started, _, _, unit} =
      ord_until(fn -> ord_find(&match?({:unit_started, ^id, _, _}, &1)) end)

    ord_until(fn -> ord_find(&match?({:start_child, _, {:ok, ^unit}}, &1)) end)
    run = %{run | unit: unit}

    if path == :stop do
      run = ord_drain(run)
      assert abstract(run.state.entries[id]) == :live
      run
    else
      run
    end
  end

  defp ord_find(pred) do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.find(messages, pred)
  end

  defp ord_until(fun, remaining \\ 2_000) do
    case fun.() do
      result when result in [nil, false] ->
        if remaining == 0, do: raise("a step's precondition never held")
        Process.sleep(1)
        ord_until(fun, remaining - 1)

      result ->
        result
    end
  end

  # Holds the supervisor; it is released when anyone asks it something besides the exit it holds,
  # or when the steps end.
  defp ord_suspend(sup) do
    run = self()

    suspender =
      spawn(fn ->
        true = :erlang.suspend_process(sup)
        send(run, {:suspended, self()})
        ord_hold(sup)
      end)

    assert_receive {:suspended, ^suspender}
    Process.put(:ord_suspender, suspender)
    suspender
  end

  defp ord_hold(sup) do
    receive do
      :release -> :ok
    after
      1 ->
        case Process.info(sup, :message_queue_len) do
          {_, n} when n >= 2 -> :ok
          _ -> ord_hold(sup)
        end
    end
  end

  defp ord_release_pid(nil), do: :ok

  defp ord_release_pid(suspender) do
    ref = Process.monitor(suspender)
    send(suspender, :release)
    assert_receive {:DOWN, ^ref, :process, ^suspender, _}
    Process.delete(:ord_suspender)
  end

  defp ord_release(run) do
    ord_release_pid(Process.get(:ord_suspender))
    # The supervisor has processed what it held, and announced any restart, before it answers.
    :sys.get_state(run.supervisor)
    run
  end

  defp ord_step(run, :dA),
    do: ord_take(run, &match?({:unit_started, _, _, pid} when pid == run.unit, &1))

  defp ord_step(run, :dA2),
    do: ord_take(run, &match?({:unit_started, _, _, pid} when pid != run.unit, &1))

  defp ord_step(run, :dS), do: ord_take(run, &match?({:start_child, _, _}, &1))

  defp ord_step(run, :dX),
    do: ord_take(run, &match?({:DOWN, _, :process, pid, _} when pid == run.starter, &1))

  defp ord_step(run, :dR),
    do: ord_take(run, &(match?({:settled, _}, &1) or match?({:children, _, _}, &1)))

  # The DOWN of the Unit the directory watches.
  defp ord_step(run, :dD) do
    case run.state.entries[run.id] do
      %{ref: ref} when is_reference(ref) -> ord_take(run, &match?({:DOWN, ^ref, _, _, _}, &1))
      _ -> run
    end
  end

  defp ord_step(run, :C), do: ord_call(run, :stop, {:stop, run.id})

  defp ord_step(run, :T) do
    caller = run.callers.start
    entry = run.state.entries[run.id]

    monitored =
      entry &&
        Enum.find(entry.waiters ++ entry.cancel, fn {from, _, _} -> match?({^caller, _}, from) end)

    # What the caller was answered so far is relayed before it dies.
    ping = make_ref()
    send(caller, {:ping, ping})
    assert_receive {:pong, ^ping}, 5_000
    ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    run = put_in(run.waiting.start, false)

    case monitored do
      {_, _, mref} when mref != nil ->
        ord_until(fn -> ord_find(&match?({:DOWN, ^mref, _, _, _}, &1)) end)
        ord_take(run, &match?({:DOWN, ^mref, _, _, _}, &1))

      _ ->
        run
    end
  end

  defp ord_step(run, :K) do
    unit = run.unit
    id = run.id

    cond do
      not Process.alive?(unit) ->
        run

      run.variant == :terminal ->
        GenServer.stop(unit, :normal)
        ord_until(fn -> DynamicSupervisor.which_children(run.supervisor) == [] end)
        ord_until(fn -> Registry.lookup(run.registry, id) == [] end)
        %{run | killed: :gone}

      run.variant == :abnormal ->
        Process.exit(unit, :kill)
        ord_until(fn -> ord_find(&match?({:unit_started, ^id, _, pid} when pid != unit, &1)) end)
        %{run | killed: :restarted}

      run.variant == :slow ->
        ord_suspend(run.supervisor)
        Process.exit(unit, :kill)
        ord_until(fn -> Registry.lookup(run.registry, id) == [] end)
        %{run | killed: :restarted}
    end
  end

  defp ord_take(run, pred) do
    case ord_find(pred) do
      nil ->
        run

      message ->
        receive do
          ^message -> ord_deliver(run, message)
        end
    end
  end

  defp ord_call(run, kind, request) do
    caller = run.callers[kind]
    from = {caller, make_ref()}
    before = abstract(run.state.entries[run.id])

    event =
      if kind == :stop and before in [:live, :reconciling],
        do: {:stop, run.killed || :alive},
        else: kind

    run = put_in(run.waiting[kind], true)

    state =
      case DynamicUnits.handle_call(request, from, run.state) do
        {:reply, reply, state} ->
          GenServer.reply(from, reply)
          state

        {:noreply, state} ->
          state
      end

    ord_transition(%{run | state: state}, before, event)
  end

  defp ord_deliver(run, message) do
    before = abstract(run.state.entries[run.id])
    event = ord_event(run, message)
    {:noreply, state} = DynamicUnits.handle_info(message, run.state)
    run = ord_transition(%{run | state: state}, before, event)

    # A reconcile or settle helper has read the supervisor before the next step.
    case run.state.entries[run.id] do
      %{phase: phase, helper: helper} when phase in [:reconciling, :settling] and is_pid(helper) ->
        ord_until(fn ->
          not Process.alive?(helper) or
            ord_find(&(match?({:children, ^helper, _}, &1) or match?({:settled, ^helper}, &1)))
        end)

        run

      _ ->
        run
    end
  end

  defp ord_event(run, message) do
    entry = run.state.entries[run.id]
    helper = entry && entry.helper

    cond do
      entry == nil ->
        :stale

      match?({:start_child, ^helper, _}, message) and entry.phase == :starting and
          entry.stage == :child ->
        if match?({_, _, {:ok, _}}, message), do: :report_ok, else: :report_error

      match?({:start_barrier, ^helper, _}, message) and entry.stage == :barrier ->
        if elem(message, 2) == :ok, do: :barrier_ok, else: :barrier_exit

      match?({:children, ^helper, _}, message) and entry.phase == :reconciling ->
        if elem(message, 2) == [] and Registry.lookup(run.registry, run.id) == [],
          do: :children_empty,
          else: :children_present

      match?({:settled, ^helper}, message) and entry.phase == :settling ->
        :settled

      match?({:unit_started, _, generation, _} when generation == entry.generation, message) ->
        if elem(message, 3) == entry.pid, do: :announce_same, else: :announce_new

      match?({:DOWN, _, _, _, _}, message) ->
        {:DOWN, ref, :process, pid, reason} = message

        cond do
          entry.ref == ref and entry.pid == pid ->
            cond do
              reason == :noproc -> {:down, :noproc}
              reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) -> {:down, :terminal}
              true -> {:down, :abnormal}
            end

          entry.helper_ref == ref ->
            if reason == :normal, do: :stale, else: :helper_down

          Enum.any?(entry.waiters ++ entry.cancel, fn {_, _, m} -> m == ref end) ->
            :caller_down

          true ->
            :stale
        end

      true ->
        :stale
    end
  end

  defp ord_transition(run, before, event) do
    now = abstract(run.state.entries[run.id])
    run = %{run | trail: run.trail ++ [{before, event, now}]}

    {next, start_reply, stop_reply} =
      if event == :stale,
        do: {before, nil, nil},
        else:
          Map.get(@table, {before, event}) ||
            raise("no table row for #{inspect({before, event})}; trail #{inspect(run.trail)}")

    if now != next,
      do:
        raise(
          "#{inspect({before, event})} gave #{inspect(now)}, the table says #{inspect(next)}; " <>
            "trail #{inspect(run.trail)}"
        )

    entry = run.state.entries[run.id]

    if entry do
      for {pid, count} <-
            Enum.frequencies(for {{pid, _}, _, _} <- entry.waiters ++ entry.cancel, do: pid),
          count > 1,
          do: raise("caller #{inspect(pid)} holds #{count} records; trail #{inspect(run.trail)}")
    end

    run
    |> ord_owe(:start, start_reply)
    |> ord_owe(:stop, stop_reply)
  end

  defp ord_owe(run, _kind, nil), do: run

  defp ord_owe(run, kind, reply) do
    if run.waiting[kind] do
      %{run | waiting: Map.put(run.waiting, kind, false), expected: run.expected ++ [{kind, reply}]}
    else
      run
    end
  end

  @directory_messages [:start_child, :start_barrier, :children, :settled, :unit_started, :DOWN]

  defp ord_drain(run) do
    receive do
      message when is_tuple(message) and elem(message, 0) in @directory_messages ->
        ord_drain(ord_deliver(run, message))
    after
      0 ->
        entry = run.state.entries[run.id]

        if entry && is_pid(entry.helper) && Process.alive?(entry.helper) do
          receive do
            message when is_tuple(message) and elem(message, 0) in @directory_messages ->
              ord_drain(ord_deliver(run, message))
          after
            5_000 -> raise("a helper never reported; trail #{inspect(run.trail)}")
          end
        else
          :sys.get_state(run.supervisor)

          if ord_find(&(is_tuple(&1) and elem(&1, 0) in @directory_messages)),
            do: ord_drain(run),
            else: run
        end
    end
  end

  defp ord_check(run) do
    entry = run.state.entries[run.id]
    children = DynamicSupervisor.which_children(run.supervisor)
    # The Registry removes an ended process's name asynchronously.
    ord_until(fn ->
      Enum.all?(Registry.lookup(run.registry, run.id), fn {pid, _} -> Process.alive?(pid) end)
    end)

    registered = Registry.lookup(run.registry, run.id)

    case abstract(entry) do
      :absent ->
        if children != [] or registered != [],
          do:
            raise(
              "no entry, but the supervisor holds #{inspect(children)}; trail #{inspect(run.trail)}"
            )

      :live ->
        pid = entry.pid

        unless match?([{_, ^pid, _, _}], children) and registered == [{pid, nil}],
          do: raise("live #{inspect(pid)} but #{inspect(children)}; trail #{inspect(run.trail)}")

      other ->
        raise("ended #{inspect(other)}; trail #{inspect(run.trail)}")
    end

    for {kind, true} <- run.waiting,
        Process.alive?(run.callers[kind]),
        do: raise("the #{kind} caller still waits; trail #{inspect(run.trail)}")

    for caller <- Map.values(run.callers), Process.alive?(caller) do
      ref = make_ref()
      send(caller, {:ping, ref})
      assert_receive {:pong, ^ref}, 5_000
    end

    replies = ord_replies([])

    expected =
      for {kind, reply} <- run.expected do
        case {kind, reply} do
          {:stop, :ok} -> {:stop, :ok}
          {kind, reply} -> {kind, reply}
        end
      end

    actual =
      for {kind, reply} <- replies do
        case reply do
          {:ok, pid} when is_pid(pid) -> {kind, :ok}
          {:error, reason} -> {kind, reason}
          reply -> {kind, reply}
        end
      end

    if Enum.sort(actual) != Enum.sort(expected),
      do:
        raise(
          "replies #{inspect(replies)}, the table owes #{inspect(run.expected)}; trail #{inspect(run.trail)}"
        )

    :ok
  end

  defp ord_replies(acc) do
    receive do
      {:replied, kind, reply} -> ord_replies([{kind, reply} | acc])
    after
      0 -> acc
    end
  end

  test "every_ordering_follows_the_state_table", ctx do
    runs =
      for {path, variant, items, rules} <- @orderings,
          order <- perms(items),
          Enum.all?(rules, fn {a, b} -> first?(order, a, b) end),
          do: {path, variant, order}

    started = System.monotonic_time(:millisecond)

    failures =
      for {path, variant, order} <- runs,
          result = ord_run(ctx, path, variant, order),
          result != :ok,
          do: {path, variant, order, result}

    IO.puts("orderings: #{length(runs)} runs, #{System.monotonic_time(:millisecond) - started} ms")

    classes =
      failures
      |> Enum.group_by(fn {_, _, _, {:failed, text}} ->
        text |> String.split("; trail") |> hd() |> String.replace(~r/#PID<[^>]+>/, "#PID")
      end)
      |> Enum.map_join("\n", fn {class, [example | _] = all} ->
        "#{length(all)} x #{class}\n    e.g. #{inspect(example)}"
      end)

    assert failures == [], "#{length(failures)} orderings fail:\n" <> classes
  end

  test "a_settlement_read_before_a_childs_exit_keeps_it", ctx do
    # The reviewer's ordering: the settlement's supervisor read completes while the Unit lives;
    # the Unit then dies while the supervisor has not processed its exit.
    assert :ok = ord_run(ctx, :settle, :slow, [:dA, :dX, :K, :dD, :dR, :C, :dA2])
  end

  test "a_cancelled_starts_child_announced_then_ended_terminally_is_busy", ctx do
    assert :ok = ord_run(ctx, :start, :terminal, [:C, :dA, :K, :dD, :dS, :T])
  end
end
