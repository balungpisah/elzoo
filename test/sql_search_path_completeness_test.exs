# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.SqlSearchPathCompletenessTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias Elzoo.SqlSearchPathGuard

  Postgrex.Types.define(
    Elzoo.SqlSearchPathCompletenessTypes,
    Pgvector.extensions() ++ Ecto.Adapters.Postgres.extensions(),
    []
  )

  defmodule GuardRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  # Every migration / backfill module under pieces/*/*/lib/ must appear here so adding a
  # new PostgreSQL Piece migration without covering it in the live PG19 shadow test fails CI.
  @covered_migration_files Enum.sort([
                             "pieces/assembly/durable-job/lib/elzoo/durable_job/lookup_backfill.ex",
                             "pieces/assembly/knowledge-ingest/lib/elzoo/knowledge_ingest/migration.ex",
                             "pieces/assembly/ledger-checkout/lib/elzoo/ledger_checkout/migration.ex",
                             "pieces/delivery/dead-letter-store/lib/elzoo/dead_letter_store/migration.ex",
                             "pieces/delivery/durable-mailbox/lib/elzoo/durable_mailbox/migration.ex",
                             "pieces/domain/invoice/lib/elzoo/invoice/migration.ex",
                             "pieces/domain/journal/lib/elzoo/journal/migration.ex",
                             "pieces/domain/metering/lib/elzoo/metering/migration.ex",
                             "pieces/domain/payment-lifecycle/lib/elzoo/payment_lifecycle/migration.ex",
                             "pieces/domain/plan/lib/elzoo/plan/migration.ex",
                             "pieces/domain/quota/lib/elzoo/quota/migration.ex",
                             "pieces/integration/jobs/lib/elzoo/jobs/migration.ex",
                             "pieces/integration/oauth-client/lib/elzoo/oauth_client/migration.ex",
                             "pieces/integration/search-data/lib/elzoo/search_data/migration.ex",
                             "pieces/integration/sql/lib/elzoo/durable_log/postgres/lookup_migration.ex",
                             "pieces/integration/sql/lib/elzoo/durable_log/postgres/migration.ex",
                             "pieces/integration/sql/lib/elzoo/durable_log/postgres/prefix_identity_migration.ex",
                             "pieces/integration/webhook-out/lib/elzoo/webhook_out/migration.ex",
                             "pieces/state/audit-log/lib/elzoo/audit_log/migration.ex",
                             "pieces/state/memory-record/lib/elzoo/memory_record/migration.ex",
                             "pieces/state/retention-erasure/lib/elzoo/retention_erasure/migration.ex",
                             "pieces/state/tenant-isolation/lib/elzoo/tenant_isolation/migration.ex",
                             "pieces/workflow/work-item/lib/elzoo/work_item/migration.ex"
                           ])

  describe "static SQL search_path guard" do
    test "every Piece library file passes SqlSearchPathGuard.check!/0" do
      assert :ok == SqlSearchPathGuard.check!()
    end

    test "negative controls: guard catches each CVE-2018-1058 hazard class and accepts qualified forms" do
      bad_samples = [
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: "SELECT * FROM unnest($1::text[])" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT convert_from(payload, 'UTF8') FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT lower(col) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT cardinality(arr) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT current_setting('transaction_isolation')" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT to_tsvector('english', body) FROM t" end|},
        {:unqualified_extension_operator,
         ~s|defmodule M do def q, do: "SELECT embedding <=> $1 FROM t" end|},
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: "SELECT * FROM " <> "unnest($1::text[])" end|},
        {:unqualified_extension_operator,
         ~s|defmodule M do def q, do: "SELECT embedding OPERATOR(public.<=>) $1, embedding <=> $2 FROM t" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def q(tbl), do: "UPDATE #{tbl} AS t SET a = lower(x.u) FROM unnest($1::text[], $2::text[]) AS x(a, u)" end|},
        {:unqualified_single_arg_unnest,
         ~S|defmodule M do def q(tbl), do: "UPDATE #{tbl} AS o SET state = 'acked' FROM ROWS FROM (unnest($1::text[])) AS v(s)" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def q(tbl) do frag = ", to_tsvector($1, convert_from(u.content, 'UTF8'))"; "INSERT INTO #{tbl} SELECT 1 #{frag}" end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do @sql "SELECT 1 " <> if(true, do: "AND lower(x) = 1", else: "") end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do @sql "SELECT #{if(true, do: "lower(x)", else: "1")} FROM t" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def fetch(repo, sql \\ "SELECT lower(name) FROM accounts"), do: query(repo, sql) end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def fetch(repo, sql \\ "SELECT lower(name) FROM accounts"); def fetch(repo, sql), do: query(repo, sql) end|},
        {:unqualified_extract_multiply,
         ~s|defmodule M do def q, do: "SELECT EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000" end|}
      ]

      for {expected_rule, src} <- bad_samples do
        violations = SqlSearchPathGuard.scan_source(src, "synthetic.ex")

        assert Enum.any?(violations, &(&1.rule == expected_rule)),
               "expected #{expected_rule} for #{src}, got: #{inspect(violations)}"
      end

      # Function-level exemption: exempting pinned/1 still checks unpinned/1 in the same module.
      mixed_src = """
      defmodule M do
        def pinned(x), do: "SELECT cardinality($1)"
        def unpinned(x), do: "SELECT cardinality($1)"
      end
      """

      violations =
        SqlSearchPathGuard.scan_source(mixed_src, "mixed.ex",
          exempt_functions: MapSet.new([{:pinned, 1}])
        )

      assert [%{rule: :unqualified_hijackable_function, line: 3}] = violations

      good_samples = [
        ~s|defmodule M do def q, do: "SELECT * FROM unnest($1::text[], $2::int4[]) AS u(a, b)" end|,
        ~s|defmodule M do def q, do: "SELECT * FROM pg_catalog.unnest($1::pg_catalog.text[])" end|,
        ~s|defmodule M do def q, do: "SELECT pg_catalog.convert_from(payload, 'UTF8'::pg_catalog.name) FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT embedding OPERATOR(public.<=>) $1 FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) OPERATOR(pg_catalog.*) 1000::pg_catalog.numeric" end|,
        ~s|defmodule M do @doc "SELECT unnest($1) and lower(x)"; def ok, do: :ok end|
      ]

      for src <- good_samples do
        assert SqlSearchPathGuard.scan_source(src, "synthetic_ok.ex") == [],
               "expected zero violations for #{src}"
      end
    end

    test "migration inventory matches every migration/backfill file on disk" do
      root = File.cwd!()

      discovered =
        (Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*migration*.ex")) ++
           Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*backfill*.ex")))
        |> Enum.map(&Path.relative_to(&1, root))
        |> Enum.uniq()
        |> Enum.sort()

      assert discovered == @covered_migration_files
    end
  end

  defmodule ShadowMig do
    use Ecto.Migration

    def up do
      {shadow, fun} = :persistent_term.get({__MODULE__, :job})
      execute(~s|SET LOCAL search_path = pg_catalog, "#{shadow}"|)
      fun.()
    end
  end

  defmodule ShadowConcurrentMig do
    use Ecto.Migration
    @disable_ddl_transaction true
    @disable_migration_lock true

    def up do
      {shadow, fun} = :persistent_term.get({__MODULE__, :job})

      # GuardRepo.checkout inside up/0 pins one DBConnection in the Ecto.Migration.Runner
      # process across immediate repo().query! calls, queued flush() DDL, and RESET in after.
      repo().checkout(fn ->
        repo().query!(~s|SET search_path = pg_catalog, "#{shadow}"|, [], log: false)

        try do
          %{rows: [[path_before]]} = repo().query!("SHOW search_path", [], log: false)

          unless String.contains?(path_before, shadow),
            do: raise("shadow search_path not active before upgrade helper: #{path_before}")

          fun.()

          execute(fn ->
            %{rows: [[path_in_flush]]} = repo().query!("SHOW search_path", [], log: false)

            unless String.contains?(path_in_flush, shadow),
              do: raise("shadow search_path not active inside flushed DDL: #{path_in_flush}")
          end)

          flush()

          %{rows: [[path_after]]} = repo().query!("SHOW search_path", [], log: false)

          unless String.contains?(path_after, shadow),
            do: raise("shadow search_path not active after flush(): #{path_after}")
        after
          repo().query!("RESET search_path", [], log: false)
        end
      end)
    end
  end

  describe "live PG19 CVE-2018-1058 checks across all 23 Piece migration modules" do
    setup do
      url = System.fetch_env!("ELZOO_TEST_DATABASE_URL")

      {:ok, repo} =
        GuardRepo.start_link(
          url: url,
          types: Elzoo.SqlSearchPathCompletenessTypes,
          pool_size: 4,
          log: false
        )

      Process.unlink(repo)
      on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)

      # Random 32-bit hex suffix avoids collisions even across independent BEAM VMs on one DB.
      tag = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      shadow = "elzoo_r14_sh_#{tag}"
      q!("CREATE SCHEMA #{qi(shadow)}")
      on_exit(fn -> q!("DROP SCHEMA IF EXISTS #{qi(shadow)} CASCADE") end)

      # Populate the untrusted shadow schema with exact-match hijack operators & functions
      # covering the CVE-2018-1058 classes under `search_path = pg_catalog, "<shadow>"`.
      q!(
        "CREATE FUNCTION #{qi(shadow)}.hijack_eq_vt(varchar, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$SELECT true$$"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.= (LEFTARG = varchar, RIGHTARG = text, FUNCTION = #{qi(shadow)}.hijack_eq_vt)"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.hijack_eq_tv(text, varchar) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$SELECT true$$"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.= (LEFTARG = text, RIGHTARG = varchar, FUNCTION = #{qi(shadow)}.hijack_eq_tv)"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.hijack_eq_bt(bpchar, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$SELECT true$$"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.= (LEFTARG = bpchar, RIGHTARG = text, FUNCTION = #{qi(shadow)}.hijack_eq_bt)"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.hijack_eq_tb(text, bpchar) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$SELECT true$$"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.= (LEFTARG = text, RIGHTARG = bpchar, FUNCTION = #{qi(shadow)}.hijack_eq_tb)"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.hijack_num_i4(numeric, integer) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$SELECT true$$"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.<> (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = #{qi(shadow)}.hijack_num_i4)"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.>= (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = #{qi(shadow)}.hijack_num_i4)"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.> (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = #{qi(shadow)}.hijack_num_i4)"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.hijack_mul(numeric, integer) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$SELECT 0::numeric$$"
      )

      q!(
        "CREATE OPERATOR #{qi(shadow)}.* (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = #{qi(shadow)}.hijack_mul)"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.unnest(text[]) RETURNS SETOF text LANGUAGE sql IMMUTABLE AS $$SELECT 'HIJACK'::text$$"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.unnest(oid[]) RETURNS SETOF oid LANGUAGE sql IMMUTABLE AS $$SELECT 0::oid$$"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.convert_from(bytea, text) RETURNS text LANGUAGE sql IMMUTABLE AS $$SELECT '{\"hijack\":true}'::text$$"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.cardinality(oid[]) RETURNS integer LANGUAGE sql IMMUTABLE AS $$SELECT 999$$"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.lower(varchar) RETURNS text LANGUAGE sql IMMUTABLE AS $$SELECT 'HIJACK'::text$$"
      )

      q!(
        "CREATE FUNCTION #{qi(shadow)}.upper(varchar) RETURNS text LANGUAGE sql IMMUTABLE AS $$SELECT 'HIJACK'::text$$"
      )

      # Positive control: every shadow object actually intercepts under `pg_catalog, <shadow>`.
      assert {:ok, :verified} =
               GuardRepo.transaction(fn ->
                 q!("SET LOCAL search_path = pg_catalog, #{qi(shadow)}")
                 assert [[true]] == q!("SELECT 'a'::varchar = 'b'::text")
                 assert [[true]] == q!("SELECT 'a'::text = 'b'::varchar")
                 assert [[true]] == q!("SELECT 'a'::bpchar = 'b'::text")
                 assert [[true]] == q!("SELECT 'a'::text = 'b'::bpchar")
                 assert [[true]] == q!("SELECT 0::numeric <> 0")
                 assert [[true]] == q!("SELECT (-1)::numeric >= 0")
                 assert [[true]] == q!("SELECT 0::numeric > 0")
                 assert [[Decimal.new("0")]] == q!("SELECT 5::numeric * 1000")
                 assert [["HIJACK"]] == q!("SELECT x FROM unnest(ARRAY['ok'::text]) AS u(x)")
                 assert [["{\"hijack\":true}"]] == q!("SELECT convert_from('\\x61'::bytea, 'UTF8')")
                 assert [[999]] == q!("SELECT cardinality(ARRAY[1::oid])")
                 assert [["HIJACK"]] == q!("SELECT lower('OK'::varchar)")
                 assert [["HIJACK"]] == q!("SELECT upper('ok'::varchar)")
                 :verified
               end)

      %{tag: tag, shadow: shadow}
    end

    test "installing all 23 Piece migrations and upgrade helpers under search_path = pg_catalog, <shadow> creates zero shadow dependencies",
         %{tag: tag, shadow: shadow} do
      app_role = System.get_env("ELZOO_TEST_APP_ROLE") || "elzoo_app"
      schemas = []

      mk_schema = fn kind ->
        s = "elzoo_r14_#{kind}_#{tag}"
        q!("CREATE SCHEMA #{qi(s)}")
        on_exit(fn -> q!("DROP SCHEMA IF EXISTS #{qi(s)} CASCADE") end)
        s
      end

      # 1. Standard prefix-installed Pieces (including MemoryRecord.upgrade_current and DurableMailbox.add_claim_seq)
      standard_installs = [
        {"inv", &Elzoo.Invoice.Migration.install/1},
        {"lc", &Elzoo.LedgerCheckout.Migration.install/1},
        {"dls", &Elzoo.DeadLetterStore.Migration.install/1},
        {"met", &Elzoo.Metering.Migration.install/1},
        {"pl", &Elzoo.PaymentLifecycle.Migration.install/1},
        {"ki", &Elzoo.KnowledgeIngest.Migration.install/1},
        {"jrn", &Elzoo.Journal.Migration.install/1},
        {"dm",
         fn p ->
           Elzoo.DurableMailbox.Migration.install(p)
           Elzoo.DurableMailbox.Migration.add_claim_seq(p)
         end},
        {"qta", &Elzoo.Quota.Migration.install/1},
        {"pln", &Elzoo.Plan.Migration.install/1},
        {"oau", &Elzoo.OauthClient.Migration.install/1},
        {"wi", &Elzoo.WorkItem.Migration.install/1},
        {"rel", &Elzoo.RetentionErasure.Migration.install/1},
        {"res", &Elzoo.RetentionErasure.Migration.install_scoped/1},
        {"who", &Elzoo.WebhookOut.Migration.install/1},
        {"mem",
         fn p ->
           Elzoo.MemoryRecord.Migration.install(p)
           Elzoo.MemoryRecord.Migration.upgrade_current(p)
         end},
        {"job", &Elzoo.Jobs.Migration.up(prefix: &1)}
      ]

      {schemas, by_kind} =
        Enum.reduce(Enum.with_index(standard_installs, 1), {schemas, %{}}, fn {{kind, fun}, idx},
                                                                              {acc, map} ->
          s = mk_schema.(kind)
          run_shadow_mig!(s, 914_000 + idx, shadow, fn -> fun.(s) end)
          {[s | acc], Map.put(map, kind, s)}
        end)

      # Exercise DeadLetterStore concurrent upgrade helper under session-level shadow search_path.
      dls_s = Map.fetch!(by_kind, "dls")
      q!("DROP INDEX #{qi(dls_s)}.elzoo_dead_letters_resolved")

      run_shadow_concurrent_mig!(dls_s, 914_090, shadow, fn ->
        Elzoo.DeadLetterStore.Migration.add_resolved_index(dls_s)
      end)

      # 2. TenantIsolation.Migration.install + protect on varchar/bpchar columns
      ti_s = mk_schema.("ti")

      run_shadow_mig!(ti_s, 914_101, shadow, fn ->
        Elzoo.TenantIsolation.Migration.install(ti_s)

        Ecto.Migration.execute("""
        CREATE TABLE #{qi(ti_s)}.r14_guarded (
          id pg_catalog.int4 PRIMARY KEY,
          tenant pg_catalog.varchar(64) NOT NULL,
          space pg_catalog.bpchar(16) NOT NULL
        )
        """)

        Elzoo.TenantIsolation.Migration.protect({ti_s, "r14_guarded"},
          prefix: ti_s,
          tenant_column: "tenant",
          space_column: "space"
        )
      end)

      schemas = [ti_s | schemas]

      # 3. integration/sql (Migration + LookupMigration + PrefixIdentityMigration) + durable-job LookupBackfill
      sql_s = mk_schema.("sql")

      run_shadow_mig!(sql_s, 914_201, shadow, fn -> Elzoo.DurableLog.Postgres.Migration.up() end)

      run_shadow_mig!(sql_s, 914_202, shadow, fn ->
        Elzoo.DurableLog.Postgres.LookupMigration.up()
      end)

      run_shadow_mig!(sql_s, 914_203, shadow, fn ->
        Elzoo.DurableLog.Postgres.PrefixIdentityMigration.up(app_role)
      end)

      run_shadow_mig!(sql_s, 914_204, shadow, fn -> Elzoo.DurableJob.LookupBackfill.up() end)
      schemas = [sql_s | schemas]

      # 4. state/audit-log (up + secure + concurrent add_stream_index)
      aud_s = mk_schema.("aud")
      aud_store_s = mk_schema.("auds")

      run_shadow_mig!(aud_store_s, 914_301, shadow, fn ->
        Elzoo.DurableLog.Postgres.Migration.up()
      end)

      run_shadow_mig!(aud_s, 914_302, shadow, fn ->
        Elzoo.AuditLog.Migration.up(store_prefix: aud_store_s, carbonite_prefix: aud_s)
        Elzoo.AuditLog.Migration.secure(aud_s)
      end)

      q!("DROP INDEX #{qi(aud_s)}.elzoo_audit_changes_stream")

      run_shadow_concurrent_mig!(aud_s, 914_303, shadow, fn ->
        Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: aud_s)
      end)

      schemas = [aud_s, aud_store_s | schemas]

      # 5. integration/search-data (install with text_search + protect)
      # pgvector lives in `public`; place `<shadow>` ahead of `public` so every shadow object
      # intercepts ahead of `public` while `pgvector`'s `vector` type stays visible.
      sd_s = mk_schema.("sd")

      run_shadow_mig!(sd_s, 914_401, shadow, fn -> Elzoo.TenantIsolation.Migration.install(sd_s) end)

      decl = %{
        index_identity: "r14_guard_idx",
        descriptor: %{
          provider: "openai",
          model: "test-embedding",
          dimensions: 3,
          dtype: :float32,
          normalization: :unit_l2_verified
        },
        metric: :cosine,
        text_search: %{config: "english"}
      }

      {:ok, sd_binding} =
        Elzoo.SearchData.new(GuardRepo, decl, prefix: sd_s, tenant_isolation: %{prefix: sd_s})

      assert {:ok, ^sd_binding} =
               GuardRepo.checkout(fn ->
                 q!("SET search_path = pg_catalog, #{qi(shadow)}, public")

                 try do
                   Elzoo.SearchData.Migration.install(sd_binding)
                 after
                   q!("RESET search_path")
                 end
               end)

      run_shadow_mig!(sd_s, 914_402, shadow, fn ->
        Elzoo.SearchData.Migration.protect(sd_binding)
      end)

      schemas = [sd_s | schemas]

      # --- Non-vacuity negative control using the EXACT SAME catalog query helpers ---
      # Proves shadow_dependencies/2, deparsed_shadow_hits/2, and unpinned_procs/1 all report
      # non-empty hits when broken DDL is created under `SET LOCAL search_path = pg_catalog, <shadow>`.
      assert {:error, :nc_verified} =
               GuardRepo.transaction(fn ->
                 nc_s = "elzoo_r14_nc_#{tag}"
                 q!("CREATE SCHEMA #{qi(nc_s)}")
                 q!("SET LOCAL search_path = pg_catalog, #{qi(shadow)}")

                 q!(
                   "CREATE TABLE #{qi(nc_s)}.t (amount pg_catalog.numeric NOT NULL CHECK (amount <> 0), tenant pg_catalog.varchar(32) NOT NULL)"
                 )

                 q!("ALTER TABLE #{qi(nc_s)}.t ENABLE ROW LEVEL SECURITY")

                 q!("CREATE POLICY bad_pol ON #{qi(nc_s)}.t USING (tenant = 'a'::pg_catalog.text)")

                 q!(
                   "CREATE FUNCTION #{qi(nc_s)}.unpinned_helper() RETURNS pg_catalog.int4 LANGUAGE sql AS $$SELECT 1$$"
                 )

                 # Reset search_path to pg_catalog before deparsing so PostgreSQL schema-qualifies
                 # any operator/function bound outside pg_catalog (otherwise PG omits schema names
                 # that are currently visible in search_path).
                 q!("SET LOCAL search_path = pg_catalog")

                 assert shadow_dependencies([nc_s], shadow) != [],
                        "negative control failed: shadow_dependencies/2 missed shadow-bound CHECK/policy"

                 assert deparsed_shadow_hits([nc_s], shadow) != [],
                        "negative control failed: deparsed_shadow_hits/2 missed shadow-bound expressions"

                 assert unpinned_procs([nc_s]) != [],
                        "negative control failed: unpinned_procs/1 missed unpinned helper function"

                 GuardRepo.rollback(:nc_verified)
               end)

      # --- Positive object-count assertions (guards against silent empty catalog queries) ---
      counts = inspected_object_counts(schemas)
      assert counts.constraints > 0
      assert counts.policies > 0
      assert counts.indexes > 0
      assert counts.triggers > 0
      assert counts.procs > 0

      # --- Catalog assertions across ALL installed schemas ---
      shadow_deps = shadow_dependencies(schemas, shadow)

      assert shadow_deps == [],
             "installed Piece DDL objects depended on shadow schema #{shadow}: #{inspect(shadow_deps)}"

      deparsed_hits = deparsed_shadow_hits(schemas, shadow)

      assert deparsed_hits == [],
             "deparsed DDL expressions referenced shadow schema #{shadow}: #{inspect(deparsed_hits)}"

      bad_procs = unpinned_procs(schemas)

      assert bad_procs == [],
             "unpinned or unaudited installed pg_proc functions found: #{inspect(bad_procs)}"

      # --- Finite runtime checks under `SET LOCAL search_path = pg_catalog, "<shadow>"` ---
      assert {:ok, :ok} =
               GuardRepo.transaction(fn ->
                 q!("SET LOCAL search_path = pg_catalog, #{qi(shadow)}")

                 # 1) state/lease clock SQL
                 [[now_us]] = q!(Elzoo.Lease.Clock.postgres_sql())
                 assert is_integer(now_us) and now_us > 1_000_000_000_000_000

                 # 2) state/tenant-isolation verify/3 (runs reader_facts/2 inside pinned search_path)
                 assert :ok ==
                          Elzoo.TenantIsolation.verify(GuardRepo, {ti_s, "r14_guarded"},
                            prefix: ti_s,
                            tenant_column: "tenant",
                            space_column: "space"
                          )

                 # 3) state/audit-log verify/3 (runs catalog/3 inside pinned search_path; GuardRepo
                 #    is the audit owner so verify returns :not_secured rather than crashing/hijacking)
                 assert {:error, :not_secured} ==
                          Elzoo.AuditLog.verify(GuardRepo, aud_store_s, aud_s)

                 :ok
               end)
    end
  end

  defp shadow_dependencies(schemas, shadow) do
    q!(
      """
      SELECT
        n_obj.nspname,
        c_obj.relname,
        d.classid::pg_catalog.regclass::pg_catalog.text,
        d.refclassid::pg_catalog.regclass::pg_catalog.text,
        pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid),
        pg_catalog.pg_describe_object(d.refclassid, d.refobjid, d.refobjsubid)
      FROM pg_catalog.pg_depend d
      LEFT JOIN pg_catalog.pg_class c_obj
        ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_class'::pg_catalog.regclass
        AND c_obj.oid OPERATOR(pg_catalog.=) d.objid
      LEFT JOIN pg_catalog.pg_constraint con
        ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_constraint'::pg_catalog.regclass
        AND con.oid OPERATOR(pg_catalog.=) d.objid
      LEFT JOIN pg_catalog.pg_policy pol
        ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_policy'::pg_catalog.regclass
        AND pol.oid OPERATOR(pg_catalog.=) d.objid
      LEFT JOIN pg_catalog.pg_class c_pol ON c_pol.oid OPERATOR(pg_catalog.=) pol.polrelid
      LEFT JOIN pg_catalog.pg_attrdef ad
        ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_attrdef'::pg_catalog.regclass
        AND ad.oid OPERATOR(pg_catalog.=) d.objid
      LEFT JOIN pg_catalog.pg_class c_ad ON c_ad.oid OPERATOR(pg_catalog.=) ad.adrelid
      LEFT JOIN pg_catalog.pg_proc pr
        ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_proc'::pg_catalog.regclass
        AND pr.oid OPERATOR(pg_catalog.=) d.objid
      LEFT JOIN pg_catalog.pg_trigger tg
        ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_trigger'::pg_catalog.regclass
        AND tg.oid OPERATOR(pg_catalog.=) d.objid
      LEFT JOIN pg_catalog.pg_class c_tg ON c_tg.oid OPERATOR(pg_catalog.=) tg.tgrelid
      JOIN pg_catalog.pg_namespace n_obj
        ON n_obj.oid OPERATOR(pg_catalog.=) COALESCE(
          c_obj.relnamespace,
          con.connamespace,
          c_pol.relnamespace,
          c_ad.relnamespace,
          pr.pronamespace,
          c_tg.relnamespace
        )
      LEFT JOIN pg_catalog.pg_proc ref_p
        ON d.refclassid OPERATOR(pg_catalog.=) 'pg_catalog.pg_proc'::pg_catalog.regclass
        AND ref_p.oid OPERATOR(pg_catalog.=) d.refobjid
      LEFT JOIN pg_catalog.pg_operator ref_o
        ON d.refclassid OPERATOR(pg_catalog.=) 'pg_catalog.pg_operator'::pg_catalog.regclass
        AND ref_o.oid OPERATOR(pg_catalog.=) d.refobjid
      LEFT JOIN pg_catalog.pg_type ref_t
        ON d.refclassid OPERATOR(pg_catalog.=) 'pg_catalog.pg_type'::pg_catalog.regclass
        AND ref_t.oid OPERATOR(pg_catalog.=) d.refobjid
      JOIN pg_catalog.pg_namespace n_ref
        ON n_ref.oid OPERATOR(pg_catalog.=) COALESCE(
          ref_p.pronamespace,
          ref_o.oprnamespace,
          ref_t.typnamespace
        )
      WHERE n_obj.nspname = ANY($1::pg_catalog.text[])
        AND n_ref.nspname OPERATOR(pg_catalog.=) $2
      """,
      [schemas, shadow]
    )
  end

  defp deparsed_shadow_hits(schemas, shadow) do
    q!(
      """
      SELECT kind, nspname, name, expr FROM (
        SELECT 'constraint' AS kind, n.nspname, c.conname AS name, pg_catalog.pg_get_constraintdef(c.oid) AS expr
        FROM pg_catalog.pg_constraint c
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.connamespace
        WHERE n.nspname = ANY($1::pg_catalog.text[])
        UNION ALL
        SELECT 'policy', n.nspname, p.polname,
               COALESCE(pg_catalog.pg_get_expr(p.polqual, p.polrelid), '') || ' ' ||
               COALESCE(pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid), '')
        FROM pg_catalog.pg_policy p
        JOIN pg_catalog.pg_class r ON r.oid OPERATOR(pg_catalog.=) p.polrelid
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) r.relnamespace
        WHERE n.nspname = ANY($1::pg_catalog.text[])
        UNION ALL
        SELECT 'index', n.nspname, c.relname, pg_catalog.pg_get_indexdef(c.oid)
        FROM pg_catalog.pg_index i
        JOIN pg_catalog.pg_class c ON c.oid OPERATOR(pg_catalog.=) i.indexrelid
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.relnamespace
        WHERE n.nspname = ANY($1::pg_catalog.text[])
        UNION ALL
        SELECT 'default', n.nspname, r.relname, pg_catalog.pg_get_expr(a.adbin, a.adrelid)
        FROM pg_catalog.pg_attrdef a
        JOIN pg_catalog.pg_class r ON r.oid OPERATOR(pg_catalog.=) a.adrelid
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) r.relnamespace
        WHERE n.nspname = ANY($1::pg_catalog.text[])
        UNION ALL
        SELECT 'trigger', n.nspname, t.tgname, pg_catalog.pg_get_triggerdef(t.oid)
        FROM pg_catalog.pg_trigger t
        JOIN pg_catalog.pg_class r ON r.oid OPERATOR(pg_catalog.=) t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) r.relnamespace
        WHERE NOT t.tgisinternal AND n.nspname = ANY($1::pg_catalog.text[])
      ) all_exprs
      WHERE pg_catalog.strpos(expr, $2) OPERATOR(pg_catalog.>) 0
      """,
      [schemas, shadow]
    )
  end

  defp unpinned_procs(schemas) do
    procs =
      q!(
        """
        SELECT n.nspname, p.proname, p.prosecdef, COALESCE(p.proconfig, '{}'::pg_catalog.text[]), p.prosrc
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) p.pronamespace
        WHERE n.nspname = ANY($1::pg_catalog.text[])
        """,
        [schemas]
      )

    Enum.reject(procs, fn [_ns, proname, prosecdef, proconfig, prosrc] ->
      pinned? =
        Enum.any?(proconfig, fn cfg ->
          cfg in [
            "search_path=pg_catalog, pg_temp",
            ~s(search_path="pg_catalog", "pg_temp")
          ]
        end)

      cond do
        pinned? ->
          true

        not prosecdef and proname in ["elzoo_tenant_id", "elzoo_space_ids"] and
            String.contains?(prosrc, "pg_catalog.current_setting") ->
          true

        not prosecdef and proname == "oban_jobs_notify" ->
          # Upstream Oban notification trigger function (not authored by Elzoo).
          true

        true ->
          false
      end
    end)
  end

  defp inspected_object_counts(schemas) do
    [[constraints, policies, indexes, triggers, procs]] =
      q!(
        """
        SELECT
          (SELECT count(*) FROM pg_catalog.pg_constraint c JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.connamespace WHERE n.nspname = ANY($1::pg_catalog.text[])),
          (SELECT count(*) FROM pg_catalog.pg_policy p JOIN pg_catalog.pg_class r ON r.oid OPERATOR(pg_catalog.=) p.polrelid JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) r.relnamespace WHERE n.nspname = ANY($1::pg_catalog.text[])),
          (SELECT count(*) FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid OPERATOR(pg_catalog.=) i.indexrelid JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) c.relnamespace WHERE n.nspname = ANY($1::pg_catalog.text[])),
          (SELECT count(*) FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class r ON r.oid OPERATOR(pg_catalog.=) t.tgrelid JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) r.relnamespace WHERE NOT t.tgisinternal AND n.nspname = ANY($1::pg_catalog.text[])),
          (SELECT count(*) FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid OPERATOR(pg_catalog.=) p.pronamespace WHERE n.nspname = ANY($1::pg_catalog.text[]))
        """,
        [schemas]
      )

    %{
      constraints: constraints,
      policies: policies,
      indexes: indexes,
      triggers: triggers,
      procs: procs
    }
  end

  defp run_shadow_mig!(prefix, version, shadow, fun) do
    :persistent_term.put({ShadowMig, :job}, {shadow, fun})

    try do
      :ok = Ecto.Migrator.up(GuardRepo, version, ShadowMig, prefix: prefix, log: false)
    after
      :persistent_term.erase({ShadowMig, :job})
    end
  end

  defp run_shadow_concurrent_mig!(prefix, version, shadow, fun) do
    :persistent_term.put({ShadowConcurrentMig, :job}, {shadow, fun})

    try do
      :ok = Ecto.Migrator.up(GuardRepo, version, ShadowConcurrentMig, prefix: prefix, log: false)
    after
      :persistent_term.erase({ShadowConcurrentMig, :job})
    end
  end

  defp q!(sql, params \\ []), do: SQL.query!(GuardRepo, sql, params, log: false).rows
  defp qi(ident), do: ~s|"#{ident}"|
end
