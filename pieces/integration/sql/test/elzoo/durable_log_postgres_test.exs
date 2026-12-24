# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/durable_log_postgres_test_helper.exs", __DIR__)

defmodule Elzoo.DurableLog.PostgresTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL
  alias Elzoo.{Checkpoint, Outbox}
  alias Elzoo.DurableLog, as: Log

  alias Elzoo.DurableLog.{
    Codec,
    Conformance,
    Memory,
    Postgres,
    PostgresHarness,
    Record,
    Store,
    TestLookupMigration,
    TestMigration,
    TestRepo,
    UnreachableRepo,
    Writer
  }

  @url PostgresHarness.database_url!()
  @limits %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
  defp fold,
    do: %{
      initial: 0,
      kinds: %{"added" => :state_bearing},
      versions: [1],
      destinations: ["sink"],
      reduce: fn n, _, _, _ -> n + 1 end
    }

  defp row(seq, nonce \\ <<1::128>>, stream \\ "pg") do
    r = %Record{
      stream: stream,
      sequence: seq,
      kind: "added",
      schema_version: 1,
      payload: "event",
      nonce: nonce
    }

    %{r | digest: Log.digest(r)}
  end

  defp checkpoint(rows, changes \\ %{}) do
    replay = Log.replay(rows, List.last(rows).sequence, fold())

    c = %{
      stream: hd(rows).stream,
      sequence: elem(replay.cursor, 0),
      fold_version: 1,
      model: Integer.to_string(replay.model),
      cursor: replay.cursor,
      seen: replay.seen,
      nonce: :crypto.strong_rand_bytes(16)
    }

    c = Map.merge(c, changes)
    Map.put(c, :digest, Codec.hash(Codec.checkpoint_bytes(c)))
  end

  test "store validates timeout before any operation" do
    for timeout <- [0, 1, 4_294_967_295, :infinity] do
      assert {Postgres, %{timeout: ^timeout}} =
               Postgres.store(TestRepo, fold: fold(), limits: @limits, timeout: timeout)
    end

    for timeout <- [nil, -1, 0.5, "5000", 4_294_967_296] do
      assert_raise ArgumentError, "invalid store timeout", fn ->
        Postgres.store(TestRepo, fold: fold(), limits: @limits, timeout: timeout)
      end
    end
  end

  defp read_store(prefix, hook) do
    Postgres.store(TestRepo,
      prefix: String.trim(prefix, "\""),
      fold: fold(),
      limits: @limits,
      test_hook: hook
    )
  end

  defp start_writer(store) do
    result = Writer.start_link(store: store, stream: "pg", fold: fold(), limits: @limits)

    if match?({:ok, _}, result) do
      {:ok, writer} = result
      Process.unlink(writer)
      on_exit(fn -> if Process.alive?(writer), do: GenServer.stop(writer) end)
    end

    result
  end

  setup_all do
    {:ok, repo} = TestRepo.start_link(url: @url, pool_size: 2, log: false)

    try do
      PostgresHarness.reachable!(TestRepo)

      observations =
        for name <- ["server_version", "fsync", "synchronous_commit"] do
          [[value]] = SQL.query!(TestRepo, "SHOW #{name}", [], log: false).rows
          "#{name}=#{value}"
        end

      IO.puts("PostgreSQL monitored: " <> Enum.join(observations, " "))
    after
      Supervisor.stop(repo)
    end

    :ok
  end

  setup do
    Process.flag(:trap_exit, true)
    {:ok, repo} = TestRepo.start_link(url: @url, pool_size: 20, log: false)
    Process.unlink(repo)
    {:ok, controller} = PostgresHarness.start_link([])
    Process.unlink(controller)
    prefix = "elzoo_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    SQL.query!(TestRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(TestRepo, 1, TestMigration, prefix: prefix, log: false)
    :ok = Ecto.Migrator.up(TestRepo, 2, TestLookupMigration, prefix: prefix, log: false)
    store = PostgresHarness.attach(TestRepo, prefix, fold(), @limits, controller)

    on_exit(fn ->
      try do
        PostgresHarness.cleanup(controller)
        SQL.query!(TestRepo, "DROP SCHEMA #{Postgres.identifier(prefix)} CASCADE", [], log: false)
      after
        Agent.stop(controller)
        if repo = Process.whereis(TestRepo), do: Supervisor.stop(repo)
      end
    end)

    %{store: store, prefix: Postgres.identifier(prefix), controller: controller}
  end

  for {{name, _}, index} <- Enum.with_index(Conformance.checks(), 1) do
    test "K#{index} #{name} against PostgreSQL", %{store: store} do
      opts = %{
        fold: fold(),
        limits: @limits,
        record: {"added", 1, "event"},
        destination: "sink",
        encode: &Integer.to_string/1,
        hook: &PostgresHarness.hook/3
      }

      assert :ok == Keyword.fetch!(Conformance.checks(), unquote(name)).(fn -> {store, opts} end)
    end
  end

  for {{name, _}, index} <- Enum.with_index(Conformance.lookup_checks(), 1) do
    test "#1125 L#{index} #{name} against PostgreSQL", %{store: store} do
      opts = %{
        fold: fold(),
        limits: @limits,
        record: {"added", 1, "event"},
        destination: "sink",
        encode: &Integer.to_string/1,
        hook: &PostgresHarness.hook/3
      }

      check = Keyword.fetch!(Conformance.lookup_checks(), unquote(name))
      assert :ok == check.(fn -> {store, opts} end)
    end
  end

  # Rows written straight to the table (bypassing append), so a test can put a
  # keyed row where append never would: below low_water or above the head.
  defp raw_keyed(prefix, stream, sequence, key) do
    SQL.query!(
      TestRepo,
      "INSERT INTO #{prefix}.elzoo_log_records (stream, sequence, kind, schema_version, payload, nonce, digest, lookup_key) VALUES ($1, $2, 'added', 1, 'event', $3, $4, $5)",
      [stream, sequence, <<sequence::128>>, :crypto.hash(:sha256, "#{sequence}"), key],
      log: false
    )
  end

  defp keyed(seq, nonce, key), do: Map.put(row(seq, nonce), :lookup_key, key)

  test "#1125 lookup's own statement uses the unique key index on a populated table", %{
    store: {_, opts},
    prefix: prefix
  } do
    # 20,000 keyed rows in one stream and 20,000 in others, then ANALYZE: the
    # planner has a real choice (the primary key covers stream and sequence).
    for {stream, offset} <- [{"big", 0}, {"other", 20_000}] do
      SQL.query!(
        TestRepo,
        "INSERT INTO #{prefix}.elzoo_log_records (stream, sequence, kind, schema_version, payload, nonce, digest, lookup_key) " <>
          "SELECT $1, g, 'added', 1, 'event', decode(lpad(to_hex(g), 32, '0'), 'hex'), sha256(int8send(g)), 'k-' || (g + $2) FROM generate_series(1, 20000) g",
        [stream, offset],
        log: false
      )

      SQL.query!(
        TestRepo,
        "INSERT INTO #{prefix}.elzoo_log_heads (stream, revision) VALUES ($1, 20000)",
        [stream],
        log: false
      )
    end

    SQL.query!(TestRepo, "ANALYZE #{prefix}.elzoo_log_records", [], log: false)
    SQL.query!(TestRepo, "ANALYZE #{prefix}.elzoo_log_heads", [], log: false)
    statement = Postgres.lookup_sql(opts)

    plan = fn sql, params ->
      SQL.query!(TestRepo, sql, params, log: false).rows |> List.flatten() |> Enum.join("\n")
    end

    # The custom plan for one key (parameters bound, no planner setting
    # changed), then the generic plan, forced for one transaction.
    assert plan.("EXPLAIN " <> statement, ["big", "k-7"]) =~ "elzoo_log_records_lookup_key"

    # The generic plan, which a prepared statement may settle on, forced with
    # SET LOCAL plan_cache_mode = force_generic_plan: its parameter stays the
    # placeholder $1, and it still uses the unique key index.
    {:ok, generic} =
      TestRepo.transaction(fn ->
        SQL.query!(TestRepo, "SET LOCAL plan_cache_mode = force_generic_plan", [], log: false)
        SQL.query!(TestRepo, "PREPARE elzoo_lookup(text, text) AS " <> statement, [], log: false)
        result = plan.("EXPLAIN EXECUTE elzoo_lookup('big', 'k-9')", [])
        SQL.query!(TestRepo, "DEALLOCATE elzoo_lookup", [], log: false)
        result
      end)

    assert generic =~ "$1"
    assert generic =~ "elzoo_log_records_lookup_key"

    assert {:ok, %{sequence: 7, lookup_key: "k-7"}} =
             Postgres.lookup({Postgres, opts}, "big", "k-7")
  end

  test "#1125 lookup never returns a row at or below low_water", %{store: s, prefix: prefix} do
    n = <<5::128>>
    rows = [keyed(1, n, "a"), keyed(2, n, "b")]
    assert {:committed, 2} = Postgres.append(s, "pg", 0, rows, [])
    assert {:committed, 1} = Postgres.put_checkpoint(s, checkpoint(Enum.take(rows, 1)))
    assert {:committed, 1} = Postgres.retain(s, "pg", 0, 1, <<6::128>>)
    # A keyed row left below the new low_water (as an earlier retention could
    # leave one): the bound, not its absence, keeps it out.
    raw_keyed(prefix, "pg", 1, "a")
    assert Postgres.lookup(s, "pg", "a") == {:ok, :absent}
    assert {:ok, %{sequence: 2}} = Postgres.lookup(s, "pg", "b")
  end

  test "#1125 lookup never returns a row above the head revision", %{store: s, prefix: prefix} do
    assert {:committed, 1} = Postgres.append(s, "pg", 0, [keyed(1, <<5::128>>, "a")], [])
    # A keyed row above the committed head: never committed state.
    raw_keyed(prefix, "pg", 3, "above")
    assert Postgres.lookup(s, "pg", "above") == {:ok, :absent}
    assert {:ok, %{sequence: 1}} = Postgres.lookup(s, "pg", "a")
  end

  test "#1125 the unique key index itself refuses a second row with one key in one stream", %{
    prefix: prefix
  } do
    # Written straight to the table, past the append's own held-key check, so
    # only the index can refuse the second row; another stream may reuse it.
    raw_keyed(prefix, "uniq", 1, "same")

    assert_raise Postgrex.Error, ~r/elzoo_log_records_lookup_key/, fn ->
      raw_keyed(prefix, "uniq", 2, "same")
    end

    raw_keyed(prefix, "uniq-other", 1, "same")
    # rows without a key are not constrained
    for seq <- 3..4,
        do:
          SQL.query!(
            TestRepo,
            "INSERT INTO #{prefix}.elzoo_log_records (stream, sequence, kind, schema_version, payload, nonce, digest) VALUES ('uniq', $1, 'added', 1, 'event', $2, $3)",
            [seq, <<seq::128>>, :crypto.hash(:sha256, "#{seq}")],
            log: false
          )
  end

  test "#1125 a key held only by a row outside the committed window is not a duplicate", %{
    store: s,
    prefix: prefix
  } do
    n = <<5::128>>
    rows = [keyed(1, n, "a"), keyed(2, n, "b")]
    assert {:committed, 2} = Postgres.append(s, "pg", 0, rows, [])
    assert {:committed, 1} = Postgres.put_checkpoint(s, checkpoint(Enum.take(rows, 1)))
    assert {:committed, 1} = Postgres.retain(s, "pg", 0, 1, <<6::128>>)

    # Rows written past the Store: one below the new low_water, one above the
    # head. Neither is committed state, so neither holds its key (as in
    # Memory, whose key index holds only committed, unpruned appends) ...
    raw_keyed(prefix, "pg", 1, "below")
    raw_keyed(prefix, "pg", 9, "above")

    for key <- ["below", "above"] do
      assert Postgres.lookup(s, "pg", key) == {:ok, :absent}
      # ... so a keyed append is not refused as a duplicate; the unique index
      # still refuses the physical collision, and nothing is written.
      assert {:conflict, %{expected: 2, observed: :unknown}} =
               Postgres.append(s, "pg", 2, [keyed(3, <<7::128>>, key)], [])

      assert {:ok, %{revision: 2}} = Postgres.head(s, "pg")
    end

    # A key held by a committed record in the window is a duplicate.
    assert {:rejected, :duplicate_lookup_key} =
             Postgres.append(s, "pg", 2, [keyed(3, <<7::128>>, "b")], [])

    assert {:committed, 3} = Postgres.append(s, "pg", 2, [keyed(3, <<7::128>>, "c")], [])

    # The ceiling is the expected revision, not the revision after the CAS: a
    # row written past the Store at the sequence this append takes (inside
    # the new revision, above the old one) does not hold its key either.
    mid = fn seq, nonce, key -> Map.put(row(seq, nonce, "mid"), :lookup_key, key) end

    assert {:committed, 2} =
             Postgres.append(s, "mid", 0, [mid.(1, n, "a"), mid.(2, n, "b")], [])

    raw_keyed(prefix, "mid", 3, "inside")

    assert {:conflict, %{expected: 2, observed: :unknown}} =
             Postgres.append(s, "mid", 2, [mid.(3, <<7::128>>, "inside")], [])

    assert {:ok, %{revision: 2}} = Postgres.head(s, "mid")
  end

  test "#1125 concurrent appends of one key at one expected revision: one commits, the rest are CAS conflicts",
       %{store: s} do
    n = <<5::128>>
    assert {:committed, 2} = Postgres.append(s, "pg", 0, [keyed(1, n, "a"), keyed(2, n, "b")], [])

    results =
      1..8
      |> Task.async_stream(
        fn i -> Postgres.append(s, "pg", 2, [keyed(3, <<100 + i::128>>, "same")], []) end,
        max_concurrency: 8,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    # Decided by the head compare-and-set: each loser observes revision 3,
    # never the unique-index fallback (observed :unknown).
    assert Enum.count(results, &(&1 == {:committed, 3})) == 1
    losers = Enum.reject(results, &(&1 == {:committed, 3}))
    assert length(losers) == 7
    assert Enum.all?(losers, &match?({:conflict, %{expected: 2, observed: 3}}, &1)), inspect(losers)
  end

  test "#1125 the lookup_key CHECK refuses an empty or a 513-octet key at the SQL boundary", %{
    prefix: prefix
  } do
    for key <- ["", String.duplicate("k", 513)] do
      assert_raise Postgrex.Error, ~r/elzoo_record_lookup_key_bounds/, fn ->
        raw_keyed(prefix, "check", 1, key)
      end
    end

    raw_keyed(prefix, "check", 1, String.duplicate("k", 512))

    # Octets, not characters: 257 two-byte characters (514 octets) are refused,
    # 256 of them (512 octets) are accepted.
    assert_raise Postgrex.Error, ~r/elzoo_record_lookup_key_bounds/, fn ->
      raw_keyed(prefix, "check", 2, String.duplicate("é", 257))
    end

    raw_keyed(prefix, "check", 2, String.duplicate("é", 256))
  end

  test "#1125 Memory and PostgreSQL answer an invalid stream or key the same way", %{store: s} do
    pid = start_supervised!({Memory, fold: fold(), limits: @limits})
    memory = Memory.store(pid)

    for {stream, key} <- [
          {"pg", ""},
          {"pg", <<0>>},
          {"pg", <<255>>},
          {"pg", String.duplicate("k", 513)},
          {"pg", String.duplicate("é", 257)},
          {"", "k"},
          {<<0>>, "k"},
          {String.duplicate("s", 201), "k"}
        ] do
      # Refused by the static check: the answer, and no statement at all.
      {result, events} = queries(fn -> Postgres.lookup(s, stream, key) end)
      assert {stream, key, result, events} == {stream, key, {:ok, :absent}, []}
      assert {stream, key, Memory.lookup(memory, stream, key)} == {stream, key, {:ok, :absent}}
    end
  end

  test "#1125 a database without LookupMigration keeps every operation and refuses keys", %{
    store: s
  } do
    prefix = "elzoo_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    SQL.query!(TestRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)

    try do
      :ok = Ecto.Migrator.up(TestRepo, 1, TestMigration, prefix: prefix, log: false)
      old = read_store(prefix, nil)
      assert {:committed, 1} = Postgres.append(old, "pg", 0, [row(1)], [])
      assert {:ok, [read], %{revision: 1}} = Postgres.read(old, "pg", 1, 10)
      assert read.digest == row(1).digest
      assert {:error, :lookup_unsupported} = Postgres.lookup(old, "pg", "k")
      assert {:error, :lookup_unsupported} = Log.lookup(old, "pg", "k", fold(), @limits)

      keyed = Map.put(row(2, <<2::128>>), :lookup_key, "k")
      assert {:rejected, :lookup_unsupported} = Postgres.append(old, "pg", 1, [keyed], [])
      assert {:ok, %{revision: 1}} = Postgres.head(old, "pg")
      assert {:ok, :absent, _} = Postgres.read_at(old, "pg", 2)
      assert {:committed, 2} = Postgres.append(old, "pg", 1, [row(2, <<2::128>>)], [])

      :ok = Ecto.Migrator.up(TestRepo, 2, TestLookupMigration, prefix: prefix, log: false)

      assert {:committed, 3} =
               Postgres.append(
                 old,
                 "pg",
                 2,
                 [%{keyed | sequence: 3, digest: row(3, <<2::128>>).digest}],
                 []
               )

      assert {:ok, %{sequence: 3, lookup_key: "k"}} = Log.lookup(old, "pg", "k", fold(), @limits)

      :ok = Ecto.Migrator.down(TestRepo, 2, TestLookupMigration, prefix: prefix, log: false)
      assert {:error, :lookup_unsupported} = Postgres.lookup(old, "pg", "k")
      assert {:ok, rows, %{revision: 3}} = Postgres.read(old, "pg", 1, 10)
      assert Enum.map(rows, & &1.sequence) == [1, 2, 3]
      :ok = Ecto.Migrator.up(TestRepo, 2, TestLookupMigration, prefix: prefix, log: false)
      assert {:ok, :absent} = Postgres.lookup(old, "pg", "k")
    after
      SQL.query!(TestRepo, "DROP SCHEMA #{Postgres.identifier(prefix)} CASCADE", [], log: false)
    end

    assert {:ok, :absent} = Postgres.lookup(s, "pg", "k")
  end

  test "D11 Repo/pool restart preserves checkpoint fold and pending identities", %{store: s} do
    rows = [row(1), row(2)]
    items = Enum.map(rows, &Outbox.new("pg", &1.sequence, 1, "sink", "effect", &1.nonce))
    assert {:committed, 2} = Postgres.append(s, "pg", 0, rows, items)
    assert {:committed, 1} = Outbox.ack(s, hd(items).idempotency_key, <<2::128>>)
    assert {:committed, 2} = Postgres.put_checkpoint(s, checkpoint(rows))
    {:ok, pending} = Outbox.pending(s, "pg", 10)
    before = Checkpoint.recover(s, "pg", fold(), 1, fn bytes -> {:ok, String.to_integer(bytes)} end)
    assert :ok = Supervisor.stop(Process.whereis(TestRepo))
    {:ok, repo} = TestRepo.start_link(url: @url, pool_size: 20, log: false)
    Process.unlink(repo)

    assert Checkpoint.recover(s, "pg", fold(), 1, fn bytes -> {:ok, String.to_integer(bytes)} end) ==
             before

    assert Outbox.pending(s, "pg", 10) == {:ok, pending}
    {:ok, writer} = start_writer(s)
    # Test-only read of the Writer's replay state.
    assert :sys.get_state(writer).replay == before
  end

  test "K6/D15 real first head INSERT and existing-head CAS stay unknown before late COMMIT", %{
    store: s,
    prefix: prefix,
    controller: controller
  } do
    for expected <- [0, 1] do
      r = row(expected + 1, :crypto.strong_rand_bytes(16))
      token = make_ref()
      PostgresHarness.hook(s, :inject, [:append, {:pause, token, :after_head_cas}])
      assert {:indeterminate, _} = Postgres.append(s, "pg", expected, [r], [])
      %{backend: backend} = PostgresHarness.paused(controller, token)

      assert [["idle in transaction"]] =
               SQL.query!(TestRepo, "SELECT state FROM pg_stat_activity WHERE pid=$1", [backend],
                 log: false
               ).rows

      visible =
        SQL.query!(TestRepo, "SELECT revision FROM #{prefix}.elzoo_log_heads WHERE stream='pg'", [],
          log: false
        ).rows

      assert visible == if(expected == 0, do: [], else: [[1]])
      assert {:unknown, :unfenced} = Log.confirm(s, "pg", expected, r.nonce, [r])
      assert {:committed, revision} = PostgresHarness.hook(s, :release, [token])
      assert revision == expected + 1
      assert {:committed, ^revision} = Log.confirm(s, "pg", expected, r.nonce, [r])
    end

    r = row(3, :crypto.strong_rand_bytes(16))
    PostgresHarness.hook(s, :inject, [:append, {:pause, :inserted, :before_commit}])
    assert {:indeterminate, _} = Postgres.append(s, "pg", 2, [r], [])
    assert {:unknown, :unfenced} = Log.confirm(s, "pg", 2, r.nonce, [r])
    assert {:committed, 3} = PostgresHarness.hook(s, :release, [:inserted])
    assert {:committed, 3} = Log.confirm(s, "pg", 2, r.nonce, [r])
  end

  test "D15 real checkpoint and retention barriers require exact receipts after COMMIT", %{store: s} do
    r = row(1)
    assert {:committed, 1} = Postgres.append(s, "pg", 0, [r], [])
    c = checkpoint([r])
    PostgresHarness.hook(s, :inject, [:put_checkpoint, {:pause, :checkpoint}])
    assert {:indeterminate, _} = Postgres.put_checkpoint(s, c)
    assert {:unknown, :unfenced} = Log.confirm_checkpoint(s, c)
    assert {:committed, 1} = PostgresHarness.hook(s, :release, [:checkpoint])
    assert {:committed, 1} = Log.confirm_checkpoint(s, c)
    receipt = Codec.receipt(:retain, "pg", 0, 1, <<3::128>>)
    PostgresHarness.hook(s, :inject, [:retain, {:pause, :retention}])
    assert {:indeterminate, _} = Postgres.retain(s, "pg", 0, 1, receipt.nonce)
    assert {:unknown, :unfenced} = Log.confirm_retention(s, receipt)
    assert {:committed, 1} = PostgresHarness.hook(s, :release, [:retention])
    assert {:committed, 1} = Log.confirm_retention(s, receipt)
  end

  test "D17 interior AND last committed UPDATE corruption yields damaged prefix without application writes",
       %{store: s, prefix: prefix} do
    for target <- [2, 3] do
      stream = "corrupt-#{target}"
      rows = Enum.map(1..3, &row(&1, <<1::128>>, stream))

      items =
        Enum.map(
          Enum.drop(rows, 1),
          &Outbox.new(stream, &1.sequence, 1, "sink", "effect", &1.nonce)
        )

      assert {:committed, 3} = Postgres.append(s, stream, 0, rows, items)
      assert {:committed, 3} = Outbox.ack(s, List.last(items).idempotency_key, <<2::128>>)

      SQL.query!(
        TestRepo,
        "UPDATE #{prefix}.elzoo_log_records SET digest=$3 WHERE stream=$1 AND sequence=$2",
        [stream, target, <<0::256>>],
        log: false
      )

      before = PostgresHarness.hook(s, :snapshot, [])
      assert {:ok, read, head} = Log.read(s, stream, 1, 10)
      replay = Log.replay(read, head, fold())
      assert replay.model == target - 1
      assert replay.cursor == {target - 1, true, [{:corrupt, target, :digest_mismatch}]}
      assert Checkpoint.recover(s, stream, fold(), 1, fn b -> {:ok, b} end) == replay

      assert {:error, {:replay_damaged, _}} =
               Writer.start_link(store: s, stream: stream, fold: fold(), limits: @limits)

      assert {:rejected, :torn_repair_unsupported} =
               Postgres.repair_torn_tail(s, stream, 3, <<1::128>>, <<2::128>>)

      assert {:ok, [_]} = Outbox.pending(s, stream, 10)
      assert PostgresHarness.hook(s, :snapshot, []) == before
    end
  end

  test "head-first ack locking, immutable FK and after-commit reply loss", %{
    store: s,
    prefix: prefix
  } do
    r = row(1)
    item = Outbox.new("pg", 1, 1, "sink", "effect", r.nonce)
    PostgresHarness.hook(s, :inject, [:append, {:pause, :committed, :after_commit_reply}])
    assert {:indeterminate, _} = Postgres.append(s, "pg", 0, [r], [item])
    assert {:committed, 1} = Log.confirm(s, "pg", 0, r.nonce, [r])
    assert {:committed, 1} = PostgresHarness.hook(s, :release, [:committed])
    before = PostgresHarness.hook(s, :snapshot, [])

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             SQL.query(TestRepo, "DELETE FROM #{prefix}.elzoo_log_records WHERE stream='pg'", [],
               log: false
             )

    assert PostgresHarness.hook(s, :snapshot, []) == before
    receipt = Codec.ack_receipt(item.idempotency_key, <<2::128>>)
    PostgresHarness.hook(s, :inject, [:ack, {:pause, :item_locked, :after_item_lock}])
    assert {:indeterminate, _} = Postgres.ack(s, item.idempotency_key, receipt.nonce)
    assert {:unknown, :unfenced} = Log.confirm_ack(s, receipt)

    # ack locks only the target outbox row, never elzoo_log_heads, so concurrent appends proceed
    assert [[1]] =
             SQL.query!(
               TestRepo,
               "SELECT revision FROM #{prefix}.elzoo_log_heads WHERE stream='pg' FOR UPDATE NOWAIT",
               [],
               log: false
             ).rows

    assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
             SQL.query(
               TestRepo,
               "SELECT sequence FROM #{prefix}.elzoo_outbox WHERE stream='pg' FOR UPDATE NOWAIT",
               [],
               log: false
             )

    assert {:committed, 1} = PostgresHarness.hook(s, :release, [:item_locked])
    assert {:committed, 1} = Log.confirm_ack(s, receipt)
    assert {:ok, []} = Outbox.pending(s, "pg", 10)
  end

  test "returned checkpoint wire/digest and outbox rows are revalidated without reader writes", %{
    store: s,
    prefix: prefix
  } do
    r = row(1)
    item = Outbox.new("pg", 1, 1, "sink", "effect", r.nonce)
    assert {:committed, 1} = Postgres.append(s, "pg", 0, [r], [item])
    c = checkpoint([r])
    assert {:committed, 1} = Postgres.put_checkpoint(s, c)

    for {cursor, seen, digest} <- [
          {<<255>>, Codec.seen_bytes(c.seen), c.digest},
          {Codec.cursor_bytes(c.cursor), <<1, 1::32>>, c.digest},
          {Codec.cursor_bytes(c.cursor), Codec.seen_bytes(c.seen), <<0::256>>}
        ] do
      SQL.query!(
        TestRepo,
        "UPDATE #{prefix}.elzoo_checkpoints SET cursor=$1,seen=$2,digest=$3",
        [cursor, seen, digest],
        log: false
      )

      before = PostgresHarness.hook(s, :snapshot, [])
      assert {:ok, invalid} = Postgres.latest_checkpoint(s, "pg", 1)
      refute Codec.checkpoint_valid?(invalid)

      assert %{model: 1, cursor: {1, false, []}} =
               Checkpoint.recover(s, "pg", fold(), 1, fn b -> {:ok, String.to_integer(b)} end)

      assert PostgresHarness.hook(s, :snapshot, []) == before
    end

    SQL.query!(TestRepo, "UPDATE #{prefix}.elzoo_outbox SET destination='undeclared'", [],
      log: false
    )

    before = PostgresHarness.hook(s, :snapshot, [])
    assert {:error, :malformed} = Outbox.pending(s, "pg", 10)
    assert PostgresHarness.hook(s, :snapshot, []) == before
  end

  test "declared empty kinds round trip through the portable text domain", %{
    prefix: prefix
  } do
    empty = %{fold() | kinds: %{"" => :state_bearing}}
    s = Postgres.store(TestRepo, prefix: String.trim(prefix, "\""), fold: empty, limits: @limits)
    r = %{row(1) | kind: ""}
    r = %{r | digest: Log.digest(r)}
    item = Outbox.new("pg", 1, 1, "sink", "effect", r.nonce)
    assert {:committed, 1} = Postgres.append(s, "pg", 0, [r], [item])
    assert {:ok, [read], _} = Postgres.read(s, "pg", 1, 10)
    assert read == r
    assert {:ok, [pending]} = Outbox.pending(s, "pg", 10)
    assert pending.destination == "sink"
  end

  @tag capture_log: true
  test "D19 pg_terminate_backend during Writer transaction is indeterminate and stops Writer", %{
    store: s
  } do
    {:ok, writer} = start_writer(s)
    monitor = Process.monitor(writer)
    PostgresHarness.hook(s, :inject, [:append, {:terminate, self()}])
    caller = Task.async(fn -> Writer.append(writer, [{"added", 1, "event"}]) end)
    assert_receive {:postgres_backend, ^writer, backend}, 5_000

    assert [[true]] =
             SQL.query!(TestRepo, "SELECT pg_terminate_backend($1)", [backend], log: false).rows

    send(writer, :continue)
    assert {:indeterminate, info} = Task.await(caller, 5_000)
    assert_receive {:DOWN, ^monitor, :process, ^writer, {:shutdown, {:indeterminate_write, ^info}}}
    assert {:unknown, :unfenced} = Log.confirm(s, "pg", 0, info.nonce, [row(1, info.nonce)])
  end

  @tag capture_log: true
  test "D19 unreachable server yields indeterminate/unavailable and Writer init refuses service", %{
    store: s
  } do
    url = @url |> URI.parse() |> Map.put(:port, 1) |> URI.to_string()

    start_supervised!(
      {UnreachableRepo,
       url: url,
       pool_size: 1,
       connect_timeout: 100,
       timeout: 150,
       queue_target: 10,
       queue_interval: 50,
       backoff_min: 100,
       backoff_max: 100,
       log: false}
    )

    bad = Postgres.store(UnreachableRepo, fold: fold(), limits: @limits, timeout: 150)
    before = PostgresHarness.hook(s, :snapshot, [])
    assert {:indeterminate, _} = Postgres.append(bad, "pg", 0, [row(1)], [])
    assert {:error, :unavailable} = Postgres.head(bad, "pg")
    assert {:error, {:storage, :unavailable}} = start_writer(bad)
    assert PostgresHarness.hook(s, :snapshot, []) == before
  end

  # ELZ-032: a caller's open Ecto transaction must never absorb a Store call.
  defp seed_caller_transaction(s) do
    rows = [row(1), row(2)]
    items = Enum.map(rows, &Outbox.new("pg", &1.sequence, 1, "sink", "effect", &1.nonce))
    assert {:committed, 2} = Postgres.append(s, "pg", 0, rows, items)
    assert {:committed, 1} = Outbox.ack(s, hd(items).idempotency_key, <<2::128>>)
    assert {:committed, 1} = Postgres.put_checkpoint(s, checkpoint([hd(rows)]))
    %{rows: rows, items: items}
  end

  defp caller_writes(s, %{rows: rows, items: items}) do
    [
      append: Postgres.append(s, "pg", 2, [row(3, <<7::128>>)], []),
      put_checkpoint: Postgres.put_checkpoint(s, checkpoint(rows)),
      retain: Postgres.retain(s, "pg", 0, 1, <<8::128>>),
      ack: Postgres.ack(s, List.last(items).idempotency_key, <<9::128>>),
      repair_torn_tail: Postgres.repair_torn_tail(s, "pg", 2, <<1::128>>, <<10::128>>)
    ]
  end

  @caller_rejected [
    append: {:rejected, :caller_transaction},
    put_checkpoint: {:rejected, :caller_transaction},
    retain: {:rejected, :caller_transaction},
    ack: {:rejected, :caller_transaction},
    repair_torn_tail: {:rejected, :caller_transaction}
  ]

  test "ELZ-032 writes inside a caller transaction are rejected; outer COMMIT keeps storage unchanged",
       %{store: s} do
    seeded = seed_caller_transaction(s)
    before = PostgresHarness.hook(s, :snapshot, [])

    assert {:ok, {results, [[1]]}} =
             TestRepo.transaction(fn ->
               results = caller_writes(s, seeded)
               {results, SQL.query!(TestRepo, "SELECT 1", [], log: false).rows}
             end)

    assert results == @caller_rejected
    assert PostgresHarness.hook(s, :snapshot, []) == before
    assert {:ok, %{revision: 2, low_water: 0}} = Postgres.head(s, "pg")
  end

  test "ELZ-032 writes inside a caller transaction are rejected; outer ROLLBACK keeps storage unchanged",
       %{store: s} do
    seeded = seed_caller_transaction(s)
    before = PostgresHarness.hook(s, :snapshot, [])

    assert {:error, results} =
             TestRepo.transaction(fn -> TestRepo.rollback(caller_writes(s, seeded)) end)

    assert results == @caller_rejected
    assert PostgresHarness.hook(s, :snapshot, []) == before
    assert {:ok, %{revision: 2, low_water: 0}} = Postgres.head(s, "pg")
  end

  test "ELZ-032 reads inside a caller transaction refuse without poisoning it", %{store: s} do
    %{items: items} = seed_caller_transaction(s)
    before = PostgresHarness.hook(s, :snapshot, [])

    assert {:ok, {[[1]], results, [[2]]}} =
             TestRepo.transaction(fn ->
               first = SQL.query!(TestRepo, "SELECT 1", [], log: false).rows

               results = [
                 head: Postgres.head(s, "pg"),
                 read: Postgres.read(s, "pg", 1, 10),
                 read_at: Postgres.read_at(s, "pg", 1),
                 latest_checkpoint: Postgres.latest_checkpoint(s, "pg", 1),
                 read_checkpoint: Postgres.read_checkpoint(s, "pg", 1, 1),
                 pending: Postgres.pending(s, "pg", 10),
                 read_ack: Postgres.read_ack(s, hd(items).idempotency_key),
                 read_maintenance_retain: Postgres.read_maintenance(s, "pg", :retain),
                 read_maintenance_repair: Postgres.read_maintenance(s, "pg", :repair_torn_tail),
                 lookup: Postgres.lookup(s, "pg", "k")
               ]

               {first, results, SQL.query!(TestRepo, "SELECT 2", [], log: false).rows}
             end)

    for {name, result} <- results,
        do: assert({name, result} == {name, {:error, :caller_transaction}})

    assert PostgresHarness.hook(s, :snapshot, []) == before
    assert {:ok, %{revision: 2, low_water: 0}} = Postgres.head(s, "pg")
  end

  test "ELZ-032 shell keeps caller-transaction results distinct from malformed or indeterminate",
       %{store: s} do
    %{rows: rows, items: items} = seed_caller_transaction(s)
    before = PostgresHarness.hook(s, :snapshot, [])
    [r1, r2] = rows
    c = checkpoint(rows)
    replay = Log.replay(rows, 2, fold())

    assert {:ok, results} =
             TestRepo.transaction(fn ->
               SQL.query!(TestRepo, "SELECT 1", [], log: false)

               [
                 outbox_ack: Outbox.ack(s, List.last(items).idempotency_key, <<9::128>>),
                 checkpoint_take:
                   Checkpoint.take({s, replay, @limits}, "pg", 1, &Integer.to_string/1),
                 log_read: Log.read(s, "pg", 1, 10),
                 outbox_pending: Outbox.pending(s, "pg", 10),
                 checkpoint_recover:
                   Checkpoint.recover(s, "pg", fold(), 1, &{:ok, String.to_integer(&1)}),
                 confirm: Log.confirm(s, "pg", 0, r1.nonce, [r1, r2]),
                 confirm_checkpoint: Log.confirm_checkpoint(s, c),
                 confirm_retention:
                   Log.confirm_retention(s, Codec.receipt(:retain, "pg", 0, 1, <<8::128>>)),
                 confirm_ack:
                   Log.confirm_ack(
                     s,
                     Codec.ack_receipt(List.last(items).idempotency_key, <<9::128>>)
                   )
               ]
             end)

    assert results == [
             outbox_ack: {:rejected, :caller_transaction},
             checkpoint_take: {:rejected, :caller_transaction},
             log_read: {:error, :caller_transaction},
             outbox_pending: {:error, :caller_transaction},
             checkpoint_recover: {:error, :caller_transaction},
             confirm: {:unknown, :caller_transaction},
             confirm_checkpoint: {:unknown, :caller_transaction},
             confirm_retention: {:unknown, :caller_transaction},
             confirm_ack: {:unknown, :caller_transaction}
           ]

    assert PostgresHarness.hook(s, :snapshot, []) == before
  end

  # ELZ-193: a read of one statement is one round trip; the rest keep the transaction.
  @query_event [:elzoo, :durable_log, :test_repo, :query]
  @set_snapshot "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY"

  # The query events of the Repo that the calling process causes while `fun` runs.
  defp queries(fun) do
    ref = make_ref()
    me = self()
    id = {__MODULE__, ref}

    :telemetry.attach(
      id,
      @query_event,
      &__MODULE__.handle_query/4,
      {me, ref}
    )

    try do
      result = fun.()
      {result, drain_queries(ref, [])}
    after
      :telemetry.detach(id)
    end
  end

  def handle_query(_event, _measurements, meta, {me, ref}) do
    if self() == me, do: send(me, {ref, meta.query})
  end

  defp drain_queries(ref, acc) do
    receive do
      {^ref, query} -> drain_queries(ref, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_read_queries(events) do
    assert [
             "begin",
             @set_snapshot,
             "SELECT revision" <> _,
             "SELECT stream, sequence" <> _,
             "commit"
           ] = events
  end

  defp assert_pruned_read_queries(events) do
    assert ["begin", @set_snapshot, "SELECT revision" <> _, "commit"] = events
  end

  defp paused_read(prefix, operation, stream, during_pause) do
    parent = self()
    token = make_ref()

    hook = fn hook_operation, phase, repo ->
      if hook_operation == operation and phase == :after_snapshot_before_validation do
        send(
          parent,
          {token, :phase, hook_operation, phase, repo.in_transaction?(), repo.checked_out?()}
        )

        receive do
          {^token, :continue} -> :ok
        after
          10_000 -> raise "post-snapshot validation pause timed out"
        end
      else
        :ok
      end
    end

    store = read_store(prefix, hook)

    call =
      case operation do
        :read -> fn -> Postgres.read(store, stream, 1, 2) end
        :read_at -> fn -> Postgres.read_at(store, stream, 1) end
      end

    task = Task.async(fn -> queries(call) end)

    assertion =
      try do
        assert_receive {^token, :phase, ^operation, :after_snapshot_before_validation, false,
                        false},
                       10_000

        during_pause.()
        :ok
      rescue
        error -> {:error, error, __STACKTRACE__}
      after
        send(task.pid, {token, :continue})
      end

    result =
      case Task.yield(task, 30_000) do
        {:ok, result} ->
          result

        {:exit, reason} ->
          flunk("paused read exited: #{inspect(reason)}")

        nil ->
          Task.shutdown(task, :brutal_kill)
          flunk("paused read did not finish")
      end

    case assertion do
      :ok -> :ok
      {:error, error, stacktrace} -> reraise error, stacktrace
    end

    refute_receive {^token, :phase, _, :after_snapshot_before_validation, _, _}, 0
    result
  end

  defp seed_reads(s) do
    %{items: items} = seeded = seed_caller_transaction(s)
    assert {:committed, 1} = Postgres.retain(s, "pg", 0, 1, <<8::128>>)
    Map.put(seeded, :calls, one_statement_calls(s, items))
  end

  defp one_statement_calls(s, items) do
    [
      head: fn -> Postgres.head(s, "pg") end,
      latest_checkpoint: fn -> Postgres.latest_checkpoint(s, "pg", 1) end,
      read_checkpoint: fn -> Postgres.read_checkpoint(s, "pg", 1, 1) end,
      pending: fn -> Postgres.pending(s, "pg", 10) end,
      read_ack: fn -> Postgres.read_ack(s, hd(items).idempotency_key) end,
      read_maintenance: fn -> Postgres.read_maintenance(s, "pg", :retain) end,
      lookup: fn -> Postgres.lookup(s, "pg", "k") end
    ]
  end

  defp one_statement_tables,
    do: [
      head: "elzoo_log_heads",
      latest_checkpoint: "elzoo_checkpoints",
      read_checkpoint: "elzoo_checkpoints",
      pending: "elzoo_outbox",
      read_ack: "elzoo_outbox",
      read_maintenance: "elzoo_log_heads",
      lookup: "elzoo_log_records"
    ]

  test "one_statement_reads_are_one_query: each changed read sends one SELECT, no transaction",
       %{store: s} do
    %{calls: calls} = seed_reads(s)

    for {name, call} <- calls do
      {result, events} = queries(call)
      assert {name, length(events)} == {name, 1}
      assert {name, String.starts_with?(hd(events), "SELECT ")} == {name, true}
      refute Enum.any?(events, &(&1 in ["begin", "commit", @set_snapshot]))

      # the same call on a held connection runs in the wrapper and reads the same value
      {wrapped, wrapped_events} = queries(fn -> TestRepo.checkout(call) end)
      assert {name, wrapped} == {name, result}
      assert {name, length(wrapped_events)} == {name, 4}
    end

    assert {:ok, %{revision: 2, low_water: 1}} = Postgres.head(s, "pg")
    assert {:ok, [_]} = Postgres.pending(s, "pg", 10)
    assert {:ok, %{sequence: 1}} = Postgres.latest_checkpoint(s, "pg", 1)
  end

  test "one_statement_reads_are_one_query: a consumer key named like the internal key changes nothing",
       %{store: s, prefix: prefix} do
    seed_reads(s)

    odd =
      Postgres.store(TestRepo,
        prefix: String.trim(prefix, "\""),
        fold: fold(),
        limits: @limits,
        direct_read_timeout: 1
      )

    assert {:committed, 3} = Postgres.append(odd, "pg", 2, [row(3, <<7::128>>)], [])
    assert {:ok, %{revision: 3}} = Postgres.head(odd, "pg")
    assert {:ok, [_, _], _} = Postgres.read(odd, "pg", 2, 10)
    assert {:ok, [_]} = Postgres.pending(odd, "pg", 10)
  end

  test "multi_statement_reads_keep_one_snapshot: validation follows the transaction and preserves caller checkout",
       %{store: s, prefix: prefix} do
    seed_caller_transaction(s)

    parent = self()

    hook = fn operation, phase, repo ->
      send(parent, {operation, phase, repo.in_transaction?(), repo.checked_out?()})
    end

    reader = read_store(prefix, hook)

    for {operation, call} <- [
          {:read, fn -> Postgres.read(reader, "pg", 1, 10) end},
          {:read_at, fn -> Postgres.read_at(reader, "pg", 2) end}
        ] do
      {result, events} = queries(call)
      assert {:ok, _, %{revision: 2}} = result
      assert_read_queries(events)
      assert_receive {^operation, :after_snapshot_before_validation, false, false}

      {held, held_events} = queries(fn -> TestRepo.checkout(fn -> call.() end) end)
      assert held == result
      assert_read_queries(held_events)
      assert_receive {^operation, :after_snapshot_before_validation, false, true}
    end

    refute_receive {_, :after_snapshot_before_validation, _, _}, 0
  end

  test "snapshot reads keep the captured rows across append and retention", %{
    store: s,
    prefix: prefix
  } do
    for operation <- [:read, :read_at] do
      stream = "snapshot-#{operation}-#{System.unique_integer([:positive])}"
      rows = [row(1, <<10::128>>, stream), row(2, <<10::128>>, stream)]

      assert {:committed, 2} = Postgres.append(s, stream, 0, rows, [])
      assert {:committed, 1} = Postgres.put_checkpoint(s, checkpoint([hd(rows)]))

      {result, events} =
        paused_read(prefix, operation, stream, fn ->
          assert {:committed, 3} = Postgres.append(s, stream, 2, [row(3, <<12::128>>, stream)], [])
          assert {:committed, 1} = Postgres.retain(s, stream, 0, 1, <<13::128>>)
        end)

      assert_read_queries(events)

      case operation do
        :read ->
          assert {:ok, ^rows, %{revision: 2, low_water: 0}} = result

        :read_at ->
          assert {:ok, first, %{revision: 2, low_water: 0}} = result
          assert first == hd(rows)
      end

      assert {:ok, %{revision: 3, low_water: 1}} = Postgres.head(s, stream)

      table = "#{Postgres.identifier(String.trim(prefix, "\""))}.elzoo_log_records"

      assert [[0]] =
               SQL.query!(
                 TestRepo,
                 "SELECT count(*) FROM #{table} WHERE stream=$1 AND sequence=1",
                 [stream],
                 log: false
               ).rows
    end
  end

  test "snapshot reads preserve empty, absent, and pruned results", %{
    store: s,
    prefix: prefix
  } do
    parent = self()

    hook = fn operation, phase, repo ->
      send(parent, {:phase, operation, phase, repo.in_transaction?(), repo.checked_out?()})
    end

    reader = read_store(prefix, hook)

    {empty, events} = queries(fn -> Postgres.read(reader, "empty", 1, 10) end)
    assert {:ok, [], %{revision: 0, low_water: 0}} = empty
    assert_read_queries(events)
    assert_receive {:phase, :read, :after_snapshot_before_validation, false, false}

    {absent, events} = queries(fn -> Postgres.read_at(reader, "empty", 1) end)
    assert {:ok, :absent, %{revision: 0, low_water: 0}} = absent
    assert_read_queries(events)
    assert_receive {:phase, :read_at, :after_snapshot_before_validation, false, false}

    stream = "pruned"
    rows = [row(1, <<20::128>>, stream), row(2, <<20::128>>, stream)]
    assert {:committed, 2} = Postgres.append(s, stream, 0, rows, [])
    assert {:committed, 1} = Postgres.put_checkpoint(s, checkpoint([hd(rows)]))
    assert {:committed, 1} = Postgres.retain(s, stream, 0, 1, <<22::128>>)

    {pruned, events} = queries(fn -> Postgres.read(reader, stream, 1, 10) end)
    assert {:error, {:pruned, 1}} = pruned
    assert_pruned_read_queries(events)

    {pruned, events} = queries(fn -> Postgres.read_at(reader, stream, 1) end)
    assert {:error, {:pruned, 1}} = pruned
    assert_pruned_read_queries(events)

    refute_receive {:phase, _, :after_snapshot_before_validation, _, _}, 0
  end

  test "invalid read rows remain plain maps", %{store: s, prefix: prefix} do
    rows = [row(1, <<30::128>>), row(2, <<30::128>>), row(3, <<30::128>>)]
    assert {:committed, 3} = Postgres.append(s, "pg", 0, rows, [])

    bad_digest = :crypto.hash(:sha256, "not the record digest")

    assert %{num_rows: 1} =
             SQL.query!(
               TestRepo,
               "UPDATE #{prefix}.elzoo_log_records SET digest=$1 WHERE stream=$2 AND sequence=$3",
               [bad_digest, "pg", 1],
               log: false
             )

    malformed = %{Enum.at(rows, 1) | nonce: <<1::8>>}
    malformed = %{malformed | digest: Log.digest(malformed)}
    assert malformed.digest == Log.digest(malformed)
    assert {:error, :malformed_row} = Log.validate_row(malformed, fold(), @limits)

    oversized = %{Enum.at(rows, 2) | payload: String.duplicate("x", @limits.max_record_bytes + 1)}
    oversized = %{oversized | digest: Log.digest(oversized)}

    assert %{num_rows: 1} =
             SQL.query!(
               TestRepo,
               "UPDATE #{prefix}.elzoo_log_records SET payload=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
               [oversized.payload, oversized.digest, "pg", 3],
               log: false
             )

    SQL.query!(
      TestRepo,
      "ALTER TABLE #{prefix}.elzoo_log_records DROP CONSTRAINT elzoo_record_bounds",
      [],
      log: false
    )

    try do
      assert %{num_rows: 1} =
               SQL.query!(
                 TestRepo,
                 "UPDATE #{prefix}.elzoo_log_records SET nonce=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
                 [malformed.nonce, malformed.digest, "pg", 2],
                 log: false
               )

      assert {:ok, [corrupt, malformed_map, oversized_map], %{revision: 3}} =
               Postgres.read(s, "pg", 1, 10)

      assert Enum.all?([corrupt, malformed_map, oversized_map], fn record ->
               is_map(record) and not Map.has_key?(record, :__struct__)
             end)

      assert corrupt.digest == bad_digest
      assert malformed_map.nonce == <<1::8>>
      assert byte_size(oversized_map.payload) == @limits.max_record_bytes + 1

      for {expected, sequence} <- Enum.with_index([corrupt, malformed_map, oversized_map], 1) do
        assert {:ok, read_at_map, %{revision: 3}} = Postgres.read_at(s, "pg", sequence)
        assert read_at_map == expected
        refute Map.has_key?(read_at_map, :__struct__)
      end
    after
      SQL.query!(
        TestRepo,
        "UPDATE #{prefix}.elzoo_log_records SET nonce=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
        [Enum.at(rows, 1).nonce, Enum.at(rows, 1).digest, "pg", 2],
        log: false
      )

      SQL.query!(
        TestRepo,
        "ALTER TABLE #{prefix}.elzoo_log_records ADD CONSTRAINT elzoo_record_bounds CHECK (sequence > 0 AND schema_version > 0 AND octet_length(nonce) = 16 AND octet_length(digest) = 32)",
        [],
        log: false
      )
    end
  end

  test "unexpected mapping exceptions are normalized without a partial result", %{
    store: s,
    prefix: prefix
  } do
    assert {:committed, 2} = Postgres.append(s, "pg", 0, [row(1), row(2)], [])
    unknown = %{row(1) | kind: "unknown"}
    unknown = %{unknown | digest: Log.digest(unknown)}

    assert %{num_rows: 1} =
             SQL.query!(
               TestRepo,
               "UPDATE #{prefix}.elzoo_log_records SET kind=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
               [unknown.kind, unknown.digest, "pg", 1],
               log: false
             )

    parent = self()

    hook = fn operation, phase, repo ->
      send(parent, {:mapping_phase, operation, phase, repo.in_transaction?(), repo.checked_out?()})
    end

    {Postgres, opts} = read_store(prefix, hook)
    broken_fold = Map.delete(opts.fold, :versions)
    broken_store = {Postgres, Map.put(opts, :fold, broken_fold)}

    {result, events} = queries(fn -> Postgres.read_at(broken_store, "pg", 1) end)
    assert {:ok, first_map, %{revision: 2}} = result
    assert first_map.kind == "unknown"
    refute Map.has_key?(first_map, :__struct__)
    assert_read_queries(events)
    assert_receive {:mapping_phase, :read_at, :after_snapshot_before_validation, false, false}

    {result, events} = queries(fn -> Postgres.read(broken_store, "pg", 1, 10) end)
    assert {:error, :unavailable} = result
    assert_read_queries(events)
    assert_receive {:mapping_phase, :read, :after_snapshot_before_validation, false, false}

    {result, events} = queries(fn -> Postgres.read_at(broken_store, "pg", 2) end)
    assert {:error, :unavailable} = result
    assert_read_queries(events)
    assert_receive {:mapping_phase, :read_at, :after_snapshot_before_validation, false, false}

    refute_receive {:mapping_phase, _, :after_snapshot_before_validation, _, _}, 0
  end

  @tag capture_log: true
  test "refusals_are_unchanged: caller transaction, test_read hook, unavailable Repo", %{
    store: s
  } do
    %{calls: calls, items: items} = seed_reads(s)

    assert {:ok, {results, []}} =
             TestRepo.transaction(fn ->
               queries(fn -> for {name, call} <- calls, do: {name, call.()} end)
             end)

    for {name, result} <- results,
        do: assert({name, result} == {name, {:error, :caller_transaction}})

    for {mode, expected} <- [unavailable: {:error, :unavailable}, malformed: {:error, :malformed}],
        {name, call} <- calls do
      PostgresHarness.hook(s, :inject, [name, mode])
      assert {{^name, ^expected}, []} = queries(fn -> {name, call.()} end)
    end

    url = @url |> URI.parse() |> Map.put(:port, 1) |> URI.to_string()

    start_supervised!(
      {UnreachableRepo,
       url: url,
       pool_size: 1,
       connect_timeout: 100,
       timeout: 150,
       queue_target: 10,
       queue_interval: 50,
       backoff_min: 100,
       backoff_max: 100,
       log: false}
    )

    bad = Postgres.store(UnreachableRepo, fold: fold(), limits: @limits, timeout: 150)

    for {name, call} <- one_statement_calls(bad, items) do
      assert {name, call.()} == {name, {:error, :unavailable}}
    end
  end

  @tag capture_log: true
  test "refusals_are_unchanged: a statement that passes the store timeout is unavailable", %{
    store: s,
    prefix: prefix
  } do
    %{items: items} = seed_reads(s)

    short =
      Postgres.store(TestRepo,
        prefix: String.trim(prefix, "\""),
        fold: fold(),
        limits: @limits,
        timeout: 200
      )

    for {name, call} <- one_statement_calls(short, items) do
      table = Keyword.fetch!(one_statement_tables(), name)
      parent = self()

      locker =
        Task.async(fn ->
          TestRepo.transaction(
            fn ->
              SQL.query!(
                TestRepo,
                "LOCK TABLE #{prefix}.#{table} IN ACCESS EXCLUSIVE MODE",
                [],
                log: false
              )

              send(parent, {:locked, name})

              receive do
                :release -> :ok
              after
                10_000 -> :timeout
              end
            end,
            timeout: 30_000
          )
        end)

      assert_receive {:locked, ^name}, 5_000
      {elapsed, result} = :timer.tc(call)
      send(locker.pid, :release)
      assert {:ok, :ok} = Task.await(locker, 10_000)

      assert {name, result} == {name, {:error, :unavailable}}
      # bounded by the store timeout (200 ms), far below the Repo timeout (15 s)
      assert {name, elapsed >= 150_000 and elapsed < 3_000_000} == {name, true}
      assert {name, match?({:ok, _}, call.())} == {name, true}
    end
  end

  test "held_connection_keeps_the_wrapper: inside checkout each changed read runs in the wrapper",
       %{store: s} do
    %{calls: calls} = seed_reads(s)

    for {name, call} <- calls do
      {direct, _} = queries(call)
      {held, events} = queries(fn -> TestRepo.checkout(call) end)
      assert {name, held} == {name, direct}

      assert {name, match?(["begin", @set_snapshot, "SELECT " <> _, "commit"], events)} ==
               {name, true}
    end
  end

  @tag capture_log: true
  test "held_connection_keeps_the_wrapper: after a raw BEGIN inside checkout a read is unavailable",
       %{store: s} do
    %{calls: calls} = seed_reads(s)

    for {name, call} <- calls do
      outcome =
        try do
          TestRepo.checkout(fn ->
            SQL.query!(TestRepo, "BEGIN", [], log: false)
            call.()
          end)
        rescue
          e -> {:raised, e.__struct__}
        end

      assert {name, outcome} == {name, {:error, :unavailable}}
    end
  end

  # ELZ-427 fixture, as in the Memory Store test: stream "s" holds records 1..3 and the
  # checkpoints a (1, fold version 2), b (2, version 1) and c (3, version 1); stream "o"
  # holds record 1 and one checkpoint at 1 of each version.
  @kept [["o", 1, 1], ["o", 1, 2], ["s", 2, 1], ["s", 3, 1]]

  defp checkpoint_at(rows, seq, version, nonce),
    do: checkpoint(Enum.take(rows, seq), %{fold_version: version, nonce: nonce})

  defp seed_retention(s) do
    rows = Enum.map(1..3, &row(&1, <<1::128>>, "s"))
    other = [row(1, <<1::128>>, "o")]
    assert {:committed, 3} = Postgres.append(s, "s", 0, rows, [])
    assert {:committed, 1} = Postgres.append(s, "o", 0, other, [])
    a = checkpoint_at(rows, 1, 2, <<11::128>>)
    b = checkpoint_at(rows, 2, 1, <<12::128>>)
    c = checkpoint_at(rows, 3, 1, <<13::128>>)
    others = [checkpoint_at(other, 1, 1, <<14::128>>), checkpoint_at(other, 1, 2, <<15::128>>)]

    for checkpoint <- [a, b, c | others],
        do: assert({:committed, checkpoint.sequence} == Postgres.put_checkpoint(s, checkpoint))

    %{rows: rows, a: a, b: b, c: c, others: others}
  end

  defp snapshot(s), do: PostgresHarness.hook(s, :snapshot, [])
  defp checkpoint_keys(s), do: Enum.map(snapshot(s).elzoo_checkpoints, &Enum.take(&1, 3))

  defp put_request(c),
    do: %{
      operation: :put_checkpoint,
      stream: c.stream,
      expected: c.sequence,
      target: c.sequence,
      nonce: c.nonce,
      digest: c.digest
    }

  defp dead_checkpoints(prefix) do
    [[count]] =
      SQL.query!(
        TestRepo,
        "SELECT count(*) FROM #{prefix}.elzoo_checkpoints c JOIN #{prefix}.elzoo_log_heads h ON h.stream = c.stream WHERE c.sequence < h.low_water",
        [],
        log: false
      ).rows

    count
  end

  # Waits until a backend of this database waits for a lock in a statement on this
  # test's head table: the second writer is queued behind the paused head lock.
  defp await_head_lock_wait(prefix, attempts \\ 250)
  defp await_head_lock_wait(_, 0), do: flunk("no statement waited for the head lock")

  defp await_head_lock_wait(prefix, attempts) do
    [[count]] =
      SQL.query!(
        TestRepo,
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock' AND position($1 in query) > 0",
        [prefix <> ~s(."elzoo_log_heads")],
        log: false
      ).rows

    if count == 1 do
      :ok
    else
      Process.sleep(20)
      await_head_lock_wait(prefix, attempts - 1)
    end
  end

  defp lock_order(controller, from) do
    PostgresHarness.history(controller)
    |> Enum.drop(from)
    |> Enum.filter(fn {_, phase} -> phase in [:after_head_lock, :before_commit] end)
  end

  test "ELZ-427 committed retention deletes the stream's checkpoints below through, of every version",
       %{store: s, prefix: prefix} do
    %{a: a, b: b, c: c, others: others} = seed_retention(s)
    assert {:committed, 2} = Postgres.retain(s, "s", 0, 2, <<20::128>>)
    assert {:ok, :absent} = Postgres.read_checkpoint(s, "s", 1, 2)
    assert {:ok, :none} = Postgres.latest_checkpoint(s, "s", 2)
    assert {:ok, ^b} = Postgres.read_checkpoint(s, "s", 2, 1)
    assert {:ok, ^c} = Postgres.read_checkpoint(s, "s", 3, 1)
    assert {:ok, ^c} = Postgres.latest_checkpoint(s, "s", 1)

    for o <- others,
        do: assert({:ok, o} == Postgres.read_checkpoint(s, "o", 1, o.fold_version))

    # The receipt of a deleted checkpoint can no longer be confirmed.
    assert {:unknown, :unfenced} = Log.confirm_checkpoint(s, a)
    assert checkpoint_keys(s) == @kept
    assert dead_checkpoints(prefix) == 0
  end

  test "ELZ-427 a retention rolled back after its deletes keeps every checkpoint", %{store: s} do
    %{a: a} = seed_retention(s)
    before = snapshot(s)
    # The injected rollback runs at :before_commit, after the checkpoint DELETE.
    PostgresHarness.hook(s, :inject, [:retain, :rollback])
    assert {:indeterminate, _} = Postgres.retain(s, "s", 0, 2, <<24::128>>)
    assert snapshot(s) == before
    assert {:ok, ^a} = Postgres.read_checkpoint(s, "s", 1, 2)
    assert {:committed, 2} = Postgres.retain(s, "s", 0, 2, <<25::128>>)
    assert checkpoint_keys(s) == @kept
  end

  test "ELZ-427 an exact retention retry keeps its conflict, deletes nothing more, and the receipt confirms",
       %{store: s, prefix: prefix} do
    %{rows: rows} = seed_retention(s)
    receipt = Codec.receipt(:retain, "s", 0, 2, <<21::128>>)
    PostgresHarness.hook(s, :inject, [:retain, :reply_loss])
    assert {:indeterminate, _} = Postgres.retain(s, "s", 0, 2, receipt.nonce)
    assert {:committed, 2} = Log.confirm_retention(s, receipt)
    assert checkpoint_keys(s) == @kept

    # A checkpoint below low-water that no retention deleted, as a database written
    # before this change holds: the retry must not delete it either.
    left = checkpoint_at(rows, 1, 1, <<22::128>>)

    SQL.query!(
      TestRepo,
      "INSERT INTO #{prefix}.elzoo_checkpoints (stream, sequence, fold_version, model, cursor, seen, nonce, digest) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
      [
        left.stream,
        left.sequence,
        left.fold_version,
        left.model,
        Codec.cursor_bytes(left.cursor),
        Codec.seen_bytes(left.seen),
        left.nonce,
        left.digest
      ],
      log: false
    )

    before = snapshot(s)
    assert {:conflict, %{expected: 0, observed: 2}} = Postgres.retain(s, "s", 0, 2, receipt.nonce)
    assert snapshot(s) == before
    assert {:committed, 2} = Log.confirm_retention(s, receipt)

    # The next committed retention deletes it with the rest below its through.
    assert {:committed, 3} = Postgres.retain(s, "s", 2, 3, <<23::128>>)
    assert checkpoint_keys(s) == [["o", 1, 1], ["o", 1, 2], ["s", 3, 1]]
    assert dead_checkpoints(prefix) == 0
  end

  test "ELZ-427 refused or conflicting retention deletes no checkpoint", %{store: s} do
    rows = Enum.map(1..3, &row(&1, <<1::128>>, "s"))
    item = Outbox.new("s", 3, 1, "sink", "effect", <<1::128>>)
    assert {:committed, 3} = Postgres.append(s, "s", 0, rows, [item])

    for c <- [checkpoint_at(rows, 1, 2, <<11::128>>), checkpoint_at(rows, 2, 1, <<12::128>>)],
        do: assert({:committed, c.sequence} == Postgres.put_checkpoint(s, c))

    before = snapshot(s)
    assert {:rejected, :retention_beyond_checkpoint} = Postgres.retain(s, "s", 0, 3, <<20::128>>)
    assert snapshot(s) == before
    assert {:committed, 3} = Postgres.put_checkpoint(s, checkpoint_at(rows, 3, 1, <<13::128>>))
    before = snapshot(s)

    assert {:rejected, :retention_beyond_pending_outbox} =
             Postgres.retain(s, "s", 0, 3, <<21::128>>)

    assert {:conflict, %{expected: 1, observed: 0}} = Postgres.retain(s, "s", 1, 2, <<22::128>>)
    assert snapshot(s) == before
    assert {:committed, 2} = Postgres.retain(s, "s", 0, 2, <<23::128>>)
    assert checkpoint_keys(s) == [["s", 2, 1], ["s", 3, 1]]
  end

  test "ELZ-427 a checkpoint below low-water is refused through Store.write and writes nothing",
       %{store: s} do
    %{rows: rows, a: a} = seed_retention(s)
    assert {:committed, 2} = Postgres.retain(s, "s", 0, 2, <<30::128>>)
    before = snapshot(s)
    unused = checkpoint_at(rows, 1, 1, <<31::128>>)
    replay = Log.replay([], 0, fold())

    empty = %{
      stream: "s",
      sequence: 0,
      fold_version: 1,
      model: "0",
      cursor: replay.cursor,
      seen: replay.seen,
      nonce: <<32::128>>
    }

    empty = Map.put(empty, :digest, Codec.hash(Codec.checkpoint_bytes(empty)))

    # An unused key, the key that retention deleted, and sequence 0.
    for c <- [unused, a, empty] do
      assert {:rejected, :checkpoint_below_low_water} =
               Store.write(s, :put_checkpoint, [c], put_request(c))
    end

    assert snapshot(s) == before
    assert {:ok, :absent} = Postgres.read_checkpoint(s, "s", 1, 1)
    at_low_water = checkpoint_at(rows, 2, 3, <<33::128>>)

    assert {:committed, 2} =
             Store.write(s, :put_checkpoint, [at_low_water], put_request(at_low_water))

    rows = rows ++ [row(4, <<4::128>>, "s")]
    assert {:committed, 4} = Postgres.append(s, "s", 3, [List.last(rows)], [])
    above = checkpoint_at(rows, 4, 1, <<34::128>>)
    assert {:committed, 4} = Store.write(s, :put_checkpoint, [above], put_request(above))
    beyond = checkpoint_at(rows ++ [row(5, <<5::128>>, "s")], 5, 1, <<35::128>>)

    assert {:rejected, :checkpoint_beyond_tail} =
             Store.write(s, :put_checkpoint, [beyond], put_request(beyond))
  end

  test "ELZ-427 a put below through racing retention commits first and is deleted, or is refused after it",
       %{store: s, prefix: prefix, controller: controller} do
    for order <- [:put_first, :retain_first] do
      stream = "race-#{order}"
      rows = Enum.map(1..3, &row(&1, <<1::128>>, stream))
      assert {:committed, 3} = Postgres.append(s, stream, 0, rows, [])
      assert {:committed, 3} = Postgres.put_checkpoint(s, checkpoint(rows))
      put = checkpoint(Enum.take(rows, 1))
      from = length(PostgresHarness.history(controller))
      token = make_ref()

      # Each writer locks the head row first; the paused one holds it until release,
      # so the other waits and runs its next statements after that COMMIT.
      case order do
        :put_first ->
          PostgresHarness.hook(s, :inject, [:put_checkpoint, {:pause, token, :before_commit}])
          assert {:indeterminate, _} = Postgres.put_checkpoint(s, put)

          waiter =
            Task.async(fn -> Postgres.retain(s, stream, 0, 2, :crypto.strong_rand_bytes(16)) end)

          await_head_lock_wait(prefix)
          assert {:committed, 1} = PostgresHarness.hook(s, :release, [token])
          assert {:committed, 2} = Task.await(waiter, 15_000)

          assert lock_order(controller, from) == [
                   {:maintenance, :after_head_lock},
                   {:put_checkpoint, :before_commit},
                   {:maintenance, :after_head_lock},
                   {:retain, :before_commit}
                 ]

        :retain_first ->
          PostgresHarness.hook(s, :inject, [:retain, {:pause, token, :before_commit}])

          assert {:indeterminate, _} =
                   Postgres.retain(s, stream, 0, 2, :crypto.strong_rand_bytes(16))

          waiter = Task.async(fn -> Store.write(s, :put_checkpoint, [put], put_request(put)) end)
          await_head_lock_wait(prefix)
          assert {:committed, 2} = PostgresHarness.hook(s, :release, [token])
          assert {:rejected, :checkpoint_below_low_water} = Task.await(waiter, 15_000)

          # The refused put rolls back after its head lock, before :before_commit.
          assert lock_order(controller, from) == [
                   {:maintenance, :after_head_lock},
                   {:retain, :before_commit},
                   {:maintenance, :after_head_lock}
                 ]
      end

      assert {:ok, :absent} = Postgres.read_checkpoint(s, stream, 1, 1)
      assert {:ok, %{sequence: 3}} = Postgres.latest_checkpoint(s, stream, 1)
      assert {:ok, %{revision: 3, low_water: 2}} = Postgres.head(s, stream)
      assert dead_checkpoints(prefix) == 0
    end
  end

  test "ELZ-427 checkpoint fallback stops below low-water: no probe of pruned sequences", %{
    store: s,
    prefix: prefix
  } do
    parent = self()

    reader =
      Postgres.store(TestRepo,
        prefix: String.trim(prefix, "\""),
        fold: fold(),
        limits: @limits,
        test_read: fn operation ->
          send(parent, {:store_read, operation})
          :ok
        end
      )

    # Valid checkpoints at N - 1 and N, the model at N rejected. Retained through N:
    # the pruned result with no read_checkpoint call. Retained through N - 1: one
    # read, of the checkpoint exactly at low-water, which seeds. Checkpoints at 4
    # and 6 retained through 4: the probes run down to low-water and stop there.
    for {checkpoints, through, probes} <- [{[5, 6], 6, 0}, {[5, 6], 5, 1}, {[4, 6], 4, 2}] do
      stream = "fallback-#{through}"
      rows = Enum.map(1..6, &row(&1, <<1::128>>, stream))
      assert {:committed, 6} = Postgres.append(s, stream, 0, rows, [])

      for n <- checkpoints,
          do: assert({:committed, n} == Postgres.put_checkpoint(s, checkpoint(Enum.take(rows, n))))

      assert {:committed, ^through} = Postgres.retain(s, stream, 0, through, <<9::128>>)
      reject = fn b -> if b == "6", do: {:error, :rejected}, else: {:ok, String.to_integer(b)} end
      result = Checkpoint.recover(reader, stream, fold(), 1, reject)

      if probes == 0,
        do: assert({:error, {:pruned, ^through}} = result),
        else: assert(%{model: 6, cursor: {6, false, []}} = result)

      expected_reads =
        if probes == 0,
          do: [:checkpoint_snapshot, :read],
          else: [:checkpoint_snapshot, :previous_checkpoint, :read]

      assert drain_store_reads([]) == expected_reads
    end
  end

  # ELZ-524: the harness names what failed; the quote_all_identifiers Need of the host's Repo.
  @unreachable "ELZOO_TEST_DATABASE_URL is unreachable: PostgreSQL tests fail closed (never skipped)"

  defp quote_repo(repo, types, value) do
    start_supervised!(
      {repo,
       url: @url, pool_size: 1, types: types, parameters: [quote_all_identifiers: value], log: false}
    )
  end

  @tag capture_log: true
  test "harness_names_the_type_bootstrap_failure" do
    quote_repo(Elzoo.DurableLog.QuoteOnRepo, Elzoo.DurableLog.QuoteOnTypes, "on")

    error =
      assert_raise RuntimeError, fn ->
        PostgresHarness.reachable!(Elzoo.DurableLog.QuoteOnRepo)
      end

    assert error.message =~ "Postgrex.QueryError"
    assert error.message =~ "can not be handled"
    assert error.message =~ "quote_all_identifiers"
    refute error.message =~ "unreachable"
  end

  @tag capture_log: true
  test "harness_keeps_unreachable_for_connection_errors" do
    password = "pw-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    url =
      @url
      |> URI.parse()
      |> Map.merge(%{port: 1, userinfo: "elzoo_test:" <> password})
      |> URI.to_string()

    start_supervised!(
      {UnreachableRepo,
       url: url,
       pool_size: 1,
       connect_timeout: 100,
       timeout: 150,
       queue_target: 10,
       queue_interval: 50,
       backoff_min: 100,
       backoff_max: 100,
       log: false}
    )

    error = assert_raise RuntimeError, fn -> PostgresHarness.reachable!(UnreachableRepo) end
    assert error.message == @unreachable
    refute error.message =~ password
  end

  test "need_option_works" do
    quote_repo(Elzoo.DurableLog.QuoteOffRepo, Elzoo.DurableLog.QuoteOffTypes, "off")
    repo = Elzoo.DurableLog.QuoteOffRepo
    assert :ok = PostgresHarness.reachable!(repo)
    assert %{rows: [[1]]} = SQL.query!(repo, "SELECT 1", [], log: false)
    assert %{rows: [["off"]]} = SQL.query!(repo, "SHOW quote_all_identifiers", [], log: false)
  end

  test "failure_message_rules" do
    connection = %DBConnection.ConnectionError{message: "tcp connect (localhost:1): refused"}
    assert PostgresHarness.failure_message({:error, connection}) == @unreachable
    assert PostgresHarness.failure_message(connection) == @unreachable

    types = %Postgrex.QueryError{
      message: "type int4 can not be handled by the types module Postgrex.DefaultTypes"
    }

    assert PostgresHarness.failure_message({:error, types}) ==
             "PostgreSQL test database refused the first query: Postgrex.QueryError: a type can not be handled by the types module; quote_all_identifiers may be on for this role or database; see the integration/sql README"

    assert PostgresHarness.failure_message(types) ==
             PostgresHarness.failure_message({:error, types})

    assert PostgresHarness.failure_message(%Postgrex.QueryError{message: "other"}) ==
             "PostgreSQL test database refused the first query: a reason of kind exception"

    assert PostgresHarness.failure_message(%ArgumentError{message: "bad argument"}) ==
             "PostgreSQL test database refused the first query: a reason of kind exception"

    assert PostgresHarness.failure_message(%Postgrex.Error{postgres: %{pg_code: "nope"}}) ==
             "PostgreSQL test database refused the first query: a reason of kind exception"

    for {reason, kind} <- [
          {%{a: 1}, "map"},
          {[a: 1], "list"},
          {{:a, 1}, "tuple"},
          {"text", "binary"},
          {1, "other"}
        ] do
      assert PostgresHarness.failure_message({:error, reason}) ==
               "PostgreSQL test database refused the first query: a reason of kind " <> kind
    end

    server = %Postgrex.Error{postgres: %{code: :invalid_password, pg_code: "28P01"}}

    assert PostgresHarness.failure_message({:error, server}) ==
             "PostgreSQL test database refused the first query: Postgrex.Error (SQLSTATE condition invalid_password)"

    assert PostgresHarness.failure_message({:error, :timeout}) ==
             "PostgreSQL test database refused the first query: a reason of kind atom"
  end

  # Every path of failure_message/1, fed a failure that carries a synthetic database URL, user and
  # password: none of them reaches the message.
  test "failure_message_never_copies_a_credential" do
    user = "u" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    password = "p" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    url = "ecto://#{user}:#{password}@db.internal:5432/app"
    secrets = [url, user, password, "db.internal"]

    cases = [
      %RuntimeError{message: "could not start: " <> url},
      %ArgumentError{message: "password " <> password},
      %Postgrex.QueryError{
        message: "type #{password} can not be handled by the types module #{user}.Types (#{url})"
      },
      %Postgrex.QueryError{message: "relation #{user} does not exist " <> password},
      %Postgrex.Error{
        message: url,
        postgres: %{
          code: :invalid_password,
          pg_code: "28P01",
          message: ~s(password authentication failed for user "#{user}"),
          user: user
        }
      },
      %Postgrex.Error{postgres: %{pg_code: password, message: password}},
      %DBConnection.ConnectionError{message: url},
      %{__exception__: true, __struct__: String.to_atom(password), message: url},
      %{url: url, password: password},
      [username: user, password: password, url: url],
      {:bad_config, url, password},
      url,
      String.to_atom(password),
      fn -> password end
    ]

    for reason <- cases, input <- [reason, {:error, reason}] do
      message = PostgresHarness.failure_message(input)
      assert message =~ "PostgreSQL test database" or message == @unreachable

      for secret <- secrets do
        refute message =~ secret, "#{inspect(input)} leaked a secret into #{inspect(message)}"
      end
    end
  end

  # No module is named or called: an exception module that is not loaded stays unloaded (its
  # on-load code does not run), a loaded module's own __struct__/0 is not called, and a loaded
  # module that only exports exception/1 is not named. Each is described by its kind only.
  test "failure_message_never_names_or_calls_a_module" do
    tag = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    dir = Path.join(System.tmp_dir!(), "elz524_" <> tag)
    File.mkdir_p!(dir)
    unloaded = Module.concat(Elzoo.DurableLog, "UnloadedError" <> tag)
    plain = Module.concat(Elzoo.DurableLog, "PlainModule" <> tag)
    callback = Module.concat(Elzoo.DurableLog, "StructCallback" <> tag)
    loaded_key = {__MODULE__, :on_load, tag}
    called_key = {__MODULE__, :struct_called, tag}

    [{^unloaded, beam}] =
      Code.compile_string("""
      defmodule #{inspect(unloaded)} do
        defexception message: "unloaded"
        @on_load :mark
        def mark, do: :persistent_term.put(#{inspect(loaded_key)}, true)
      end
      """)

    File.write!(Path.join(dir, Atom.to_string(unloaded) <> ".beam"), beam)
    :code.purge(unloaded)
    :code.delete(unloaded)
    :code.purge(unloaded)
    true = :code.add_patha(String.to_charlist(dir))

    on_exit(fn ->
      :code.del_path(String.to_charlist(dir))
      File.rm_rf!(dir)
      :persistent_term.erase(loaded_key)
      :persistent_term.erase(called_key)
    end)

    [{^plain, _}] =
      Code.compile_string("""
      defmodule #{inspect(plain)} do
        def exception(_), do: :not_an_exception
      end
      """)

    [{^callback, _}] =
      Code.compile_string("""
      defmodule #{inspect(callback)} do
        def __struct__ do
          :persistent_term.put(#{inspect(called_key)}, true)
          %{__struct__: __MODULE__, __exception__: true, message: "x"}
        end

        def exception(_), do: __struct__()
        def message(_), do: "x"
      end
      """)

    :persistent_term.erase(loaded_key)
    assert :code.is_loaded(unloaded) == false
    assert {:file, _} = :code.is_loaded(plain)
    assert {:file, _} = :code.is_loaded(callback)

    for module <- [unloaded, plain, callback],
        reason <- [
          %{__exception__: true, __struct__: module, message: "x"},
          {:error, %{__exception__: true, __struct__: module, message: "x"}}
        ] do
      message = PostgresHarness.failure_message(reason)

      assert message ==
               "PostgreSQL test database refused the first query: a reason of kind exception"

      refute message =~ inspect(module)
    end

    assert :code.is_loaded(unloaded) == false
    assert :persistent_term.get(loaded_key, false) == false
    assert :persistent_term.get(called_key, false) == false

    assert PostgresHarness.failure_message(%ArgumentError{message: "x"}) ==
             "PostgreSQL test database refused the first query: a reason of kind exception"
  end

  test "Wave 2: migration creates partial outbox, checkpoint, and lease indexes; retain paginates > 100 anchors",
       %{store: s, prefix: prefix} do
    schema_name = String.trim(prefix, "\"")

    indexes =
      SQL.query!(
        TestRepo,
        "SELECT indexname FROM pg_indexes WHERE schemaname = $1 ORDER BY indexname",
        [schema_name],
        log: false
      ).rows
      |> List.flatten()

    assert "elzoo_outbox_pending_idx" in indexes
    assert "elzoo_checkpoints_stream_version_seq_idx" in indexes
    assert "elzoo_log_records_lease_kind_idx" in indexes

    # Seed 105 damaged checkpoints at higher fold versions and 1 valid anchor at fold_version 1
    # so retain/5 must paginate past the first 100-row batch to find the valid anchor.
    r1 = row(1, <<1::128>>, "paginated-retain")
    r2 = row(2, <<1::128>>, "paginated-retain")
    assert {:committed, 2} = Postgres.append(s, "paginated-retain", 0, [r1, r2], [])
    valid = checkpoint_at([r1, r2], 2, 1, <<10::128>>)
    assert {:committed, 2} = Postgres.put_checkpoint(s, valid)

    damaged_base = %{valid | cursor: {2, true, [{2, :gap}]}}

    for v <- 2..106 do
      d = %{damaged_base | fold_version: v, nonce: <<v::128>>}
      d = %{d | digest: Codec.hash(Codec.checkpoint_bytes(d))}
      assert {:committed, 2} = Postgres.put_checkpoint(s, d)
    end

    assert {:committed, 2} = Postgres.retain(s, "paginated-retain", 0, 2, <<99::128>>)

    assert {:ok, [], %{revision: 2, low_water: 2}} =
             Postgres.pending_snapshot(s, "paginated-retain", 10)
  end

  test "Wave 5: Postgres.read_acks/2 fetches mixed outbox rows in one UNNEST query and enforces input and caller-transaction guards",
       %{store: s} do
    assert {:ok, %{}} = Store.read(s, :read_acks, [[]])

    stream = "batch-acks"
    r1 = row(1, <<71::128>>, stream)
    r2 = row(2, <<72::128>>, stream)

    item_for = fn r, payload ->
      item = %{
        stream: r.stream,
        sequence: r.sequence,
        position: 1,
        destination: "sink",
        payload: payload,
        nonce: r.nonce,
        state: :pending,
        ack_nonce: nil,
        ack_digest: nil,
        idempotency_key: Codec.item_key(r.stream, r.sequence, 1)
      }

      Map.put(item, :digest, Codec.hash(Codec.item_bytes(item)))
    end

    i1 = item_for.(r1, "p1")
    i2 = item_for.(r2, "p2")
    missing = Codec.item_key(stream, 99, 1)

    assert {:committed, 1} = Postgres.append(s, stream, 0, [r1], [i1])
    assert {:committed, 2} = Postgres.append(s, stream, 1, [r2], [i2])
    assert {:committed, 1} = Postgres.ack(s, i1.idempotency_key, <<81::128>>)

    # Verify a single SQL query executes for multiple distinct + duplicate keys.
    handler_id = {:read_acks_sql_count, make_ref()}
    parent = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:elzoo, :durable_log, :test_repo, :query],
        &__MODULE__.handle_unnest_telemetry/4,
        parent
      )

    try do
      assert {:ok, batch} =
               Store.read(s, :read_acks, [
                 [i1.idempotency_key, i2.idempotency_key, missing, i1.idempotency_key]
               ])

      assert map_size(batch) == 3
      assert %{state: :acked, nonce: <<71::128>>} = batch[i1.idempotency_key]
      assert %{state: :pending, nonce: <<72::128>>} = batch[i2.idempotency_key]
      assert batch[missing] == :absent

      assert_received {:unnest_query, _}
      refute_received {:unnest_query, _}

      # Malformed inputs and improper lists fail before touching SQL.
      assert {:error, :malformed} = Store.read(s, :read_acks, [["bad-key"]])
      assert {:error, :malformed} = Store.read(s, :read_acks, [[i1.idempotency_key | :improper]])
      assert {:error, :malformed} = Store.read(s, :read_acks, [:not_a_list])
      refute_received {:unnest_query, _}

      # ELZ-032: caller transaction refusal applies to read_acks/2 (empty and non-empty).
      assert {:ok, :checked} =
               TestRepo.transaction(fn ->
                 assert {:error, :caller_transaction} = Store.read(s, :read_acks, [[]])

                 assert {:error, :caller_transaction} =
                          Store.read(s, :read_acks, [[i1.idempotency_key]])

                 :checked
               end)

      refute_received {:unnest_query, _}
    after
      :telemetry.detach(handler_id)
    end
  end

  def handle_unnest_telemetry(_event, _measurements, meta, parent) do
    if is_binary(meta[:query]) and meta.query =~ "UNNEST" do
      send(parent, {:unnest_query, meta.query})
    end
  end

  test "Wave 1: retain/5 enforces max_retain_records/0 bound and invokes :before_write inside the transaction",
       %{prefix: prefix} do
    assert Postgres.max_retain_records() == 10_000
    s = Postgres.store(TestRepo, prefix: String.trim(prefix, "\""), fold: fold(), limits: @limits)

    # Ranges strictly above max_retain_records/0 are rejected statically before any SQL.
    assert {:rejected, :invalid_retention_range} =
             Postgres.retain(s, "cap-stream", 0, 10_001, <<91::128>>)

    # :before_write runs inside the Store write transaction (with in_transaction?/0 == true)
    # and receives transaction opts and the write receipt before SQL mutations commit.
    parent = self()
    {mod, opts} = s

    hooked =
      {mod,
       Map.put(opts, :before_write, fn tx_opts, request ->
         send(parent, {:before_write, tx_opts.repo.in_transaction?(), request.operation})
       end)}

    record = row(1, <<92::128>>, "hook-stream")
    assert {:committed, 1} = Postgres.append(hooked, "hook-stream", 0, [record], [])
    assert_received {:before_write, true, :append}
  end

  test "Wave 4: Postgres.ack_batch/2 rejects duplicate keys, respects caller_transaction, and never raises on unreachable Repo",
       %{prefix: prefix} do
    s = Postgres.store(TestRepo, prefix: String.trim(prefix, "\""), fold: fold(), limits: @limits)
    r1 = row(1, <<101::128>>, "ack-batch")
    r2 = row(2, <<102::128>>, "ack-batch")

    i1 = Outbox.new("ack-batch", 1, 1, "sink", "p1", r1.nonce)
    i2 = Outbox.new("ack-batch", 2, 1, "sink", "p2", r2.nonce)

    assert {:committed, 1} = Postgres.append(s, "ack-batch", 0, [r1], [i1])
    assert {:committed, 2} = Postgres.append(s, "ack-batch", 1, [r2], [i2])

    # Duplicate key in one batch is rejected without acknowledging it; distinct valid key commits.
    res =
      Outbox.ack_batch(s, [
        {i1.idempotency_key, <<1::128>>},
        {i1.idempotency_key, <<2::128>>},
        {i2.idempotency_key, <<3::128>>},
        {"not-a-valid-key", <<4::128>>}
      ])

    assert res[i1.idempotency_key] == {:rejected, :invalid_outbox_item}
    assert res[i2.idempotency_key] == {:committed, 2}
    assert res["not-a-valid-key"] == {:rejected, :invalid_outbox_item}

    # Inside caller transaction -> {:rejected, :caller_transaction} without mutating i1.
    {:ok, tx_res} =
      TestRepo.transaction(fn ->
        Outbox.ack_batch(s, [{i1.idempotency_key, <<5::128>>}])
      end)

    assert tx_res == %{i1.idempotency_key => {:rejected, :caller_transaction}}

    # Stopped Repo (where in_transaction?/0 would raise if unguarded) returns {:indeterminate, _}.
    stopped =
      Postgres.store(UnreachableRepo, prefix: "public", fold: fold(), limits: @limits, timeout: 150)

    stopped_res = Outbox.ack_batch(stopped, [{i1.idempotency_key, <<6::128>>}])
    assert {:indeterminate, _} = stopped_res[i1.idempotency_key]

    # Running but unreachable Repo also returns {:indeterminate, _} without raising.
    url = @url |> URI.parse() |> Map.put(:port, 1) |> URI.to_string()

    start_supervised!(
      {UnreachableRepo,
       url: url,
       pool_size: 1,
       connect_timeout: 100,
       timeout: 150,
       queue_target: 10,
       queue_interval: 50,
       backoff_min: 100,
       backoff_max: 100,
       log: false}
    )

    down_res = Outbox.ack_batch(stopped, [{i1.idempotency_key, <<7::128>>}])
    assert {:indeterminate, _} = down_res[i1.idempotency_key]
  end

  test "PostgresHarness aliases :pending and :latest_checkpoint faults to snapshot reads",
       %{prefix: prefix} do
    ctrl = start_supervised!(PostgresHarness)
    s = PostgresHarness.attach(TestRepo, String.trim(prefix, "\""), fold(), @limits, ctrl)

    PostgresHarness.hook(s, :inject, [:pending, :unavailable])
    assert {:error, :unavailable} = Outbox.pending(s, "alias-stream", 10)
    assert {:ok, []} = Outbox.pending(s, "alias-stream", 10)

    PostgresHarness.hook(s, :inject, [:latest_checkpoint, :unavailable])

    assert {:error, :unavailable} =
             Postgres.checkpoint_snapshot(s, "alias-stream", 1)

    assert {:ok, %{revision: 0, low_water: 0}, :none} =
             Postgres.checkpoint_snapshot(s, "alias-stream", 1)
  end

  defmodule HostileSearchPathRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  test "R9-1: put_checkpoint/2 returns malformed_reply on non-map inputs and read_acks/ack_batch qualify unnest and array types",
       %{store: {Postgres, opts} = s} do
    for bad <- [nil, :not_a_map, [], 42] do
      assert {:indeterminate, %{operation: :put_checkpoint, cause: :malformed_reply}} =
               Postgres.put_checkpoint(s, bad)
    end

    nonce = <<42::128>>
    i1 = Elzoo.Outbox.new("r9-unnest", 1, 1, "sink", "payload-1", nonce)

    assert {:committed, 1} =
             Postgres.append(s, "r9-unnest", 0, [row(1, nonce, "r9-unnest")], [i1])

    hostile = "r9_unnest_hostile_" <> Integer.to_string(System.unique_integer([:positive]))
    hostile_ident = Postgres.identifier(hostile)
    SQL.query!(TestRepo, "CREATE SCHEMA #{hostile_ident}", [])

    try do
      SQL.query!(
        TestRepo,
        "CREATE DOMAIN #{hostile_ident}.text AS pg_catalog.text CHECK (false)",
        []
      )

      SQL.query!(
        TestRepo,
        "CREATE DOMAIN #{hostile_ident}.bytea AS pg_catalog.bytea CHECK (false)",
        []
      )

      {:ok, hostile_repo_pid} =
        HostileSearchPathRepo.start_link(
          url: System.get_env("ELZOO_TEST_DATABASE_URL"),
          pool_size: 2,
          after_connect:
            {Postgrex, :query!, ["SET search_path TO #{hostile_ident}, pg_catalog, public", []]},
          log: false
        )

      try do
        assert [[sp]] = SQL.query!(HostileSearchPathRepo, "SHOW search_path", []).rows
        assert sp =~ hostile
        hs = {Postgres, %{opts | repo: HostileSearchPathRepo}}
        i1_key = i1.idempotency_key

        assert {:ok, %{^i1_key => %{state: :pending}}} =
                 Postgres.read_acks(hs, [i1_key])

        assert %{^i1_key => {:committed, 1}} =
                 Outbox.ack_batch(hs, [{i1_key, <<99::128>>}])
      after
        Supervisor.stop(hostile_repo_pid)
      end
    after
      SQL.query!(TestRepo, "DROP SCHEMA IF EXISTS #{hostile_ident} CASCADE", [])
    end
  end

  test "R11-12/R11-13: ack_batch/2 refuses improper lists and append/5 refuses duplicate outbox keys",
       %{store: store} do
    stream = "dup-outbox-" <> Integer.to_string(System.unique_integer([:positive]))
    nonce = :crypto.strong_rand_bytes(16)
    rec = row(1, nonce, stream)
    item = Elzoo.Outbox.new(stream, 1, 1, "sink", "payload-1", nonce)

    assert {:error, :malformed} =
             Postgres.ack_batch(store, [{item.idempotency_key, nonce} | :bad_tail])

    for non_list <- [nil, 123, :bad, %{}, "pairs"] do
      assert {:error, :malformed} = Postgres.ack_batch(store, non_list)
    end

    assert {:rejected, :invalid_outbox_item} =
             Postgres.append(store, stream, 0, [rec], [item, item])
  end

  test "R13-9.4: stopped Ecto.Repo in write/3 and run_ack_batch_tx/3 classifies as :unavailable while unrelated errors stay :exception",
       %{store: {Postgres, opts}} do
    defmodule UnstartedSqlRepo do
      use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    end

    defmodule MidStopSqlRepo do
      def in_transaction?, do: false
      def transaction(fun, tx_opts \\ []), do: UnstartedSqlRepo.transaction(fun, tx_opts)
    end

    defmodule FaultSqlRepo do
      def in_transaction?, do: false
      def transaction(_fun, _tx_opts \\ []), do: raise(ArgumentError, "unrelated sql fault")
    end

    nonce = :crypto.strong_rand_bytes(16)
    rec = row(1, nonce, "r13-sql")
    item = Elzoo.Outbox.new("r13-sql", 1, 1, "sink", "p", nonce)
    key = item.idempotency_key

    stopped_store = {Postgres, %{opts | repo: UnstartedSqlRepo}}
    mid_stop_store = {Postgres, %{opts | repo: MidStopSqlRepo}}
    fault_store = {Postgres, %{opts | repo: FaultSqlRepo}}

    assert {:indeterminate, %{cause: :unavailable}} =
             Postgres.append(stopped_store, "r13-sql", 0, [rec], [])

    assert {:indeterminate, %{cause: :unavailable}} =
             Postgres.append(mid_stop_store, "r13-sql", 0, [rec], [])

    assert %{^key => {:indeterminate, %{cause: :unavailable}}} =
             Postgres.ack_batch(mid_stop_store, [{key, nonce}])

    assert {:indeterminate, %{cause: :exception}} =
             Postgres.append(fault_store, "r13-sql", 0, [rec], [])

    assert %{^key => {:indeterminate, %{cause: :exception}}} =
             Postgres.ack_batch(fault_store, [{key, nonce}])
  end

  defp drain_store_reads(acc) do
    receive do
      {:store_read, operation} -> drain_store_reads([operation | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
