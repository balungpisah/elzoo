# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/lease_test_helper.exs", __DIR__)

Postgrex.Types.define(Elzoo.Lease.QuoteOnTypes, [], [])

defmodule Elzoo.Lease.QuoteOnRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

# ELZ-551: a Repo whose sessions start with a search_path that names a prefix ahead of pg_catalog.
defmodule Elzoo.Lease.PathRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.Lease.LS28Repo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

# Query-level fault fixture of LS29 (ELZ-428): a PostgreSQL adapter identical
# to Ecto.Adapters.Postgres whose connection module lets the calling process
# replace the rows of one successful query reply. Phase hooks can throw inside
# a transaction but cannot replace a query reply; the pinned table shape makes
# a malformed head or clock row unreachable through stored data, so only a
# reply-level seam exercises the malformed paths of the write transactions.
# The replacement lives in the process dictionary of the lease caller, which
# is the process that runs the transaction and its queries.
defmodule Elzoo.Lease.FaultQuery do
  @moduledoc false
  @key {__MODULE__, :faults}

  @doc "Replace the rows of the next `times` successful replies whose SQL contains `match`, after `skip` matching replies."
  def replace_rows(match, rows, times \\ 1, skip \\ 0) do
    fault = %{match: match, rows: rows, times: times, skip: skip}
    Process.put(@key, Process.get(@key, []) ++ [fault])
    :ok
  end

  @doc "Replace the whole result of the next successful reply whose SQL contains `match`, after `skip` matching replies."
  def replace_result(match, result, skip \\ 0) do
    fault = %{match: match, result: result, times: 1, skip: skip}
    Process.put(@key, Process.get(@key, []) ++ [fault])
    :ok
  end

  @doc false
  def take(sql) do
    faults = Process.get(@key, [])

    case Enum.find(faults, &String.contains?(sql, &1.match)) do
      nil ->
        :pass

      %{skip: skip} = fault when skip > 0 ->
        put(
          List.replace_at(faults, Enum.find_index(faults, &(&1 == fault)), %{fault | skip: skip - 1})
        )

        :pass

      fault ->
        index = Enum.find_index(faults, &(&1 == fault))

        if fault.times > 1,
          do: put(List.replace_at(faults, index, %{fault | times: fault.times - 1})),
          else: put(List.delete_at(faults, index))

        if Map.has_key?(fault, :result), do: {:result, fault.result}, else: {:rows, fault.rows}
    end
  end

  defp put([]), do: Process.delete(@key)
  defp put(faults), do: Process.put(@key, faults)
end

defmodule Elzoo.Lease.FaultAdapter.Connection do
  @moduledoc false
  @behaviour Ecto.Adapters.SQL.Connection

  alias Elzoo.Lease.FaultQuery

  @pg Ecto.Adapters.Postgres.Connection

  @impl true
  defdelegate child_spec(opts), to: @pg

  @impl true
  defdelegate prepare_execute(conn, name, sql, params, opts), to: @pg

  @impl true
  defdelegate execute(conn, cached, params, opts), to: @pg

  @impl true
  defdelegate query_many(conn, sql, params, opts), to: @pg

  @impl true
  defdelegate stream(conn, sql, params, opts), to: @pg

  @impl true
  defdelegate to_constraints(error, opts), to: @pg

  @impl true
  def all(query, as_prefix \\ []), do: @pg.all(query, as_prefix)

  @impl true
  def update_all(query, prefix \\ nil), do: @pg.update_all(query, prefix)

  @impl true
  defdelegate delete_all(query), to: @pg

  @impl true
  def insert(prefix, table, header, rows, on_conflict, returning, placeholders, opts \\ []),
    do: @pg.insert(prefix, table, header, rows, on_conflict, returning, placeholders, opts)

  @impl true
  defdelegate update(prefix, table, fields, filters, returning), to: @pg

  @impl true
  defdelegate delete(prefix, table, filters, returning), to: @pg

  @impl true
  defdelegate explain_query(conn, query, params, opts), to: @pg

  @impl true
  defdelegate execute_ddl(command), to: @pg

  @impl true
  defdelegate ddl_logs(result), to: @pg

  @impl true
  defdelegate table_exists_query(table), to: @pg

  @impl true
  def query(conn, sql, params, opts) do
    case @pg.query(conn, sql, params, opts) do
      {:ok, result} ->
        case FaultQuery.take(IO.iodata_to_binary(sql)) do
          :pass -> {:ok, result}
          {:rows, rows} -> {:ok, %{result | rows: rows}}
          {:result, replacement} -> {:ok, replacement}
        end

      other ->
        other
    end
  end
end

defmodule Elzoo.Lease.FaultAdapter do
  @moduledoc false
  use Ecto.Adapters.SQL, driver: :postgrex

  @impl true
  defdelegate supports_ddl_transaction?, to: Ecto.Adapters.Postgres

  @impl true
  defdelegate lock_for_migrations(meta, opts, fun), to: Ecto.Adapters.Postgres
end

defmodule Elzoo.Lease.FaultRepo do
  @moduledoc false
  use Ecto.Repo, otp_app: :elzoo, adapter: Elzoo.Lease.FaultAdapter
end

defmodule Elzoo.Lease.TestWrappedStore do
  @moduledoc false
  @behaviour Elzoo.DurableLog.Store

  def wrap(inner, sink) when is_pid(sink), do: {__MODULE__, %{inner: inner, sink: sink}}

  def unwrap({__MODULE__, %{inner: inner}}), do: inner

  def attribute_append!({__MODULE__, %{sink: sink}}, repo, stream, records) do
    send(sink, {:attributed, repo.in_transaction?(), stream, Enum.map(records, & &1.kind)})
    :ok
  end

  defp delegate({__MODULE__, %{inner: {mod, _} = inner}}, fun, args),
    do: apply(mod, fun, [inner | args])

  @impl true
  def capabilities(s), do: delegate(s, :capabilities, [])
  @impl true
  def head(s, stream), do: delegate(s, :head, [stream])
  @impl true
  def read(s, stream, from, limit), do: delegate(s, :read, [stream, from, limit])
  @impl true
  def read_at(s, stream, seq), do: delegate(s, :read_at, [stream, seq])
  @impl true
  def append(s, stream, exp, rows, items), do: delegate(s, :append, [stream, exp, rows, items])
  @impl true
  def retain(s, stream, exp, through, nonce),
    do: delegate(s, :retain, [stream, exp, through, nonce])

  @impl true
  def put_checkpoint(s, cp), do: delegate(s, :put_checkpoint, [cp])
  @impl true
  def latest_checkpoint(s, stream, v), do: delegate(s, :latest_checkpoint, [stream, v])
  @impl true
  def read_checkpoint(s, stream, seq, v), do: delegate(s, :read_checkpoint, [stream, seq, v])
  @impl true
  def pending(s, stream, limit), do: delegate(s, :pending, [stream, limit])
  @impl true
  def read_ack(s, id), do: delegate(s, :read_ack, [id])
  @impl true
  def ack(s, id, nonce), do: delegate(s, :ack, [id, nonce])
  @impl true
  def read_maintenance(s, stream, op), do: delegate(s, :read_maintenance, [stream, op])
  @impl true
  def repair_torn_tail(s, stream, exp, nonce, digest),
    do: delegate(s, :repair_torn_tail, [stream, exp, nonce, digest])
end

