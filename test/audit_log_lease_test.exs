# SPDX-License-Identifier: Apache-2.0
Code.require_file("../pieces/state/audit-log/test/support/audit_log_test_helper.exs", __DIR__)

defmodule Elzoo.AuditLogLeaseTest.TestRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLogLeaseTest.AppRepo do
  use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
end

defmodule Elzoo.AuditLogLeaseTest do
  use ExUnit.Case, async: false
  alias Elzoo.AuditLog
  alias Elzoo.AuditLog.Harness
  alias Elzoo.AuditLogLeaseTest.{AppRepo, TestRepo}

  @a %{actor: "user:1", action: "refund.request", reason: "customer request"}

  setup_all do
    :ok = Harness.start!(TestRepo, 4)
    :ok = Harness.start_app!(AppRepo, 4)
    :ok
  end

  setup do
    install = Harness.install!(TestRepo, [])
    on_exit(fn -> Harness.drop!(TestRepo, install) end)
    Harness.grant_app!(TestRepo, install, [])
    install
  end

  test "AuditLog.bind/2 composes end-to-end with Elzoo.Lease (claim, write, renew, complete, multi-key sweep)",
       c do
    lease_fold = %{
      initial: 0,
      kinds:
        Map.merge(
          %{"work" => :state_bearing, "done" => :state_bearing},
          Elzoo.Lease.kinds()
        ),
      versions: [1],
      destinations: [],
      reduce: fn n, _, _, _ -> n + 1 end
    }

    lease_limits = %{max_record_bytes: 1_024, max_batch_size: 8, max_checkpoint_bytes: 10_000}

    lease_store =
      Elzoo.DurableLog.Postgres.store(AppRepo,
        prefix: c.prefix,
        fold: lease_fold,
        limits: lease_limits
      )

    {:ok, bound} = AuditLog.bind(lease_store, @a)

    assert {:ok, lease} =
             Elzoo.Lease.new(
               store: bound,
               fold: lease_fold,
               limits: lease_limits,
               clock: :store
             )

    # Single-key lifecycle: claim -> write -> renew -> complete
    assert {:held, h1} = Elzoo.Lease.claim(lease, "lease/k1", "holder-1", 60_000)
    assert {:held, h1} = Elzoo.Lease.write(lease, h1, [{"work", 1, "step-1"}])
    assert h1.live.revision == 2

    assert {:renewed, %{held: %{"lease/k1" => h2}}} =
             Elzoo.Lease.renew(lease, "holder-1", ["lease/k1"], 60_000)

    assert {:completed, done} = Elzoo.Lease.complete(lease, h2, [{"done", 1, "ok"}])
    assert done.revision == h2.live.revision + 2

    # Multi-key sweep (claim_expired) inside one transaction with attribution on every seized key.
    assert {:held, _} = Elzoo.Lease.claim(lease, "lease/s1", "old-1", 10)
    assert {:held, _} = Elzoo.Lease.claim(lease, "lease/s2", "old-2", 10)
    Process.sleep(30)

    assert {:claimed, %{held: seized, refused: %{}, skipped_locked: [], skipped: []}} =
             Elzoo.Lease.claim_expired(lease, "sweeper", 60_000, 10, ["lease/s1", "lease/s2"])

    assert Enum.sort(Enum.map(seized, & &1.live.key)) == ["lease/s1", "lease/s2"]

    # Every single lease operation and sweep row is captured in Carbonite with actor/action/reason.
    assert {:ok, txs} = AuditLog.read(TestRepo, c.carbonite, limit: 20)

    # 4 single-key ops (claim, write, renew, complete) + 2 initial claims + 1 atomic sweep tx = 7 txs
    assert length(txs) == 7

    for tx <- txs do
      assert tx.actor == "user:1"
      assert tx.action == "refund.request"
      assert tx.reason == "customer request"
    end

    # The final transaction is the atomic multi-key sweep containing both seized streams.
    sweep_tx = List.last(txs)
    sweep_streams = sweep_tx.changes |> Enum.map(& &1.stream) |> Enum.uniq() |> Enum.sort()
    assert sweep_streams == ["lease/s1", "lease/s2"]
    assert length(sweep_tx.changes) == 4

    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite)
    assert :ok = AuditLog.verify(AppRepo, c.prefix, c.carbonite, probe: true)
  end
end
