# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AuditLogTest do
  use ExUnit.Case, async: true
  alias Elzoo.AuditLog
  alias Elzoo.AuditLog.{Attribution, Migration, Retention}

  # bind/2 performs no database I/O: a Repo module that does not exist is never queried.
  @inner {Elzoo.DurableLog.Postgres,
          %{repo: Elzoo.AuditLog.NoSuchRepo, prefix: "s", fold: %{}, limits: %{}}}
  @good %{actor: "user:1", action: "refund.request", reason: ""}

  @layouts [
    Path.expand("../../piece.json", __DIR__),
    Path.expand("../../.elzoo/pieces/state/audit-log/piece.json", __DIR__)
  ]

  # The verify probe pins search_path to pg_catalog, pg_temp before its set_config calls, so no
  # schema can shadow them at run time; this source audit holds every call site to the rule.
  test "M5 every set_config in the Piece's own lib files is pg_catalog-qualified (source audit of the listed files)" do
    assert [manifest] = Enum.filter(@layouts, &File.regular?/1)
    root = Path.expand("../..", __DIR__)
    files = for f <- Jason.decode!(File.read!(manifest))["files"], f =~ ~r/\Alib\//, do: f
    assert "lib/elzoo/audit_log/store.ex" in files

    for file <- files do
      source = File.read!(Path.join(root, file))
      assert Regex.scan(~r/(?<!pg_catalog\.)\bset_config\s*\(/, source) == [], file
    end
  end

  test "T3 attribution shape: accepted and refused inputs, typed refusal at bind without I/O" do
    assert {:ok, @good} = Attribution.validate(@good)
    assert {:ok, _} = Attribution.validate(%{@good | actor: String.duplicate("a", 256)})
    assert {:ok, _} = Attribution.validate(%{@good | reason: String.duplicate("r", 1024)})
    assert {:ok, _} = Attribution.validate(%{@good | actor: "pengguna:é"})

    refusals = [
      {nil, :shape},
      {%{}, :shape},
      {Map.delete(@good, :reason), :shape},
      {Map.put(@good, :extra, "x"), :shape},
      {%{@good | actor: ""}, :actor},
      {%{@good | actor: String.duplicate("a", 257)}, :actor},
      {%{@good | actor: "a\nb"}, :actor},
      {%{@good | actor: <<0xFF>>}, :actor},
      {%{@good | actor: :user}, :actor},
      {%{@good | action: ""}, :action},
      {%{@good | action: "x\u0085"}, :action},
      {%{@good | reason: String.duplicate("r", 1025)}, :reason},
      {%{@good | reason: "tab\t"}, :reason},
      {%{"actor" => "a", "action" => "b", "reason" => ""}, :actor}
    ]

    for {input, field} <- refusals do
      assert Attribution.validate(input) == {:error, {:attribution, field}}, inspect(input)
      assert AuditLog.bind(@inner, input) == {:error, {:attribution, field}}
    end

    # a valid attribution reaches the pool check; a Repo that is not running has no
    # DBConnection.ConnectionPool (accepted bindings are exercised in the PostgreSQL tests)
    assert AuditLog.bind(@inner, @good) == {:error, {:store, :unsupported_pool}}
  end

  test "bind accepts only the ready PostgreSQL Store with a Repo, fold and limits" do
    for inner <- [
          {Elzoo.DurableLog.Memory, %{}},
          {Elzoo.DurableLog.Postgres, %{repo: "Repo", fold: %{}, limits: %{}}},
          {Elzoo.DurableLog.Postgres, %{repo: Repo, limits: %{}}},
          {Elzoo.DurableLog.Postgres, [repo: Repo]},
          :store
        ] do
      assert AuditLog.bind(inner, @good) == {:error, {:store, :unsupported}}
    end
  end

  test "migration options: prefixes and excluded columns are validated before any DDL" do
    assert {"public", "audit", ["payload", "nonce"]} = Migration.options!(carbonite_prefix: "audit")

    assert {"st", "audit", []} =
             Migration.options!(store_prefix: "st", carbonite_prefix: "audit", excluded_columns: [])

    for opts <- [
          [],
          [carbonite_prefix: "Audit"],
          [carbonite_prefix: "a-b"],
          [carbonite_prefix: "audit", store_prefix: "audit"],
          [carbonite_prefix: "audit", store_prefix: "x\"y"],
          [carbonite_prefix: "audit", excluded_columns: ["stream"]],
          [carbonite_prefix: "audit", excluded_columns: ["sequence"]],
          [carbonite_prefix: "audit", excluded_columns: ["payload", "payload"]],
          [carbonite_prefix: "audit", excluded_columns: ["unknown"]],
          [carbonite_prefix: "audit", excluded_columns: "payload"]
        ] do
      assert_raise ArgumentError, fn -> Migration.options!(opts) end
    end
  end

  test "T12 retention: explicit dated rule, pure decision at the boundaries" do
    rule = %{keep_days: 30, effective_from: ~D[2026-11-01]}
    now = ~U[2026-11-09 12:00:00Z]
    cutoff = ~N[2026-10-10 12:00:00]
    assert {:ok, ^cutoff} = Retention.cutoff(rule, now)
    assert {:ok, true} = Retention.expired?(rule, ~N[2026-10-10 11:59:59.999999], now)
    assert {:ok, false} = Retention.expired?(rule, cutoff, now)
    assert {:ok, false} = Retention.expired?(rule, ~N[2026-11-09 12:00:00], now)
    # before the rule's date nothing is past the rule, however old
    early = ~U[2026-10-31 23:59:59Z]
    assert {:ok, :not_in_force} = Retention.cutoff(rule, early)
    assert {:ok, false} = Retention.expired?(rule, ~N[2000-01-01 00:00:00], early)
    # the effective date itself is inclusive (UTC date)
    assert {:ok, true} = Retention.expired?(rule, ~N[2000-01-01 00:00:00], ~U[2026-11-01 00:00:00Z])

    for bad <- [
          %{keep_days: 0, effective_from: ~D[2026-11-01]},
          %{keep_days: 36_501, effective_from: ~D[2026-11-01]},
          %{keep_days: 1.5, effective_from: ~D[2026-11-01]},
          %{keep_days: 30, effective_from: "2026-11-01"},
          %{keep_days: 30},
          Map.put(rule, :extra, 1),
          nil
        ] do
      assert Retention.validate(bad) == {:error, :invalid_rule}
      assert Retention.expired?(bad, ~N[2000-01-01 00:00:00], now) == {:error, :invalid_rule}
    end

    assert Retention.expired?(rule, ~U[2000-01-01 00:00:00Z], now) == {:error, :invalid_option}

    assert Retention.expired?(rule, ~N[2000-01-01 00:00:00], ~N[2026-11-09 12:00:00]) ==
             {:error, :invalid_rule}

    assert Retention.expired(Repo, "audit", rule, now, 0) == {:error, :invalid_option}
    assert Retention.expired(Repo, "Audit", rule, now, 10) == {:error, :invalid_prefix}
  end

  test "R11-13: read/3, read_transaction/4, and verify/4 reject non-keyword and improper opts" do
    for bad_opts <- [:not_a_list, [1, 2], ["string_key"], [{:limit, 10} | :tail], %URI{}] do
      assert {:error, :invalid_option} = Elzoo.AuditLog.read(Repo, "audit", bad_opts)

      assert {:error, :invalid_option} =
               Elzoo.AuditLog.read_transaction(Repo, "audit", 1, bad_opts)

      assert {:error, :invalid_option} = Elzoo.AuditLog.verify(Repo, "store", "audit", bad_opts)
    end
  end

  test "R12-8 & R12-11: stopped Repo returns :unavailable, reserved words fail identifier/1, and malformed DateTime fails cutoff/2" do
    defmodule UnstartedAuditLogRepo do
      use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    end

    rule = %{keep_days: 7, effective_from: ~D[2026-01-01]}
    now = ~U[2026-12-14 00:00:00Z]

    assert {:error, :unavailable} = Elzoo.AuditLog.read(UnstartedAuditLogRepo, "audit")

    assert {:error, :unavailable} =
             Elzoo.AuditLog.read_transaction(UnstartedAuditLogRepo, "audit", 1)

    assert {:error, :unavailable} =
             Elzoo.AuditLog.verify(UnstartedAuditLogRepo, "store", "audit")

    assert {:error, :unavailable} =
             Elzoo.AuditLog.verify(UnstartedAuditLogRepo, "store", "audit", probe: true)

    assert {:error, :unavailable} =
             Retention.expired(UnstartedAuditLogRepo, "audit", rule, now, 10)

    for kw <- ["order", "user", "default", "select", "table", "join", "like"] do
      assert {:error, :invalid_prefix} = Elzoo.AuditLog.identifier(kw)
      assert {:error, :invalid_prefix} = Elzoo.AuditLog.read(UnstartedAuditLogRepo, kw)
    end

    bad_dt = %{now | utc_offset: :bad}
    bad_before_rule_dt = %{now | year: 2025, utc_offset: :bad}
    bad_utc_offset_dt = %{~U[2026-01-01 00:30:00Z] | utc_offset: 3600}
    bad_std_offset_dt = %{~U[2026-01-01 00:30:00Z] | std_offset: 3600}
    bad_hour_dt = %{now | hour: 45}
    bad_date_dt = %{now | month: 2, day: 30}
    non_iso_dt = %{now | calendar: :non_iso}
    bad_rule = %{keep_days: 7, effective_from: %Date{year: 2026, month: 2, day: 30}}

    for dt <- [
          bad_dt,
          bad_before_rule_dt,
          bad_utc_offset_dt,
          bad_std_offset_dt,
          bad_hour_dt,
          bad_date_dt,
          non_iso_dt
        ] do
      assert {:error, :invalid_rule} = Retention.cutoff(rule, dt)
      assert {:error, :invalid_rule} = Retention.expired?(rule, ~N[2026-01-01 00:00:00], dt)
    end

    assert {:error, :invalid_rule} = Retention.cutoff(bad_rule, now)

    assert_raise UndefinedFunctionError, fn ->
      Elzoo.AuditLog.verify(String, "store", "audit")
    end

    defmodule NonRepoWithAdapter do
      def __adapter__, do: :other
    end

    for non_repo <- [String, NonRepoWithAdapter] do
      assert_raise RuntimeError, fn ->
        Elzoo.AuditLog.read(non_repo, "audit", [])
      end

      assert_raise RuntimeError, fn ->
        Elzoo.AuditLog.read_transaction(non_repo, "audit", 1, [])
      end

      assert_raise RuntimeError, fn ->
        Retention.expired(non_repo, "audit", rule, now, 10)
      end
    end
  end

  test "R13-6: Retention.expired?/3 returns {:error, :invalid_option} on hand-constructed malformed NaiveDateTime structs" do
    rule = %{keep_days: 30, effective_from: ~D[2026-01-01]}
    now = ~U[2026-06-01 00:00:00Z]

    bad_naives = [
      %NaiveDateTime{
        year: 2026,
        month: 13,
        day: 1,
        hour: 0,
        minute: 0,
        second: 0,
        microsecond: {0, 0},
        calendar: Calendar.ISO
      },
      %NaiveDateTime{
        year: 2026,
        month: 2,
        day: 30,
        hour: 0,
        minute: 0,
        second: 0,
        microsecond: {0, 0},
        calendar: Calendar.ISO
      },
      %NaiveDateTime{
        year: 2026,
        month: 1,
        day: 1,
        hour: :bad,
        minute: 0,
        second: 0,
        microsecond: {0, 0},
        calendar: Calendar.ISO
      },
      %NaiveDateTime{
        year: 2026,
        month: 1,
        day: 1,
        hour: 0,
        minute: 0,
        second: 0,
        microsecond: {0, 0},
        calendar: :bad_calendar
      }
    ]

    for bad <- bad_naives do
      assert {:error, :invalid_option} = Retention.expired?(rule, bad, now)
    end

    assert {:ok, true} = Retention.expired?(rule, ~N[2026-01-01 00:00:00], now)
  end
end