defmodule Elzoo.LeasePostgresTest do
  @moduledoc """
  `state/lease` on a disposable PostgreSQL database with the store clock sampled
  under the head row lock. Scenario IDs follow the ELZ-028 work record. The
  database is verified before any schema or data effect (R6). Finite scenarios
  on one local PostgreSQL; locking, clock and transaction semantics are upstream.
  """
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Conformance, Memory, Postgres, PostgresHarness}
  alias Elzoo.Lease
  alias Elzoo.Lease.{FaultQuery, FaultRepo, LS28Repo, Record, TestHelper, TestRepo}

  @minute 60_000
  @hour_us 3_600_000_000

  alias Elzoo.Lease.HistoryCheck
  @pg_keys ["lease/a", "lease/b"]
  @pg_owners ["first", "second"]
  @pg_base [:claim_a, :claim_b, :release_a, :release_b]
  @pg_races [:commit_a, :commit_b, :rollback_a, :rollback_b]
  @pg_sweeps [:sweep_ab, :sweep_ba]

  @tag :lease_sql_history
  @tag timeout: 120_000
  test "ELZ-612 database leases publish one authority at each revision", ctx do
    opts = [
      base: @pg_base,
      core: [],
      directed: Enum.map(@pg_races ++ @pg_sweeps, &[&1]),
      random: @pg_base,
      normal: {0, 4},
      soak: {8, 6},
      path: "pieces/state/lease/test/elzoo/lease_postgres_test.exs"
    ]

    supervisor = start_supervised!(Task.Supervisor)

    HistoryCheck.run(:sql, supervisor, opts, fn trace ->
      prefix = Postgres.identifier(ctx.prefix)

      names =
        Enum.map_join(
          ~w(elzoo_log_heads elzoo_log_records elzoo_outbox elzoo_checkpoints),
          ",",
          fn table ->
            prefix <> "." <> Postgres.identifier(table)
          end
        )

      SQL.query!(TestRepo, "TRUNCATE " <> names, [], log: false)
      empty = Map.new(@pg_keys, &{&1, []})
      see_sql_leases(ctx, empty)

      Enum.reduce(trace, empty, fn event, m ->
        next =
          cond do
            event in @pg_base -> sql_lease_step(ctx, m, event)
            m != empty -> m
            event in @pg_races -> sql_lease_race(ctx, m, event)
            event in @pg_sweeps -> sql_lease_sweep(ctx, m, event)
          end

        see_sql_leases(ctx, next)
        next
      end)
    end)
  end

  defp pg_holder(rows) do
    case List.last(rows) do
      %{kind: kind, owner: owner} when kind in ["lease_claimed", "lease_seized", "lease_renewed"] ->
        owner

      _ ->
        nil
    end
  end

  # The Store samples its own clock under lock. The expected history records
  # a permitted time interval, then checks each stored stamp and expiry.
  defp pg_record(kind, owner, lo, hi, extras \\ %{}),
    do: Map.merge(%{kind: kind, owner: owner, lo: lo, hi: hi}, extras)

  defp pg_authority(m, key, owner, action, reply, lo, hi) do
    rows = m[key]
    rev = length(rows)
    holder = pg_holder(rows)

    case {action, holder} do
      {:claim, h} when h == nil or h == owner ->
        case reply do
          {:held, %{owner: ^owner, live: %{key: ^key, revision: n, at: at, until: until}}} ->
            HistoryCheck.expect(
              :sql_claim,
              {rev + 1, true, at + @minute * 1000},
              {n, at in lo..hi, until}
            )

            Map.put(m, key, rows ++ [pg_record("lease_claimed", owner, at, at)])

          _ ->
            HistoryCheck.expect(:sql_claim, :held, reply)
        end

      {:release, ^owner} ->
        HistoryCheck.expect(:sql_release, {:free, %{as_of: rev + 1, revision: rev + 1}}, reply)

        Map.put(
          m,
          key,
          rows ++ [pg_record("lease_released", owner, lo, hi, %{by: owner, reason: "released"})]
        )

      {:release, nil} ->
        HistoryCheck.expect(:sql_free_release, {:free, %{as_of: rev, revision: rev}}, reply)
        m

      _ ->
        reason = if action == :claim, do: :active, else: :not_holder

        HistoryCheck.expect(
          :sql_refusal,
          {:lease_refused, %{holder: holder, status: :active, revision: rev, reason: reason}},
          reply
        )

        m
    end
  end

  defp sql_lease_step(ctx, m, event) do
    key = hd(@pg_keys)
    owner = if event in [:claim_a, :release_a], do: hd(@pg_owners), else: List.last(@pg_owners)
    action = if event in [:claim_a, :claim_b], do: :claim, else: :release
    lo = TestHelper.pg_now(TestRepo)

    reply =
      if action == :claim,
        do: Lease.claim(ctx.lease, key, owner, @minute),
        else: Lease.release(ctx.lease, key, owner)

    pg_authority(m, key, owner, action, reply, lo, TestHelper.pg_now(TestRepo))
  end

  defp check_sql_rows(ctx, key, expected) do
    rows = TestHelper.rows(ctx.store, key)
    HistoryCheck.expect(:sql_row_count, length(expected), length(rows))

    for {{r, e}, index} <- Enum.with_index(Enum.zip(rows, expected), 1) do
      data = Jason.decode!(r.payload)
      at = data["at"]

      fields =
        if e.kind == "lease_released" do
          %{"v" => 1, "owner" => e.owner, "at" => at, "by" => e.by, "reason" => e.reason}
        else
          %{
            "v" => 1,
            "owner" => e.owner,
            "at" => at,
            "ttl_ms" => @minute,
            "until" => at + @minute * 1000
          }
        end

      HistoryCheck.expect(
        :sql_contents,
        {key, index, 1, e.kind, true, fields},
        {r.stream, r.sequence, r.schema_version, r.kind, at in e.lo..e.hi, data}
      )
    end

    rows
  end

  defp see_sql_leases(ctx, m) do
    for key <- @pg_keys do
      expected = m[key]
      rows = check_sql_rows(ctx, key, expected)
      rev = length(expected)
      before_sample = TestHelper.pg_now(TestRepo)
      {:ok, s} = Lease.status(ctx.lease, key)
      after_sample = TestHelper.pg_now(TestRepo)
      HistoryCheck.expect(:sql_clock_sample, true, s.now in before_sample..after_sample)
      owner = pg_holder(expected)

      holder =
        if owner do
          data = Jason.decode!(List.last(rows).payload)
          %{owner: owner, at: data["at"], until: data["until"]}
        end

      status =
        cond do
          holder == nil -> :free
          s.now < holder.at -> :ambiguous
          s.now >= holder.until -> :stale
          true -> :active
        end

      HistoryCheck.expect(
        :sql_view,
        {rev, rev, 0, status, holder},
        {s.revision, s.as_of, s.low_water, s.status, s.holder}
      )

      for caller <- @pg_owners do
        wanted =
          cond do
            status == :free ->
              {:free, %{revision: rev, as_of: rev}}

            status == :active and caller == owner ->
              {:held,
               %{owner: owner, live: %{key: key, revision: rev, at: holder.at, until: holder.until}}}

            true ->
              {:lease_refused, %{reason: status, status: status, holder: owner, revision: rev}}
          end

        HistoryCheck.expect(:sql_read_holder, wanted, Lease.hold(ctx.lease, key, caller))
      end

      HistoryCheck.expect(
        :sql_retention,
        {:ok, %{as_of: rev, through: max(0, rev - 1)}},
        Lease.retention_bound(ctx.lease, key)
      )
    end
  end

  defp sql_lease_race(ctx, m, event) do
    [first, second] =
      if event in [:commit_a, :rollback_a], do: @pg_owners, else: Enum.reverse(@pg_owners)

    key = hd(@pg_keys)
    driver = self()
    ref = make_ref()

    first_hook = fn
      :after_write, %{repo: repo} ->
        [[backend]] = SQL.query!(repo, "SELECT pg_backend_pid()", [], log: false).rows
        send(driver, {ref, :staged, self(), backend})

        receive do
          {^ref, :commit} -> :ok
          {^ref, :rollback} -> raise "fixture rollback"
        after
          5_000 -> raise "holder timed out"
        end

      _, _ ->
        :ok
    end

    second_hook = fn
      :before_lock, %{repo: repo} ->
        [[backend]] = SQL.query!(repo, "SELECT pg_backend_pid()", [], log: false).rows
        send(driver, {ref, :contender, self(), backend})

      _, _ ->
        :ok
    end

    {:ok, left} = TestHelper.pg_lease(ctx.store, hook: first_hook)
    {:ok, right} = TestHelper.pg_lease(ctx.store, hook: second_hook)
    lo = TestHelper.pg_now(TestRepo)
    a = Task.async(fn -> Lease.claim(left, key, first, @minute) end)
    {holder, backend} = lease_barrier(ref, :staged)
    b = Task.async(fn -> Lease.claim(right, key, second, @minute) end)

    try do
      {_, contender} = lease_barrier(ref, :contender)

      wait_until(
        fn ->
          SQL.query!(
            TestRepo,
            "SELECT $1::int = ANY(pg_blocking_pids($2::int))",
            [backend, contender],
            log: false
          ).rows == [[true]]
        end,
        3_000
      )

      see_sql_leases(ctx, m)
      commit = event in [:commit_a, :commit_b]
      send(holder, {ref, if(commit, do: :commit, else: :rollback)})
      ar = Task.await(a)
      br = Task.await(b)
      hi = TestHelper.pg_now(TestRepo)

      model =
        if commit do
          pg_authority(m, key, first, :claim, ar, lo, hi)
        else
          case ar do
            {:indeterminate, %{cause: :unavailable, target: 1, expected: 0, stream: ^key}} -> :ok
            other -> HistoryCheck.expect(:rollback_receipt, :unknown, other)
          end

          m
        end

      pg_authority(model, key, second, :claim, br, lo, hi)
    after
      send(holder, {ref, :rollback})
      Task.shutdown(a, :brutal_kill)
      Task.shutdown(b, :brutal_kill)
    end
  end

  defp lease_barrier(ref, phase) do
    receive do
      {^ref, ^phase, pid, backend} -> {pid, backend}
    after
      3_000 -> HistoryCheck.expect({:sql_barrier, phase}, :entered, :timeout)
    end
  end

  defp sql_lease_sweep(ctx, _m, event) do
    [locked, open] = if event == :sweep_ab, do: @pg_keys, else: Enum.reverse(@pg_keys)
    [prior, owner] = @pg_owners
    past = TestHelper.pg_now(TestRepo) - @hour_us

    expected =
      Map.new(@pg_keys, fn key ->
        TestHelper.forge!(ctx.store, key, 0, [
          {"lease_claimed", TestHelper.holder_payload(prior, past, @minute)}
        ])

        {key, [pg_record("lease_claimed", prior, past, past)]}
      end)

    see_sql_leases(ctx, expected)
    lock = hold_lock(ctx.prefix, locked)
    lo = TestHelper.pg_now(TestRepo)

    try do
      {:claimed, r} =
        Lease.claim_expired(ctx.lease, owner, @minute, 3, [locked, open, "lease/absent"])

      hi = TestHelper.pg_now(TestRepo)
      HistoryCheck.expect(:sql_skip_locked, [locked], r.skipped_locked)

      HistoryCheck.expect(
        :sql_sweep_refused,
        %{"lease/absent" => %{reason: :free, holder: nil, status: :free, revision: 0}},
        r.refused
      )

      case r.held do
        [%{owner: ^owner, live: %{key: ^open, revision: 3, at: at, until: until}}] ->
          HistoryCheck.expect(:sql_sweep_sample, {true, at + @minute * 1000}, {at in lo..hi, until})

          additions = [
            pg_record("lease_released", prior, at, at, %{by: owner, reason: "stale"}),
            pg_record("lease_claimed", owner, at, at)
          ]

          result = Map.update!(expected, open, &(&1 ++ additions))
          see_sql_leases(ctx, result)
          prefix = Postgres.identifier(ctx.prefix)

          HistoryCheck.expect(
            :sql_absent_head,
            [],
            SQL.query!(
              TestRepo,
              "SELECT revision FROM #{prefix}.elzoo_log_heads WHERE stream=$1",
              ["lease/absent"],
              log: false
            ).rows
          )

          result

        other ->
          HistoryCheck.expect(:sql_sweep_grant, {open, 3}, other)
      end
    after
      release_lock(lock)
    end
  end

  setup_all do
    {:ok, repo} = TestRepo.start_link(url: TestHelper.url!(), pool_size: 2, log: false)

    try do
      :ok = TestHelper.database_guard!(TestRepo)

      observations =
        for name <- ["server_version", "fsync", "synchronous_commit"] do
          [[value]] = SQL.query!(TestRepo, "SHOW #{name}", [], log: false).rows
          "#{name}=#{value}"
        end

      [[db]] = SQL.query!(TestRepo, "SELECT current_database()", [], log: false).rows
      offset = TestHelper.pg_now(TestRepo) - System.os_time(:microsecond)

      IO.puts(
        "PostgreSQL monitored (state/lease): #{Enum.join(observations, " ")} database=#{db} store_clock_minus_node_clock_us=#{offset}"
      )
    after
      Supervisor.stop(repo)
    end

    {:ok, fault_repo} = FaultRepo.start_link(url: TestHelper.url!(), pool_size: 2, log: false)
    Process.unlink(fault_repo)

    on_exit(fn ->
      if pid = Process.whereis(FaultRepo), do: Supervisor.stop(pid)
    end)

    :ok
  end

  setup do
    Process.flag(:trap_exit, true)
    {:ok, repo} = TestRepo.start_link(url: TestHelper.url!(), pool_size: 20, log: false)
    Process.unlink(repo)
    :ok = TestHelper.database_guard!(TestRepo)
    prefix = TestHelper.schema!(TestRepo)
    store = TestHelper.pg_store(TestRepo, prefix)
    {:ok, lease} = TestHelper.pg_lease(store)

    on_exit(fn ->
      try do
        TestHelper.drop!(TestRepo, prefix)
      after
        if pid = Process.whereis(TestRepo), do: Supervisor.stop(pid)
      end
    end)

    %{store: store, lease: lease, prefix: prefix}
  end

  # A separate transaction that holds the head row lock of `key` until released.
  defp hold_lock(prefix, key, fun \\ fn -> :ok end) do
    test = self()

    task =
      Task.async(fn ->
        TestRepo.transaction(
          fn ->
            SQL.query!(
              TestRepo,
              "SELECT revision FROM #{Postgres.identifier(prefix)}.elzoo_log_heads WHERE stream = $1 FOR UPDATE",
              [key],
              log: false
            )

            send(test, {:locked, self()})

            receive do
              :release -> fun.()
            after
              20_000 -> :timeout
            end
          end,
          timeout: 30_000
        )
      end)

    receive do
      {:locked, pid} -> {task, pid}
    after
      5_000 -> raise "lock not acquired"
    end
  end

  defp release_lock({task, pid}) do
    send(pid, :release)
    Task.await(task, 30_000)
  end

  defp wait_until(fun, deadline_ms) do
    started = System.monotonic_time(:millisecond)

    Stream.repeatedly(fn -> fun.() end)
    |> Enum.find(fn ok -> ok or System.monotonic_time(:millisecond) - started > deadline_ms end)
    |> Kernel.||(raise("condition not reached within #{deadline_ms} ms"))
  end

  defp contender_waits_on_lock?(pid) do
    [[waiting]] =
      SQL.query!(
        TestRepo,
        "SELECT COALESCE(wait_event_type = 'Lock', FALSE) FROM pg_stat_activity WHERE pid = $1",
        [pid],
        log: false
      ).rows

    waiting
  end

  defp forge_rows(prefix, key, expected, specs) do
    {:ok, rows, request} =
      Record.records(
        key,
        expected,
        Enum.map(specs, fn {k, p} -> {k, 1, p} end),
        TestHelper.fold(),
        TestHelper.limits()
      )

    for r <- rows do
      SQL.query!(
        TestRepo,
        "INSERT INTO #{Postgres.identifier(prefix)}.elzoo_log_records (stream, sequence, kind, schema_version, payload, nonce, digest) VALUES ($1,$2,$3,$4,$5,$6,$7)",
        [r.stream, r.sequence, r.kind, r.schema_version, r.payload, r.nonce, r.digest],
        log: false
      )
    end

    SQL.query!(
      TestRepo,
      "INSERT INTO #{Postgres.identifier(prefix)}.elzoo_log_heads (stream, revision) VALUES ($1, $2) ON CONFLICT (stream) DO UPDATE SET revision = $2",
      [key, request.target],
      log: false
    )

    request
  end

  test "ELZ-095 active checked-out backend reports no lock wait as false" do
    TestRepo.checkout(fn ->
      [[pid]] = SQL.query!(TestRepo, "SELECT pg_backend_pid()", [], log: false).rows

      assert [[nil]] =
               SQL.query!(
                 TestRepo,
                 "SELECT wait_event_type FROM pg_stat_activity WHERE pid = $1",
                 [pid],
                 log: false
               ).rows

      assert contender_waits_on_lock?(pid) === false
    end)
  end

  test "LS1/LS5 claim, hold, status by the store clock; a lease stamped in the past is stale", %{
    lease: lease,
    store: store
  } do
    before = TestHelper.pg_now(TestRepo)
    assert {:held, held} = Lease.claim(lease, "k", "alice", @minute)
    assert held.live.at >= before and held.live.at <= TestHelper.pg_now(TestRepo)
    assert {:held, ^held} = Lease.hold(lease, "k", "alice")
    assert {:ok, %{status: :active, holder: %{owner: "alice"}, as_of: 1}} = Lease.status(lease, "k")

    # expiry is judged by the server clock: a forged lease stamped two hours ago with a one-minute ttl is stale
    TestHelper.forge!(store, "old", 0, [
      {"lease_claimed",
       TestHelper.holder_payload("bob", TestHelper.pg_now(TestRepo) - 2 * @hour_us, @minute)}
    ])

    assert {:ok, %{status: :stale, holder: %{owner: "bob"}}} = Lease.status(lease, "old")
    assert {:held, %{live: %{revision: 3}}} = Lease.claim(lease, "old", "carol", @minute)
    [_, released, _] = TestHelper.rows(store, "old")

    assert %{"owner" => "bob", "by" => "carol", "reason" => "stale"} =
             Jason.decode!(released.payload)
  end

  test "LS4 the expired holder's old fence is refused by revision after a replacement; control without takeover",
       %{lease: lease, store: store} do
    now = TestHelper.pg_now(TestRepo)

    {_, _} =
      TestHelper.forge!(store, "k", 0, [
        {"lease_claimed", TestHelper.holder_payload("alice", now - @hour_us, @minute)}
      ])

    a = %{
      owner: "alice",
      live: %{key: "k", revision: 1, at: now - @hour_us, until: now - @hour_us + @minute * 1000}
    }

    assert {:held, b} = Lease.claim(lease, "k", "bob", @minute)
    assert {:fenced, %{expected: 1, observed: 3}} = Lease.write(lease, a, [{"added", 1, "x"}])
    assert {:held, %{live: %{revision: 4}}} = Lease.write(lease, b, [{"added", 1, "x"}])

    TestHelper.forge!(store, "lonely", 0, [
      {"lease_claimed", TestHelper.holder_payload("carol", now - @hour_us, @minute)}
    ])

    c = %{owner: "carol", live: %{key: "lonely", revision: 1, at: now - @hour_us, until: 0}}
    assert {:ok, %{status: :stale}} = Lease.status(lease, "lonely")
    assert {:held, _} = Lease.write(lease, c, [{"added", 1, "late"}])
  end

  test "LS6 concurrent claims from separate connections: exactly one holder", %{lease: lease} do
    results =
      1..8
      |> Task.async_stream(fn i -> Lease.claim(lease, "k", "w#{i}", @minute) end,
        max_concurrency: 8,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &match?({:held, _}, &1)) == 1
    assert Enum.count(results, &match?({:lease_refused, %{reason: :active}}, &1)) == 7
    assert {:ok, %{revision: 1}} = Lease.status(lease, "k")
  end

  test "LS7 claim_expired as one transaction: skipped_locked, free-running sweeps, limit, return barrier, no head insert",
       %{lease: lease, store: store, prefix: prefix} do
    past = TestHelper.pg_now(TestRepo) - @hour_us

    for k <- ~w(s1 s2 s3 s4),
        do:
          TestHelper.forge!(store, k, 0, [
            {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
          ])

    {:held, _} = Lease.claim(lease, "active", "old", @minute)
    # LS7a: a locked candidate is skipped, never waited for
    lock = hold_lock(prefix, "s1")
    assert {:claimed, r} = Lease.claim_expired(lease, "sweeper", @minute, 10, ~w(s1 s2 free active))
    release_lock(lock)
    assert r.skipped_locked == ["s1"] and Enum.map(r.held, & &1.live.key) == ["s2"]
    assert %{reason: :free} = r.refused["free"]
    assert %{reason: :active} = r.refused["active"]
    assert [] = TestHelper.rows(store, "free")
    # LS7b: four free-running sweeps over shared candidates: no key granted to two live owners
    results =
      1..4
      |> Task.async_stream(
        fn i -> Lease.claim_expired(lease, "sw#{i}", @minute, 10, ~w(s1 s3 s4 active)) end,
        max_concurrency: 4,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    held = results |> Enum.flat_map(fn {:claimed, r} -> r.held end) |> Enum.map(& &1.live.key)
    assert Enum.sort(held) == ~w(s1 s3 s4)

    for {:claimed, r} <- results,
        do: refute(Map.has_key?(r.held |> Map.new(&{&1.live.key, 1}), "active"))

    # LS7c: limit stops the sweep; the rest is reported skipped
    for k <- ~w(l1 l2 l3),
        do:
          TestHelper.forge!(store, k, 0, [
            {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
          ])

    assert {:claimed, %{held: [_], skipped: ~w(l2 l3)}} =
             Lease.claim_expired(lease, "sweeper", @minute, 1, ~w(l1 l2 l3))

    # LS7d: overlapping invocations with a return barrier: A pending at :before_return while B sweeps the expired key
    test = self()

    {:ok, lease_a} =
      TestHelper.pg_lease(store,
        hook: fn
          :before_return, _ ->
            send(test, :a_pending)
            receive do: (:go -> :ok)

          _, _ ->
            :ok
        end
      )

    TestHelper.forge!(store, "ov", 0, [
      {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
    ])

    a = Task.async(fn -> Lease.claim_expired(lease_a, "A", 1, 1, ~w(ov)) end)
    receive do: (:a_pending -> :ok)
    wait_until(fn -> match?({:ok, %{status: :stale}}, Lease.status(lease, "ov")) end, 5_000)
    assert {:claimed, %{held: [b]}} = Lease.claim_expired(lease, "B", @minute, 1, ~w(ov))
    send(a.pid, :go)
    assert {:claimed, %{held: [a_held]}} = Task.await(a, 10_000)
    assert a_held.live.key == "ov" and b.live.key == "ov" and a_held.live.revision < b.live.revision
  end

  test "LS8/LS8b/LS8c renewal across a handoff and across expiry, sampled under the lock", %{
    lease: lease,
    store: store,
    prefix: prefix
  } do
    # LS8: A's renewal waits on the lock while the lock holder records B's takeover of A's expired lease
    past = TestHelper.pg_now(TestRepo) - @hour_us

    TestHelper.forge!(store, "k", 0, [
      {"lease_claimed", TestHelper.holder_payload("alice", past, @minute)}
    ])

    now = TestHelper.pg_now(TestRepo)

    lock =
      hold_lock(prefix, "k", fn ->
        forge_rows(prefix, "k", 1, [
          {"lease_released", TestHelper.release_payload("alice", "bob", now, :stale)},
          {"lease_claimed", TestHelper.holder_payload("bob", now, @minute)}
        ])
      end)

    renew = Task.async(fn -> Lease.renew(lease, "alice", ["k"], @minute) end)
    Process.sleep(200)
    refute Task.yield(renew, 0)
    release_lock(lock)

    assert {:renewed, %{refused: %{"k" => %{reason: :not_holder, holder: "bob"}}}} =
             Task.await(renew, 10_000)

    assert length(TestHelper.rows(store, "k")) == 3

    # LS8b: the lease expires while the renewal waits on the lock; sampled after expiry -> refused, nothing written
    {:held, _} = Lease.claim(lease, "b", "alice", 300)
    lock = hold_lock(prefix, "b")
    renew_b = Task.async(fn -> Lease.renew(lease, "alice", ["b"], @minute) end)
    wait_until(fn -> match?({:ok, %{status: :stale}}, Lease.status(lease, "b")) end, 5_000)
    release_lock(lock)
    assert {:renewed, %{refused: %{"b" => %{reason: :stale}}}} = Task.await(renew_b, 10_000)
    assert length(TestHelper.rows(store, "b")) == 1

    # LS8c: sampled live, the store clock passes expiry after the sample, the commit is accepted with the earlier sample
    test = self()

    {:ok, lease_c} =
      TestHelper.pg_lease(store,
        hook: fn
          :after_clock, %{key: "c"} ->
            send(test, :sampled)
            receive do: (:go -> :ok)

          _, _ ->
            :ok
        end
      )

    {:held, c} = Lease.claim(lease, "c", "alice", 2_000)
    renew_c = Task.async(fn -> Lease.renew(lease_c, "alice", ["c"], 60 * @minute) end)
    receive do: (:sampled -> :ok)
    wait_until(fn -> TestHelper.pg_now(TestRepo) >= c.live.until end, 10_000)
    send(renew_c.pid, :go)

    assert {:renewed, %{held: %{"c" => %{live: %{at: at, until: until}}}}} =
             Task.await(renew_c, 15_000)

    assert at < c.live.until and until == at + 60 * @minute * 1000
    assert {:ok, %{status: :active}} = Lease.status(lease, "c")
  end

  test "LS9/LS10/LS18/LS25 future stamp, unreadable record, regression on a free key, the 100 -> 90 -> 95 terminal sequence",
       %{lease: lease, store: store, prefix: prefix} do
    future = TestHelper.pg_now(TestRepo) + @hour_us
    # LS9
    TestHelper.forge!(store, "f", 0, [
      {"lease_claimed", TestHelper.holder_payload("alice", future, @minute)}
    ])

    assert {:ok, %{status: :ambiguous, reason: :future_stamp, holder: %{owner: "alice"}}} =
             Lease.status(lease, "f")

    assert {:lease_refused, %{reason: :ambiguous}} = Lease.claim(lease, "f", "bob", @minute)
    assert {:lease_refused, %{reason: :ambiguous}} = Lease.release(lease, "f", "alice")
    assert {:held, _} = Lease.seize(lease, "f", "op", @minute, :clock_regression)
    assert {:ok, %{status: :active, holder: %{owner: "op"}}} = Lease.status(lease, "f")
    # LS10: garbage payload and a digest mismatch
    TestHelper.forge!(store, "u", 0, [{"lease_claimed", "{garbage"}])
    assert {:ok, %{status: :ambiguous, reason: :unreadable, holder: nil}} = Lease.status(lease, "u")
    {:held, _} = Lease.claim(lease, "d", "alice", @minute)

    SQL.query!(
      TestRepo,
      "UPDATE #{Postgres.identifier(prefix)}.elzoo_log_records SET payload = $2 WHERE stream = $1",
      ["d", TestHelper.holder_payload("mallory", 1, 1)],
      log: false
    )

    assert {:ok, %{status: :ambiguous, reason: :unreadable}} = Lease.status(lease, "d")
    assert {:lease_refused, %{reason: :unreadable}} = Lease.claim(lease, "d", "bob", @minute)
    assert {:held, _} = Lease.seize(lease, "d", "op", @minute, :corrupt_record)

    # LS18: a release stamped in the future makes the free key regressed for every ordinary operation
    TestHelper.forge!(store, "r", 0, [
      {"lease_released", TestHelper.release_payload("x", "x", future, :released)}
    ])

    assert {:ok, %{status: :free}} = Lease.status(lease, "r")
    assert {:lease_refused, %{reason: :regression}} = Lease.claim(lease, "r", "bob", @minute)

    assert {:claimed, %{refused: %{"r" => %{reason: :regression}}}} =
             Lease.claim_expired(lease, "bob", @minute, 1, ["r"])

    assert {:held, _} = Lease.seize(lease, "r", "op", @minute, :clock_regression)

    # LS25: latest holder stamp ahead of the clock (100); samples now (90) and later (95) stay earlier than it
    TestHelper.forge!(store, "t", 0, [
      {"lease_claimed", TestHelper.holder_payload("alice", future, @minute)}
    ])

    h = %{
      owner: "alice",
      live: %{key: "t", revision: 1, at: future, until: future + @minute * 1000}
    }

    assert {:lease_refused, %{reason: :regression}} = Lease.complete(lease, h, [{"done", 1, "r"}])
    assert length(TestHelper.rows(store, "t")) == 1

    assert {:ok, %{status: :ambiguous, reason: :future_stamp, holder: %{owner: "alice"}}} =
             Lease.status(lease, "t")

    assert {:lease_refused, %{reason: :regression}} = Lease.complete(lease, h, [{"done", 1, "r"}])

    assert {:renewed, %{refused: %{"t" => %{reason: :ambiguous}}}} =
             Lease.renew(lease, "alice", ["t"], @minute)

    assert {:held, s} = Lease.seize(lease, "t", "op", @minute, :clock_regression)

    assert %{"reason" => "clock_regression", "owner" => "alice", "by" => "op"} =
             Jason.decode!(Enum.at(TestHelper.rows(store, "t"), 1).payload)

    assert {:fenced, %{expected: 1, observed: 3}} = Lease.complete(lease, h, [{"done", 1, "r"}])
    assert {:completed, %{revision: 5}} = Lease.complete(lease, s, [{"done", 1, "r"}])
    assert {:ok, %{status: :free}} = Lease.status(lease, "t")
  end

  test "LS11 unknown outcomes: a committed write with a lost reply confirms; a failure before commit leaves nothing",
       %{store: store} do
    test = self()

    {:ok, lease} =
      TestHelper.pg_lease(store,
        hook: fn phase, %{key: key} ->
          case {phase, Process.get({:fail, key})} do
            {^phase, ^phase} ->
              Process.delete({:fail, key})
              send(test, {:failed, phase})
              raise DBConnection.ConnectionError, "injected failure"

            _ ->
              :ok
          end
        end
      )

    Process.put({:fail, "k"}, :after_commit)
    assert {:indeterminate, info} = Lease.claim(lease, "k", "alice", @minute)
    assert {:committed, 1} = Lease.confirm(lease, info)
    assert {:held, _} = Lease.hold(lease, "k", "alice")
    Process.put({:fail, "s"}, :after_write)
    assert {:indeterminate, info2} = Lease.claim(lease, "s", "alice", @minute)
    assert {:unknown, :unfenced} = Lease.confirm(lease, info2)
    assert [] = TestHelper.rows(store, "s")
    {:held, _} = Lease.claim(lease, "s", "bob", @minute)
    assert :superseded = Lease.confirm(lease, info2)

    # LS11c the terminal batch is atomic: a failure after the writes but before commit leaves neither record
    {:held, h} = Lease.claim(lease, "t", "alice", @minute)
    Process.put({:fail, "t"}, :after_write)
    assert {:indeterminate, _} = Lease.complete(lease, h, [{"done", 1, "r"}])
    assert length(TestHelper.rows(store, "t")) == 1
    assert {:completed, %{revision: 3}} = Lease.complete(lease, h, [{"done", 1, "r"}])
    assert [_, %{kind: "done"}, %{kind: "lease_released"}] = TestHelper.rows(store, "t")
  end

  test "LS12/LS13/LS14 caller transaction, unreachable repo stays unavailable, construction pairing",
       %{
         lease: lease,
         store: store
       } do
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)

    TestRepo.transaction(fn ->
      assert {:error, :caller_transaction} = Lease.claim(lease, "k2", "alice", @minute)
      assert {:error, :caller_transaction} = Lease.status(lease, "k")

      assert {:error, :caller_transaction} =
               Lease.renew(lease, "alice", ["k"], @minute)
               |> elem(1)
               |> Map.fetch!(:errors)
               |> Map.fetch!("k")

      assert {:error, :caller_transaction} = Lease.claim_expired(lease, "alice", @minute, 1, ["k"])
      assert {:error, :caller_transaction} = Lease.complete(lease, h, [{"done", 1, "r"}])
      assert {:error, :caller_transaction} = Lease.write(lease, h, [{"added", 1, "x"}])

      assert {:error, :caller_transaction} =
               Lease.confirm(lease, %{stream: "k", expected: 0, nonce: <<0::128>>, records: []})

      assert {:error, :caller_transaction} = TestHelper.pg_lease(store)
    end)

    assert [] = TestHelper.rows(store, "k2")
    {:ok, manual} = Elzoo.Lease.Clock.manual(0)

    assert {:error, {:invalid, :clock}} =
             Lease.new(
               store: store,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: {:manual, manual}
             )

    Supervisor.stop(Process.whereis(TestRepo))
    assert {:error, :unavailable} = Lease.claim(lease, "k3", "alice", @minute)
    assert {:error, :unavailable} = Lease.claim_expired(lease, "alice", @minute, 1, ["k3"])
    assert {:error, :unavailable} = Lease.status(lease, "k")
    assert {:error, :unavailable} = Lease.write(lease, h, [{"added", 1, "x"}])

    assert {:error, :unavailable} =
             Lease.confirm(lease, %{stream: "k", expected: 0, nonce: <<0::128>>, records: []})

    {:ok, repo} = TestRepo.start_link(url: TestHelper.url!(), pool_size: 20, log: false)
    Process.unlink(repo)
  end

  test "LS15/LS16/LS17 retention: pruned latest record fails closed, concurrent retention is serialized by the head lock",
       %{lease: lease, store: store, prefix: prefix} do
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    {:held, _} = Lease.write(lease, h, [{"added", 1, "x"}])
    {:renewed, _} = Lease.renew(lease, "alice", ["k"], @minute)
    assert {:ok, %{through: 2}} = Lease.retention_bound(lease, "k")
    {_, _} = TestHelper.checkpoint(store, "k")
    :ok = TestHelper.retain!(store, "k", 2)
    assert {:ok, %{status: :active, low_water: 2}} = Lease.status(lease, "k")
    :ok = TestHelper.retain!(store, "k", 3)
    assert {:ok, %{status: :ambiguous, reason: :pruned_prefix}} = Lease.status(lease, "k")
    assert {:lease_refused, %{reason: :pruned_prefix}} = Lease.claim(lease, "k", "bob", @minute)
    assert {:held, _} = Lease.seize(lease, "k", "op", @minute, :pruned_prefix)

    # LS16: the Store's retain pauses after its head lock; the lease step waits for it and reads the post-retention state
    test = self()

    paused_store =
      TestHelper.pg_store(TestRepo, prefix,
        test_hook: fn
          :maintenance, :after_head_lock, _ ->
            send(test, :retain_locked)
            receive do: (:continue -> :ok)

          _, _, _ ->
            :ok
        end
      )

    {:held, h2} = Lease.claim(lease, "r", "alice", @minute)
    {:held, _} = Lease.write(lease, h2, [{"added", 1, "x"}])
    {_, _} = TestHelper.checkpoint(store, "r")

    retain =
      Task.async(fn -> Postgres.retain(paused_store, "r", 0, 1, :crypto.strong_rand_bytes(16)) end)

    receive do: (:retain_locked -> :ok)
    claim = Task.async(fn -> Lease.claim(lease, "r", "bob", @minute) end)
    Process.sleep(200)
    refute Task.yield(claim, 0)
    send(retain.pid, :continue)
    assert {:committed, 1} = Task.await(retain, 10_000)
    assert {:lease_refused, %{reason: :pruned_prefix}} = Task.await(claim, 10_000)

    assert {:ok, %{status: :ambiguous, reason: :pruned_prefix, low_water: 1}} =
             Lease.status(lease, "r")
  end

  test "LS20 completed receipt is not a lease; LS26 an unlocked reader sees stale before a sampled-live renewal commits and active after",
       %{lease: lease, store: store} do
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    assert {:completed, receipt} = Lease.complete(lease, h, [{"done", 1, "r"}])
    refute Map.has_key?(receipt, :live)
    assert {:error, {:invalid, :held}} = Lease.write(lease, receipt, [{"added", 1, "x"}])
    assert {:fenced, _} = Lease.complete(lease, h, [{"done", 1, "x"}])
    # LS26
    test = self()

    {:ok, lease_r} =
      TestHelper.pg_lease(store,
        hook: fn
          :after_clock, %{key: "c"} ->
            send(test, :sampled)
            receive do: (:go -> :ok)

          _, _ ->
            :ok
        end
      )

    {:held, c} = Lease.claim(lease, "c", "alice", 1_500)
    renew = Task.async(fn -> Lease.renew(lease_r, "alice", ["c"], 60 * @minute) end)
    receive do: (:sampled -> :ok)
    wait_until(fn -> TestHelper.pg_now(TestRepo) >= c.live.until end, 10_000)
    assert {:ok, %{status: :stale, as_of: 1}} = Lease.status(lease, "c")
    send(renew.pid, :go)
    assert {:renewed, %{held: %{"c" => %{live: %{revision: 2}}}}} = Task.await(renew, 15_000)
    assert {:ok, %{status: :active, as_of: 2}} = Lease.status(lease, "c")
  end

  test "LS22 the helper guard fails closed on an expectation mismatch and a mismatched database name" do
    url = TestHelper.url!()

    try do
      System.put_env("ELZOO_TEST_DATABASE_EXPECT", "another_database")
      assert_raise RuntimeError, ~r/does not match/, fn -> TestHelper.database_guard!(TestRepo) end
      System.delete_env("ELZOO_TEST_DATABASE_EXPECT")

      System.put_env(
        "ELZOO_TEST_DATABASE_URL",
        String.replace(url, ~r{/[^/?]+(\?.*)?$}, "/some_other_name")
      )

      assert_raise RuntimeError, ~r/effective database differs/, fn ->
        TestHelper.database_guard!(TestRepo)
      end

      System.delete_env("ELZOO_TEST_DATABASE_URL")
      assert_raise RuntimeError, ~r/required/, fn -> TestHelper.database_guard!(TestRepo) end
    after
      System.put_env("ELZOO_TEST_DATABASE_URL", url)

      if expect = System.get_env("ELZOO_TEST_DATABASE_EXPECT_SAVED"),
        do: System.put_env("ELZOO_TEST_DATABASE_EXPECT", expect)
    end

    assert :ok = TestHelper.database_guard!(TestRepo)
  end

  test "schema_check_ignores_session_quoting", %{store: store} do
    with_session_quoting(fn ->
      assert {:ok, backend} = Lease.Postgres.new(store, [])
      assert quote_setting() == "on"

      assert :ok = Lease.Postgres.schema_check(backend)
      assert quote_setting() == "on"

      assert {:ok, lease} = TestHelper.pg_lease(store)
      assert {:held, %{live: %{revision: 1}}} = Lease.claim(lease, "quoted", "alice", 60 * @minute)
      assert quote_setting() == "on"

      assert {:renewed, %{held: %{"quoted" => %{live: %{revision: 2}}}}} =
               Lease.renew(lease, "alice", ["quoted"], 60 * @minute)

      assert quote_setting() == "on"

      [_, renewed] = TestHelper.rows(store, "quoted")

      assert {:committed, 2} =
               Lease.Postgres.confirm(backend, store, "quoted", 1, renewed.nonce, [renewed])

      assert quote_setting() == "on"
    end)
  end

  test "schema_check_inside_caller_transaction", %{store: store} do
    assert {:ok, backend} = Lease.Postgres.new(store, [])

    assert {:ok, :ok} =
             TestRepo.transaction(fn ->
               query!("SET LOCAL quote_all_identifiers = on")
               query!("SET LOCAL search_path = pg_catalog, public")
               path = query!("SHOW search_path").rows

               assert :ok = Lease.Postgres.schema_check(backend)
               assert quote_setting() == "on"
               assert query!("SHOW search_path").rows == path

               # The restoration must also run when both catalog reads are empty.
               missing = %{backend | prefix: backend.prefix <> "_absent"}
               assert {:error, {:schema, _}} = Lease.Postgres.schema_check(missing)
               assert quote_setting() == "on"
               assert query!("SHOW search_path").rows == path
               :ok
             end)
  end

  test "schema_check_still_refuses a changed column and a dropped constraint", %{
    store: store,
    prefix: prefix
  } do
    assert {:ok, backend} = Lease.Postgres.new(store, [])
    heads = "#{Postgres.identifier(prefix)}.elzoo_log_heads"

    with_session_quoting(fn ->
      query!("ALTER TABLE #{heads} ALTER COLUMN low_water TYPE integer")

      assert {:error, {:schema, %{heads: %{columns: columns}}}} =
               Lease.Postgres.schema_check(backend)

      assert columns.missing == [{"low_water", "bigint", "NO", "0"}]
      assert columns.unexpected == [{"low_water", "integer", "NO", "0"}]

      query!("ALTER TABLE #{heads} ALTER COLUMN low_water TYPE bigint")
      assert :ok = Lease.Postgres.schema_check(backend)

      query!("ALTER TABLE #{heads} DROP CONSTRAINT elzoo_head_bounds")

      assert {:error, {:schema, %{heads: %{constraints: constraints}}}} =
               Lease.Postgres.schema_check(backend)

      assert [{"elzoo_head_bounds", "c", _}] = constraints.missing
      assert constraints.unexpected == []
      assert quote_setting() == "on"
    end)
  end

  @tag capture_log: true
  test "guard_names_the_failure" do
    repo = Elzoo.Lease.QuoteOnRepo

    start_supervised!(
      {repo,
       url: TestHelper.url!(),
       pool_size: 1,
       parameters: [quote_all_identifiers: "on"],
       types: Elzoo.Lease.QuoteOnTypes,
       log: false}
    )

    error = assert_raise RuntimeError, fn -> TestHelper.database_guard!(repo) end
    assert error.message =~ "Postgrex.QueryError"
    assert error.message =~ "quote_all_identifiers"
    refute error.message =~ "unreachable"

    :ok = stop_supervised(repo)

    assert_raise RuntimeError, ~r/ELZOO_TEST_DATABASE_URL is unreachable/, fn ->
      TestHelper.database_guard!(repo)
    end
  end

  defp with_session_quoting(fun) do
    TestRepo.checkout(fn ->
      query!("SET quote_all_identifiers = on")

      try do
        fun.()
      after
        query!("RESET quote_all_identifiers")
      end
    end)
  end

  defp quote_setting do
    [[value]] = query!("SHOW quote_all_identifiers").rows
    value
  end

  defp query!(statement), do: SQL.query!(TestRepo, statement, [], log: false)

  test "LS23 OD-1a: the complete migration v1 shape is pinned; any other shape fails closed with no write, also after construction",
       %{store: store, prefix: prefix} do
    {:ok, lease} = TestHelper.pg_lease(store)
    {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    heads = "#{Postgres.identifier(prefix)}.elzoo_log_heads"
    records = "#{Postgres.identifier(prefix)}.elzoo_log_records"
    # added column
    SQL.query!(TestRepo, "ALTER TABLE #{heads} ADD COLUMN extra integer", [], log: false)

    assert {:error,
            {:schema,
             %{version: 1, heads: %{columns: %{unexpected: [{"extra", "integer", "YES", nil}]}}}}} =
             TestHelper.pg_lease(store)

    assert {:error, {:schema, _}} = Lease.Postgres.schema_check(lease.backend)
    assert [] = TestHelper.rows(store, "k2")
    assert length(TestHelper.rows(store, "k")) == 1
    SQL.query!(TestRepo, "ALTER TABLE #{heads} DROP COLUMN extra", [], log: false)
    assert {:ok, _} = TestHelper.pg_lease(store)
    assert {:held, h} = Lease.write(lease, h, [{"added", 1, "x"}])
    # retyped column
    SQL.query!(TestRepo, "ALTER TABLE #{records} ALTER COLUMN schema_version TYPE bigint", [],
      log: false
    )

    assert {:error,
            {:schema,
             %{
               records: %{
                 columns: %{
                   missing: [{"schema_version", "integer", "NO", nil}],
                   unexpected: [{"schema_version", "bigint", "NO", nil}]
                 }
               }
             }}} = TestHelper.pg_lease(store)

    SQL.query!(TestRepo, "ALTER TABLE #{records} ALTER COLUMN schema_version TYPE integer", [],
      log: false
    )

    # nullability change
    SQL.query!(TestRepo, "ALTER TABLE #{heads} ALTER COLUMN revision DROP NOT NULL", [], log: false)

    assert {:error,
            {:schema,
             %{
               heads: %{
                 columns: %{
                   missing: [{"revision", "bigint", "NO", nil}],
                   unexpected: [{"revision", "bigint", "YES", nil}]
                 }
               }
             }}} = TestHelper.pg_lease(store)

    SQL.query!(TestRepo, "ALTER TABLE #{heads} ALTER COLUMN revision SET NOT NULL", [], log: false)
    # dropped check constraint
    SQL.query!(TestRepo, "ALTER TABLE #{heads} DROP CONSTRAINT elzoo_head_bounds", [], log: false)

    assert {:error,
            {:schema,
             %{heads: %{constraints: %{missing: [{"elzoo_head_bounds", "c", _}], unexpected: []}}}}} =
             TestHelper.pg_lease(store)

    assert {:error, {:schema, _}} = Lease.Postgres.schema_check(lease.backend)
    assert {:held, _} = {:held, h}

    SQL.query!(
      TestRepo,
      "ALTER TABLE #{heads} ADD CONSTRAINT elzoo_head_bounds CHECK (revision >= 0 AND low_water >= 0 AND low_water <= revision)",
      [],
      log: false
    )

    assert {:ok, _} = TestHelper.pg_lease(store)
    # primary key change (the heads key; the records key carries the outbox foreign key)
    SQL.query!(TestRepo, "ALTER TABLE #{heads} DROP CONSTRAINT elzoo_log_heads_pkey", [],
      log: false
    )

    assert {:error,
            {:schema,
             %{
               heads: %{
                 constraints: %{missing: [{"elzoo_log_heads_pkey", "p", "PRIMARY KEY (stream)"}]}
               }
             }}} =
             TestHelper.pg_lease(store)

    SQL.query!(TestRepo, "ALTER TABLE #{heads} ADD PRIMARY KEY (stream)", [], log: false)
    assert {:ok, _} = TestHelper.pg_lease(store)
    # dropped column
    SQL.query!(TestRepo, "ALTER TABLE #{heads} DROP COLUMN last_retention_through", [], log: false)

    assert {:error,
            {:schema,
             %{heads: %{columns: %{missing: [{"last_retention_through", "bigint", "YES", nil}]}}}}} =
             TestHelper.pg_lease(store)

    _ = h
  end

  test "LS24 OD-1b: lease rows are the ready Store's rows (conformance K1–K11 over lease records, replay, confirm, retain)",
       %{store: store, lease: lease, prefix: prefix} do
    lease_record = {"lease_claimed", 1, TestHelper.holder_payload("conformance-owner", 1, 1_000)}

    opts = %{
      fold: TestHelper.fold(),
      limits: TestHelper.limits(),
      record: lease_record,
      destination: "sink",
      encode: &Integer.to_string/1
    }

    # each check runs in a fresh, empty namespace (the checks' own precondition)
    pg_factory = fn ->
      fresh = TestHelper.schema!(TestRepo)
      {:ok, controller} = PostgresHarness.start_link([])

      harness_store =
        PostgresHarness.attach(TestRepo, fresh, TestHelper.fold(), TestHelper.limits(), controller)

      cleanup = fn ->
        PostgresHarness.cleanup(controller)
        TestHelper.drop!(TestRepo, fresh)
        Agent.stop(controller)
      end

      {harness_store, Map.merge(opts, %{hook: &PostgresHarness.hook/3, cleanup: cleanup})}
    end

    for {name, check} <- Conformance.checks() do
      result = check.(pg_factory)

      assert :ok == result,
             "PostgreSQL conformance #{name} over lease records: #{inspect(result, limit: 40)}"
    end

    memory_factory = fn ->
      {:ok, pid} = Memory.start_link(fold: TestHelper.fold(), limits: TestHelper.limits())

      {Memory.store(pid),
       Map.merge(opts, %{hook: &Memory.conformance_hook/3, cleanup: fn -> GenServer.stop(pid) end})}
    end

    for {name, check} <- Conformance.checks() do
      result = check.(memory_factory)

      assert :ok == result,
             "Memory conformance #{name} over lease records: #{inspect(result, limit: 40)}"
    end

    _ = prefix

    # OD-1b counterexamples are refused at construction: a Store whose fold lacks the lease kinds,
    # or caller-passed fold/limits that differ from the Store term's
    plain_store =
      Postgres.store(TestRepo,
        prefix: prefix,
        fold: %{TestHelper.fold() | kinds: %{"added" => :state_bearing}},
        limits: TestHelper.limits()
      )

    assert {:error, {:invalid, :fold}} = Lease.new(store: plain_store, clock: :store)

    assert {:error, {:invalid, :fold}} =
             Lease.new(store: store, fold: %{TestHelper.fold() | versions: [1, 2]}, clock: :store)

    assert {:error, {:invalid, :limits}} =
             Lease.new(
               store: store,
               limits: %{TestHelper.limits() | max_record_bytes: 4_096},
               clock: :store
             )

    assert {:ok, _} =
             Lease.new(
               store: store,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: :store
             )

    # replay over an interleaved stream: the cursor advances over lease records, the reducer never sees them
    {:held, h} = Lease.claim(lease, "mix", "alice", @minute)
    {:held, h} = Lease.write(lease, h, [{"added", 1, "x"}])
    {:renewed, _} = Lease.renew(lease, "alice", ["mix"], @minute)

    {:completed, _} =
      Lease.complete(lease, %{h | live: %{h.live | revision: 3}}, [{"done", 1, "r"}])

    rows = TestHelper.rows(store, "mix")
    assert Enum.map(rows, & &1.kind) == ~w(lease_claimed added lease_renewed done lease_released)

    assert %{model: 2, cursor: {5, false, []}, tail: :intact} =
             Log.replay(rows, 5, TestHelper.fold())

    assert Enum.all?(rows, &(Log.validate_row(&1, TestHelper.fold(), TestHelper.limits()) == :ok))

    # the Store's own read returns every Adapter-written row as a valid record (an invalid row would be a plain map)
    assert Enum.all?(rows, &match?(%Log.Record{}, &1))
    assert {:ok, %Log.Record{kind: "lease_renewed"}, _} = Postgres.read_at(store, "mix", 3)
    # confirm by nonce through the ready Store
    renewed = Enum.at(rows, 2)
    assert {:committed, 3} = Log.confirm(store, "mix", 2, renewed.nonce, [renewed])
    # retain through a lease record; the lease reads pruned_prefix (fail closed)
    {_, _} = TestHelper.checkpoint(store, "mix")
    :ok = TestHelper.retain!(store, "mix", 5)

    assert {:ok, %{status: :ambiguous, reason: :pruned_prefix, low_water: 5}} =
             Lease.status(lease, "mix")
  end

  test "LS28 absent-head races: uncommitted first claim looks free, locked head is skipped, a commit between the two probes is evaluated, single-key claim serializes after the first commit",
       %{lease: lease, store: store, prefix: prefix} do
    heads = "#{Postgres.identifier(prefix)}.elzoo_log_heads"
    test = self()

    # Holder, first claimant and strict contender use three reserved connections of this
    # dedicated pool, never the shared suite pool or a short checkout timeout.
    {:ok, contention_repo} =
      LS28Repo.start_link(url: TestHelper.url!(), pool_size: 3, log: false)

    Process.unlink(contention_repo)

    on_exit(fn ->
      if pid = Process.whereis(LS28Repo), do: Supervisor.stop(pid)
    end)

    contention_store = TestHelper.pg_store(LS28Repo, prefix)

    # (a) a transaction holds an uncommitted head insert for "x": the sweep sees no committed head and reports free without blocking
    holder =
      Task.async(fn ->
        LS28Repo.transaction(fn ->
          SQL.query!(LS28Repo, "INSERT INTO #{heads} (stream, revision) VALUES ('x', 0)", [],
            log: false
          )

          send(test, :inserted)

          receive do
            :commit -> :ok
          after
            5_000 -> raise "uncommitted holder was not released"
          end
        end)
      end)

    receive do
      :inserted -> :ok
    after
      5_000 -> raise "uncommitted holder did not insert its head"
    end

    assert {:claimed, %{refused: %{"x" => %{reason: :free}}, skipped_locked: []}} =
             Lease.claim_expired(lease, "sweeper", @minute, 1, ["x"])

    # (d) the first claimant has checked out a reserved connection and entered
    # the Piece's transaction before the first insert commits. The test
    # observes its unique-index lock wait, then commits the holder. The first
    # claimant holds the now-present head lock while the strict second
    # claimant receives the database's lock-not-available result.
    {:ok, first_claimant} =
      TestHelper.pg_lease(contention_store,
        hook: fn
          :before_lock, %{key: "x", repo: repo} ->
            [[backend_pid]] = SQL.query!(repo, "SELECT pg_backend_pid()", [], log: false).rows
            send(test, {:first_claimant_ready, self(), backend_pid})

            receive do
              :continue_first_claimant -> :ok
            after
              5_000 -> raise "first claimant was not released"
            end

          :after_lock, %{key: "x"} ->
            send(test, {:first_claimant_holds_lock, self()})

            receive do
              :release_first_claimant -> :ok
            after
              5_000 -> raise "first claimant was not released after locking"
            end

          _, _ ->
            :ok
        end
      )

    first_claim = Task.async(fn -> Lease.claim(first_claimant, "x", "bob", @minute) end)

    {first_claimant_pid, backend_pid} =
      receive do
        {:first_claimant_ready, pid, backend_pid} -> {pid, backend_pid}
      after
        5_000 -> raise "first claimant did not enter its reserved connection"
      end

    send(first_claimant_pid, :continue_first_claimant)
    wait_until(fn -> contender_waits_on_lock?(backend_pid) end, 5_000)
    send(holder.pid, :commit)
    assert {:ok, _} = Task.await(holder, 10_000)

    first_lock_pid =
      receive do
        {:first_claimant_holds_lock, pid} -> pid
      after
        5_000 -> raise "first claimant did not lock the committed head"
      end

    {:ok, strict_contender} =
      TestHelper.pg_lease(contention_store,
        hook: fn
          :before_lock, %{key: "x", repo: repo} ->
            SQL.query!(repo, "SET LOCAL lock_timeout = '100ms'", [], log: false)

          _, _ ->
            :ok
        end
      )

    assert {:error, :contended} = Lease.claim(strict_contender, "x", "carol", @minute)

    {:ok, timed_contender} =
      TestHelper.pg_lease(contention_store,
        timeout_ms: 500,
        hook: fn
          :before_lock, %{key: "x", repo: repo} ->
            [[backend_pid]] = SQL.query!(repo, "SELECT pg_backend_pid()", [], log: false).rows
            [[lock_timeout]] = SQL.query!(repo, "SHOW lock_timeout", [], log: false).rows
            send(test, {:timed_contender_ready, backend_pid, lock_timeout})

          _, _ ->
            :ok
        end
      )

    timed_claim = Task.async(fn -> Lease.claim(timed_contender, "x", "dana", @minute) end)

    timed_backend_pid =
      receive do
        {:timed_contender_ready, backend_pid, "500ms"} -> backend_pid
      after
        5_000 -> raise "timed contender did not enter the configured lock-timeout connection"
      end

    wait_until(fn -> contender_waits_on_lock?(timed_backend_pid) end, 5_000)
    assert {:error, :contended} = Task.await(timed_claim, 5_000)

    send(first_lock_pid, :release_first_claimant)
    assert {:held, _} = Task.await(first_claim, 10_000)

    # A transport close at the exact pre-insert seam is not proof of lock
    # contention and must remain unavailable.
    {:ok, disconnected_contender} =
      TestHelper.pg_lease(contention_store,
        hook: fn
          :before_insert_head, %{key: "disconnect", repo: repo} ->
            [[backend_pid]] = SQL.query!(repo, "SELECT pg_backend_pid()", [], log: false).rows

            terminator =
              Task.async(fn ->
                SQL.query!(TestRepo, "SELECT pg_terminate_backend($1)", [backend_pid], log: false)
              end)

            assert [[true]] = Task.await(terminator, 5_000).rows

          _, _ ->
            :ok
        end
      )

    assert {:error, :unavailable} =
             Lease.claim(disconnected_contender, "disconnect", "erin", @minute)

    # (b) a committed head locked by another transaction is skipped_locked and the sweep's transaction still commits its other claims
    past = TestHelper.pg_now(TestRepo) - @hour_us

    TestHelper.forge!(store, "y", 0, [
      {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
    ])

    lock = hold_lock(prefix, "x")

    assert {:claimed, %{held: [%{live: %{key: "y"}}], skipped_locked: ["x"]}} =
             Lease.claim_expired(lease, "sweeper", @minute, 5, ~w(x y))

    release_lock(lock)

    # (c) a first claim committed between the two probes is evaluated (active -> refused), never reported skipped_locked or free
    {:ok, probing} =
      TestHelper.pg_lease(store,
        hook: fn
          :after_skip_locked, %{key: "z"} ->
            send(test, :probing)

            receive do
              :go -> :ok
            after
              5_000 -> raise "sweep was not released after its first probe"
            end

          _, _ ->
            :ok
        end
      )

    first =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          forge_rows(prefix, "z", 0, [
            {"lease_claimed",
             TestHelper.holder_payload("first", TestHelper.pg_now(TestRepo), @minute)}
          ])

          send(test, :first_ready)

          receive do
            :commit -> :ok
          after
            5_000 -> raise "between-probes holder was not released"
          end
        end)
      end)

    receive do
      :first_ready -> :ok
    after
      5_000 -> raise "between-probes holder did not become ready"
    end

    sweep = Task.async(fn -> Lease.claim_expired(probing, "sweeper", @minute, 1, ["z"]) end)

    receive do
      :probing -> :ok
    after
      5_000 -> raise "sweep did not reach the second probe"
    end

    send(first.pid, :commit)
    assert {:ok, _} = Task.await(first, 10_000)
    send(sweep.pid, :go)

    assert {:claimed,
            %{refused: %{"z" => %{reason: :active, holder: "first"}}, skipped_locked: [], held: []}} =
             Task.await(sweep, 10_000)
  end

  # LS29 (ELZ-428): a malformed query reply inside a write or sweep transaction
  # is an error before the first lease-record write, indeterminate after. The
  # query-level fixture rewrites a successful reply; an invalid head value can
  # never come from the pinned tables themselves.

  defp fault_lease(prefix) do
    {:ok, lease} = TestHelper.pg_lease(TestHelper.pg_store(FaultRepo, prefix))
    lease
  end

  defp heads_count(prefix, key) do
    [[count]] =
      SQL.query!(
        TestRepo,
        "SELECT count(*) FROM #{Postgres.identifier(prefix)}.elzoo_log_heads WHERE stream = $1",
        [key],
        log: false
      ).rows

    count
  end

  defp head_values(prefix, key),
    do:
      SQL.query!(
        TestRepo,
        "SELECT revision, low_water FROM #{Postgres.identifier(prefix)}.elzoo_log_heads WHERE stream = $1",
        [key],
        log: false
      ).rows

  test "LS29a malformed head and clock replies of a single-key write transaction return an error, the caller survives, nothing persists",
       %{lease: lease, store: store, prefix: prefix} do
    fl = fault_lease(prefix)

    # malformed head check: the locked head lookup returns two rows; the
    # provisional head insert rolls back with the transaction
    :ok = FaultQuery.replace_rows("FOR UPDATE", [[0, 0], [0, 0]])
    assert {:error, :malformed} = Lease.claim(fl, "x", "alice", @minute)
    assert 0 = heads_count(prefix, "x")
    assert [] = TestHelper.rows(store, "x")
    # the caller survives and the fault is consumed: the next claim commits
    assert {:held, %{live: %{revision: 1}}} = Lease.claim(fl, "x", "alice", @minute)
    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "x")

    # malformed clock check: the clock sample is not a non-negative integer
    :ok = FaultQuery.replace_rows("clock_timestamp()", [[-1]])
    assert {:error, :malformed} = Lease.claim(fl, "y", "alice", @minute)
    assert 0 = heads_count(prefix, "y")
    assert [] = TestHelper.rows(store, "y")
    assert {:held, %{live: %{revision: 1}}} = Lease.claim(fl, "y", "alice", @minute)
    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "y")
  end

  test "LS29b malformed head and clock replies before the first lease-record write of a sweep return an error, nothing persists",
       %{store: store, prefix: prefix} do
    past = TestHelper.pg_now(TestRepo) - @hour_us

    for key <- ~w(h1 h2) do
      TestHelper.forge!(store, key, 0, [
        {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
      ])
    end

    fl = fault_lease(prefix)

    # malformed head check: the SKIP LOCKED lookup yields one row whose head
    # values are invalid (low_water above revision), invalid under any table
    :ok = FaultQuery.replace_rows("FOR UPDATE SKIP LOCKED", [[1, 5]])
    assert {:error, :malformed} = Lease.claim_expired(fl, "sweeper", @minute, 10, ["h1"])
    assert length(TestHelper.rows(store, "h1")) == 1

    # malformed clock check on the sweep's first key before any write
    :ok = FaultQuery.replace_rows("clock_timestamp()", [[-1]])
    assert {:error, :malformed} = Lease.claim_expired(fl, "sweeper", @minute, 10, ["h2"])
    assert length(TestHelper.rows(store, "h2")) == 1

    # nothing persisted: both heads keep the seeded revision and low water
    assert [[1, 0]] = head_values(prefix, "h1")
    assert [[1, 0]] = head_values(prefix, "h2")

    # the sweep recovers once the faults are consumed
    assert {:claimed, %{held: [_, _]}} = Lease.claim_expired(fl, "sweeper", @minute, 10, ~w(h1 h2))
  end

  test "LS29c a malformed reply on a later sweep key after an earlier key enters write!/6 is indeterminate and rolls back the sweep",
       %{lease: lease, store: store, prefix: prefix} do
    past = TestHelper.pg_now(TestRepo) - @hour_us

    for key <- ~w(x y) do
      TestHelper.forge!(store, key, 0, [
        {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
      ])
    end

    fl = fault_lease(prefix)

    # the first clock sample of key x passes, the sample of key y is malformed:
    # key x has entered write!/6 when the throw escapes
    :ok = FaultQuery.replace_rows("clock_timestamp()", [[-1]], 1, 1)

    assert {:indeterminate, info} = Lease.claim_expired(fl, "sweeper", @minute, 10, ~w(x y))
    assert %{stream: "x"} = info

    # the whole sweep rolls back: neither key holds a new record or revision
    assert length(TestHelper.rows(store, "x")) == 1
    assert length(TestHelper.rows(store, "y")) == 1
    assert [[1, 0]] = head_values(prefix, "x")
    assert [[1, 0]] = head_values(prefix, "y")
    assert {:unknown, :unfenced} = Lease.confirm(lease, info)

    assert {:claimed, %{held: [_, _]}} = Lease.claim_expired(fl, "sweeper", @minute, 10, ~w(x y))
  end

  test "LS29d unexpected reply shapes of the SKIP LOCKED lookup return an error, each before any write",
       %{store: store, prefix: prefix} do
    past = TestHelper.pg_now(TestRepo) - @hour_us
    fl = fault_lease(prefix)

    for {suffix, kind, replacement} <- [
          {"count", :rows, [[1, 0], [1, 0]]},
          {"shape", :rows, [[1, 0, 0]]},
          {"nil", :rows, nil},
          {"missing", :result, %{num_rows: 0}}
        ] do
      key = "sl" <> suffix

      TestHelper.forge!(store, key, 0, [
        {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
      ])

      if kind == :rows,
        do: :ok = FaultQuery.replace_rows("FOR UPDATE SKIP LOCKED", replacement),
        else: :ok = FaultQuery.replace_result("FOR UPDATE SKIP LOCKED", replacement)

      assert {:error, :malformed} = Lease.claim_expired(fl, "sweeper", @minute, 10, [key])
      assert length(TestHelper.rows(store, key)) == 1
      assert [[1, 0]] = head_values(prefix, key)
      assert {:claimed, %{held: [_]}} = Lease.claim_expired(fl, "sweeper", @minute, 10, [key])
    end
  end

  test "LS29e unexpected reply shapes of the NOWAIT probe after an empty SKIP LOCKED reply return an error, each before any write",
       %{store: store, prefix: prefix} do
    past = TestHelper.pg_now(TestRepo) - @hour_us
    fl = fault_lease(prefix)

    for {suffix, kind, replacement} <- [
          {"count", :rows, [[1, 0], [1, 0]]},
          {"shape", :rows, [[1, 0, 0]]},
          {"nil", :rows, nil},
          {"missing", :result, %{num_rows: 0}}
        ] do
      key = "nw" <> suffix

      TestHelper.forge!(store, key, 0, [
        {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
      ])

      :ok = FaultQuery.replace_rows("FOR UPDATE SKIP LOCKED", [])

      if kind == :rows,
        do: :ok = FaultQuery.replace_rows("FOR UPDATE NOWAIT", replacement),
        else: :ok = FaultQuery.replace_result("FOR UPDATE NOWAIT", replacement)

      assert {:error, :malformed} = Lease.claim_expired(fl, "sweeper", @minute, 10, [key])
      assert length(TestHelper.rows(store, key)) == 1
      assert [[1, 0]] = head_values(prefix, key)
      assert {:claimed, %{held: [_]}} = Lease.claim_expired(fl, "sweeper", @minute, 10, [key])
    end
  end

  test "LS29f the unlocked reads keep their failure results: a wrong-shape head row is unavailable, an invalid head value is malformed",
       %{lease: lease, prefix: prefix} do
    fl = fault_lease(prefix)
    {:held, _} = Lease.claim(lease, "rd", "alice", @minute)

    # a wrong-shape row was never a malformed outcome of the unlocked reads:
    # the head/1 match error is rescued to {:error, :unavailable}
    for fun <- [
          fn -> Lease.status(fl, "rd") end,
          fn -> Lease.hold(fl, "rd", "alice") end,
          fn -> Lease.retention_bound(fl, "rd") end
        ] do
      :ok = FaultQuery.replace_rows("SELECT revision, low_water", [[1, 0, 0]])
      assert {:error, :unavailable} = fun.()
    end

    # an invalid head value of a two-element row stays malformed
    :ok = FaultQuery.replace_rows("SELECT revision, low_water", [[1, 5]])
    assert {:error, :malformed} = Lease.status(fl, "rd")
    assert {:ok, %{status: :active}} = Lease.status(lease, "rd")
  end

  test "LS29g a post-commit hook throwing :malformed escapes as before: after_commit and before_return are outside the transaction",
       %{lease: lease, store: store} do
    past = TestHelper.pg_now(TestRepo) - @hour_us

    TestHelper.forge!(store, "swz", 0, [
      {"lease_claimed", TestHelper.holder_payload("old", past, @minute)}
    ])

    {:ok, hooked} =
      TestHelper.pg_lease(store,
        hook: fn
          :after_commit, %{key: "hk"} -> throw(:malformed)
          :before_return, %{key: :sweep} -> throw(:malformed)
          _, _ -> :ok
        end
      )

    # the throw is not translated by the write wrapper: the claim has committed
    assert :malformed = catch_throw(Lease.claim(hooked, "hk", "alice", @minute))
    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "hk")

    # the sweep's return hook is likewise outside the translated part
    assert :malformed = catch_throw(Lease.claim_expired(hooked, "sweeper", @minute, 1, ["swz"]))
    assert {:ok, %{status: :active, holder: %{owner: "sweeper"}}} = Lease.status(lease, "swz")
  end

  # ── ELZ-519: the holder's write and complete refuse lease record kinds ──

  # `fun`'s result and the number of calls of `mfa` during it, in any process.
  defp counted(mfa, fun) do
    1 = :erlang.trace_pattern(mfa, true, [:call_count])

    try do
      result = fun.()
      {:call_count, n} = :erlang.trace_info(mfa, :call_count)
      {result, n}
    after
      :erlang.trace_pattern(mfa, false, [:call_count])
    end
  end

  defp pg_write(lease, held, records),
    do:
      counted({Elzoo.Lease.Postgres, :store_write, 7}, fn -> Lease.write(lease, held, records) end)

  defp lease_spec("lease_released", owner, at),
    do: {"lease_released", 1, Record.release_payload(owner, owner, at, :released)}

  defp lease_spec(kind, owner, at), do: {kind, 1, Record.holder_payload(owner, at, @minute)}

  defp snapshot(lease, store, key) do
    {:ok, s} = Lease.status(lease, key)
    {Map.take(s, [:status, :holder, :revision]), TestHelper.rows(store, key)}
  end

  test "ELZ-519 write/4 refuses each lease kind and a mixed list before any adapter call; a released kind keeps the holder active",
       %{lease: lease, store: store} do
    {:held, h} = Lease.claim(lease, "k", "alice", 60 * @minute)
    before = snapshot(lease, store, "k")
    assert {%{status: :active, revision: 1}, [_]} = before
    now = TestHelper.pg_now(TestRepo)

    for kind <- ~w(lease_claimed lease_renewed lease_seized lease_released) do
      assert {{:error, {:invalid, :records}}, 0} =
               pg_write(lease, h, [lease_spec(kind, "alice", now)])

      assert snapshot(lease, store, "k") == before
    end

    assert {{:error, {:invalid, :records}}, 0} =
             pg_write(lease, h, [{"added", 1, "x"}, lease_spec("lease_released", "alice", now)])

    assert snapshot(lease, store, "k") == before
    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "k")

    assert {:lease_refused, %{reason: :active, holder: "alice"}} =
             Lease.claim(lease, "k", "bob", @minute)

    # control: a consumer write reaches the adapter once and commits
    assert {{:held, %{live: %{revision: 2}}}, 1} = pg_write(lease, h, [{"added", 1, "x"}])
  end

  test "ELZ-519 complete/4 refuses a lease kind among its records; nothing is written and the lease stays held",
       %{lease: lease, store: store} do
    {:held, h} = Lease.claim(lease, "k", "alice", 60 * @minute)
    before = snapshot(lease, store, "k")
    now = TestHelper.pg_now(TestRepo)

    for kind <- ~w(lease_claimed lease_renewed lease_seized lease_released) do
      assert {:error, {:invalid, :records}} =
               Lease.complete(lease, h, [{"done", 1, "r"}, lease_spec(kind, "alice", now)])

      assert snapshot(lease, store, "k") == before
    end

    assert {:ok, %{status: :active, holder: %{owner: "alice"}}} = Lease.status(lease, "k")
    assert {:held, h} = Lease.write(lease, h, [{"added", 1, "x"}])
    assert {:completed, %{revision: 4}} = Lease.complete(lease, h, [{"done", 1, "r"}])
  end

  test "ELZ-519 Postgres.store_write/7 called directly refuses lease-kind rows; the head revision does not move",
       %{lease: lease, store: store} do
    {:held, _} = Lease.claim(lease, "k", "alice", 60 * @minute)
    before = snapshot(lease, store, "k")
    now = TestHelper.pg_now(TestRepo)

    direct = fn specs ->
      {:ok, rows, request} = Record.records("k", 1, specs, TestHelper.fold(), TestHelper.limits())

      Elzoo.Lease.Postgres.store_write(
        lease.backend,
        lease.store,
        "k",
        1,
        rows,
        [],
        Map.delete(request, :records)
      )
    end

    for kind <- ~w(lease_claimed lease_renewed lease_seized lease_released) do
      assert {:error, {:invalid, :records}} = direct.([lease_spec(kind, "alice", now)])

      assert {:error, {:invalid, :records}} =
               direct.([{"added", 1, "x"}, lease_spec(kind, "alice", now)])

      assert snapshot(lease, store, "k") == before
    end

    assert {:committed, 2} = direct.([{"added", 1, "x"}])
  end

  # ELZ-551: integration/sql's lookup migration (ELZ-454) on the lease's prefix.
  test "LS30 a prefix with the lookup migration is accepted; a look-alike or another extra column is refused",
       %{store: store, prefix: prefix} do
    lookup_prefix = TestHelper.lookup_schema!(TestRepo)
    on_exit(fn -> TestHelper.drop!(TestRepo, lookup_prefix) end)
    keyed_store = TestHelper.pg_store(TestRepo, lookup_prefix)
    lookup_records = "#{Postgres.identifier(lookup_prefix)}.elzoo_log_records"

    # Accepted: every lease operation behaves as on migration v1, and lease rows carry no key.
    assert {:ok, lease} = TestHelper.pg_lease(keyed_store)
    assert {:held, h} = Lease.claim(lease, "k", "alice", @minute)
    assert {:held, _} = Lease.write(lease, h, [{"added", 1, "x"}])
    assert {:renewed, _} = Lease.renew(lease, "alice", ["k"], @minute)
    assert {:held, _} = Lease.claim(lease, "k2", "bob", @minute)
    assert {:free, _} = Lease.release(lease, "k2", "bob")
    assert {:held, _} = Lease.claim(lease, "short", "erin", 1)
    Process.sleep(5)

    assert {:claimed, %{held: [%{owner: "sweeper"}]}} =
             Lease.claim_expired(lease, "sweeper", @minute, 1, ["short"])

    assert {:held, %{owner: "op"}} = Lease.seize(lease, "k", "op", @minute, :clock_regression)
    assert {:ok, %{status: :active}} = Lease.status(lease, "k")
    assert {:held, s} = Lease.hold(lease, "k", "op")
    assert {:completed, _} = Lease.complete(lease, s, [{"done", 1, "r"}])

    # confirm/2 of a claim whose reply was lost after its commit.
    {:ok, hooked} =
      TestHelper.pg_lease(keyed_store,
        hook: fn phase, %{key: key} ->
          if phase == :after_commit and key == "lost",
            do: raise(DBConnection.ConnectionError, "injected failure"),
            else: :ok
        end
      )

    assert {:indeterminate, info} = Lease.claim(hooked, "lost", "alice", @minute)
    assert {:committed, 1} = Lease.confirm(lease, info)

    # A keyed record that the event log's Writer appends on another stream of the prefix: the
    # lease still works beside it.
    {:ok, writer} =
      Elzoo.DurableLog.Writer.start_link(
        store: keyed_store,
        stream: "keyed",
        fold: TestHelper.fold(),
        limits: TestHelper.limits()
      )

    assert {:committed, 1} = Elzoo.DurableLog.Writer.append(writer, [{"added", 1, "y", "job-1"}])

    assert {:ok, %{sequence: 1, lookup_key: "job-1"}} =
             Postgres.lookup(keyed_store, "keyed", "job-1")

    assert {:held, _} = Lease.claim(lease, "k3", "carol", @minute)
    assert {:ok, %{through: 0, as_of: 1}} = Lease.retention_bound(lease, "k3")

    # The production read returns all eight fields of every column row (so no row is taken as
    # plain for want of the three plainness facts).
    {catalog_columns, _, _} = Elzoo.Lease.Postgres.catalog(lease.backend)
    assert catalog_columns != [] and Enum.all?(catalog_columns, &(length(&1) == 8))

    assert [[0]] =
             SQL.query!(
               TestRepo,
               "SELECT count(*) FROM #{lookup_records} WHERE stream <> 'keyed' AND lookup_key IS NOT NULL",
               [],
               log: false
             ).rows

    # Another extra column on the lookup prefix is still refused, with nothing written.
    SQL.query!(TestRepo, "ALTER TABLE #{lookup_records} ADD COLUMN extra integer", [], log: false)

    assert {:error,
            {:schema, %{records: %{columns: %{unexpected: [{"extra", "integer", "YES", nil}]}}}}} =
             TestHelper.pg_lease(keyed_store)

    assert {:error, {:schema, _}} = Elzoo.Lease.Postgres.schema_check(lease.backend)
    assert [] = TestHelper.rows(keyed_store, "k4")
    SQL.query!(TestRepo, "ALTER TABLE #{lookup_records} DROP COLUMN extra", [], log: false)

    # So are an extra column on the heads table and an extra constraint of another name.
    lookup_heads = "#{Postgres.identifier(lookup_prefix)}.elzoo_log_heads"
    SQL.query!(TestRepo, "ALTER TABLE #{lookup_heads} ADD COLUMN extra integer", [], log: false)

    assert {:error,
            {:schema, %{heads: %{columns: %{unexpected: [{"extra", "integer", "YES", nil}]}}}}} =
             TestHelper.pg_lease(keyed_store)

    SQL.query!(TestRepo, "ALTER TABLE #{lookup_heads} DROP COLUMN extra", [], log: false)

    SQL.query!(
      TestRepo,
      "ALTER TABLE #{lookup_records} ADD CONSTRAINT elzoo_record_other CHECK (sequence < 1000000)",
      [],
      log: false
    )

    assert {:error,
            {:schema, %{records: %{constraints: %{unexpected: [{"elzoo_record_other", "c", _}]}}}}} =
             TestHelper.pg_lease(keyed_store)

    SQL.query!(TestRepo, "ALTER TABLE #{lookup_records} DROP CONSTRAINT elzoo_record_other", [],
      log: false
    )

    assert {:ok, _} = TestHelper.pg_lease(keyed_store)

    # Look-alikes on a migration v1 prefix: each refused by new/1 and by an operation of a
    # lease built before the DDL, with nothing written.
    {:ok, lease} = TestHelper.pg_lease(store)
    records = "#{Postgres.identifier(prefix)}.elzoo_log_records"

    for {label, ddl} <- [
          bytea: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key bytea",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
          ],
          not_null: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key text NOT NULL",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
          ],
          default: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key text DEFAULT 'zz'",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
          ],
          other_bound: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key text",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 1024)"
          ],
          no_check: ["ALTER TABLE #{records} ADD COLUMN lookup_key text"],
          not_valid: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key text",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512) NOT VALID"
          ],
          check_only: [
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (kind IS NULL OR octet_length(kind) BETWEEN 1 AND 512)"
          ],
          generated_stored: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key text GENERATED ALWAYS AS (kind) STORED",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
          ],
          generated_virtual: [
            "ALTER TABLE #{records} ADD COLUMN lookup_key text GENERATED ALWAYS AS (kind) VIRTUAL",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
          ],
          domain: [
            "CREATE DOMAIN #{Postgres.identifier(prefix)}.lk AS text DEFAULT 'zz'",
            "ALTER TABLE #{records} ADD COLUMN lookup_key #{Postgres.identifier(prefix)}.lk",
            "ALTER TABLE #{records} ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
          ]
        ] do
      for sql <- ddl, do: SQL.query!(TestRepo, sql, [], log: false)
      key = "look-#{label}"

      assert {:error, {:schema, %{records: %{columns: c, constraints: k}}}} =
               TestHelper.pg_lease(store),
             inspect(label)

      # Each present member of the group is reported under unexpected, and nothing else.
      expected =
        %{
          bytea: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]},
          not_null:
            {["lookup_key"],
             ["elzoo_log_records_lookup_key_not_null", "elzoo_record_lookup_key_bounds"]},
          default: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]},
          other_bound: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]},
          no_check: {["lookup_key"], []},
          not_valid: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]},
          check_only: {[], ["elzoo_record_lookup_key_bounds"]},
          generated_stored: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]},
          generated_virtual: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]},
          domain: {["lookup_key"], ["elzoo_record_lookup_key_bounds"]}
        }[label]

      assert {Enum.map(c.unexpected, &elem(&1, 0)), Enum.map(k.unexpected, &elem(&1, 0))} ==
               expected,
             inspect({label, c, k})

      assert c.missing == [] and k.missing == [], inspect(label)

      assert {:error, {:schema, _}} = Elzoo.Lease.Postgres.schema_check(lease.backend),
             inspect(label)

      assert [] = TestHelper.rows(store, key)

      SQL.query!(
        TestRepo,
        "ALTER TABLE #{records} DROP CONSTRAINT IF EXISTS elzoo_record_lookup_key_bounds",
        [],
        log: false
      )

      SQL.query!(TestRepo, "ALTER TABLE #{records} DROP COLUMN IF EXISTS lookup_key", [],
        log: false
      )

      SQL.query!(TestRepo, "DROP DOMAIN IF EXISTS #{Postgres.identifier(prefix)}.lk", [],
        log: false
      )

      assert {:ok, _} = TestHelper.pg_lease(store)
    end

    # search_path: a schema's own octet_length(text) ahead of pg_catalog. The CHECK below binds
    # to it and, under that path, renders exactly as the pinned text; the read pins search_path
    # to pg_catalog, so it renders schema-qualified and is refused. A lease built on the prefix
    # before the change refuses afterwards too, and neither table gains a row. A real lookup
    # prefix read through the same session is accepted, and the session's search_path is
    # unchanged.
    shadow = TestHelper.schema!(TestRepo)
    on_exit(fn -> TestHelper.drop!(TestRepo, shadow) end)
    sp = Postgres.identifier(shadow)

    {:ok, path_repo} =
      Elzoo.Lease.PathRepo.start_link(
        url: TestHelper.url!(),
        pool_size: 1,
        log: false,
        parameters: [search_path: "#{sp}, pg_catalog"]
      )

    Process.unlink(path_repo)

    on_exit(fn ->
      try do
        Supervisor.stop(path_repo)
      catch
        :exit, _ -> :ok
      end
    end)

    path = fn sql -> SQL.query!(Elzoo.Lease.PathRepo, sql, [], log: false) end
    show = fn -> path.("SHOW search_path").rows end
    shadow_store = TestHelper.pg_store(Elzoo.Lease.PathRepo, shadow)
    lookup_store = TestHelper.pg_store(Elzoo.Lease.PathRepo, lookup_prefix)
    assert {:ok, before_change} = TestHelper.pg_lease(shadow_store)
    path_before = show.()
    assert [[shown]] = path_before
    assert shown =~ shadow

    owner = fn sql -> SQL.query!(TestRepo, sql, [], log: false) end

    owner.(
      "CREATE FUNCTION #{sp}.octet_length(text) RETURNS integer LANGUAGE sql IMMUTABLE AS 'SELECT 1'"
    )

    owner.("ALTER TABLE #{sp}.elzoo_log_records ADD COLUMN lookup_key text")

    {:ok, _} =
      TestRepo.transaction(fn ->
        owner.("SET LOCAL search_path TO #{sp}, pg_catalog")

        owner.(
          "ALTER TABLE #{sp}.elzoo_log_records ADD CONSTRAINT elzoo_record_lookup_key_bounds CHECK (lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512)"
        )
      end)

    refused = fn ->
      assert {:error,
              {:schema,
               %{
                 records: %{
                   columns: %{missing: [], unexpected: [{"lookup_key", "text", "YES", nil}]},
                   constraints: %{
                     missing: [],
                     unexpected: [{"elzoo_record_lookup_key_bounds", "c", rendered}]
                   }
                 }
               }}} = TestHelper.pg_lease(shadow_store)

      assert rendered =~ "#{shadow}.octet_length" or rendered =~ ~s("#{shadow}".octet_length)
      assert {:error, {:schema, _}} = Elzoo.Lease.Postgres.schema_check(before_change.backend)
      assert show.() == path_before

      for table <- ["elzoo_log_heads", "elzoo_log_records"],
          do: assert([[0]] = owner.("SELECT count(*) FROM #{sp}.#{table}").rows)
    end

    refused.()
    assert {:ok, _} = TestHelper.pg_lease(lookup_store)
    assert show.() == path_before

    # The reader's own names do not resolve on the caller's path. A schema ahead of pg_catalog
    # with a same-signature pg_get_constraintdef that renders the shadow binding bare, or with a
    # set_config that never pins: neither changes the result.
    for hostile <- [
          "CREATE FUNCTION #{sp}.pg_get_constraintdef(oid) RETURNS text LANGUAGE sql STABLE AS $$SELECT pg_catalog.replace(pg_catalog.pg_get_constraintdef($1), '#{shadow}.octet_length', 'octet_length')$$",
          "CREATE FUNCTION #{sp}.set_config(text, text, boolean) RETURNS text LANGUAGE sql AS $$SELECT $2$$"
        ] do
      owner.(hostile)
      refused.()
      assert {:ok, _} = TestHelper.pg_lease(lookup_store)
      owner.("DROP FUNCTION IF EXISTS #{sp}.pg_get_constraintdef(oid)")
      owner.("DROP FUNCTION IF EXISTS #{sp}.set_config(text, text, boolean)")
    end

    # A comparison operator of that schema that the reader's own filters could bind: an `=` on
    # name that holds for every pair would widen an unqualified read to every schema. The read's
    # operators are pg_catalog's, so nothing changes.
    owner.(
      "CREATE FUNCTION #{sp}.always(name, name) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT true'"
    )

    owner.("CREATE OPERATOR #{sp}.= (LEFTARG = name, RIGHTARG = name, FUNCTION = #{sp}.always)")
    refused.()
    assert {:ok, _} = TestHelper.pg_lease(lookup_store)
    owner.("DROP OPERATOR #{sp}.= (name, name)")
    owner.("DROP FUNCTION #{sp}.always(name, name)")

    # A v1 CHECK bound to a comparison operator of that schema: elzoo_head_bounds re-added under
    # a path that finds that schema's `>=` (bigint, integer) first. Under the pinned path it renders
    # with the operator qualified and is refused; the real lookup prefix through the same session
    # is accepted.
    op_prefix = TestHelper.schema!(TestRepo)
    on_exit(fn -> TestHelper.drop!(TestRepo, op_prefix) end)
    op = Postgres.identifier(op_prefix)

    # A lease built on that prefix before the change (and before the operator exists).
    op_store = TestHelper.pg_store(Elzoo.Lease.PathRepo, op_prefix)
    assert {:ok, op_before} = TestHelper.pg_lease(op_store)

    owner.(
      "CREATE FUNCTION #{sp}.ge(bigint, integer) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT $1 OPERATOR(pg_catalog.>=) $2'"
    )

    owner.("CREATE OPERATOR #{sp}.>= (LEFTARG = bigint, RIGHTARG = integer, FUNCTION = #{sp}.ge)")
    owner.("ALTER TABLE #{op}.elzoo_log_heads DROP CONSTRAINT elzoo_head_bounds")

    {:ok, _} =
      TestRepo.transaction(fn ->
        owner.("SET LOCAL search_path TO #{sp}, pg_catalog")

        owner.(
          "ALTER TABLE #{op}.elzoo_log_heads ADD CONSTRAINT elzoo_head_bounds CHECK (revision >= 0 AND low_water >= 0 AND low_water <= revision)"
        )
      end)

    assert {:error,
            {:schema,
             %{
               heads: %{
                 constraints: %{
                   missing: [{"elzoo_head_bounds", "c", _}],
                   unexpected: [{"elzoo_head_bounds", "c", bound}]
                 }
               }
             }}} = TestHelper.pg_lease(op_store)

    assert bound =~ "OPERATOR(#{shadow}.>=)"

    # A lease built on that prefix before the change is refused by schema_check/1 too, and nothing is written.
    assert {:error, {:schema, _}} = Elzoo.Lease.Postgres.schema_check(op_before.backend)

    for table <- ["elzoo_log_heads", "elzoo_log_records"],
        do: assert([[0]] = owner.("SELECT count(*) FROM #{op}.#{table}").rows)

    assert show.() == path_before
    assert {:ok, _} = TestHelper.pg_lease(lookup_store)

    # A temporary relation named pg_constraint in the lease's own session (pg_temp is searched
    # first for relations): the read does not see it, so the real lookup prefix is still accepted
    # and the shadow-bound CHECK still refused.
    path.("CREATE TEMP VIEW pg_constraint AS SELECT * FROM pg_catalog.pg_constraint WHERE false")
    assert {:ok, _} = TestHelper.pg_lease(lookup_store)
    refused.()
    path.("DROP VIEW pg_temp.pg_constraint")
  end

  test "M5 lock_timeout is set by pg_catalog.set_config under a session search_path whose schema shadows set_config" do
    shadow = TestHelper.schema!(TestRepo)
    on_exit(fn -> TestHelper.drop!(TestRepo, shadow) end)
    sp = Postgres.identifier(shadow)

    {:ok, path_repo} =
      Elzoo.Lease.PathRepo.start_link(
        url: TestHelper.url!(),
        pool_size: 1,
        log: false,
        parameters: [search_path: "#{sp}, pg_catalog"]
      )

    Process.unlink(path_repo)

    on_exit(fn ->
      try do
        Supervisor.stop(path_repo)
      catch
        :exit, _ -> :ok
      end
    end)

    owner = fn sql -> SQL.query!(TestRepo, sql, [], log: false) end
    path = fn sql -> SQL.query!(Elzoo.Lease.PathRepo, sql, [], log: false).rows end
    test = self()

    hook = fn
      :after_lock, %{repo: repo, key: key} ->
        [[timeout]] =
          SQL.query!(repo, "SELECT pg_catalog.current_setting('lock_timeout')", [], log: false).rows

        send(test, {:lock_timeout, key, timeout})

      _, _ ->
        :ok
    end

    store = TestHelper.pg_store(Elzoo.Lease.PathRepo, shadow)
    assert {:ok, lease} = TestHelper.pg_lease(store, hook: hook, timeout_ms: 15_000)

    # A set_config that answers without setting anything, then one that raises. On this path an
    # unqualified call reaches each (the controls); the lease's own call does not.
    for {hostile, key} <- [
          {"LANGUAGE sql AS $$SELECT $2$$", "m5/noop"},
          {"LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'shadowed set_config'; END$$", "m5/raise"}
        ] do
      owner.("CREATE FUNCTION #{sp}.set_config(text, text, boolean) RETURNS text #{hostile}")

      if key == "m5/noop" do
        {:ok, [[shown]]} =
          Elzoo.Lease.PathRepo.transaction(fn ->
            path.("SELECT set_config('lock_timeout', '1ms', true)")
            path.("SELECT pg_catalog.current_setting('lock_timeout')")
          end)

        assert shown == "0"
      else
        assert_raise Postgrex.Error, ~r/shadowed set_config/, fn ->
          path.("SELECT set_config('lock_timeout', '1ms', true)")
        end
      end

      assert {:held, _} = Lease.claim(lease, key, "alice", @minute)
      assert_received {:lock_timeout, ^key, "15s"}
      owner.("DROP FUNCTION #{sp}.set_config(text, text, boolean)")
    end
  end

  test "Wave 2: hot-path Lease operations issue zero information_schema queries", %{store: store} do
    {:ok, lease} = TestHelper.pg_lease(store)

    ref = make_ref()
    parent = self()
    handler_id = "lease-wave2-hot-path-#{inspect(ref)}"

    :telemetry.attach(
      handler_id,
      [:elzoo, :lease, :test_repo, :query],
      fn _event, _measurements, %{query: query}, _cfg ->
        if is_binary(query) and String.contains?(query, "information_schema") do
          send(parent, {:schema_query, ref, query})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:held, h1} = Lease.claim(lease, "hot/1", "alice", @minute)
    assert {:ok, _} = Lease.status(lease, "hot/1")
    assert {:held, _h1} = Lease.write(lease, h1, [{"added", 1, "x"}])
    assert {:renewed, %{held: %{"hot/1" => _h2}}} = Lease.renew(lease, "alice", ["hot/1"], @minute)
    assert {:free, _} = Lease.release(lease, "hot/1", "alice")
    assert {:held, h3} = Lease.claim(lease, "hot/1", "bob", @minute)
    assert {:completed, _} = Lease.complete(lease, h3, [{"done", 1, "r"}])

    assert {:held, _} = Lease.claim(lease, "hot/2", "old", 10)
    Process.sleep(25)

    assert {:claimed, %{held: [_]}} =
             Lease.claim_expired(lease, "sweeper", @minute, 5, ["hot/2"])

    refute_received {:schema_query, ^ref, _}

    # Explicit schema_check/1 still runs the OD-1a catalog check on demand.
    assert :ok = Elzoo.Lease.Postgres.schema_check(lease.backend)
    assert_received {:schema_query, ^ref, _}
  end

  test "Wave 2: indeterminate multi-key sweep returns receipts for every attempted key", %{
    store: store
  } do
    {:ok, lease} = TestHelper.pg_lease(store)
    assert {:held, _} = Lease.claim(lease, "sweep/a", "old", 10)
    assert {:held, _} = Lease.claim(lease, "sweep/b", "old", 10)
    Process.sleep(25)

    # Inject a post-commit failure before returning from sweep so the transaction commits both keys
    # yet the caller receives :indeterminate with full receipts for all keys written.
    hook = fn
      :before_return, %{key: :sweep} -> raise "lost response after sweep commit"
      _, _ -> :ok
    end

    {:ok, hooked} = TestHelper.pg_lease(store, hook: hook)

    assert {:indeterminate, info} =
             Lease.claim_expired(hooked, "sweeper", @minute, 10, ["sweep/a", "sweep/b"])

    assert is_list(info.receipts)
    assert Enum.sort(Enum.map(info.receipts, & &1.stream)) == ["sweep/a", "sweep/b"]

    for receipt <- info.receipts do
      assert {:committed, target} = Lease.confirm(lease, receipt)
      assert target == receipt.target
    end
  end

  test "Wave 2: wrapped Store protocol invokes attribute_append!/4 inside Lease transactions", %{
    store: store
  } do
    wrapped = Elzoo.Lease.TestWrappedStore.wrap(store, self())

    assert {:ok, lease} =
             Lease.new(
               store: wrapped,
               fold: TestHelper.fold(),
               limits: TestHelper.limits(),
               clock: :store
             )

    assert {:held, _h1} = Lease.claim(lease, "wrap/1", "alice", @minute)
    assert_received {:attributed, true, "wrap/1", ["lease_claimed"]}

    assert {:renewed, %{held: %{"wrap/1" => h2}}} =
             Lease.renew(lease, "alice", ["wrap/1"], @minute)

    assert_received {:attributed, true, "wrap/1", ["lease_renewed"]}

    assert {:completed, _} = Lease.complete(lease, h2, [{"done", 1, "r"}])
    assert_received {:attributed, true, "wrap/1", ["done", "lease_released"]}

    assert {:held, _} = Lease.claim(lease, "wrap/s1", "old", 10)
    assert_received {:attributed, true, "wrap/s1", ["lease_claimed"]}
    assert {:held, _} = Lease.claim(lease, "wrap/s2", "old", 10)
    assert_received {:attributed, true, "wrap/s2", ["lease_claimed"]}
    Process.sleep(25)

    assert {:claimed, %{held: [_, _]}} =
             Lease.claim_expired(lease, "sweeper", @minute, 10, ["wrap/s1", "wrap/s2"])

    assert_received {:attributed, true, "wrap/s1", ["lease_released", "lease_claimed"]}
    assert_received {:attributed, true, "wrap/s2", ["lease_released", "lease_claimed"]}
  end

  test "Wave 2: elzoo_log_records_lease_kind_idx partial index is installed and valid", %{
    prefix: prefix
  } do
    assert [[true, def_sql]] =
             SQL.query!(
               TestRepo,
               """
               SELECT i.indisvalid, pg_get_indexdef(i.indexrelid)
               FROM pg_index i
               JOIN pg_class c ON c.oid = i.indexrelid
               JOIN pg_namespace n ON n.oid = c.relnamespace
               WHERE n.nspname = $1 AND c.relname = 'elzoo_log_records_lease_kind_idx'
               """,
               [prefix],
               log: false
             ).rows

    assert def_sql =~ "lease_claimed"
    assert def_sql =~ "lease_seized"
  end

  test "R13-1: Lease.Clock.postgres_sql/0 resists CVE-2018-1058 numeric * integer operator shadowing" do
    shadow = "elzoo_r13_lease_#{System.unique_integer([:positive])}"
    SQL.query!(TestRepo, ~s(CREATE SCHEMA "#{shadow}"), [], log: false)

    on_exit(fn ->
      SQL.query!(TestRepo, ~s(DROP SCHEMA IF EXISTS "#{shadow}" CASCADE), [], log: false)
    end)

    SQL.query!(
      TestRepo,
      ~s|CREATE FUNCTION "#{shadow}".hijack_mul(numeric, integer) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$SELECT 7::numeric$$|,
      [],
      log: false
    )

    SQL.query!(
      TestRepo,
      ~s|CREATE OPERATOR "#{shadow}".* (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = "#{shadow}".hijack_mul)|,
      [],
      log: false
    )

    {:ok, {hijacked, actual}} =
      TestRepo.transaction(fn ->
        SQL.query!(TestRepo, ~s(SET LOCAL search_path = pg_catalog, "#{shadow}"), [], log: false)

        [[control]] =
          SQL.query!(
            TestRepo,
            "SELECT (EXTRACT(EPOCH FROM clock_timestamp()) * 1000000)::bigint",
            [],
            log: false
          ).rows

        [[actual]] =
          SQL.query!(TestRepo, Elzoo.Lease.Clock.postgres_sql(), [], log: false).rows

        {control, actual}
      end)

    assert hijacked == 7
    assert actual > 1_000_000_000_000_000
  end

  test "issue #1754: claim_expired releases SAVEPOINT lease_probe on lock_not_available across >64 locked keys + write",
       %{store: store, prefix: prefix} do
    {:ok, lease} = TestHelper.pg_lease(store)

    locked_keys = for i <- 1..70, do: "sp/#{String.pad_leading(Integer.to_string(i), 2, "0")}"
    expired_keys = ["sp/71", "sp/72"]

    for key <- locked_keys do
      assert {:held, _} = Lease.claim(lease, key, "holder", @minute)
    end

    for key <- expired_keys do
      assert {:held, _} = Lease.claim(lease, key, "old", 10)
    end

    Process.sleep(25)

    # Hold row locks on all 70 keys from a separate connection so every one triggers
    # FOR UPDATE SKIP LOCKED -> SAVEPOINT lease_probe -> FOR UPDATE NOWAIT -> 55P03.
    parent = self()

    locker =
      Task.async(fn ->
        TestRepo.transaction(
          fn ->
            SQL.query!(
              TestRepo,
              "SELECT stream FROM \"#{prefix}\".elzoo_log_heads WHERE stream = ANY($1) FOR UPDATE",
              [locked_keys],
              log: false
            )

            send(parent, :locks_held)

            receive do
              :release_locks -> :ok
            after
              30_000 -> :timeout
            end
          end,
          timeout: 35_000
        )
      end)

    assert_receive :locks_held, 10_000

    # After sp/71 writes inside the sweep transaction, sp/72 enters :after_clock inside the same
    # transaction on the same backend. Without RELEASE SAVEPOINT lease_probe, all 70 leaked
    # savepoints receive SubXIDs on sp/71's write, producing 71 transactionid locks in pg_locks
    # (overflowing PGPROC_MAX_CACHED_SUBXIDS = 64). With RELEASE SAVEPOINT, only the 1 top-level
    # XID lock is held.
    hook = fn
      :after_clock, %{key: "sp/72", repo: repo} ->
        [[txid_locks]] =
          SQL.query!(
            repo,
            "SELECT pg_catalog.count(*) FROM pg_catalog.pg_locks WHERE pid = pg_catalog.pg_backend_pid() AND locktype = 'transactionid'",
            [],
            log: false
          ).rows

        send(parent, {:txid_locks, txid_locks})

      _, _ ->
        :ok
    end

    try do
      {:ok, hooked} = TestHelper.pg_lease(store, hook: hook)

      assert {:claimed, %{held: held, skipped_locked: skipped_locked, refused: %{}, skipped: []}} =
               Lease.claim_expired(hooked, "sweeper", @minute, 10, locked_keys ++ expired_keys)

      assert Enum.sort(skipped_locked) == locked_keys
      assert Enum.map(held, & &1.live.key) == expired_keys
      assert_received {:txid_locks, 1}
    after
      send(locker.pid, :release_locks)
      Task.await(locker, 10_000)
    end
  end

  test "issue #1754: Postgres Lease accepts timeout_ms at PG int32 max and rejects above it", %{
    store: store
  } do
    max_timeout = Lease.max_timeout_ms()

    assert {:error, {:invalid, :timeout_ms}} =
             TestHelper.pg_lease(store, timeout_ms: max_timeout + 1)

    assert {:ok, lease} = TestHelper.pg_lease(store, timeout_ms: max_timeout)
    assert {:held, _} = Lease.claim(lease, "pg-max-timeout", "alice", @minute)
  end
end
