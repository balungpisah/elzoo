# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/conversation_test_helper.exs", __DIR__)

defmodule Elzoo.ConversationStoreTest do
  @moduledoc """
  Store scenarios, each on the volatile Memory Store and on the PostgreSQL Store
  (ELZOO_TEST_DATABASE_URL, fail closed): the owner, its writes and check,
  page and tail, a pruned prefix and the version 1 import.
  """
  use ExUnit.Case, async: false

  alias Elzoo.Conversation
  alias Elzoo.Conversation.{Record, V1}
  alias Elzoo.ConversationTest.Helper, as: H
  alias Elzoo.ConversationTest.ProbeStore

  setup_all do
    repo = H.start_repo!()
    on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
    :ok
  end

  @tag timeout: 600_000
  test "100,000 messages on the Memory Store: no refusal, a deep page, a tail window and a measured owner start" do
    hundred_thousand(:memory, H.memory())
  end

  # The time limit of the PostgreSQL 100,000-message test, from six runs taken on
  # 2026-12-03, as recorded in the task text. For the hosted runs the measure is
  # the printed append ms plus owner-start ms; the page, tail and final appends
  # add well under a second at hosted speed.
  #
  # Hosted runner (ubuntu-24.04), date 2026-12-03:
  #   commit 747fe9d8: append 64,452 ms + owner start 1,400 ms = 65,852 ms
  #   commit dedf4313: append 165,396 ms + owner start 1,731 ms = 167,127 ms
  #   commit 435c7e94: append 138,679 ms + owner start 1,797 ms = 140,476 ms
  #
  # Shared developer host (8 cores), date 2026-12-03, commit 7916f702, each run
  # alone through the host's CPU-slot rule, `--slowest 1` ExUnit test time, the
  # printed append ms and owner-start ms, and the one-minute load before and
  # after the run:
  #   run 1: 585,839.0 ms (append 579,183 ms, owner start 6,536 ms);
  #          load 7.83, 14.17
  #   run 2: 987,063.0 ms (append 982,759 ms, owner start 4,182 ms);
  #          load 16.01, 11.90; started above the core count
  #   run 3: 691,168.4 ms (append 687,287 ms, owner start 3,757 ms);
  #          load 14.50, 10.40; started above the core count
  #
  # The limit is the largest of three terms, rounded up to whole 5 minutes
  # (300,000 ms):
  #   3x the slowest hosted run:                        3 * 167,127 =   501,381
  #   2x the slowest developer-host run that started
  #      at or below the core count (run 1):            2 * 585,839 = 1,171,678
  #   1.5x the slowest developer-host run at any load
  #      (run 2):                                  1.5 * 987,063 = 1,480,595
  # The largest is 1,480,595 ms, which rounds up to 1,500,000 ms, below the
  # 1,800,000 ms ceiling of the task.
  @postgres_100k_timeout_ms 1_500_000

  @tag timeout: @postgres_100k_timeout_ms
  test "100,000 messages on PostgreSQL: no refusal, a deep page, a tail window and a measured owner start" do
    hundred_thousand(:postgres, H.postgres())
  end

  test "identical retries of an input, an association and an answer keep one record each" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      input = H.input("m1")
      association = H.association("m1", "run-1")
      answer = H.answer("a1", "m1", "run-1")

      assert {:ok, %{sequence: 1}} = Conversation.append_input(owner, input)
      assert {:ok, %{sequence: 2}} = Conversation.associate_run(owner, association)
      assert {:ok, %{sequence: 3}} = Conversation.append_answer(owner, answer)

      for owner <- [owner, owner, H.owner!(store)] do
        assert {:ok, :already_present} = Conversation.append_input(owner, input)
        assert {:ok, :already_present} = Conversation.associate_run(owner, association)
        assert {:ok, :already_present} = Conversation.append_answer(owner, answer)
      end

      assert H.head!(store).revision == 3
      assert length(H.rows!(store)) == 3
    end)
  end

  test "two independent owners race one message ID with other content: one record, one duplicate" do
    H.each_store(fn _kind, store ->
      for round <- 1..10 do
        id = "race-#{round}"
        first = H.owner!(store)
        second = H.owner!(store)

        results =
          [
            Task.async(fn -> Conversation.append_input(first, H.input(id, text: "first")) end),
            Task.async(fn -> Conversation.append_input(second, H.input(id, text: "second")) end)
          ]
          |> Task.await_many()

        assert [{:ok, %{sequence: ^round}}] = Enum.filter(results, &match?({:ok, _}, &1))
        assert Enum.count(results, &(&1 == {:refused, "duplicate_message_id"})) == 1
        GenServer.stop(first)
        GenServer.stop(second)
      end

      assert length(H.rows!(store)) == 10
    end)
  end

  test "a refusal is decided after reading the rows another owner appended" do
    H.each_store(fn _kind, store ->
      stale = H.owner!(store)
      writer = H.owner!(store)

      assert {:ok, %{sequence: 1}} = Conversation.append_input(writer, H.input("i1"))

      assert {:ok, %{sequence: 2}} =
               Conversation.associate_run(writer, H.association("i1", "run-1"))

      assert {:ok, %{sequence: 3}} =
               Conversation.append_answer(writer, H.answer("a1", "i1", "run-1"))

      # The stale owner has read none of rows 1..3. On its own model the answer
      # retried with completed: false would be run_not_completed; on the rows
      # after its head it is the identical record.
      assert {:ok, :already_present} =
               Conversation.append_answer(stale, H.answer("a1", "i1", "run-1", completed: false))

      # A refusal on a stale model that newer rows make admissible is admitted:
      # the input exists once the owner reads past its head.
      late = H.owner!(store)
      assert {:ok, %{sequence: 4}} = Conversation.append_input(writer, H.input("i2"))

      assert {:ok, %{sequence: 5}} =
               Conversation.associate_run(late, H.association("i2", "run-2"))

      # A refusal that the newer rows confirm stays a refusal.
      assert {:ok, %{sequence: 6}} = Conversation.append_input(writer, H.input("i3"))

      assert {:refused, "duplicate_message_id"} =
               Conversation.append_input(stale, H.input("i3", text: "other"))

      assert H.head!(store).revision == 6
      Enum.each([stale, writer, late], &GenServer.stop/1)
    end)
  end

  test "concurrent appends from independent owners keep contiguous sequences and lose no message" do
    H.each_store(fn _kind, store ->
      owners = for _ <- 1..4, do: H.owner!(store)

      results =
        owners
        |> Enum.with_index()
        |> Enum.map(fn {owner, writer} ->
          Task.async(fn ->
            for index <- 1..25 do
              id = "w#{writer}-#{index}"
              {id, settle(fn -> Conversation.append_input(owner, H.input(id)) end)}
            end
          end)
        end)
        |> Task.await_many(120_000)
        |> List.flatten()

      rows = H.rows!(store)
      assert Enum.map(rows, & &1.sequence) == Enum.to_list(1..100)
      ids = Enum.map(rows, &H.decode!(&1).message_id)
      assert Enum.sort(ids) == Enum.sort(Enum.map(results, &elem(&1, 0)))

      for {id, result} <- results do
        assert {:ok, %{sequence: sequence}} = result
        assert Enum.at(ids, sequence - 1) == id
      end
    end)
  end

  test "already_answered and missing_input refuse new answer IDs" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      assert {:ok, _} = Conversation.append_input(owner, H.input("m1"))
      assert {:ok, _} = Conversation.associate_run(owner, H.association("m1", "run-1"))
      assert {:ok, _} = Conversation.append_answer(owner, H.answer("a1", "m1", "run-1"))

      assert {:refused, "already_answered"} =
               Conversation.append_answer(owner, H.answer("a2", "m1", "run-1"))

      assert {:refused, "missing_input"} =
               Conversation.append_answer(owner, H.answer("a3", "m-missing", "run-1"))

      assert H.head!(store).revision == 3
    end)
  end

  test "a committed message append and association whose reply is lost resolve to ok" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)

      H.inject(store, :append, :reply_loss)
      assert {:ok, %{sequence: 1}} = Conversation.append_input(owner, H.input("m1"))
      assert {:ok, :already_present} = Conversation.append_input(owner, H.input("m1"))

      H.inject(store, :append, :reply_loss)
      assert {:ok, %{sequence: 2}} = Conversation.associate_run(owner, H.association("m1", "run-1"))

      assert {:ok, :already_present} =
               Conversation.associate_run(owner, H.association("m1", "run-1"))

      assert length(H.rows!(store)) == 2
    end)
  end

  test "an unresolved message append and association are safe to retry identically, committed or not" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)

      # Committed, but neither confirmation nor the read of the new rows answers.
      unresolvable(store)
      assert {:unknown, :unresolved} = Conversation.append_input(owner, H.input("m1"))
      assert H.head!(store).revision == 1
      assert {:ok, :already_present} = Conversation.append_input(owner, H.input("m1"))

      # Not committed: no row, which proves nothing; the retry commits once.
      H.inject(store, :append, :unavailable)
      assert {:unknown, :unresolved} = Conversation.append_input(owner, H.input("m2"))
      assert H.head!(store).revision == 1
      assert {:ok, %{sequence: 2}} = Conversation.append_input(owner, H.input("m2"))

      unresolvable(store)

      assert {:unknown, :unresolved} =
               Conversation.associate_run(owner, H.association("m1", "run-1"))

      assert H.head!(store).revision == 3

      assert {:ok, :already_present} =
               Conversation.associate_run(owner, H.association("m1", "run-1"))

      # The referenced input exists, yet an unconfirmed association stays unknown.
      H.inject(store, :append, :unavailable)

      assert {:unknown, :unresolved} =
               Conversation.associate_run(owner, H.association("m2", "run-2"))

      assert H.head!(store).revision == 3
      assert {:ok, %{sequence: 4}} = Conversation.associate_run(owner, H.association("m2", "run-2"))

      assert length(H.rows!(store)) == 4
    end)
  end

  test "check decides like the write for every result, without appending" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)

      steps = [
        {:input, H.input("i1"), :ok},
        {:input, H.input("i1"), {:ok, :already_present}},
        {:input, H.input("i1", text: "other"), {:refused, "duplicate_message_id"}},
        {:association, H.association("i9", "run-1"), {:refused, "missing_input"}},
        {:association, H.association("i1", "run-1"), :ok},
        {:association, H.association("i1", "run-1"), {:ok, :already_present}},
        {:association, H.association("i1", "run-2"), {:refused, "already_associated"}},
        {:answer, H.answer("a1", "i1", "run-1", completed: false), {:refused, "run_not_completed"}},
        {:answer, H.answer("a1", "i1", "run-2"), {:refused, "association_mismatch"}},
        {:answer, H.answer("a1", "i1", "run-1"), :ok},
        {:answer, H.answer("a1", "i1", "run-1", completed: false), {:ok, :already_present}},
        {:answer, H.answer("a2", "i1", "run-1"), {:refused, "already_answered"}},
        {:input, %{message_id: "i2"}, {:refused, "invalid_request"}}
      ]

      for {mode, dto, expected} <- steps do
        before = H.head!(store)
        assert {:ok, [^expected]} = Conversation.check(owner, [{mode, dto}]), inspect(dto)
        assert H.head!(store) == before

        case {expected, write(owner, mode, dto)} do
          {:ok, {:ok, %{sequence: sequence}}} -> assert sequence == before.revision + 1
          {same, same} -> :ok
          other -> flunk("check and write disagree: #{inspect(other)}")
        end
      end

      assert {:error, :invalid_request} = Conversation.check(owner, [])
      assert {:error, :invalid_request} = Conversation.check(owner, [{:other, H.input("x")}])
      assert {:error, :invalid_request} = Conversation.check(owner, :not_a_list)

      assert {:error, :invalid_request} =
               Conversation.check(owner, [{:input, H.input("x")} | :tail])

      # No intent count bound: a chain longer than any page is decided in full.
      before = H.head!(store)
      chain = for n <- 1..2_500, do: {:input, H.input("chain-#{n}")}
      assert {:ok, decisions} = Conversation.check(owner, chain ++ [{:input, H.input("chain-1")}])
      assert length(decisions) == 2_501
      assert Enum.take(decisions, 2_500) == List.duplicate(:ok, 2_500)
      assert List.last(decisions) == {:ok, :already_present}
      assert H.head!(store) == before
    end)
  end

  test "a timeout above the 4,294,967,295 ms timer limit is refused before anything reaches the owner" do
    # 4,294,967,295 ms (2^32 - 1) is the largest timeout that an OTP receive
    # takes. A larger one used to pass the guard and raise inside the call,
    # after the write had already been sent to the owner.
    limit = 4_294_967_295

    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      assert {:ok, %{sequence: 1}} = Conversation.append_input(owner, H.input("m1"), limit)
      assert {:ok, [:ok]} = Conversation.check(owner, [{:input, H.input("m2")}], limit)
      before = H.head!(store)

      for timeout <- [limit + 1, 1_000_000_000_000_000_000_000] do
        assert_raise FunctionClauseError, fn ->
          Conversation.append_input(owner, H.input("over"), timeout)
        end

        assert_raise FunctionClauseError, fn ->
          Conversation.associate_run(owner, H.association("m1", "run-1"), timeout)
        end

        assert_raise FunctionClauseError, fn ->
          Conversation.append_answer(owner, H.answer("a1", "m1", "run-1"), timeout)
        end

        assert_raise FunctionClauseError, fn ->
          Conversation.check(owner, [{:input, H.input("over")}], timeout)
        end
      end

      # The refused calls sent nothing: the owner has no request waiting and
      # the stream is unchanged once it has answered a later call.
      assert {:ok, [:ok]} = Conversation.check(owner, [{:input, H.input("over")}])
      assert H.head!(store) == before
      GenServer.stop(owner)
    end)
  end

  test "a check's timeout is one deadline that also covers preparing a long list" do
    text = String.duplicate("x", 300)
    intents = for n <- 1..150_000, do: {:input, H.input("long-#{n}", text: text)}

    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      before = H.head!(store)

      # Validating and encoding 150,000 intents takes far longer than 50 ms;
      # the deadline stops the preparation itself, not only the owner call.
      started = System.monotonic_time(:millisecond)
      assert {:error, :timeout} = Conversation.check(owner, intents, 50)
      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 300, "check returned after #{elapsed} ms"

      assert H.head!(store) == before
      assert {:ok, [:ok]} = Conversation.check(owner, [{:input, H.input("after-timeout")}])
      GenServer.stop(owner)
    end)
  end

  test "check refreshes after an independent append and admits a chain of undelivered intents" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      other = H.owner!(store)
      assert {:ok, %{sequence: 1}} = Conversation.append_input(other, H.input("i1"))

      assert {:ok, [{:refused, "duplicate_message_id"}]} =
               Conversation.check(owner, [{:input, H.input("i1", text: "claimed")}])

      assert {:ok, [{:ok, :already_present}]} = Conversation.check(owner, [{:input, H.input("i1")}])

      undelivered = [{:input, H.input("i2")}, {:association, H.association("i2", "run-2")}]

      assert {:ok, [:ok, :ok, :ok]} =
               Conversation.check(owner, undelivered ++ [{:answer, H.answer("a2", "i2", "run-2")}])

      assert {:ok, [:ok, :ok, {:refused, "association_mismatch"}]} =
               Conversation.check(owner, undelivered ++ [{:answer, H.answer("a2", "i2", "run-9")}])

      assert {:ok, [:ok, {:refused, "duplicate_message_id"}]} =
               Conversation.check(owner, [
                 {:input, H.input("i2")},
                 {:input, H.input("i2", text: "reused")}
               ])

      assert H.head!(store).revision == 1
      assert {:ok, %{sequence: 2}} = Conversation.append_input(owner, H.input("i2"))
    end)
  end

  test "a refresh that cannot read or finds damage fails the check and the append" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      assert {:ok, %{sequence: 1}} = Conversation.append_input(owner, H.input("i1"))

      H.inject(store, :head, :unavailable)
      assert {:error, :unavailable} = Conversation.check(owner, [{:input, H.input("i2")}])

      H.append_raw!(store, H.stream(), [H.entry!(:input, H.input("outside-1"))])
      H.inject(store, :head, :unavailable)
      assert {:error, :unavailable} = Conversation.append_input(owner, H.input("i2"))
      assert H.head!(store).revision == 2

      # An outside writer reuses an ID with other content: the stream is damaged.
      H.append_raw!(store, H.stream(), [H.entry!(:input, H.input("i1", text: "claimed"))])
      assert {:error, :damaged} = Conversation.check(owner, [{:input, H.input("i2")}])
      assert {:error, :damaged} = Conversation.append_input(owner, H.input("i2"))
      assert H.head!(store).revision == 3

      assert {:error, :damaged} =
               Conversation.start_link(
                 store: store,
                 target_tenant: H.tenant(),
                 conversation_id: H.conversation()
               )
    end)
  end

  test "a timed-out check is an error and a timed-out append is unknown, also when it commits later" do
    H.each_store(fn _kind, inner ->
      {store, probe} = ProbeStore.wrap(inner)
      owner = H.owner!(store)
      test = self()

      ProbeStore.hook(probe, :append, fn _operation, _args, run ->
        send(test, {:append_blocked, self()})

        receive do
          :release_append -> run.()
        end
      end)

      assert {:unknown, :unresolved} = Conversation.append_input(owner, H.input("m1"), 100)
      assert_receive {:append_blocked, ^owner}
      assert {:error, :timeout} = Conversation.check(owner, [{:input, H.input("m2")}], 100)
      assert H.head!(inner).revision == 0

      ProbeStore.unhook(probe, :append)
      send(owner, :release_append)
      assert {:ok, :already_present} = Conversation.append_input(owner, H.input("m1"))
      assert H.head!(inner).revision == 1
      assert {:ok, [:ok]} = Conversation.check(owner, [{:input, H.input("m2")}])
    end)
  end

  test "page and tail refuse another tenant, an ungranted conversation and a malformed scope with zero Store calls" do
    H.each_store(fn _kind, inner ->
      owner = H.owner!(inner)
      assert {:ok, _} = Conversation.append_input(owner, H.input("m1"))
      assert {:ok, _} = Conversation.append_input(owner, H.input("m2"))
      {store, probe} = ProbeStore.wrap(inner)
      reference = H.reference()

      cases = [
        {:not_found, %{H.scope() | tenant: "tenant-2"}, reference},
        {:not_found, H.scope(["conversation-2"]), reference},
        {:not_found, H.scope([]), reference},
        {{:error, :invalid_scope}, Map.put(H.scope(), :extra, true), reference},
        {{:error, :invalid_scope}, Map.delete(H.scope(), :actor), reference},
        {{:error, :invalid_scope}, Map.put(H.scope(), :__struct__, URI), reference},
        {{:error, :invalid_scope}, H.scope(Enum.map(1..65, &"conversation-#{&1}")), reference},
        {{:error, :invalid_scope}, %{H.scope() | tenant: "tenant\0"}, reference},
        {{:error, :invalid_scope}, %{H.scope() | actor: ""}, reference},
        {{:error, :invalid_scope}, %{H.scope() | resources: "conversation-1"}, reference},
        {{:error, :invalid_scope}, %{H.scope() | resources: ["conversation-1" | "x"]}, reference},
        {{:error, :invalid_scope}, :not_a_scope, reference},
        {{:error, :invalid_request}, H.scope(), Map.put(reference, :extra, true)}
      ]

      malformed_references =
        for segment <- H.refused_segments(),
            bad <- [%{reference | target_tenant: segment}, %{reference | conversation_id: segment}],
            do: {{:error, :invalid_request}, H.scope(), bad}

      cases = cases ++ malformed_references

      for {expected, scope, reference} <- cases do
        ProbeStore.reset(probe)
        assert Conversation.page(store, scope, reference, 1, 10) == expected, inspect(scope)
        assert Conversation.tail(store, scope, reference, 10) == expected, inspect(scope)
        assert ProbeStore.calls(probe) == []
      end

      for {from, limit} <- [{0, 10}, {1, 0}, {1, 1_001}, {:one, 10}, {1, 10.0}] do
        assert {:error, :invalid_request} =
                 Conversation.page(store, H.scope(), reference, from, limit)
      end

      for count <- [0, 1_001, :all] do
        assert {:error, :invalid_request} = Conversation.tail(store, H.scope(), reference, count)
      end

      assert ProbeStore.calls(probe) == []

      assert {:ok, %{revision: 2, entries: [%{sequence: 1, message_id: "m1"}, %{sequence: 2}]}} =
               Conversation.page(store, H.scope(), reference, 1, 10)

      assert [{:read, _}] = ProbeStore.calls(probe)
      ProbeStore.reset(probe)

      assert {:ok, %{revision: 2, entries: [%{sequence: 2, message_id: "m2", kind: :input}]}} =
               Conversation.tail(store, H.scope(), reference, 1)

      assert [{:head, _}, {:read, _}] = ProbeStore.calls(probe)
    end)
  end

  test "page and tail require every expected row and stop at the sampled head" do
    H.each_store(fn _kind, inner ->
      owner = H.owner!(inner)

      for index <- 1..5,
          do: assert({:ok, _} = Conversation.append_input(owner, H.input("m#{index}")))

      {store, probe} = ProbeStore.wrap(inner)
      read = fn -> Conversation.page(store, H.scope(), H.reference(), 1, 5) end
      tail = fn -> Conversation.tail(store, H.scope(), H.reference(), 5) end

      ProbeStore.hook(probe, :read, fn _, _, run ->
        {:ok, rows, head} = run.()
        {:ok, List.delete_at(rows, 1), head}
      end)

      assert {:error, :damaged} = read.()
      assert {:error, :damaged} = tail.()

      ProbeStore.hook(probe, :read, fn _, _, run ->
        {:ok, rows, head} = run.()
        {:ok, rows, %{head | low_water: 1}}
      end)

      assert {:error, :damaged} = read.()
      assert {:error, :damaged} = tail.()

      ProbeStore.hook(probe, :read, fn _, _, run ->
        H.append_raw!(inner, H.stream(), [
          H.entry!(:input, H.input("late-#{System.unique_integer([:positive])}"))
        ])

        run.()
      end)

      assert {:ok, %{revision: 5, entries: entries}} =
               Conversation.tail(store, H.scope(), H.reference(), 3)

      assert Enum.map(entries, & &1.sequence) == [3, 4, 5]
      ProbeStore.unhook(probe, :read)

      H.corrupt!(
        inner,
        H.stream(),
        2,
        Record.payload(H.entry!(:input, H.input("m2", text: "changed")))
      )

      assert {:error, :damaged} = read.()
      assert {:error, :damaged} = Conversation.tail(store, H.scope(), H.reference(), 10)

      assert {:ok, %{entries: [%{sequence: 3}, %{sequence: 4}]}} =
               Conversation.page(store, H.scope(), H.reference(), 3, 2)
    end)
  end

  test "a retained prefix stops the owner from starting and damages page, tail and check" do
    H.each_store(fn _kind, store ->
      owner = H.owner!(store)

      for index <- 1..5,
          do: assert({:ok, _} = Conversation.append_input(owner, H.input("m#{index}")))

      :ok = H.prune!(store, H.stream(), 3)
      assert H.head!(store).low_water == 3

      assert {:error, :damaged} =
               Conversation.start_link(
                 store: store,
                 target_tenant: H.tenant(),
                 conversation_id: H.conversation()
               )

      assert {:error, :damaged} = Conversation.page(store, H.scope(), H.reference(), 1, 10)
      assert {:error, :damaged} = Conversation.page(store, H.scope(), H.reference(), 4, 10)
      assert {:error, :damaged} = Conversation.tail(store, H.scope(), H.reference(), 2)
      assert {:error, :damaged} = Conversation.check(owner, [{:input, H.input("m6")}])
    end)
  end

  test "start refuses invalid options, unsupported Stores and damaged or unreadable streams" do
    valid = [store: H.memory(), target_tenant: H.tenant(), conversation_id: H.conversation()]
    assert {:ok, _owner} = Conversation.start_link(valid)

    seg64 = String.duplicate("s", 64)

    assert {:ok, _owner} =
             Conversation.start_link(
               Keyword.merge(valid, target_tenant: seg64, conversation_id: seg64)
             )

    bad_segments =
      for segment <- H.refused_segments(),
          position <- [:target_tenant, :conversation_id],
          do: Keyword.put(valid, position, segment)

    for options <-
          [
            [],
            Keyword.delete(valid, :store),
            Keyword.put(valid, :extra, true),
            Map.new(valid)
          ] ++ bad_segments do
      assert {:error, :invalid_options} = Conversation.start_link(options), inspect(options)
    end

    for store <- [
          H.memory(visibility: :staged_uncommitted_tail),
          H.memory(limits: H.limits(Record.max_payload_bytes() - 1)),
          H.memory(fold: H.fold(tl(Record.kinds()))),
          H.memory(fold: %{H.fold() | versions: [2]}),
          :not_a_store
        ] do
      assert {:error, :unsupported_store} =
               Conversation.start_link(Keyword.put(valid, :store, store))
    end

    H.each_store(fn _kind, store ->
      owner = H.owner!(store)
      assert {:ok, _} = Conversation.append_input(owner, H.input("m1"))
      assert {:ok, _} = Conversation.append_input(owner, H.input("m2"))

      H.corrupt!(
        store,
        H.stream(),
        2,
        Record.payload(H.entry!(:input, H.input("m2", text: "changed")))
      )

      assert {:error, :damaged} = start(store, H.conversation())

      H.append_raw!(store, H.stream("duplicate"), [
        H.entry!(:input, H.input("m1")),
        H.entry!(:input, H.input("m1", text: "again"))
      ])

      assert {:error, :damaged} = start(store, "duplicate")

      H.append_foreign!(store, H.stream("foreign"))
      assert {:error, :damaged} = start(store, "foreign")

      H.inject(store, :head, :unavailable)
      assert {:error, :unavailable} = start(store, "fresh")
      H.append_raw!(store, H.stream("fresh"), [H.entry!(:input, H.input("m1"))])
      H.inject(store, :read, :unavailable)
      assert {:error, :unavailable} = start(store, "fresh")
      assert {:ok, _owner} = start(store, "fresh")
    end)
  end

  test "a compare-and-set that keeps losing returns contended after nine attempts, reading only new rows" do
    H.each_store(fn _kind, inner ->
      {store, probe} = ProbeStore.wrap(inner)
      owner = H.owner!(store)
      assert {:ok, %{sequence: 1}} = Conversation.append_input(owner, H.input("m0"))

      ProbeStore.hook(probe, :append, fn _operation, _args, run ->
        H.append_raw!(inner, H.stream(), [
          H.entry!(:input, H.input("outside-#{System.unique_integer([:positive])}"))
        ])

        run.()
      end)

      ProbeStore.reset(probe)
      assert {:error, :contended} = Conversation.append_input(owner, H.input("m1"))
      ProbeStore.unhook(probe, :append)
      calls = ProbeStore.calls(probe)

      assert Enum.count(calls, &match?({:append, _}, &1)) == 9
      assert for({:read, [_stream, from, _limit]} <- calls, do: from) == Enum.to_list(2..9)
      assert H.head!(inner).revision == 10

      assert {:ok, %{sequence: 11}} = Conversation.append_input(owner, H.input("m1"))
    end)
  end

  test "import_v1 migrates 32 inputs, 32 answers and 32 associations, completes a cut import and refuses other content" do
    snapshot = H.v1_fixture()
    {:ok, v1} = V1.parse(snapshot)
    v1_runs = Map.new(v1.associations, &{&1.input_message_id, &1.run_id})

    H.each_store(fn _kind, store ->
      assert {:ok, %{sequence: 96}} = Conversation.import_v1(store, H.reference(), snapshot)
      assert_imported(store, H.reference(), v1, v1_runs)
      assert {:ok, :already_present} = Conversation.import_v1(store, H.reference(), snapshot)

      owner = H.owner!(store)

      assert {:refused, "already_answered"} =
               Conversation.append_answer(owner, H.answer("answer-new", "input-1", "run-1"))

      {cut_store, probe} = ProbeStore.wrap(store)
      appends = :counters.new(1, [])

      ProbeStore.hook(probe, :append, fn _operation, _args, run ->
        :counters.add(appends, 1, 1)
        if :counters.get(appends, 1) == 40, do: {:error, :unavailable}, else: run.()
      end)

      cut = H.reference("conversation-2")
      assert {:unknown, :unresolved} = Conversation.import_v1(cut_store, cut, snapshot)
      assert H.head!(store, H.stream("conversation-2")).revision == 39
      assert {:ok, %{sequence: 96}} = Conversation.import_v1(store, cut, snapshot)
      assert_imported(store, cut, v1, v1_runs)

      H.append_raw!(store, H.stream("conversation-2"), [H.entry!(:input, H.input("later"))])
      assert {:error, :not_empty} = Conversation.import_v1(store, cut, snapshot)

      H.append_raw!(store, H.stream("conversation-3"), [H.entry!(:input, H.input("foreign"))])

      assert {:error, :not_empty} =
               Conversation.import_v1(store, H.reference("conversation-3"), snapshot)

      empty = %{tenant: "t", resource: "r", revision: 0, fields: %{}}

      assert {:ok, :already_present} =
               Conversation.import_v1(store, H.reference("conversation-4"), empty)

      assert {:error, :not_empty} =
               Conversation.import_v1(store, H.reference("conversation-3"), empty)
    end)

    store = H.memory()

    assert {:error, :invalid_snapshot} =
             Conversation.import_v1(store, H.reference(), %{snapshot | revision: -1})

    for segment <- H.refused_segments(),
        bad <- [
          %{H.reference() | target_tenant: segment},
          %{H.reference() | conversation_id: segment}
        ] do
      assert {:error, :invalid_request} = Conversation.import_v1(store, bad, snapshot), inspect(bad)
    end

    assert {:error, :unsupported_store} =
             Conversation.import_v1(
               H.memory(visibility: :staged_uncommitted_tail),
               H.reference(),
               snapshot
             )
  end

  test "65,536-byte input and answer texts round-trip through page, tail and owner restart; 65,537 is refused" do
    chunk = IO.iodata_to_binary([Enum.to_list(0..127), "é漢😀"])
    input_prefix = chunk |> String.duplicate(500) |> binary_part(0, 65_536) |> trim_utf8()
    input_text = input_prefix <> String.duplicate("a", 65_536 - byte_size(input_prefix))
    assert byte_size(input_text) == 65_536
    assert String.valid?(input_text)

    answer_prefix =
      (<<0>> <> String.reverse(chunk))
      |> String.duplicate(500)
      |> binary_part(0, 65_536)
      |> trim_utf8()

    answer_text = answer_prefix <> String.duplicate(<<0>>, 65_536 - byte_size(answer_prefix))
    assert byte_size(answer_text) == 65_536
    assert String.valid?(answer_text)

    over_text = String.duplicate("x", 65_537)

    H.each_store(fn _kind, store ->
      owner = H.owner!(store)

      assert {:ok, %{sequence: 1}} =
               Conversation.append_input(owner, H.input("i-max", text: input_text))

      assert {:ok, %{sequence: 2}} =
               Conversation.associate_run(owner, H.association("i-max", "run-max"))

      assert {:ok, %{sequence: 3}} =
               Conversation.append_answer(
                 owner,
                 H.answer("a-max", "i-max", "run-max", text: answer_text)
               )

      assert {:refused, "invalid_request"} =
               Conversation.append_input(owner, H.input("i-over", text: over_text))

      assert {:refused, "invalid_request"} =
               Conversation.append_answer(
                 owner,
                 H.answer("a-over", "i-max", "run-max", text: over_text)
               )

      assert {:ok, [{:refused, "invalid_request"}, {:refused, "invalid_request"}]} =
               Conversation.check(owner, [
                 {:input, H.input("i-over", text: over_text)},
                 {:answer, H.answer("a-over", "i-max", "run-max", text: over_text)}
               ])

      assert H.head!(store).revision == 3

      assert {:ok, %{revision: 3, entries: page_entries}} =
               Conversation.page(store, H.scope(), H.reference(), 1, 10)

      assert [
               %{sequence: 1, kind: :input, message_id: "i-max", text: ^input_text},
               %{sequence: 2, kind: :association, input_message_id: "i-max", run_id: "run-max"},
               %{sequence: 3, kind: :answer, message_id: "a-max", text: ^answer_text}
             ] = page_entries

      assert {:ok, %{revision: 3, entries: tail_entries}} =
               Conversation.tail(store, H.scope(), H.reference(), 3)

      assert tail_entries == page_entries

      GenServer.stop(owner)
      assert {:ok, restarted} = start(store, H.conversation())

      assert {:ok, :already_present} =
               Conversation.append_input(restarted, H.input("i-max", text: input_text))

      assert {:ok, :already_present} =
               Conversation.append_answer(
                 restarted,
                 H.answer("a-max", "i-max", "run-max", text: answer_text)
               )

      assert {:refused, "duplicate_message_id"} =
               Conversation.append_input(restarted, H.input("i-max", text: "other"))

      assert {:ok, %{sequence: 4}} = Conversation.append_input(restarted, H.input("after-restart"))
    end)
  end

  test "the worst-case 396,360-byte answer payload encodes and appends with distinct control-byte IDs" do
    id01 = String.duplicate(<<1>>, 128)
    id02 = String.duplicate(<<2>>, 128)
    id03 = String.duplicate(<<3>>, 128)
    nul65536 = String.duplicate(<<0>>, 65_536)

    canonical_worst =
      H.entry!(:answer, H.answer(id01, id01, id01, actor: id01, text: nul65536))

    assert byte_size(Record.payload(canonical_worst)) == Record.max_payload_bytes()
    assert Record.max_payload_bytes() == 396_360

    answer_dto = H.answer(id02, id01, id01, actor: id03, text: nul65536)
    assert byte_size(Record.payload(H.entry!(:answer, answer_dto))) == Record.max_payload_bytes()

    H.each_store(fn _kind, store ->
      owner = H.owner!(store)

      assert {:ok, %{sequence: 1}} =
               Conversation.append_input(owner, H.input(id01, actor: id03, text: nul65536))

      assert {:ok, %{sequence: 2}} =
               Conversation.associate_run(owner, H.association(id01, id01))

      assert {:ok, %{sequence: 3}} = Conversation.append_answer(owner, answer_dto)

      [_, _, stored_answer] = H.rows!(store)
      assert byte_size(stored_answer.payload) == Record.max_payload_bytes()

      assert {:ok, %{revision: 3, entries: [%{text: ^nul65536, message_id: ^id02}]}} =
               Conversation.tail(store, H.scope(), H.reference(), 1)

      assert {:ok, %{revision: 3, entries: [_, _, %{text: ^nul65536, message_id: ^id02}]}} =
               Conversation.page(store, H.scope(), H.reference(), 1, 3)

      GenServer.stop(owner)
      assert {:ok, restarted} = start(store, H.conversation())
      assert {:ok, :already_present} = Conversation.append_answer(restarted, answer_dto)
    end)
  end

  test "a Store limit one byte below the worst case is refused on an empty stream by start, import_v1, page and tail" do
    empty_v1 = %{tenant: "t", resource: "r", revision: 0, fields: %{}}

    H.each_store([limits: H.limits(Record.max_payload_bytes() - 1)], fn _kind, store ->
      assert H.head!(store).revision == 0

      assert {:error, :unsupported_store} = start(store, H.conversation())

      assert {:error, :unsupported_store} =
               Conversation.import_v1(store, H.reference(), empty_v1)

      assert {:error, :invalid_request} =
               Conversation.page(store, H.scope(), H.reference(), 1, 10)

      assert {:error, :invalid_request} =
               Conversation.tail(store, H.scope(), H.reference(), 10)
    end)
  end

  test "owner start and catch-up over more than 169 rows read at most 169 rows per Store read" do
    H.each_store(fn _kind, inner ->
      initial_entries = for n <- 1..350, do: H.entry!(:input, H.input("init-#{n}"))
      H.append_raw!(inner, H.stream(), initial_entries)

      {store, probe} = ProbeStore.wrap(inner)
      owner = H.owner!(store)

      start_reads =
        for {:read, [_stream, from, limit]} <- ProbeStore.calls(probe), do: {from, limit}

      assert start_reads == [{1, 169}, {170, 169}, {339, 12}]
      assert Enum.all?(start_reads, fn {_from, limit} -> limit <= 169 end)

      assert {:refused, "duplicate_message_id"} =
               Conversation.append_input(owner, H.input("init-1", text: "other"))

      # Catch-up before a refusal when another writer appended > 169 rows.
      catchup_entries = for n <- 1..350, do: H.entry!(:input, H.input("ext-#{n}"))
      H.append_raw!(inner, H.stream(), catchup_entries)
      ProbeStore.reset(probe)

      assert {:refused, "duplicate_message_id"} =
               Conversation.append_input(owner, H.input("ext-350", text: "other"))

      refusal_reads =
        for {:read, [_stream, from, limit]} <- ProbeStore.calls(probe), do: {from, limit}

      assert refusal_reads == [{351, 169}, {520, 169}, {689, 12}]
      assert Enum.all?(refusal_reads, fn {_from, limit} -> limit <= 169 end)

      # Catch-up after a lost compare-and-set when another writer appended > 169 rows.
      cas_entries = for n <- 1..200, do: H.entry!(:input, H.input("cas-#{n}"))
      H.append_raw!(inner, H.stream(), cas_entries)
      ProbeStore.reset(probe)

      assert {:ok, %{sequence: 901}} = Conversation.append_input(owner, H.input("after-cas"))

      cas_reads = for {:read, [_stream, from, limit]} <- ProbeStore.calls(probe), do: {from, limit}
      assert cas_reads == [{701, 169}, {870, 31}]
      assert Enum.all?(cas_reads, fn {_from, limit} -> limit <= 169 end)
    end)
  end

  test "Stores configured directly with Conversation.fold/0 and Conversation.limits/0 support owner writes, reads, and import_v1" do
    H.each_store([fold: Conversation.fold(), limits: Conversation.limits()], fn _kind, store ->
      owner = H.owner!(store)
      assert {:ok, %{sequence: 1}} = Conversation.append_input(owner, H.input("i1", text: "hello"))

      assert {:ok, [:ok, :ok]} =
               Conversation.check(owner, [
                 {:association, H.association("i1", "run-1")},
                 {:answer, H.answer("a1", "i1", "run-1", text: "world")}
               ])

      assert {:ok, %{sequence: 2}} = Conversation.associate_run(owner, H.association("i1", "run-1"))

      assert {:ok, %{sequence: 3}} =
               Conversation.append_answer(owner, H.answer("a1", "i1", "run-1", text: "world"))

      assert {:ok, %{revision: 3, entries: entries}} =
               Conversation.page(store, H.scope(), H.reference(), 1, 10)

      assert length(entries) == 3

      assert {:ok, %{revision: 3, entries: [%{kind: :answer, message_id: "a1"}]}} =
               Conversation.tail(store, H.scope(), H.reference(), 1)

      import_ref = H.reference("imported-1")
      snapshot = H.v1_snapshot([H.v1_input("v1-i1", "migrated")], [])
      assert {:ok, %{sequence: 1}} = Conversation.import_v1(store, import_ref, snapshot)
    end)
  end

  defp hundred_thousand(kind, store) do
    owner = H.owner!(store)

    {append_us, :ok} =
      :timer.tc(fn ->
        Enum.each(1..100_000, fn index ->
          assert {:ok, %{sequence: ^index}} =
                   Conversation.append_input(owner, H.input("m-#{index}", text: "message #{index}"))
        end)
      end)

    assert {:ok, %{revision: 100_000, entries: page}} =
             Conversation.page(store, H.scope(), H.reference(), 50_001, 1_000)

    assert Enum.map(page, & &1.sequence) == Enum.to_list(50_001..51_000)
    assert Enum.map(page, & &1.message_id) == Enum.map(50_001..51_000, &"m-#{&1}")

    assert {:ok, %{revision: 100_000, entries: tail}} =
             Conversation.tail(store, H.scope(), H.reference(), 100)

    assert Enum.map(tail, & &1.message_id) == Enum.map(99_901..100_000, &"m-#{&1}")

    GenServer.stop(owner)
    {start_us, {:ok, restarted}} = :timer.tc(fn -> start(store, H.conversation()) end)
    {:memory, owner_bytes} = :erlang.process_info(restarted, :memory)

    IO.puts(
      "#{kind}: 100,000 appends through one owner in #{div(append_us, 1_000)} ms; " <>
        "owner start over 100,000 rows in #{div(start_us, 1_000)} ms; owner memory #{owner_bytes} bytes"
    )

    assert {:ok, %{sequence: 100_001}} = Conversation.append_input(restarted, H.input("m-100001"))

    assert {:refused, "duplicate_message_id"} =
             Conversation.append_input(restarted, H.input("m-1", text: "other"))
  end

  defp assert_imported(store, reference, v1, v1_runs) do
    assert {:ok, %{revision: 96, entries: entries}} =
             Conversation.page(store, H.scope([reference.conversation_id]), reference, 1, 100)

    messages =
      for entry <- entries, entry.kind in [:input, :answer] do
        case entry do
          %{kind: :input} ->
            Map.take(entry, [:message_id, :role, :actor, :text])

          %{kind: :answer} ->
            entry
            |> Map.take([:message_id, :actor, :text, :run_id, :input_message_id])
            |> Map.put(:role, "assistant")
        end
      end

    assert messages == v1.messages

    associations =
      for %{kind: :association} = entry <- entries, do: {entry.input_message_id, entry.run_id}

    assert Map.new(associations) == v1_runs

    assert Enum.map(associations, &elem(&1, 0)) == Enum.map(1..32, &"input-#{&1}")
    refute Enum.map(associations, &elem(&1, 0)) == Enum.map(v1.associations, & &1.input_message_id)

    for {%{kind: :association} = entry, index} <- Enum.with_index(entries) do
      assert Enum.at(entries, index - 1).message_id == entry.input_message_id
    end
  end

  defp unresolvable(store) do
    H.inject(store, :append, :reply_loss)
    H.inject(store, :read_at, :unavailable)
    H.inject(store, :head, :unavailable)
  end

  defp start(store, id),
    do: Conversation.start_link(store: store, target_tenant: H.tenant(), conversation_id: id)

  defp write(owner, :input, dto), do: Conversation.append_input(owner, dto)
  defp write(owner, :association, dto), do: Conversation.associate_run(owner, dto)
  defp write(owner, :answer, dto), do: Conversation.append_answer(owner, dto)

  defp settle(append) do
    case append.() do
      {:error, :contended} -> settle(append)
      result -> result
    end
  end

  defp trim_utf8(binary) do
    if String.valid?(binary),
      do: binary,
      else: trim_utf8(binary_part(binary, 0, byte_size(binary) - 1))
  end
end
