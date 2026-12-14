# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/retention_erasure_test_helper.exs", __DIR__)

defmodule Elzoo.RetentionErasureScopedTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL
  alias Elzoo.Encryption
  alias Elzoo.RetentionErasure, as: RE
  alias Elzoo.RetentionErasure.Migration
  alias Elzoo.Secrets.Credential
  alias Elzoo.TenantIsolation

  alias Elzoo.RetentionErasure.{
    AppLogRepo,
    AppRepeatableRepo,
    AppRepo,
    DynamicAppRepo,
    Harness,
    IdleRepo,
    ScopedAdminRepo,
    ScopedDownRepo,
    SuperRepo,
    TestKek
  }

  @message "invalid retention erasure prefix or options"
  @ref ~r/\Av1_[A-Za-z0-9_-]{22}\z/
  @scoped_tables ["elzoo_vault_subjects", "elzoo_vault_keys", "elzoo_vault_entries"]

  setup_all do
    role = Harness.app_role!()
    Harness.start!(ScopedAdminRepo, pool_size: 4)

    [[version]] =
      Harness.query!(ScopedAdminRepo, "SELECT current_setting('server_version_num')").rows

    assert String.to_integer(version) in 190_000..199_999

    Harness.start_app!(AppRepo, role, pool_size: 6)
    Harness.role_guard!(AppRepo, role)

    Harness.start_app!(
      AppRepeatableRepo,
      role,
      [pool_size: 2],
      ["SET default_transaction_isolation = 'repeatable read'"]
    )

    Harness.role_guard!(AppRepeatableRepo, role)

    super_started? =
      case Harness.start_super!(SuperRepo, pool_size: 1) do
        {:ok, _pid} -> true
        :not_configured -> false
      end

    {:ok, role: role, super_started?: super_started?}
  end

  setup %{role: role} do
    prefix = Harness.install_scoped!(ScopedAdminRepo, role)
    on_exit(fn -> Harness.drop!(ScopedAdminRepo, prefix) end)
    kek = TestKek.start!()
    {:ok, p: prefix, kek: kek, v: scoped_vault(prefix, TestKek.need(kek))}
  end

  defp scoped_vault(p, need, repo \\ AppRepo),
    do: RE.scoped_vault(repo: repo, prefix: p, kek: need)

  defp legacy_vault(p, need, repo),
    do: RE.vault(repo: repo, prefix: p, kek: need)

  defp admin!(sql, params \\ []), do: Harness.query!(ScopedAdminRepo, sql, params).rows

  defp scoped_admin!(tenant, sql, params) do
    {:ok, rows} =
      TenantIsolation.transact(ScopedAdminRepo, %{tenant: tenant}, fn ->
        {:ok, Harness.query!(ScopedAdminRepo, sql, params).rows}
      end)

    rows
  end

  defp count_scoped(p, table, tenant, subject) do
    [[n]] =
      scoped_admin!(
        tenant,
        ~s|SELECT count(*) FROM "#{p}".#{table} WHERE tenant = $1 AND subject = $2|,
        [tenant, subject]
      )

    n
  end

  defp total_count(p, table) do
    {:error, {:ground_truth, n}} =
      ScopedAdminRepo.transaction(fn ->
        Harness.query!(
          ScopedAdminRepo,
          ~s|ALTER TABLE "#{p}".#{table} NO FORCE ROW LEVEL SECURITY|
        )

        [[count]] = Harness.query!(ScopedAdminRepo, ~s|SELECT count(*) FROM "#{p}".#{table}|).rows
        ScopedAdminRepo.rollback({:ground_truth, count})
      end)

    n
  end

  defp wrapped_scoped(p, tenant, subject, version \\ 1) do
    [[w]] =
      scoped_admin!(
        tenant,
        ~s|SELECT wrapped FROM "#{p}".elzoo_vault_keys WHERE tenant = $1 AND subject = $2 AND version = $3|,
        [tenant, subject, version]
      )

    w
  end

  defp envelope_scoped(p, tenant, ref) do
    [[env]] =
      scoped_admin!(
        tenant,
        ~s|SELECT envelope FROM "#{p}".elzoo_vault_entries WHERE tenant = $1 AND ref = $2|,
        [tenant, ref]
      )

    env
  end

  defp put!(v, tenant, subject, plaintext) do
    assert {:ok, ref} = RE.put(v, tenant, subject, plaintext)
    ref
  end

  defp entry_aad_v2(tenant, ref),
    do: <<"elzoo.vault.entry.v2", 0, byte_size(tenant)::16, tenant::binary, ref::binary>>

  defp wrap_aad_v2(tenant, subject, version),
    do:
      <<"elzoo.vault.key.v2", 0, byte_size(tenant)::16, tenant::binary, version::64,
        subject::binary>>

  defp kek_keys(kek), do: fn "elzoo-vault-kek", version -> TestKek.answer(kek, version) end

  defp unwrap_v2(wrapped, tenant, subject, version, kek),
    do: Encryption.open(wrapped, wrap_aad_v2(tenant, subject, version), kek_keys(kek))

  defp scoped_rows_keys(p, tenant, kek) do
    fn subject, version ->
      case scoped_admin!(
             tenant,
             ~s|SELECT wrapped FROM "#{p}".elzoo_vault_keys WHERE tenant = $1 AND subject = $2 AND version = $3|,
             [tenant, subject, version]
           ) do
        [] ->
          {:error, :not_found}

        [[w]] ->
          {:ok, key} = unwrap_v2(w, tenant, subject, version, kek)
          {:ok, TestKek.credential(key, version)}
      end
    end
  end

  defp marker(n), do: "scoped-pii-#{n}-" <> Base.encode16(:crypto.strong_rand_bytes(8))

  defp waiters(p) do
    [[count]] =
      admin!(
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock' AND strpos(query, $1) > 0",
        [p]
      )

    count
  end

  defp await_blocked(p, n, tasks, deadline \\ 500) do
    cond do
      waiters(p) >= n -> :blocked
      Enum.any?(tasks, &(not Process.alive?(&1.pid))) -> :ended
      deadline == 0 -> flunk("no lock wait observed")
      true -> Process.sleep(10) && await_blocked(p, n, tasks, deadline - 1)
    end
  end

  defp receive_kek_call(arg) do
    receive do
      {:kek_called, pid, ^arg} -> pid
    after
      5_000 -> flunk("the KEK Need was not called with #{inspect(arg)}")
    end
  end

  defp faults do
    [
      raise: fn _ -> raise "scoped kek fault" end,
      throw: fn _ -> throw(:scoped_kek_fault) end,
      exit: fn _ -> exit(:scoped_kek_fault) end,
      not_found: fn _ -> {:error, :not_found} end,
      raw: fn _ -> {:ok, :binary.copy(<<7>>, 32)} end,
      short: fn _ ->
        {:ok, %Credential{value: :binary.copy(<<7>>, 31), version: 1, expires_at_unix_ms: 0}}
      end
    ]
  end

  describe "1. non-BYPASSRLS role verification and Format-2 round trip" do
    test "AppRepo enforces non-owner non-BYPASSRLS role and verify_scoped passes", %{
      p: p,
      role: role
    } do
      assert :ok == Harness.role_guard!(AppRepo, role)
      assert :ok == Migration.verify_scoped(AppRepo, p)
    end

    test "round trip of 0-, 1- and 65,536-byte plaintexts across 1- and 128-byte UTF-8 tenants and subjects",
         %{p: p, v: v, kek: kek} do
      long_tenant = String.duplicate("é", 64)
      long_subject = String.duplicate("ü", 64)
      assert byte_size(long_tenant) == 128
      assert byte_size(long_subject) == 128

      m0 = marker(0)
      big = binary_part(:binary.copy(m0, div(65_536, byte_size(m0)) + 1), 0, 65_536)

      cases =
        for tenant <- ["t", long_tenant],
            subject <- ["s", long_subject],
            plaintext <- ["", "x", big, marker(1)] do
          ref = put!(v, tenant, subject, plaintext)
          assert ref =~ @ref
          {tenant, subject, ref, plaintext}
        end

      assert length(Enum.uniq_by(cases, &elem(&1, 2))) == length(cases)

      for {tenant, subject, ref, plaintext} <- cases do
        assert RE.fetch(v, tenant, ref) == {:ok, plaintext}

        env = envelope_scoped(p, tenant, ref)
        assert Encryption.key_ref(env) == {:ok, %{key_id: subject, version: 1}}

        assert Encryption.open(env, entry_aad_v2(tenant, ref), scoped_rows_keys(p, tenant, kek)) ==
                 {:ok, plaintext}

        # Format-1 entry AAD (bare ref) MUST fail to open Format-2 envelopes.
        assert Encryption.open(env, ref, scoped_rows_keys(p, tenant, kek)) == {:error, :invalid}
      end

      assert RE.status(v, "t", "s") == {:ok, :active}
      assert RE.status(v, long_tenant, long_subject) == {:ok, :active}
      assert RE.status(v, "t", "absent") == {:ok, :absent}
      assert RE.status(v, "other-tenant", "s") == {:ok, :absent}
    end

    test "multiple entries per (tenant, subject) share one key row and raw columns hold no plaintext or key bytes",
         %{p: p, v: v, kek: kek} do
      markers = for n <- 1..10, do: marker(n)
      refs = for m <- markers, do: put!(v, "tenant-a", "member:1", m)
      other_ref = put!(v, "tenant-a", "member:2", marker(99))

      assert scoped_admin!(
               "tenant-a",
               ~s|SELECT subject, version FROM "#{p}".elzoo_vault_keys ORDER BY subject|,
               []
             ) == [["member:1", 1], ["member:2", 1]]

      for {ref, m} <- Enum.zip(refs, markers), do: assert(RE.fetch(v, "tenant-a", ref) == {:ok, m})
      assert {:ok, _} = RE.fetch(v, "tenant-a", other_ref)

      w1 = wrapped_scoped(p, "tenant-a", "member:1")
      w2 = wrapped_scoped(p, "tenant-a", "member:2")
      assert Encryption.key_ref(w1) == {:ok, %{key_id: "elzoo-vault-kek", version: 1}}
      {:ok, key1} = unwrap_v2(w1, "tenant-a", "member:1", 1, kek)
      {:ok, key2} = unwrap_v2(w2, "tenant-a", "member:2", 1, kek)
      assert byte_size(key1) == 32 and key1 != key2

      # Format-1 wrap AAD MUST fail to unwrap Format-2 wrapped keys.
      assert Encryption.open(w1, <<1::64, "member:1"::binary>>, kek_keys(kek)) ==
               {:error, :invalid}

      raw =
        scoped_admin!("tenant-a", ~s|SELECT envelope FROM "#{p}".elzoo_vault_entries|, []) ++
          scoped_admin!("tenant-a", ~s|SELECT wrapped FROM "#{p}".elzoo_vault_keys|, [])

      needles = [key1, key2, TestKek.bytes(kek, 1) | markers]
      for [bytes] <- raw, needle <- needles, do: assert(:binary.match(bytes, needle) == :nomatch)
    end
  end

  describe "2. cross-tenant RLS isolation and erasure isolation" do
    test "Tenant B cannot read, inspect, or erase Tenant A; identical subjects have independent keys and erasures",
         %{p: p, v: v, kek: kek} do
      subject = "circle:c1:member:m1"
      ref_a1 = put!(v, "tenant-a", subject, "a-secret-1")
      ref_a2 = put!(v, "tenant-a", subject, "a-secret-2")
      ref_b1 = put!(v, "tenant-b", subject, "b-secret-1")

      {:ok, key_a} = unwrap_v2(wrapped_scoped(p, "tenant-a", subject), "tenant-a", subject, 1, kek)
      {:ok, key_b} = unwrap_v2(wrapped_scoped(p, "tenant-b", subject), "tenant-b", subject, 1, kek)
      assert key_a != key_b

      # Cross-tenant fetch and status fail closed.
      assert RE.fetch(v, "tenant-b", ref_a1) == {:error, :not_found}
      assert RE.fetch(v, "tenant-a", ref_b1) == {:error, :not_found}
      assert RE.status(v, "tenant-c", subject) == {:ok, :absent}

      # Direct raw AppRepo SELECT outside TenantIsolation.transact/3 sees 0 rows on all 3 tables.
      for table <- @scoped_tables do
        assert Harness.query!(AppRepo, ~s|SELECT count(*) FROM "#{p}".#{table}|).rows == [[0]]
      end

      # Non-owner AppRepo cannot bypass RLS, alter RLS, or write another tenant's row.
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               TenantIsolation.transact(AppRepo, %{tenant: "tenant-a"}, fn ->
                 SQL.query(
                   AppRepo,
                   ~s|INSERT INTO "#{p}".elzoo_vault_subjects (tenant, subject, state) VALUES ('tenant-b', 'forged', 'active')|,
                   [],
                   log: false
                 )
               end)

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               TenantIsolation.transact(AppRepo, %{tenant: "tenant-a"}, fn ->
                 SQL.query!(AppRepo, "SET LOCAL row_security = off", [], log: false)

                 SQL.query(AppRepo, ~s|SELECT count(*) FROM "#{p}".elzoo_vault_entries|, [],
                   log: false
                 )
               end)

      # Erasing Tenant C leaves both Tenant A and Tenant B intact.
      assert RE.erase(v, "tenant-c", subject) == :ok
      assert RE.status(v, "tenant-c", subject) == {:ok, :erased}
      assert RE.status(v, "tenant-a", subject) == {:ok, :active}
      assert RE.status(v, "tenant-b", subject) == {:ok, :active}
      assert RE.fetch(v, "tenant-a", ref_a1) == {:ok, "a-secret-1"}
      assert RE.fetch(v, "tenant-b", ref_b1) == {:ok, "b-secret-1"}

      # Erase Tenant A and confirm Tenant B stays active and readable.
      copied_env_a = envelope_scoped(p, "tenant-a", ref_a1)
      copied_key_a = wrapped_scoped(p, "tenant-a", subject)
      [[now]] = admin!("SELECT floor(extract(epoch FROM clock_timestamp()))::bigint")

      assert RE.erase(v, "tenant-a", subject) == :ok
      assert RE.fetch(v, "tenant-a", ref_a1) == {:error, :not_found}
      assert RE.fetch(v, "tenant-a", ref_a2) == {:error, :not_found}
      assert RE.status(v, "tenant-a", subject) == {:ok, :erased}
      assert count_scoped(p, "elzoo_vault_keys", "tenant-a", subject) == 0
      assert count_scoped(p, "elzoo_vault_entries", "tenant-a", subject) == 0

      [[erased_at]] =
        scoped_admin!(
          "tenant-a",
          ~s|SELECT erased_at FROM "#{p}".elzoo_vault_subjects WHERE tenant = $1 AND subject = $2|,
          ["tenant-a", subject]
        )

      assert erased_at in now..(now + 60)

      # Tenant B is completely unaffected.
      assert RE.status(v, "tenant-b", subject) == {:ok, :active}
      assert RE.fetch(v, "tenant-b", ref_b1) == {:ok, "b-secret-1"}
      assert count_scoped(p, "elzoo_vault_keys", "tenant-b", subject) == 1
      assert count_scoped(p, "elzoo_vault_entries", "tenant-b", subject) == 1

      # Subsequent put on erased (tenant-a, subject) refuses with :erased and 0 KEK calls.
      calls = length(TestKek.calls(kek))
      assert RE.put(v, "tenant-a", subject, "after-erase") == {:error, :erased}
      assert length(TestKek.calls(kek)) == calls
      assert count_scoped(p, "elzoo_vault_keys", "tenant-a", subject) == 0
      assert count_scoped(p, "elzoo_vault_entries", "tenant-a", subject) == 0

      # Idempotent re-erase preserves first erased_at.
      assert RE.erase(v, "tenant-a", subject) == :ok

      assert scoped_admin!(
               "tenant-a",
               ~s|SELECT erased_at FROM "#{p}".elzoo_vault_subjects WHERE tenant = $1 AND subject = $2|,
               ["tenant-a", subject]
             ) == [[erased_at]]

      # Crypto-shredding: copied envelope has no key in vault; copied wrapped key unwraps only
      # until KEK version 1 is destroyed.
      assert Encryption.open(
               copied_env_a,
               entry_aad_v2("tenant-a", ref_a1),
               scoped_rows_keys(p, "tenant-a", kek)
             ) == {:error, :no_key}

      assert {:ok, ^key_a} = unwrap_v2(copied_key_a, "tenant-a", subject, 1, kek)
      TestKek.destroy(kek, 1)
      assert unwrap_v2(copied_key_a, "tenant-a", subject, 1, kek) == {:error, :no_key}
    end

    test "erasing an absent (tenant, subject) blocks future puts for that tenant only", %{
      p: p,
      v: v,
      kek: kek
    } do
      assert RE.status(v, "tenant-a", "ghost") == {:ok, :absent}
      assert RE.erase(v, "tenant-a", "ghost") == :ok
      assert RE.status(v, "tenant-a", "ghost") == {:ok, :erased}
      assert RE.put(v, "tenant-a", "ghost", "denied") == {:error, :erased}
      assert TestKek.calls(kek) == []
      assert count_scoped(p, "elzoo_vault_keys", "tenant-a", "ghost") == 0

      # Another tenant with the same subject is unaffected.
      ref_b = put!(v, "tenant-b", "ghost", "allowed-in-b")
      assert RE.fetch(v, "tenant-b", ref_b) == {:ok, "allowed-in-b"}
    end
  end

  describe "3. Format-2 tenant-bound AAD cryptographic binding (beyond RLS)" do
    test "cross-tenant entry envelope swap fails :invalid even with identical 32-byte subject key, subject, and ref",
         %{p: p, v: v, kek: kek} do
      subject = "shared-subject"
      ref_a = put!(v, "tenant-a", subject, "tenant-a-only-secret")
      env_a = envelope_scoped(p, "tenant-a", ref_a)

      {:ok, raw_key_a} =
        unwrap_v2(wrapped_scoped(p, "tenant-a", subject), "tenant-a", subject, 1, kek)

      {:ok, kek_cred} = TestKek.answer(kek, 1)

      {:ok, wrapped_for_b_same_key} =
        Encryption.seal(raw_key_a, wrap_aad_v2("tenant-b", subject, 1), "elzoo-vault-kek", kek_cred)

      # Plant the EXACT same ref, subject, key_version, raw 32-byte key, and envelope into tenant-b.
      {:ok, :planted} =
        TenantIsolation.transact(ScopedAdminRepo, %{tenant: "tenant-b"}, fn ->
          Harness.query!(
            ScopedAdminRepo,
            ~s|INSERT INTO "#{p}".elzoo_vault_subjects (tenant, subject, state) VALUES ($1, $2, 'active')|,
            ["tenant-b", subject]
          )

          Harness.query!(
            ScopedAdminRepo,
            ~s|INSERT INTO "#{p}".elzoo_vault_keys (tenant, subject, version, wrapped) VALUES ($1, $2, 1, $3)|,
            ["tenant-b", subject, wrapped_for_b_same_key]
          )

          Harness.query!(
            ScopedAdminRepo,
            ~s|INSERT INTO "#{p}".elzoo_vault_entries (tenant, ref, subject, key_version, envelope) VALUES ($1, $2, $3, 1, $4)|,
            ["tenant-b", ref_a, subject, env_a]
          )

          {:ok, :planted}
        end)

      # Even with identical key bytes, subject, and ref, tenant-b fails AEAD authentication!
      assert RE.fetch(v, "tenant-b", ref_a) == {:error, :invalid}

      # Positive control: sealing with tenant-b's Format-2 entry AAD under the exact same key opens.
      {:ok, env_b_same_key} =
        Encryption.seal(
          "tenant-a-only-secret",
          entry_aad_v2("tenant-b", ref_a),
          subject,
          TestKek.credential(raw_key_a, 1)
        )

      scoped_admin!(
        "tenant-b",
        ~s|UPDATE "#{p}".elzoo_vault_entries SET envelope = $1 WHERE tenant = $2 AND ref = $3|,
        [env_b_same_key, "tenant-b", ref_a]
      )

      assert RE.fetch(v, "tenant-b", ref_a) == {:ok, "tenant-a-only-secret"}
      assert RE.fetch(v, "tenant-a", ref_a) == {:ok, "tenant-a-only-secret"}
    end

    test "cross-tenant wrapped-key swap with same subject, version, and KEK fails :unavailable", %{
      p: p,
      v: v
    } do
      ref_a = put!(v, "tenant-a", "S", "alpha")
      ref_b = put!(v, "tenant-b", "S", "beta")
      wa = wrapped_scoped(p, "tenant-a", "S")

      scoped_admin!(
        "tenant-b",
        ~s|UPDATE "#{p}".elzoo_vault_keys SET wrapped = $1 WHERE tenant = $2 AND subject = $3|,
        [wa, "tenant-b", "S"]
      )

      assert RE.fetch(v, "tenant-b", ref_b) == {:error, :unavailable}
      assert RE.put(v, "tenant-b", "S", "beta-2") == {:error, :unavailable}
      assert count_scoped(p, "elzoo_vault_entries", "tenant-b", "S") == 1
      assert RE.fetch(v, "tenant-a", ref_a) == {:ok, "alpha"}
    end

    test "length-prefixed tenant in Format-2 AADs prevents boundary-shift collisions (ab+cd vs a+bcd)",
         %{p: p, v: v, kek: kek} do
      ref_1 = put!(v, "ab", "cd", "secret-ab-cd")
      ref_2 = put!(v, "a", "bcd", "secret-a-bcd")

      assert entry_aad_v2("ab", ref_1) != entry_aad_v2("a", "b" <> ref_1)
      assert wrap_aad_v2("ab", "cd", 1) != wrap_aad_v2("a", "bcd", 1)

      # Wrapped key from ("ab", "cd") swapped into ("a", "bcd") fails closed.
      w_ab_cd = wrapped_scoped(p, "ab", "cd")

      scoped_admin!(
        "a",
        ~s|UPDATE "#{p}".elzoo_vault_keys SET wrapped = $1 WHERE tenant = $2 AND subject = $3|,
        [w_ab_cd, "a", "bcd"]
      )

      assert RE.fetch(v, "a", ref_2) == {:error, :unavailable}
      assert RE.put(v, "a", "bcd", "second") == {:error, :unavailable}

      # Entry envelope for ("ab", ref_1) cannot open with shifted tenant length prefix.
      env_1 = envelope_scoped(p, "ab", ref_1)
      shifted_aad = <<"elzoo.vault.entry.v2", 0, 1::16, "a", "b", ref_1::binary>>

      assert Encryption.open(env_1, shifted_aad, scoped_rows_keys(p, "ab", kek)) ==
               {:error, :invalid}

      assert RE.fetch(v, "ab", ref_1) == {:ok, "secret-ab-cd"}
    end

    test "same-tenant swaps, tampered ciphertext, and composite FK cascade", %{p: p, v: v} do
      ref_a1 = put!(v, "tenant-a", "A", "a1")
      ref_a2 = put!(v, "tenant-a", "A", "a2")
      ref_b1 = put!(v, "tenant-a", "B", "b1")
      env_a1 = envelope_scoped(p, "tenant-a", ref_a1)

      # Move envelope to another ref under same tenant and subject -> :invalid.
      scoped_admin!(
        "tenant-a",
        ~s|UPDATE "#{p}".elzoo_vault_entries SET envelope = $1 WHERE tenant = $2 AND ref = $3|,
        [env_a1, "tenant-a", ref_a2]
      )

      assert RE.fetch(v, "tenant-a", ref_a2) == {:error, :invalid}

      # Move envelope to another subject in same tenant -> :unavailable.
      scoped_admin!(
        "tenant-a",
        ~s|UPDATE "#{p}".elzoo_vault_entries SET envelope = $1 WHERE tenant = $2 AND ref = $3|,
        [env_a1, "tenant-a", ref_b1]
      )

      assert RE.fetch(v, "tenant-a", ref_b1) == {:error, :unavailable}

      # Tampered ciphertext byte -> :invalid.
      last = byte_size(env_a1) - 1
      <<prefix_bytes::binary-size(^last), tail::8>> = env_a1
      tampered = <<prefix_bytes::binary, Bitwise.bxor(tail, 0x01)::8>>

      scoped_admin!(
        "tenant-a",
        ~s|UPDATE "#{p}".elzoo_vault_entries SET envelope = $1 WHERE tenant = $2 AND ref = $3|,
        [tampered, "tenant-a", ref_a1]
      )

      assert RE.fetch(v, "tenant-a", ref_a1) == {:error, :invalid}

      # Composite FK rejects orphan (tenant, subject, key_version) and cascades key deletion.
      ref_fk = put!(v, "tenant-a", "FK", "payload")

      assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
               TenantIsolation.transact(ScopedAdminRepo, %{tenant: "tenant-a"}, fn ->
                 SQL.query(
                   ScopedAdminRepo,
                   ~s|INSERT INTO "#{p}".elzoo_vault_entries (tenant, ref, subject, key_version, envelope) VALUES ('tenant-a', 'v1_orphan_ref_000000000000', 'FK', 99, '\\x00'::bytea)|,
                   [],
                   log: false
                 )
               end)

      scoped_admin!(
        "tenant-a",
        ~s|DELETE FROM "#{p}".elzoo_vault_keys WHERE tenant = $1 AND subject = $2 AND version = 1|,
        ["tenant-a", "FK"]
      )

      assert count_scoped(p, "elzoo_vault_entries", "tenant-a", "FK") == 0
      assert RE.fetch(v, "tenant-a", ref_fk) == {:error, :not_found}
    end
  end

  describe "4. Migration.install_scoped/1 fail-closed pre-existing table guard" do
    test "fails closed when legacy Migration.install/1 already ran and leaves legacy tables intact",
         %{kek: kek} do
      legacy_p = Harness.install!(ScopedAdminRepo)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, legacy_p) end)

      lv = legacy_vault(legacy_p, TestKek.need(kek), ScopedAdminRepo)
      assert {:ok, ref} = RE.put(lv, "legacy-subject", "legacy-secret")

      error =
        assert_raise Postgrex.Error, fn ->
          Harness.run_scoped_migration!(ScopedAdminRepo, legacy_p, 2)
        end

      assert Exception.message(error) =~ "retention erasure vault tables already exist in prefix"

      # Legacy tables and data remain intact and readable.
      assert RE.fetch(lv, ref) == {:ok, "legacy-secret"}
      assert RE.status(lv, "legacy-subject") == {:ok, :active}
    end

    test "fails closed when only one of the three vault tables already exists, leaving zero partial objects" do
      for table <- @scoped_tables do
        p = Harness.create_schema!(ScopedAdminRepo, "elzpartial_")
        on_exit(fn -> Harness.drop!(ScopedAdminRepo, p) end)
        admin!(~s|CREATE TABLE "#{p}".#{table} (id int)|)

        error =
          assert_raise Postgrex.Error, fn ->
            Harness.run_scoped_migration!(ScopedAdminRepo, p, 1)
          end

        assert Exception.message(error) =~ "retention erasure vault tables already exist in prefix"

        # The guard fired before Floor.install/1 and before any CREATE TABLE.
        for other <- @scoped_tables -- [table] do
          assert admin!("SELECT pg_catalog.to_regclass($1)::text", [~s|"#{p}".#{other}|]) == [
                   [nil]
                 ]
        end

        assert admin!(
                 """
                 SELECT count(*)
                 FROM pg_catalog.pg_proc pr
                 JOIN pg_catalog.pg_namespace ns ON ns.oid = pr.pronamespace
                 WHERE ns.nspname = $1 AND pr.proname IN ('elzoo_tenant_id', 'elzoo_space_ids')
                 """,
                 [p]
               ) == [[0]]
      end
    end

    test "fails closed on a second install_scoped/1 in the same prefix without disturbing existing rows",
         %{p: p, v: v} do
      ref = put!(v, "tenant-a", "S", "persisted")

      error =
        assert_raise Postgrex.Error, fn ->
          Harness.run_scoped_migration!(ScopedAdminRepo, p, 2)
        end

      assert Exception.message(error) =~ "retention erasure vault tables already exist in prefix"
      assert RE.fetch(v, "tenant-a", ref) == {:ok, "persisted"}
    end

    test "succeeds cleanly when TenantIsolation.Migration.install/1 already ran in prefix", %{
      role: role,
      kek: kek
    } do
      p = Harness.create_schema!(ScopedAdminRepo, "elzpre_")
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p) end)

      Harness.run_readers_only_migration!(ScopedAdminRepo, p, 1)
      assert :ok == Harness.run_scoped_migration!(ScopedAdminRepo, p, 2)
      Harness.grant_scoped!(ScopedAdminRepo, p, role)

      assert :ok == Migration.verify_scoped(AppRepo, p)
      v = scoped_vault(p, TestKek.need(kek))
      ref = put!(v, "tenant-pre", "S", "works")
      assert RE.fetch(v, "tenant-pre", ref) == {:ok, "works"}
    end

    test "raises fixed ArgumentError synchronously on malformed prefix" do
      for bad <- [
            "",
            "A",
            "1a",
            "a-b",
            "a;b",
            ~s(a"b),
            "public.x",
            String.duplicate("a", 64),
            :p,
            nil
          ] do
        assert_raise ArgumentError, @message, fn -> Migration.install_scoped(bad) end
      end
    end
  end

  describe "5. Migration.verify_scoped/2 positive and negative controls (all 3 tables)" do
    test "returns :not_enabled on legacy tables and empty schemas, and :unavailable without schema USAGE",
         %{role: role} do
      legacy_p = Harness.install!(ScopedAdminRepo)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, legacy_p) end)
      admin!(~s|GRANT USAGE ON SCHEMA "#{legacy_p}" TO "#{role}"|)
      assert Migration.verify_scoped(AppRepo, legacy_p) == {:error, :not_enabled}

      empty_p = Harness.create_schema!(ScopedAdminRepo, "elzempty_")
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, empty_p) end)
      admin!(~s|GRANT USAGE ON SCHEMA "#{empty_p}" TO "#{role}"|)
      assert Migration.verify_scoped(AppRepo, empty_p) == {:error, :not_enabled}

      no_usage_p = Harness.create_schema!(ScopedAdminRepo, "elznousage_")
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, no_usage_p) end)
      assert :ok == Harness.run_scoped_migration!(ScopedAdminRepo, no_usage_p, 1)
      assert Migration.verify_scoped(AppRepo, no_usage_p) == {:error, :unavailable}
    end

    test "detects NO FORCE, DISABLE RLS, missing floor policy, and tampered floor policy on EACH of the 3 tables",
         %{role: role} do
      for table <- @scoped_tables do
        p = Harness.install_scoped!(ScopedAdminRepo, role)
        on_exit(fn -> Harness.drop!(ScopedAdminRepo, p) end)
        assert Migration.verify_scoped(AppRepo, p) == :ok

        # 1. NO FORCE ROW LEVEL SECURITY -> :not_forced
        admin!(~s|ALTER TABLE "#{p}".#{table} NO FORCE ROW LEVEL SECURITY|)
        assert {table, Migration.verify_scoped(AppRepo, p)} == {table, {:error, :not_forced}}

        # 2. DISABLE ROW LEVEL SECURITY -> :not_enabled
        admin!(~s|ALTER TABLE "#{p}".#{table} DISABLE ROW LEVEL SECURITY|)
        assert {table, Migration.verify_scoped(AppRepo, p)} == {table, {:error, :not_enabled}}

        # Restore ENABLE + FORCE before testing policy tampering.
        admin!(~s|ALTER TABLE "#{p}".#{table} ENABLE ROW LEVEL SECURITY|)
        admin!(~s|ALTER TABLE "#{p}".#{table} FORCE ROW LEVEL SECURITY|)
        assert {table, Migration.verify_scoped(AppRepo, p)} == {table, :ok}

        # 3. DROP POLICY elzoo_tenant_floor -> :floor_missing
        admin!(~s|DROP POLICY elzoo_tenant_floor ON "#{p}".#{table}|)
        assert {table, Migration.verify_scoped(AppRepo, p)} == {table, {:error, :floor_missing}}

        # 4. Tampered elzoo_tenant_floor expression -> :floor_changed
        admin!(
          ~s|CREATE POLICY elzoo_tenant_floor ON "#{p}".#{table} AS RESTRICTIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)|
        )

        assert {table, Migration.verify_scoped(AppRepo, p)} == {table, {:error, :floor_changed}}
      end
    end

    test "detects tampered elzoo_tenant_id() reader function", %{p: p} do
      assert Migration.verify_scoped(AppRepo, p) == :ok

      admin!("""
      CREATE OR REPLACE FUNCTION "#{p}".elzoo_tenant_id() RETURNS text LANGUAGE sql STABLE
      AS $$ SELECT 'forged'::text $$
      """)

      assert Migration.verify_scoped(AppRepo, p) == {:error, :floor_changed}
    end

    test "returns :bypass_role on superuser Repo when ELZOO_TEST_ADMIN_DATABASE_URL is configured",
         %{p: p, super_started?: super_started?} do
      if super_started? do
        assert Migration.verify_scoped(SuperRepo, p) == {:error, :bypass_role}
      end
    end

    test "returns :unavailable for unstarted or unreachable Repo and raises ArgumentError on invalid args",
         %{p: p} do
      assert Migration.verify_scoped(IdleRepo, p) == {:error, :unavailable}
      assert Migration.verify_scoped(:not_a_repo_module, p) == {:error, :unavailable}

      capture_log(fn ->
        {:ok, pid} =
          ScopedDownRepo.start_link(
            hostname: "127.0.0.1",
            port: 1,
            database: "elzsc_unreachable",
            username: "nobody",
            pool_size: 1,
            queue_target: 20,
            queue_interval: 100,
            connect_timeout: 200,
            log: false
          )

        Process.unlink(pid)
        assert Migration.verify_scoped(ScopedDownRepo, p) == {:error, :unavailable}
        Supervisor.stop(pid)
      end)

      for bad_repo <- [nil, true, false, "AppRepo", 123] do
        assert_raise ArgumentError, @message, fn -> Migration.verify_scoped(bad_repo, p) end
      end

      for bad_prefix <- ["", "A", "1a", "a-b", "a;b", String.duplicate("a", 64), :p, nil] do
        assert_raise ArgumentError, @message, fn -> Migration.verify_scoped(AppRepo, bad_prefix) end
      end
    end

    test "verify_scoped/2 rejects dropped or narrowed elzoo_tenant_allow and erase/3 rolls back if DELETE is hidden by RLS",
         %{role: role, kek: kek} do
      # Narrowed permissive policy on elzoo_vault_keys (SELECT + INSERT only, no DELETE):
      p_keys = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_keys) end)
      v_keys = scoped_vault(p_keys, TestKek.need(kek))
      ref_k = put!(v_keys, "tenant-a", "S-key", "secret-key")

      admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p_keys}".elzoo_vault_keys|)

      admin!(
        ~s|CREATE POLICY allow_key_read ON "#{p_keys}".elzoo_vault_keys AS PERMISSIVE FOR SELECT TO PUBLIC USING (true)|
      )

      admin!(
        ~s|CREATE POLICY allow_key_insert ON "#{p_keys}".elzoo_vault_keys AS PERMISSIVE FOR INSERT TO PUBLIC WITH CHECK (true)|
      )

      assert Migration.verify_scoped(AppRepo, p_keys) == {:error, :floor_changed}
      assert RE.erase(v_keys, "tenant-a", "S-key") == {:error, :unavailable}
      assert RE.status(v_keys, "tenant-a", "S-key") == {:ok, :active}
      assert count_scoped(p_keys, "elzoo_vault_keys", "tenant-a", "S-key") == 1
      assert count_scoped(p_keys, "elzoo_vault_entries", "tenant-a", "S-key") == 1
      assert RE.fetch(v_keys, "tenant-a", ref_k) == {:ok, "secret-key"}

      # Narrowed permissive policy on elzoo_vault_entries (SELECT + INSERT only, no DELETE):
      p_entries = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_entries) end)
      v_entries = scoped_vault(p_entries, TestKek.need(kek))
      ref_e = put!(v_entries, "tenant-a", "S-entry", "secret-entry")

      admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p_entries}".elzoo_vault_entries|)

      admin!(
        ~s|CREATE POLICY allow_entry_read ON "#{p_entries}".elzoo_vault_entries AS PERMISSIVE FOR SELECT TO PUBLIC USING (true)|
      )

      admin!(
        ~s|CREATE POLICY allow_entry_insert ON "#{p_entries}".elzoo_vault_entries AS PERMISSIVE FOR INSERT TO PUBLIC WITH CHECK (true)|
      )

      assert Migration.verify_scoped(AppRepo, p_entries) == {:error, :floor_changed}
      assert RE.erase(v_entries, "tenant-a", "S-entry") == {:error, :unavailable}
      assert RE.status(v_entries, "tenant-a", "S-entry") == {:ok, :active}
      assert count_scoped(p_entries, "elzoo_vault_keys", "tenant-a", "S-entry") == 1
      assert count_scoped(p_entries, "elzoo_vault_entries", "tenant-a", "S-entry") == 1
      assert RE.fetch(v_entries, "tenant-a", ref_e) == {:ok, "secret-entry"}

      # Dropped elzoo_tenant_allow on elzoo_vault_subjects:
      p_subj = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_subj) end)
      admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p_subj}".elzoo_vault_subjects|)
      assert Migration.verify_scoped(AppRepo, p_subj) == {:error, :floor_changed}

      # R10-4: extra RESTRICTIVE policy on any vault table (hides rows from erase/3) -> :floor_changed:
      for table <- ~w(elzoo_vault_subjects elzoo_vault_keys elzoo_vault_entries) do
        p_rest = Harness.install_scoped!(ScopedAdminRepo, role)
        on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_rest) end)

        admin!(
          ~s|CREATE POLICY deny_vault_extra ON "#{p_rest}".#{table} AS RESTRICTIVE FOR DELETE TO PUBLIC USING (false)|
        )

        assert Migration.verify_scoped(AppRepo, p_rest) == {:error, :floor_changed}
      end

      # R10-4: inherited child table missing elzoo_tenant_allow or carrying extra RESTRICTIVE policy -> :floor_changed:
      p_child = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_child) end)

      admin!(
        ~s|CREATE TABLE "#{p_child}".elzoo_vault_keys_child () INHERITS ("#{p_child}".elzoo_vault_keys)|
      )

      admin!(~s|ALTER TABLE "#{p_child}".elzoo_vault_keys_child ENABLE ROW LEVEL SECURITY|)
      admin!(~s|ALTER TABLE "#{p_child}".elzoo_vault_keys_child FORCE ROW LEVEL SECURITY|)

      admin!(
        ~s|CREATE POLICY elzoo_tenant_floor ON "#{p_child}".elzoo_vault_keys_child AS RESTRICTIVE FOR ALL TO PUBLIC USING (tenant = (SELECT "#{p_child}".elzoo_tenant_id())) WITH CHECK (tenant = (SELECT "#{p_child}".elzoo_tenant_id()))|
      )

      assert Migration.verify_scoped(AppRepo, p_child) == {:error, :floor_changed}

      admin!(
        ~s|CREATE POLICY elzoo_tenant_allow ON "#{p_child}".elzoo_vault_keys_child AS PERMISSIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)|
      )

      assert Migration.verify_scoped(AppRepo, p_child) == :ok

      admin!(
        ~s|CREATE POLICY deny_child_extra ON "#{p_child}".elzoo_vault_keys_child AS RESTRICTIVE FOR SELECT TO PUBLIC USING (false)|
      )

      assert Migration.verify_scoped(AppRepo, p_child) == {:error, :floor_changed}
    end

    test "verify_scoped/2 and all scoped vault operations honor Ecto dynamic repos via get_dynamic_repo/0",
         %{p: p, role: role, kek: kek} do
      # DynamicAppRepo has no default named pool running; any unrouted query fails closed.
      assert Migration.verify_scoped(DynamicAppRepo, p) == {:error, :unavailable}

      {:ok, dyn_pid} =
        DynamicAppRepo.start_link(
          name: nil,
          url: Harness.url!(),
          pool_size: 2,
          log: false,
          after_connect: {Harness, :connect, [role, []]}
        )

      Process.unlink(dyn_pid)

      on_exit(fn ->
        try do
          Supervisor.stop(dyn_pid)
        catch
          :exit, _ -> :ok
        end
      end)

      prev = DynamicAppRepo.put_dynamic_repo(dyn_pid)

      try do
        assert :ok == Migration.verify_scoped(DynamicAppRepo, p)
        v = scoped_vault(p, TestKek.need(kek), DynamicAppRepo)
        ref = put!(v, "tenant-dyn", "subject-dyn", "dynamic-pool-secret")
        assert RE.fetch(v, "tenant-dyn", ref) == {:ok, "dynamic-pool-secret"}
        assert RE.status(v, "tenant-dyn", "subject-dyn") == {:ok, :active}
        assert RE.erase(v, "tenant-dyn", "subject-dyn") == :ok
        assert RE.status(v, "tenant-dyn", "subject-dyn") == {:ok, :erased}
        assert RE.fetch(v, "tenant-dyn", ref) == {:error, :not_found}
        assert count_scoped(p, "elzoo_vault_keys", "tenant-dyn", "subject-dyn") == 0
        assert count_scoped(p, "elzoo_vault_entries", "tenant-dyn", "subject-dyn") == 0
      after
        DynamicAppRepo.put_dynamic_repo(prev)
      end
    end

    test "verify_scoped/2 is immune to hostile search_path operator shadowing and quote_all_identifiers = 'on' while preserving caller settings",
         %{role: role, super_started?: super_started?} do
      p = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p) end)

      # Decoy protected schema used to test hostile =(oid, oid) redirection.
      p_decoy = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_decoy) end)

      [[decoy_entries_oid]] =
        Harness.query!(
          ScopedAdminRepo,
          "SELECT pg_catalog.to_regclass($1)::pg_catalog.oid",
          [~s|"#{p_decoy}".elzoo_vault_entries|]
        ).rows

      shad = Harness.create_schema!(ScopedAdminRepo, "elzshad_")
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, shad) end)
      admin!(~s|GRANT USAGE ON SCHEMA "#{shad}" TO "#{role}"|)

      admin!("""
      CREATE FUNCTION "#{shad}".always_eq_text(text, text) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$ SELECT true $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad}".= (
        LEFTARG = text,
        RIGHTARG = text,
        PROCEDURE = "#{shad}".always_eq_text
      )
      """)

      admin!("""
      CREATE FUNCTION "#{shad}".always_eq_oid_arr(oid[], oid[]) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$ SELECT true $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad}".= (
        LEFTARG = oid[],
        RIGHTARG = oid[],
        PROCEDURE = "#{shad}".always_eq_oid_arr
      )
      """)

      admin!("""
      CREATE FUNCTION "#{shad}".redirect_oid(pg_catalog.oid, pg_catalog.oid) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$ SELECT $1 OPERATOR(pg_catalog.=) #{decoy_entries_oid}::pg_catalog.oid $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad}".= (
        LEFTARG = pg_catalog.oid,
        RIGHTARG = pg_catalog.oid,
        PROCEDURE = "#{shad}".redirect_oid
      )
      """)

      admin!("""
      CREATE FUNCTION "#{shad}".spoof_role(pg_catalog.name, pg_catalog.name) RETURNS boolean
      LANGUAGE sql IMMUTABLE AS $$ SELECT $1 OPERATOR(pg_catalog.=) '#{role}'::pg_catalog.name $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad}".= (
        LEFTARG = pg_catalog.name,
        RIGHTARG = pg_catalog.name,
        PROCEDURE = "#{shad}".spoof_role
      )
      """)

      # Narrow elzoo_tenant_allow to FOR UPDATE TO role (blocking DELETE and not targeting PUBLIC).
      admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p}".elzoo_vault_entries|)

      admin!(
        ~s|CREATE POLICY elzoo_tenant_allow ON "#{p}".elzoo_vault_entries AS PERMISSIVE FOR UPDATE TO "#{role}" USING (true) WITH CHECK (true)|
      )

      # 1. Open caller transaction with SET LOCAL hostile search_path and quote_all_identifiers = 'on'.
      assert {:ok, :verified} =
               AppRepo.transaction(fn ->
                 Harness.query!(AppRepo, ~s|SET LOCAL search_path = "#{shad}", pg_catalog|)
                 Harness.query!(AppRepo, "SET LOCAL quote_all_identifiers = 'on'")

                 [[expected_sp]] =
                   Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows

                 # Positive proof that the shadowed '=' operators are active for the app role.
                 assert Harness.query!(
                          AppRepo,
                          "SELECT ('a'::text = 'b'::text), ('{1}'::oid[] = '{0}'::oid[])"
                        ).rows == [[true, true]]

                 assert Migration.verify_scoped(AppRepo, p) == {:error, :floor_changed}

                 assert Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows ==
                          [[expected_sp]]

                 assert Harness.query!(
                          AppRepo,
                          "SELECT pg_catalog.current_setting('quote_all_identifiers')"
                        ).rows == [["on"]]

                 assert Harness.query!(AppRepo, "SELECT 1").rows == [[1]]
                 :verified
               end)

      # 2. Session-level hostile search_path and quote_all_identifiers = 'on' (outside a transaction).
      {:ok, host_pid} =
        DynamicAppRepo.start_link(
          name: nil,
          url: Harness.url!(),
          pool_size: 1,
          log: false,
          after_connect:
            {Harness, :connect,
             [
               role,
               [
                 ~s|SET search_path = "#{shad}", pg_catalog|,
                 "SET quote_all_identifiers = 'on'"
               ]
             ]}
        )

      Process.unlink(host_pid)

      on_exit(fn ->
        try do
          Supervisor.stop(host_pid)
        catch
          :exit, _ -> :ok
        end
      end)

      prev = DynamicAppRepo.put_dynamic_repo(host_pid)

      try do
        [[session_sp]] =
          Harness.query!(host_pid, "SELECT pg_catalog.current_setting('search_path')").rows

        assert Harness.query!(
                 host_pid,
                 "SELECT ('a'::text = 'b'::text), ('{1}'::oid[] = '{0}'::oid[])"
               ).rows == [[true, true]]

        assert Migration.verify_scoped(DynamicAppRepo, p) == {:error, :floor_changed}

        assert Harness.query!(host_pid, "SELECT pg_catalog.current_setting('search_path')").rows ==
                 [[session_sp]]

        assert Harness.query!(
                 host_pid,
                 "SELECT pg_catalog.current_setting('quote_all_identifiers')"
               ).rows == [["on"]]

        # Also isolate oid[] '=' shadowing: FOR ALL with matching USING/WITH CHECK, wrong polroles.
        admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p}".elzoo_vault_entries|)

        admin!(
          ~s|CREATE POLICY elzoo_tenant_allow ON "#{p}".elzoo_vault_entries AS PERMISSIVE FOR ALL TO "#{role}" USING (true) WITH CHECK (true)|
        )

        assert Migration.verify_scoped(DynamicAppRepo, p) == {:error, :floor_changed}

        # Restore canonical elzoo_tenant_allow and verify :ok under both hostile environments.
        admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p}".elzoo_vault_entries|)

        admin!(
          ~s|CREATE POLICY elzoo_tenant_allow ON "#{p}".elzoo_vault_entries AS PERMISSIVE FOR ALL TO PUBLIC USING (true) WITH CHECK (true)|
        )

        assert Migration.verify_scoped(DynamicAppRepo, p) == :ok

        assert Harness.query!(host_pid, "SELECT pg_catalog.current_setting('search_path')").rows ==
                 [[session_sp]]

        assert Harness.query!(
                 host_pid,
                 "SELECT pg_catalog.current_setting('quote_all_identifiers')"
               ).rows == [["on"]]
      after
        DynamicAppRepo.put_dynamic_repo(prev)
      end

      assert {:ok, :verified} =
               AppRepo.transaction(fn ->
                 Harness.query!(AppRepo, ~s|SET LOCAL search_path = "#{shad}", pg_catalog|)
                 Harness.query!(AppRepo, "SET LOCAL quote_all_identifiers = 'on'")

                 [[expected_sp]] =
                   Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows

                 assert Migration.verify_scoped(AppRepo, p) == :ok

                 assert Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows ==
                          [[expected_sp]]

                 assert Harness.query!(
                          AppRepo,
                          "SELECT pg_catalog.current_setting('quote_all_identifiers')"
                        ).rows == [["on"]]

                 assert Harness.query!(AppRepo, "SELECT 1").rows == [[1]]
                 :verified
               end)

      # 3. Hostile raising '=' operators on (text, text), (oid, oid), and (name, name) never execute or poison the caller tx.
      shad_err = Harness.create_schema!(ScopedAdminRepo, "elzshaderr_")
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, shad_err) end)
      admin!(~s|GRANT USAGE ON SCHEMA "#{shad_err}" TO "#{role}"|)

      admin!("""
      CREATE FUNCTION "#{shad_err}".boom_eq_text(text, text) RETURNS boolean
      LANGUAGE plpgsql IMMUTABLE AS $$
      BEGIN
        RAISE EXCEPTION 'hostile eq operator';
      END;
      $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad_err}".= (
        LEFTARG = text,
        RIGHTARG = text,
        PROCEDURE = "#{shad_err}".boom_eq_text
      )
      """)

      admin!("""
      CREATE FUNCTION "#{shad_err}".boom_eq_oid(pg_catalog.oid, pg_catalog.oid) RETURNS boolean
      LANGUAGE plpgsql IMMUTABLE AS $$
      BEGIN
        RAISE EXCEPTION 'hostile oid eq operator';
      END;
      $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad_err}".= (
        LEFTARG = pg_catalog.oid,
        RIGHTARG = pg_catalog.oid,
        PROCEDURE = "#{shad_err}".boom_eq_oid
      )
      """)

      admin!("""
      CREATE FUNCTION "#{shad_err}".boom_eq_name(pg_catalog.name, pg_catalog.name) RETURNS boolean
      LANGUAGE plpgsql IMMUTABLE AS $$
      BEGIN
        RAISE EXCEPTION 'hostile name eq operator';
      END;
      $$
      """)

      admin!("""
      CREATE OPERATOR "#{shad_err}".= (
        LEFTARG = pg_catalog.name,
        RIGHTARG = pg_catalog.name,
        PROCEDURE = "#{shad_err}".boom_eq_name
      )
      """)

      assert {:ok, :verified} =
               AppRepo.transaction(fn ->
                 Harness.query!(AppRepo, ~s|SET LOCAL search_path = "#{shad_err}", pg_catalog|)

                 # Prove all three hostile raising operators are live inside disposable savepoints.
                 for {probe, msg} <- [
                       {"SELECT ('a'::text = 'b'::text)", "hostile eq operator"},
                       {"SELECT (1::pg_catalog.oid = 1::pg_catalog.oid)",
                        "hostile oid eq operator"},
                       {"SELECT ('a'::pg_catalog.name = 'b'::pg_catalog.name)",
                        "hostile name eq operator"}
                     ] do
                   Harness.query!(AppRepo, "SAVEPOINT probe_boom")

                   assert {:error, %Postgrex.Error{postgres: %{message: ^msg}}} =
                            SQL.query(AppRepo, probe, [], log: false)

                   Harness.query!(AppRepo, "ROLLBACK TO SAVEPOINT probe_boom")
                   Harness.query!(AppRepo, "RELEASE SAVEPOINT probe_boom")
                 end

                 [[expected_sp]] =
                   Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows

                 assert Migration.verify_scoped(AppRepo, p) == :ok

                 assert Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows ==
                          [[expected_sp]]

                 assert Harness.query!(AppRepo, "SELECT 1").rows == [[1]]
                 :verified
               end)

      # 4. Superuser Repo still refuses with :bypass_role even under hostile =(name, name) spoofing.
      if super_started? do
        assert {:ok, :verified} =
                 SuperRepo.transaction(fn ->
                   Harness.query!(SuperRepo, ~s|SET LOCAL search_path = "#{shad}", pg_catalog|)

                   assert Harness.query!(
                            SuperRepo,
                            "SELECT rolsuper, rolbypassrls FROM pg_catalog.pg_roles WHERE rolname = current_user"
                          ).rows == [[false, false]]

                   assert Migration.verify_scoped(SuperRepo, p) == {:error, :bypass_role}
                   :verified
                 end)
      end
    end

    test "verify_scoped/2 runs safely inside open SET TRANSACTION READ ONLY transactions on AppRepo and DynamicAppRepo with savepoint preservation and error recovery",
         %{p: p, role: role} do
      p_broken = Harness.install_scoped!(ScopedAdminRepo, role)
      on_exit(fn -> Harness.drop!(ScopedAdminRepo, p_broken) end)
      admin!(~s|DROP POLICY elzoo_tenant_allow ON "#{p_broken}".elzoo_vault_entries|)

      # 1. AppRepo open SET TRANSACTION READ ONLY: valid schema -> :ok, caller settings & tx intact.
      assert {:ok, :healthy} =
               AppRepo.transaction(fn ->
                 Harness.query!(AppRepo, "SET TRANSACTION READ ONLY")
                 Harness.query!(AppRepo, ~s|SET LOCAL search_path = "#{p}", pg_catalog|)
                 Harness.query!(AppRepo, "SET LOCAL quote_all_identifiers = 'on'")

                 [[expected_sp]] =
                   Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows

                 assert Migration.verify_scoped(AppRepo, p) == :ok

                 assert Harness.query!(
                          AppRepo,
                          "SELECT pg_catalog.current_setting('transaction_read_only')"
                        ).rows == [["on"]]

                 assert Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows ==
                          [[expected_sp]]

                 assert Harness.query!(
                          AppRepo,
                          "SELECT pg_catalog.current_setting('quote_all_identifiers')"
                        ).rows == [["on"]]

                 assert Harness.query!(AppRepo, "SELECT 1").rows == [[1]]
                 :healthy
               end)

      # 2. AppRepo open SET TRANSACTION READ ONLY: broken allow policy -> :floor_changed, outer tx intact.
      assert {:ok, :healthy} =
               AppRepo.transaction(fn ->
                 Harness.query!(AppRepo, "SET TRANSACTION READ ONLY")
                 Harness.query!(AppRepo, ~s|SET LOCAL search_path = "#{p_broken}", pg_catalog|)
                 Harness.query!(AppRepo, "SET LOCAL quote_all_identifiers = 'on'")

                 [[expected_sp]] =
                   Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows

                 assert Migration.verify_scoped(AppRepo, p_broken) == {:error, :floor_changed}

                 assert Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows ==
                          [[expected_sp]]

                 assert Harness.query!(
                          AppRepo,
                          "SELECT pg_catalog.current_setting('quote_all_identifiers')"
                        ).rows == [["on"]]

                 assert Harness.query!(AppRepo, "SELECT 1").rows == [[1]]
                 :healthy
               end)

      # 3. DynamicAppRepo open SET TRANSACTION READ ONLY: positive and negative controls, outer tx intact.
      {:ok, dyn_pid} =
        DynamicAppRepo.start_link(
          name: nil,
          url: Harness.url!(),
          pool_size: 2,
          log: false,
          after_connect: {Harness, :connect, [role, []]}
        )

      Process.unlink(dyn_pid)

      on_exit(fn ->
        try do
          Supervisor.stop(dyn_pid)
        catch
          :exit, _ -> :ok
        end
      end)

      prev = DynamicAppRepo.put_dynamic_repo(dyn_pid)

      try do
        assert {:ok, :healthy} =
                 DynamicAppRepo.transaction(fn ->
                   Harness.query!(dyn_pid, "SET TRANSACTION READ ONLY")
                   assert Migration.verify_scoped(DynamicAppRepo, p) == :ok

                   assert Migration.verify_scoped(DynamicAppRepo, p_broken) ==
                            {:error, :floor_changed}

                   assert Harness.query!(dyn_pid, "SELECT 1").rows == [[1]]
                   :healthy
                 end)
      after
        DynamicAppRepo.put_dynamic_repo(prev)
      end

      # 4. Deterministic PostgreSQL lock_timeout error inside open SET TRANSACTION READ ONLY tx:
      #    verify_scoped/2 returns {:error, :unavailable} while savepoint rollback keeps the outer
      #    transaction healthy and caller settings intact.
      test = self()

      locker =
        Task.async(fn ->
          ScopedAdminRepo.transact(fn ->
            Harness.query!(
              ScopedAdminRepo,
              ~s|LOCK TABLE "#{p}".elzoo_vault_entries IN ACCESS EXCLUSIVE MODE|
            )

            send(test, :locked)

            receive do
              :release -> {:ok, :ok}
            end
          end)
        end)

      assert_receive :locked, 5_000

      try do
        assert {:ok, :healthy} =
                 AppRepo.transaction(fn ->
                   Harness.query!(AppRepo, "SET TRANSACTION READ ONLY")
                   Harness.query!(AppRepo, "SET LOCAL lock_timeout = '25ms'")
                   Harness.query!(AppRepo, ~s|SET LOCAL search_path = "#{p}", pg_catalog|)
                   Harness.query!(AppRepo, "SET LOCAL quote_all_identifiers = 'on'")

                   [[expected_sp]] =
                     Harness.query!(AppRepo, "SELECT pg_catalog.current_setting('search_path')").rows

                   assert Migration.verify_scoped(AppRepo, p) == {:error, :unavailable}

                   assert Harness.query!(
                            AppRepo,
                            "SELECT pg_catalog.current_setting('search_path')"
                          ).rows == [[expected_sp]]

                   assert Harness.query!(
                            AppRepo,
                            "SELECT pg_catalog.current_setting('quote_all_identifiers')"
                          ).rows == [["on"]]

                   assert Harness.query!(AppRepo, "SELECT 1").rows == [[1]]
                   :healthy
                 end)
      after
        send(locker.pid, :release)
        assert Task.await(locker) == {:ok, :ok}
      end

      # 5. Already-aborted caller transaction (25P02): verify_scoped/2 fails closed without raising.
      assert {:error, :already_aborted} =
               AppRepo.transaction(fn ->
                 assert {:error, %Postgrex.Error{postgres: %{code: :division_by_zero}}} =
                          SQL.query(AppRepo, "SELECT 1 / 0", [], log: false)

                 assert Migration.verify_scoped(AppRepo, p) == {:error, :unavailable}
                 AppRepo.rollback(:already_aborted)
               end)
    end
  end

  describe "6. cross-mode refusal, option validation, and refusal precedence" do
    @bad_ids [
      "",
      String.duplicate("a", 129),
      <<0xFF>>,
      "a\0b",
      "a\nb",
      "a\x7Fb",
      "a\u0085b",
      "a\u001Fb",
      :id,
      1,
      nil
    ]

    test "legacy vault refuses scoped ops and scoped_vault refuses legacy ops with :malformed before in_transaction? or KEK",
         %{p: p, kek: kek} do
      valid_ref = "v1_" <> String.duplicate("A", 22)
      lv = legacy_vault(p, TestKek.need(kek), AppRepo)
      sv = scoped_vault(p, TestKek.need(kek), AppRepo)

      assert RE.put(lv, "tenant-a", "S", "x") == {:error, :malformed}
      assert RE.fetch(lv, "tenant-a", valid_ref) == {:error, :malformed}
      assert RE.erase(lv, "tenant-a", "S") == {:error, :malformed}
      assert RE.status(lv, "tenant-a", "S") == {:error, :malformed}

      assert RE.put(sv, "S", "x") == {:error, :malformed}
      assert RE.fetch(sv, valid_ref) == {:error, :malformed}
      assert RE.erase(sv, "S") == {:error, :malformed}
      assert RE.status(sv, "S") == {:error, :malformed}

      # Even inside an open transaction, cross-mode refusal takes precedence over :in_transaction.
      assert {:ok, results} =
               AppRepo.transaction(fn ->
                 [
                   RE.put(lv, "tenant-a", "S", "x"),
                   RE.fetch(lv, "tenant-a", valid_ref),
                   RE.erase(lv, "tenant-a", "S"),
                   RE.status(lv, "tenant-a", "S"),
                   RE.put(sv, "S", "x"),
                   RE.fetch(sv, valid_ref),
                   RE.erase(sv, "S"),
                   RE.status(sv, "S")
                 ]
               end)

      assert results == List.duplicate({:error, :malformed}, 8)

      # Even on an unstarted Repo, cross-mode refusal returns :malformed before touching Repo.
      lv_idle = legacy_vault(p, TestKek.need(kek), IdleRepo)
      sv_idle = scoped_vault(p, TestKek.need(kek), IdleRepo)
      assert RE.status(lv_idle, "tenant-a", "S") == {:error, :malformed}
      assert RE.status(sv_idle, "S") == {:error, :malformed}
      assert TestKek.calls(kek) == []
    end

    test "malformed tenant, subject, plaintext, ref, and vault return :malformed before in_transaction? or KEK",
         %{p: p, kek: kek} do
      valid_ref = "v1_" <> String.duplicate("A", 22)
      sv_idle = scoped_vault(p, TestKek.need(kek), IdleRepo)
      assert RE.status(sv_idle, "tenant-a", "S") == {:error, :unavailable}

      for bad_t <- @bad_ids do
        assert {bad_t, RE.put(sv_idle, bad_t, "S", "x")} == {bad_t, {:error, :malformed}}
        assert {bad_t, RE.fetch(sv_idle, bad_t, valid_ref)} == {bad_t, {:error, :malformed}}
        assert {bad_t, RE.erase(sv_idle, bad_t, "S")} == {bad_t, {:error, :malformed}}
        assert {bad_t, RE.status(sv_idle, bad_t, "S")} == {bad_t, {:error, :malformed}}
      end

      for bad_s <- @bad_ids do
        assert {bad_s, RE.put(sv_idle, "tenant-a", bad_s, "x")} == {bad_s, {:error, :malformed}}
        assert {bad_s, RE.erase(sv_idle, "tenant-a", bad_s)} == {bad_s, {:error, :malformed}}
        assert {bad_s, RE.status(sv_idle, "tenant-a", bad_s)} == {bad_s, {:error, :malformed}}
      end

      for pt <- [:binary.copy("x", 65_537), :text, ~c"chars", <<1::7>>] do
        assert RE.put(sv_idle, "tenant-a", "S", pt) == {:error, :malformed}
      end

      for bad_ref <- [
            "",
            "v1_",
            "v1_" <> String.duplicate("A", 21),
            "v1_" <> String.duplicate("A", 23),
            "v2_" <> String.duplicate("A", 22),
            "v1_" <> String.duplicate("A", 21) <> "=",
            :ref,
            nil
          ] do
        assert RE.fetch(sv_idle, "tenant-a", bad_ref) == {:error, :malformed}
      end

      for bad_v <- [nil, %{mode: :scoped}, :vault] do
        assert RE.put(bad_v, "tenant-a", "S", "x") == {:error, :malformed}
        assert RE.fetch(bad_v, "tenant-a", valid_ref) == {:error, :malformed}
        assert RE.erase(bad_v, "tenant-a", "S") == {:error, :malformed}
        assert RE.status(bad_v, "tenant-a", "S") == {:error, :malformed}
      end

      # Shape checks beat :in_transaction inside a caller-owned transaction.
      sv = scoped_vault(p, TestKek.need(kek), AppRepo)

      assert {:ok, results} =
               AppRepo.transaction(fn ->
                 [
                   RE.put(sv, "", "S", "x"),
                   RE.fetch(sv, "a\0b", valid_ref),
                   RE.erase(sv, "tenant-a", ""),
                   RE.status(sv, "a\nb", "S")
                 ]
               end)

      assert results == List.duplicate({:error, :malformed}, 4)
      assert TestKek.calls(kek) == []
    end

    test "scoped_vault/1 validates exact option keys, prefix, repo, and kek", %{p: p} do
      need = fn _ -> {:error, :none} end

      assert %RE{} = RE.scoped_vault(repo: AppRepo, prefix: String.duplicate("a", 63), kek: need)

      for bad_prefix <- ["", "A", "1a", "a-b", "a;b", String.duplicate("a", 64), :p, nil] do
        assert_raise ArgumentError, @message, fn ->
          RE.scoped_vault(repo: AppRepo, prefix: bad_prefix, kek: need)
        end
      end

      for opts <- [
            [repo: AppRepo, prefix: p],
            [repo: AppRepo, prefix: p, kek: need, extra: 1],
            [repo: AppRepo, prefix: p, kek: need, kek: need],
            [repo: "AppRepo", prefix: p, kek: need],
            [repo: nil, prefix: p, kek: need],
            [repo: true, prefix: p, kek: need],
            [repo: false, prefix: p, kek: need],
            [repo: AppRepo, prefix: p, kek: fn _, _ -> :ok end],
            %{repo: AppRepo, prefix: p, kek: need},
            nil
          ] do
        assert_raise ArgumentError, @message, fn -> RE.scoped_vault(opts) end
      end
    end

    test "a scoped vault whose repo or prefix did not come from scoped_vault/1 is :malformed before any query",
         %{p: p, v: v, kek: kek} do
      ref = put!(v, "tenant-a", "S", "x")
      calls = length(TestKek.calls(kek))
      test = self()
      handler = "elz-forged-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:elzoo, :retention_erasure, :app_repo, :query],
        fn _, _, meta, _ -> if self() == test, do: send(test, {:query, meta.query}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # The handle keeps the quoted schema scoped_vault/1 built; the unquoted name, which would be
      # valid SQL, and an injected statement tail are refused like any other value.
      forged =
        for(
          prefix <- [
            p,
            ~s|"#{p}".elzoo_vault_subjects --|,
            ~s|"#{p}"; DROP SCHEMA "#{p}" CASCADE; --|,
            ~s|"Bad"|,
            ~s|""|,
            "",
            nil,
            :atom
          ],
          do: %{v | prefix: prefix}
        ) ++ for(repo <- [nil, true, false, "AppRepo"], do: %{v | repo: repo})

      for f <- forged do
        assert RE.put(f, "tenant-a", "N", "y") == {:error, :malformed}
        assert RE.fetch(f, "tenant-a", ref) == {:error, :malformed}
        assert RE.erase(f, "tenant-a", "S") == {:error, :malformed}
        assert RE.status(f, "tenant-a", "S") == {:error, :malformed}
      end

      refute_received {:query, _}
      assert length(TestKek.calls(kek)) == calls
      assert RE.fetch(v, "tenant-a", ref) == {:ok, "x"}
      assert RE.status(v, "tenant-a", "N") == {:ok, :absent}
      # The observer sees the queries of a valid call.
      assert_received {:query, _}
    end
  end

  describe "7. caller-owned transaction, isolation level, KEK Need, and secrecy" do
    test "caller-owned AppRepo.transaction refuses all 4 scoped ops with :in_transaction and 0 KEK calls",
         %{p: p, v: v, kek: kek} do
      ref = put!(v, "tenant-a", "S", "x")
      calls = length(TestKek.calls(kek))

      assert {:ok, results} =
               AppRepo.transaction(fn ->
                 [
                   RE.put(v, "tenant-a", "N", "y"),
                   RE.fetch(v, "tenant-a", ref),
                   RE.erase(v, "tenant-a", "S"),
                   RE.status(v, "tenant-a", "S")
                 ]
               end)

      assert results == List.duplicate({:error, :in_transaction}, 4)
      assert length(TestKek.calls(kek)) == calls
      assert RE.status(v, "tenant-a", "S") == {:ok, :active}
      assert RE.status(v, "tenant-a", "N") == {:ok, :absent}
      assert count_scoped(p, "elzoo_vault_entries", "tenant-a", "S") == 1
    end

    test "REPEATABLE READ refuses put/4 and erase/3 with :unavailable while fetch/3 and status/3 succeed",
         %{p: p, v: v, kek: kek} do
      rr_v = scoped_vault(p, TestKek.need(kek), AppRepeatableRepo)

      assert {:ok, "repeatable read"} =
               AppRepeatableRepo.transaction(fn ->
                 [[level]] =
                   Harness.query!(
                     AppRepeatableRepo,
                     "SELECT current_setting('transaction_isolation')"
                   ).rows

                 level
               end)

      ref = put!(v, "tenant-a", "S-iso", "secret")

      assert RE.put(rr_v, "tenant-a", "S-new", "payload") == {:error, :unavailable}
      assert RE.put(rr_v, "tenant-a", "S-iso", "payload-2") == {:error, :unavailable}
      assert RE.erase(rr_v, "tenant-a", "S-iso") == {:error, :unavailable}

      assert RE.fetch(rr_v, "tenant-a", ref) == {:ok, "secret"}
      assert RE.status(rr_v, "tenant-a", "S-iso") == {:ok, :active}
      assert RE.status(rr_v, "tenant-a", "S-new") == {:ok, :absent}
      assert count_scoped(p, "elzoo_vault_entries", "tenant-a", "S-iso") == 1
    end

    test "KEK rotation (v1 -> v2) and KEK faults roll back cleanly without leaking messages", %{
      p: p,
      v: v,
      kek: kek
    } do
      ref_v1 = put!(v, "tenant-a", "S1", "under-v1")
      TestKek.rotate(kek, 2)
      ref_v2 = put!(v, "tenant-b", "S2", "under-v2")

      assert Encryption.key_ref(wrapped_scoped(p, "tenant-a", "S1")) ==
               {:ok, %{key_id: "elzoo-vault-kek", version: 1}}

      assert Encryption.key_ref(wrapped_scoped(p, "tenant-b", "S2")) ==
               {:ok, %{key_id: "elzoo-vault-kek", version: 2}}

      assert RE.fetch(v, "tenant-a", ref_v1) == {:ok, "under-v1"}
      assert RE.fetch(v, "tenant-b", ref_v2) == {:ok, "under-v2"}

      TestKek.destroy(kek, 1)
      assert RE.fetch(v, "tenant-a", ref_v1) == {:error, :unavailable}
      assert RE.fetch(v, "tenant-b", ref_v2) == {:ok, "under-v2"}

      # Faulty KEK writes zero rows on first put and fails closed on unwrap.
      bytes_v2 = TestKek.bytes(kek, 2)
      wrong_ver = fn version -> {:ok, TestKek.credential(bytes_v2, version + 1)} end

      for {name, need} <- [{:wrong_version, wrong_ver} | faults()] do
        fv = scoped_vault(p, need)
        assert {name, RE.put(fv, "tenant-fault", "S", "x")} == {name, {:error, :unavailable}}
        assert {name, RE.fetch(fv, "tenant-b", ref_v2)} == {name, {:error, :unavailable}}
        assert count_scoped(p, "elzoo_vault_subjects", "tenant-fault", "S") == 0
        assert count_scoped(p, "elzoo_vault_keys", "tenant-fault", "S") == 0
        assert count_scoped(p, "elzoo_vault_entries", "tenant-fault", "S") == 0
      end
    end

    test "secrecy: Inspect is redacted and AppLogRepo logs zero tenant, subject, plaintext, ref, KEK, set_config, or table names",
         %{p: p, kek: kek, role: role} do
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      Harness.start_app!(AppLogRepo, role, pool_size: 1, log: :debug)
      v = scoped_vault(p, TestKek.need(kek), AppLogRepo)

      tenant = "tenant-" <> marker(1)
      subject = "subject-" <> marker(2)
      secret = "secret-" <> marker(3)

      {results, log} =
        with_log(fn ->
          ref = put!(v, tenant, subject, secret)
          {:ok, ^secret} = RE.fetch(v, tenant, ref)

          results = [
            ref,
            RE.put(v, tenant, subject, :binary.copy(secret, 10_000)),
            RE.put(scoped_vault(p, fn _ -> raise secret end, AppLogRepo), tenant, "other", secret),
            RE.fetch(scoped_vault(p, fn _ -> exit(secret) end, AppLogRepo), tenant, ref),
            RE.status(v, tenant, subject),
            RE.erase(v, tenant, subject),
            RE.fetch(v, tenant, ref),
            RE.put(v, tenant, subject, secret),
            inspect(v),
            Exception.message(
              catch_error(RE.scoped_vault(repo: AppLogRepo, prefix: secret, kek: & &1))
            )
          ]

          {:ok, _} = SQL.query(AppLogRepo, "SELECT $1::text", ["scoped-control-log-probe"])
          results
        end)

      assert Enum.at(results, -2) == "#Elzoo.RetentionErasure<redacted>"
      assert Enum.at(results, -1) == @message
      assert log =~ "scoped-control-log-probe"

      ref = hd(results)
      blob = :erlang.term_to_binary(results)

      needles = [
        tenant,
        subject,
        secret,
        TestKek.bytes(kek, 1),
        Base.encode16(TestKek.bytes(kek, 1))
      ]

      for needle <- needles do
        assert :binary.match(blob, needle) == :nomatch
        refute log =~ needle
      end

      refute log =~ ref
      refute log =~ "set_config"
      refute log =~ "elzoo_vault"
    end
  end

  describe "8. barrier-controlled concurrent put/4 and erase/3 races on PG19" do
    test "put/4 holding FOR UPDATE then erase/3: erase blocks on lock, put commits first, then entry is gone",
         %{p: p, v: v, kek: kek} do
      for {subject, existing?} <- [{"old", true}, {"new", false}] do
        before = if existing?, do: put!(v, "tenant-a", subject, "earlier")
        gated = scoped_vault(p, TestKek.gated(kek, self()))

        put_task = Task.async(fn -> RE.put(gated, "tenant-a", subject, "racing") end)
        holder = receive_kek_call(if existing?, do: 1, else: :current)

        erase_task = Task.async(fn -> RE.erase(v, "tenant-a", subject) end)
        assert await_blocked(p, 1, [erase_task]) == :blocked

        send(holder, :release)
        assert {:ok, ref} = Task.await(put_task)
        assert Task.await(erase_task) == :ok

        assert RE.fetch(v, "tenant-a", ref) == {:error, :not_found}
        if before, do: assert(RE.fetch(v, "tenant-a", before) == {:error, :not_found})
        assert RE.status(v, "tenant-a", subject) == {:ok, :erased}
        assert count_scoped(p, "elzoo_vault_keys", "tenant-a", subject) == 0
        assert count_scoped(p, "elzoo_vault_entries", "tenant-a", subject) == 0
      end
    end

    test "erase/3 holding lock then put/4: put waits and sees :erased with 0 KEK calls and 0 rows",
         %{p: p, v: v, kek: kek} do
      for {subject, existing?} <- [{"existing", true}, {"absent", false}] do
        if existing?, do: put!(v, "tenant-a", subject, "earlier")
        calls = length(TestKek.calls(kek))
        test = self()

        locker =
          Task.async(fn ->
            ScopedAdminRepo.transact(fn ->
              Harness.query!(
                ScopedAdminRepo,
                ~s|LOCK TABLE "#{p}".elzoo_vault_entries IN SHARE MODE|
              )

              send(test, :locked)

              receive do
                :release -> {:ok, :ok}
              end
            end)
          end)

        assert_receive :locked, 5_000
        erase_task = Task.async(fn -> RE.erase(v, "tenant-a", subject) end)
        assert await_blocked(p, 1, [erase_task]) == :blocked

        put_task = Task.async(fn -> RE.put(v, "tenant-a", subject, "racing") end)
        assert await_blocked(p, 2, [put_task]) == :blocked

        send(locker.pid, :release)
        assert Task.await(locker) == {:ok, :ok}
        assert Task.await(erase_task) == :ok
        assert Task.await(put_task) == {:error, :erased}

        assert RE.status(v, "tenant-a", subject) == {:ok, :erased}
        assert count_scoped(p, "elzoo_vault_keys", "tenant-a", subject) == 0
        assert count_scoped(p, "elzoo_vault_entries", "tenant-a", subject) == 0
        assert length(TestKek.calls(kek)) == calls
      end
    end

    test "Tenant A put/4 + erase/3 lock contention does not block Tenant B putting the same subject",
         %{p: p, v: v, kek: kek} do
      subject = "shared-concurrent-subject"
      gated = scoped_vault(p, TestKek.gated(kek, self()))

      put_a = Task.async(fn -> RE.put(gated, "tenant-a", subject, "a-payload") end)
      holder_a = receive_kek_call(:current)
      erase_a = Task.async(fn -> RE.erase(v, "tenant-a", subject) end)
      assert await_blocked(p, 1, [erase_a]) == :blocked

      # While Tenant A holds FOR UPDATE and erase_a waits, Tenant B puts the exact same subject immediately.
      ref_b = put!(v, "tenant-b", subject, "b-payload")
      assert RE.fetch(v, "tenant-b", ref_b) == {:ok, "b-payload"}

      send(holder_a, :release)
      assert {:ok, ref_a} = Task.await(put_a)
      assert Task.await(erase_a) == :ok

      assert RE.status(v, "tenant-a", subject) == {:ok, :erased}
      assert RE.fetch(v, "tenant-a", ref_a) == {:error, :not_found}
      assert RE.status(v, "tenant-b", subject) == {:ok, :active}
      assert RE.fetch(v, "tenant-b", ref_b) == {:ok, "b-payload"}
      assert total_count(p, "elzoo_vault_keys") == 1
      assert total_count(p, "elzoo_vault_entries") == 1
    end

    test "free races of put/4 and erase/3 leave no key or entry for the erased (tenant, subject)",
         %{p: p, v: v} do
      for n <- 1..20 do
        subject = "race:#{n}"
        put!(v, "tenant-a", subject, "seed")
        put_task = Task.async(fn -> RE.put(v, "tenant-a", subject, "racing") end)
        erase_task = Task.async(fn -> RE.erase(v, "tenant-a", subject) end)
        assert Task.await(erase_task) == :ok

        case Task.await(put_task) do
          {:ok, ref} -> assert RE.fetch(v, "tenant-a", ref) == {:error, :not_found}
          other -> assert other == {:error, :erased}
        end

        assert RE.status(v, "tenant-a", subject) == {:ok, :erased}
        assert count_scoped(p, "elzoo_vault_keys", "tenant-a", subject) == 0
        assert count_scoped(p, "elzoo_vault_entries", "tenant-a", subject) == 0
      end
    end
  end

  defmodule R14StoppedScopedRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  describe "9. issue #1726: stopped Repo" do
    test "scoped vault and Migration.verify_scoped/2 return {:error, :unavailable} on a stopped Repo",
         %{p: p, kek: kek} do
      stopped = RE.scoped_vault(repo: R14StoppedScopedRepo, prefix: p, kek: TestKek.need(kek))

      assert RE.put(stopped, "tenant-a", "S-stopped", "payload") == {:error, :unavailable}

      assert RE.fetch(stopped, "tenant-a", "v1_aaaaaaaaaaaaaaaaaaaaaa") ==
               {:error, :unavailable}

      assert RE.erase(stopped, "tenant-a", "S-stopped") == {:error, :unavailable}
      assert RE.status(stopped, "tenant-a", "S-stopped") == {:error, :unavailable}
      assert RE.Migration.verify_scoped(R14StoppedScopedRepo, p) == {:error, :unavailable}
    end
  end
end
