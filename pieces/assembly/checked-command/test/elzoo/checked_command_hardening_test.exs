# SPDX-License-Identifier: Apache-2.0
unless Code.ensure_loaded?(Elzoo.DurableLog.PostgresHarness) do
  sql_helper =
    Enum.find(
      [
        Path.expand("../support/durable_log_postgres_test_helper.exs", __DIR__),
        Path.expand(
          "../../../../integration/sql/test/support/durable_log_postgres_test_helper.exs",
          __DIR__
        )
      ],
      &File.regular?/1
    ) || raise "CheckedCommand PostgreSQL test support is unavailable"

  Code.require_file(sql_helper)
end

defmodule Elzoo.CheckedCommandHardeningTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias Elzoo.{CheckedCommand, Outbox, PayloadSchema}
  alias Elzoo.CheckedCommand.{Projection, Values}
  alias Elzoo.DurableLog.{Memory, Postgres, PostgresHarness, TestRepo}

  defmodule BatchSpy do
    @moduledoc false
    @behaviour Elzoo.DurableLog.Store

    def wrap({_module, config} = inner) do
      {:ok, agent} = Agent.start_link(fn -> %{ops: [], on_read: nil} end)
      {__MODULE__, %{inner: inner, agent: agent, fold: config.fold, limits: config.limits}}
    end

    def ops({__MODULE__, config}), do: Agent.get(config.agent, &Enum.reverse(&1.ops))
    def reset({__MODULE__, config}), do: Agent.update(config.agent, &%{&1 | ops: []})

    def on_read({__MODULE__, config}, fun),
      do: Agent.update(config.agent, &%{&1 | on_read: fun})

    @impl true
    def capabilities({__MODULE__, %{inner: {module, _} = inner}}), do: module.capabilities(inner)

    for {name, args} <- [
          head: [:stream],
          read: [:stream, :from, :limit],
          read_at: [:stream, :sequence],
          latest_checkpoint: [:stream, :version],
          read_checkpoint: [:stream, :sequence, :version],
          pending: [:stream, :limit],
          read_ack: [:id],
          read_acks: [:ids],
          read_maintenance: [:stream, :operation],
          append: [:stream, :expected, :records, :items],
          put_checkpoint: [:checkpoint],
          retain: [:stream, :expected, :through, :nonce],
          ack: [:id, :nonce],
          repair_torn_tail: [:stream, :expected, :staged, :nonce]
        ] do
      variables = Enum.map(args, &Macro.var(&1, nil))

      @impl true
      def unquote(name)(store, unquote_splicing(variables)),
        do: delegate(store, unquote(name), [unquote_splicing(variables)])
    end

    defp delegate({__MODULE__, %{inner: {module, _} = inner, agent: agent}}, op, args) do
      Agent.update(agent, &%{&1 | ops: [{op, args} | &1.ops]})
      result = apply(module, op, [inner | args])

      if op == :read do
        hook = Agent.get(agent, & &1.on_read)
        if is_function(hook, 2), do: hook.(args, result)
      end

      result
    end
  end

  @hash :crypto.hash(:sha256, "checked-command-hardening")
  @port %{
    "id" => "command",
    "direction" => "input",
    "schema_id" => "command/write",
    "schema_version" => 1
  }

  setup_all do
    case TestRepo.start_link(url: PostgresHarness.database_url!(), pool_size: 10, log: false) do
      {:ok, repo} ->
        Process.unlink(repo)
        :ok = PostgresHarness.reachable!(TestRepo)
        on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)

      {:error, {:already_started, _}} ->
        :ok = PostgresHarness.reachable!(TestRepo)
    end

    :ok
  end

  defp memory_store do
    {:ok, pid} =
      Memory.start_link(
        fold: CheckedCommand.fold(destinations: ["notify"]),
        limits: CheckedCommand.limits(),
        append_visibility: :atomic
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    Memory.store(pid)
  end

  defp postgres_store do
    prefix = "cc_hard_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    _ = SQL.query!(TestRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)

    :ok =
      Ecto.Migrator.up(TestRepo, 1, Elzoo.DurableLog.TestMigration, prefix: prefix, log: false)

    on_exit(fn ->
      _ =
        SQL.query!(TestRepo, "DROP SCHEMA #{Postgres.identifier(prefix)} CASCADE", [], log: false)
    end)

    Postgres.store(TestRepo,
      prefix: prefix,
      fold: CheckedCommand.fold(destinations: ["notify"]),
      limits: CheckedCommand.limits()
    )
  end

  defp policy(verdict \\ :allow) do
    rule =
      case verdict do
        :ask ->
          %{
            id: "review",
            effect_class: "publish",
            verdict: :ask,
            requirement: %{name: "change-review", version: 1, scope: :once}
          }

        _ ->
          %{id: "allow", effect_class: "publish", verdict: verdict}
      end

    %{id: "policy", version: 1, content_hash: @hash, effect_classes: ["publish"], rules: [rule]}
  end

  defp descriptor(extra \\ %{}) do
    {:ok, schema} = PayloadSchema.build(@port, %{})

    Map.merge(
      %{
        id: "checked/hardening",
        version: 1,
        content_hash: @hash,
        effect_class: "publish",
        port: @port,
        schema: schema,
        prepare: fn _snapshot, request, _facts ->
          {:ok, [%{target: request.resource, field: "v", value: {:text, request.payload["v"]}}],
           {:record, [{"ok", true}]}}
        end,
        gate: %{call: fn _frame, _ctx -> :allow end},
        approval: %{verifiers: ["command-reviewer"], max_age: 60_000},
        outbox: "notify",
        window_ms: 1_000,
        max_skew_ms: 100,
        checkpoint_rows: 1_024
      },
      extra
    )
  end

  defp context(resource, now, extra) do
    Map.merge(
      %{
        tenant: "tenant-1",
        actor: "actor-1",
        policy: policy(),
        own: [%{target: resource, field: "v", value: {:text, "x"}}],
        parent: :none,
        facts: {:record, []},
        now: now
      },
      extra
    )
  end

  defp request(op_id, resource, expected, val, issued_at_ms) do
    %{
      operation_id: op_id,
      resource: resource,
      expected_revision: expected,
      payload: %{"v" => val},
      issued_at_ms: issued_at_ms
    }
  end

  defp ack_stream(store, stream) do
    {:ok, items} = Outbox.pending(store, stream, 1_000)

    Enum.each(items, fn item ->
      assert {:committed, _} =
               Outbox.ack(store, item.idempotency_key, :crypto.strong_rand_bytes(16))
    end)

    length(items)
  end

  test "Projection.load/2 succeeds without livelock when concurrent writes advance head between pages" do
    base = memory_store()
    spy = BatchSpy.wrap(base)
    {:ok, handle} = CheckedCommand.new(base, descriptor(%{outbox: nil}))

    # Write 140 rows so Projection.load spans two 128-row pages without a checkpoint.
    for n <- 1..140 do
      ctx =
        context("res-1", 100 + n, %{
          own: [%{target: "res-1", field: "v", value: {:text, "v#{n}"}}]
        })

      assert {:completed, %{revision: ^n}} =
               CheckedCommand.execute(handle, ctx, request("op-#{n}", "res-1", n - 1, "v#{n}", 100))
    end

    # Inject a concurrent committed write immediately after page 1 (from == 1) is read.
    injected = :atomics.new(1, [])

    BatchSpy.on_read(spy, fn [_stream, from, _limit], _res ->
      if from == 1 and :atomics.compare_exchange(injected, 1, 0, 1) == :ok do
        ctx =
          context("res-1", 300, %{
            own: [%{target: "res-1", field: "v", value: {:text, "concurrent"}}]
          })

        assert {:completed, %{revision: 141}} =
                 CheckedCommand.execute(
                   handle,
                   ctx,
                   request("op-141", "res-1", 140, "concurrent", 300)
                 )
      end
    end)

    # Projection.load must complete in a single load at the captured head revision (140)
    # without returning {:error, :changed}.
    assert {:ok, projection} = Projection.load(spy, "tenant-1")
    assert projection.revision == 140
    assert :atomics.get(injected, 1) == 1
  end

  test "maintain/3 batches outbox ack verification via Store.read(:read_acks) on Memory" do
    base = memory_store()
    spy = BatchSpy.wrap(base)
    {:ok, handle} = CheckedCommand.new(spy, descriptor())
    {:ok, stream} = CheckedCommand.stream("tenant-1")

    for n <- 1..20 do
      ctx =
        context("res-1", 100, %{
          own: [%{target: "res-1", field: "v", value: {:text, "v#{n}"}}]
        })

      assert {:completed, %{revision: ^n}} =
               CheckedCommand.execute(handle, ctx, request("op-#{n}", "res-1", n - 1, "v#{n}", 100))
    end

    assert 20 == ack_stream(base, stream)

    BatchSpy.reset(spy)

    assert {:ok, %{checkpoint: 21, low_water: 21}} =
             CheckedCommand.maintain(handle, "tenant-1", 2_000)

    ops = BatchSpy.ops(spy)
    read_acks_calls = Enum.count(ops, fn {op, _} -> op == :read_acks end)
    read_ack_calls = Enum.count(ops, fn {op, _} -> op == :read_ack end)

    assert read_acks_calls >= 1 and read_acks_calls <= 2
    assert read_ack_calls == 0

    # All 20 expired receipts were evicted.
    assert {:unknown, :not_observed} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "op-1"}
             )
  end

  @tag :postgres
  test "PostgreSQL: maintain/3 batches outbox ack verification via :read_acks" do
    base = postgres_store()
    spy = BatchSpy.wrap(base)
    {:ok, handle} = CheckedCommand.new(spy, descriptor())
    {:ok, stream} = CheckedCommand.stream("tenant-1")

    for n <- 1..12 do
      ctx =
        context("res-1", 100, %{
          own: [%{target: "res-1", field: "v", value: {:text, "v#{n}"}}]
        })

      assert {:completed, %{revision: ^n}} =
               CheckedCommand.execute(handle, ctx, request("op-#{n}", "res-1", n - 1, "v#{n}", 100))
    end

    assert 12 == ack_stream(base, stream)

    BatchSpy.reset(spy)

    assert {:ok, %{checkpoint: 13, low_water: 13}} =
             CheckedCommand.maintain(handle, "tenant-1", 2_000)

    ops = BatchSpy.ops(spy)
    assert Enum.any?(ops, fn {op, _} -> op == :read_acks end)
    refute Enum.any?(ops, fn {op, _} -> op == :read_ack end)
  end

  test "stream_scope: :resource shards tenant resources onto independent cc2 streams with full execute/release/result/maintain lifecycle" do
    store = memory_store()
    exercise_resource_scope(store)
  end

  @tag :postgres
  test "PostgreSQL: stream_scope: :resource shards tenant resources onto independent cc2 streams" do
    store = postgres_store()
    exercise_resource_scope(store)
  end

  defp exercise_resource_scope(store) do
    assert {:error, :invalid_descriptor} =
             CheckedCommand.new(store, descriptor(%{stream_scope: :invalid}))

    {:ok, tenant_handle} = CheckedCommand.new(store, descriptor())
    {:ok, res_handle} = CheckedCommand.new(store, descriptor(%{stream_scope: :resource}))

    assert {:ok, stream_a} = CheckedCommand.stream("tenant-1", "res-a")
    assert {:ok, stream_b} = CheckedCommand.stream("tenant-1", "res-b")
    assert String.starts_with?(stream_a, "cc2:")
    assert byte_size(stream_a) == 68
    assert stream_a != stream_b
    assert :error = CheckedCommand.decode_stream(stream_a)
    assert {:error, :invalid_request} = CheckedCommand.stream("", "res-a")
    assert {:error, :invalid_request} = CheckedCommand.stream("tenant-1", "")

    # Execute on res-a and res-b independently (same tenant, independent stream revisions).
    ctx_a = context("res-a", 100, %{own: [%{target: "res-a", field: "v", value: {:text, "a1"}}]})
    ctx_b = context("res-b", 100, %{own: [%{target: "res-b", field: "v", value: {:text, "b1"}}]})

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(res_handle, ctx_a, request("op-a1", "res-a", 0, "a1", 100))

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(res_handle, ctx_b, request("op-b1", "res-b", 0, "b1", 100))

    # Each stream has revision 1 and its own isolated outbox item.
    assert {:ok, %{revision: 1}} = Elzoo.DurableLog.Store.read(store, :head, [stream_a])
    assert {:ok, %{revision: 1}} = Elzoo.DurableLog.Store.read(store, :head, [stream_b])

    # Tenant stream remains untouched.
    {:ok, tenant_stream} = CheckedCommand.stream("tenant-1")
    assert {:ok, %{revision: 0}} = Elzoo.DurableLog.Store.read(store, :head, [tenant_stream])

    # Resource reads and result/4 route to the resource stream.
    assert {:ok, %{resource: "res-a", revision: 1, fields: %{"v" => {:text, "a1"}}}} =
             CheckedCommand.resource(
               res_handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["res-a", "res-b"]},
               "res-a"
             )

    assert {:completed, %{revision: 1}} =
             CheckedCommand.result(
               res_handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               "res-a",
               {"tenant-1", "actor-1", "op-a1"}
             )

    assert {:unknown, :not_observed} =
             CheckedCommand.result(
               res_handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               "res-b",
               {"tenant-1", "actor-1", "op-a1"}
             )

    # ASK -> release/5 lifecycle on res-a.
    ask_ctx =
      context("res-a", 150, %{
        policy: policy(:ask),
        own: [%{target: "res-a", field: "v", value: {:text, "a2"}}]
      })

    assert {:approval_pending, %{key: key}} =
             CheckedCommand.execute(res_handle, ask_ctx, request("op-a2", "res-a", 1, "a2", 150))

    identity = {"tenant-1", "actor-1", "op-a2"}
    assert elem(key, 0) == Values.approval_owner(identity, stream_a)
    refute elem(key, 0) == Values.approval_owner(identity)

    # Start a second ASK with the same operation identity on res-b and grant the
    # reviewer authority over BOTH res-a and res-b.
    ask_ctx_b =
      context("res-b", 150, %{
        policy: policy(:ask),
        own: [%{target: "res-b", field: "v", value: {:text, "a2"}}]
      })

    assert {:approval_pending, %{key: key_b}} =
             CheckedCommand.execute(res_handle, ask_ctx_b, request("op-a2", "res-b", 1, "a2", 150))

    assert elem(key_b, 0) == Values.approval_owner(identity, stream_b)
    refute elem(key_b, 0) == elem(key, 0)

    release_ctx =
      Map.merge(ask_ctx, %{
        now: 160,
        approver: %{
          identity: "reviewer-1",
          authority: [
            %{target: "res-a", field: "v", value: {:text, "a2"}},
            %{target: "res-b", field: "v", value: {:text, "a2"}}
          ]
        },
        revoked: []
      })

    envelope = %{
      purpose: :command,
      tenant: "tenant-1",
      evidence: %{
        verifier: "command-reviewer",
        evidence_id: "ev-1",
        reviewer: "reviewer-1",
        request: key,
        decision: :approve,
        scope: :once,
        issued_at: 155,
        expiry: 50_000
      }
    }

    # Approval evidence issued for res-a cannot authorize res-b even with the same
    # operation_id and a reviewer holding authority over both resources.
    assert {:release_refused, :invalid_request} =
             CheckedCommand.release(res_handle, release_ctx, "res-b", identity, envelope)

    # Wrong arities fail closed across tenant/resource scopes.
    assert {:refused, :invalid_request} =
             CheckedCommand.result(res_handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    assert {:release_refused, :invalid_request} =
             CheckedCommand.release(res_handle, release_ctx, identity, envelope)

    assert {:error, :invalid_request} = CheckedCommand.maintain(res_handle, "tenant-1", 2_000)

    assert {:refused, :invalid_request} =
             CheckedCommand.result(
               tenant_handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               "res-a",
               identity
             )

    assert {:release_refused, :invalid_request} =
             CheckedCommand.release(tenant_handle, release_ctx, "res-a", identity, envelope)

    assert {:error, :invalid_request} =
             CheckedCommand.maintain(tenant_handle, "tenant-1", "res-a", 2_000)

    # Release via release/5 commits on res-a without touching res-b (res-b still at rev 2 from its ASK).
    assert {:completed, %{revision: 2}} =
             CheckedCommand.release(res_handle, release_ctx, "res-a", identity, envelope)

    assert {:ok, %{revision: 2}} = Elzoo.DurableLog.Store.read(store, :head, [stream_b])

    # Maintain res-a independently via maintain/4 (verifying checkpoint decode with stream-bound approval owner).
    assert 2 == ack_stream(store, stream_a)

    assert {:ok, %{checkpoint: 4, low_water: 4}} =
             CheckedCommand.maintain(res_handle, "tenant-1", "res-a", 2_000)

    # res-b is unaffected (still unmaintained at revision 2, low_water 0, and still pending approval).
    assert {:ok, %{revision: 2, low_water: 0}} =
             Elzoo.DurableLog.Store.read(store, :head, [stream_b])

    assert {:approval_pending, %{key: ^key_b}} =
             CheckedCommand.result(
               res_handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               "res-b",
               identity
             )
  end
end
