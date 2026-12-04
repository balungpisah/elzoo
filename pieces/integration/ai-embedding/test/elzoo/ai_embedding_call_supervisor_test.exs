# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ai_embedding_test_helper.exs", __DIR__)

defmodule Elzoo.AiEmbeddingCallSupervisorTest do
  # The construction option `call_supervisor` (ELZ-535): validated and kept,
  # and the guarantee that a provider call never outlives a stop of the
  # Task.Supervisor that runs the send when the option names it (ELZ-478:
  # through runtime/bounded-call the call is that supervisor's child; nil gives
  # no such guarantee).
  use ExUnit.Case, async: false

  alias Elzoo.AiEmbedding
  alias Elzoo.AiEmbedding.{Adapter, Conformance, Sink}

  @secret "sk-test-SECRET-c35"

  defp base(respond) do
    test = self()

    [
      binding: Elzoo.AiEmbedding.TestBinding,
      tenant: "tenant-a",
      provider: Elzoo.AiEmbedding.TestProvider,
      provider_config: %{parent: test, respond: respond},
      credentials: fn -> {:ok, @secret} end,
      models: ["test-embed"],
      sink: Sink.to_pid(test)
    ]
  end

  defp never(_req), do: {:transport, :timeout}

  test "C1 call_supervisor accepts nil, :owner, a pid and the name forms; refuses every other value; absent is nil" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}

    accepted = [
      nil,
      :owner,
      self(),
      dead,
      :some_name,
      {:global, :x},
      {:via, Registry, {:reg, :x}},
      {:some_name, :nonode@nohost}
    ]

    for value <- accepted do
      assert {:ok, %{call_supervisor: ^value}} =
               AiEmbedding.configure(base(&never/1) ++ [call_supervisor: value]),
             inspect(value)
    end

    refused = ["sup", {:via, "Registry", :x}, {"x", :nonode@nohost}, 1, true, false, []]

    for value <- refused do
      assert {:error, :configuration} =
               AiEmbedding.configure(base(&never/1) ++ [call_supervisor: value]),
             inspect(value)
    end

    assert {:ok, %{call_supervisor: nil}} = AiEmbedding.configure(base(&never/1))
  end

  test "C2 the Config keeps the value unchanged, and inspect shows no secret" do
    {:ok, sup} = Task.Supervisor.start_link()

    for value <- [sup, :owner, {:via, Registry, {:reg, :x}}] do
      {:ok, c} = AiEmbedding.configure(base(&never/1) ++ [call_supervisor: value])
      assert c.call_supervisor === value
      refute inspect(c) =~ @secret
    end
  end

  # Starts send_effect/1 as a task of `sup` with a provider call/2 that reports
  # itself and blocks; returns the pid that ran call/2.
  defp blocked_send(sup, call_supervisor) do
    test = self()

    blocking = fn _req ->
      send(test, {:entered, self()})

      receive do
        :never -> {:transport, :timeout}
      end
    end

    {:ok, c} = AiEmbedding.configure(base(blocking) ++ [call_supervisor: call_supervisor])

    {:ok, a} =
      AiEmbedding.admission(
        c,
        Conformance.declaration(Conformance.request(:single_input, "test-embed", nil), "r", 10_000)
      )

    req = %{
      context: c,
      key: a.key,
      attempt_id: "att-1",
      arguments: a.arguments,
      binding: Elzoo.AiEmbedding.TestBinding.__effect_intent_binding__().digest
    }

    Task.Supervisor.async_nolink(sup, fn -> Adapter.send_effect(req) end)
    assert_receive {:entered, call}, 5_000
    call
  end

  # Every accepted form, each naming the Task.Supervisor that runs the send:
  # {start options of that supervisor, the call_supervisor value}; :pid stands
  # for the supervisor's pid.
  defp forms do
    reg = :"c535_reg_#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.start_link(keys: :unique, name: reg)
    n = System.unique_integer([:positive])
    {a, g, v, l} = {:"c535_a_#{n}", :"c535_g_#{n}", :"c535_v_#{n}", :"c535_l_#{n}"}

    [
      {[], :pid},
      {[name: a], a},
      {[name: {:global, g}], {:global, g}},
      {[name: {:via, Registry, {reg, v}}], {:via, Registry, {reg, v}}},
      {[name: l], {l, node()}},
      {[], :owner},
      {[], nil}
    ]
  end

  test "C3 a stop of the Task.Supervisor that runs the send returns only after the provider call has ended (Supervisor.stop), for every accepted form naming it" do
    test = self()

    for {opts, value} <- forms(), value != nil do
      {:ok, sup} = Task.Supervisor.start_link(opts)
      Process.unlink(sup)
      call = blocked_send(sup, if(value == :pid, do: sup, else: value))
      assert Process.alive?(call)

      spawn(fn ->
        :ok = Supervisor.stop(sup)
        send(test, {:stopped, Process.alive?(call)})
      end)

      assert_receive {:stopped, false}, 10_000, inspect(value)
    end
  end

  test "C4 when the parent of the Task.Supervisor that runs the send is killed, the provider call has ended by the supervisor's :DOWN, for every accepted form naming it" do
    test = self()

    for {opts, value} <- forms(), value != nil do
      parent =
        spawn(fn ->
          {:ok, sup} = Task.Supervisor.start_link(opts)
          send(test, {:sup, sup})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:sup, sup}, 5_000
      call = blocked_send(sup, if(value == :pid, do: sup, else: value))
      sup_ref = Process.monitor(sup)
      Process.exit(parent, :kill)
      assert_receive {:DOWN, ^sup_ref, :process, ^sup, _}, 10_000
      refute Process.alive?(call), inspect(value)
    end
  end
end
