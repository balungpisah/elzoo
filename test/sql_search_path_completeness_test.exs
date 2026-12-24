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

  defmodule ShadowRuntimeRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  # Minimal test doubles for Pieces that require a provider/transport/intent Need on construction.
  defmodule FakePaymentProvider do
    def charge(_req), do: {:ok, %{provider_ref: "ch_r15", state: :succeeded}}
    def refund(_req), do: {:ok, %{provider_ref: "re_r15", state: :succeeded}}
    def poll(_req), do: {:ok, %{provider_ref: "ch_r15", state: :succeeded}}
    def verify_event(_raw, _opts), do: {:error, :invalid}
  end

  defmodule FakeWebhookBinding do
    use Elzoo.WebhookOut.Binding, provider_account: "wh:r15", recovery_grace_ms: 1_000
  end

  defmodule FakeEmbedBinding do
    use Elzoo.AiEmbedding.Binding,
      id: "r15-embed",
      provider_account: "embed:r15",
      recovery_grace_ms: 600_000
  end

  defmodule FakeEmbedProvider do
    @behaviour Elzoo.AiEmbedding.Provider

    @impl true
    def capabilities do
      %{
        piece: "test/r15-embed",
        provider: "openai",
        wire_surface: "embeddings",
        models: %{"test-embedding" => %{native: 3, min: 3, max: 3}},
        input_types: [:unspecified, :document],
        max_inputs: 64,
        convention: %{input_includes_cached: false},
        options: %{}
      }
    end

    @impl true
    def translate(request, cfg), do: {:ok, %{request: request, cfg: cfg}}

    @impl true
    def call(_req, _opts), do: {:transport, :timeout}

    @impl true
    def decode(_raw, _req), do: {:error, :malformed}

    @impl true
    def classify_failure(_err), do: :unavailable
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

  # Every PostgreSQL-backed Piece under pieces/*/*/ must appear here and be exercised live
  # against ShadowRuntimeRepo (`search_path = pg_catalog, "<shadow>", public`).
  @covered_pg_pieces Enum.sort([
                       "pieces/assembly/durable-job",
                       "pieces/assembly/knowledge-ingest",
                       "pieces/assembly/ledger-checkout",
                       "pieces/delivery/dead-letter-store",
                       "pieces/delivery/durable-mailbox",
                       "pieces/domain/invoice",
                       "pieces/domain/journal",
                       "pieces/domain/metering",
                       "pieces/domain/payment-lifecycle",
                       "pieces/domain/plan",
                       "pieces/domain/quota",
                       "pieces/integration/jobs",
                       "pieces/integration/oauth-client",
                       "pieces/integration/search-data",
                       "pieces/integration/sql",
                       "pieces/integration/webhook-out",
                       "pieces/state/audit-log",
                       "pieces/state/lease",
                       "pieces/state/memory-record",
                       "pieces/state/retention-erasure",
                       "pieces/state/tenant-isolation",
                       "pieces/workflow/work-item"
                     ])

  describe "static SQL search_path guard" do
    test "every Piece library file passes SqlSearchPathGuard.check!/0" do
      assert :ok == SqlSearchPathGuard.check!()
    end

    test "negative controls: guard catches each CVE-2018-1058 hazard class, cross-function/module helpers, and accepts qualified forms" do
      bad_samples = [
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: "SELECT * FROM unnest($1::text[])" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT convert_from(payload, 'UTF8') FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT convert_to(name, 'UTF8') FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT lower(col) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT cardinality(arr) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT array_length(arr, 1) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT current_setting('transaction_isolation')" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT to_tsvector('english', body) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT pg_advisory_xact_lock(42)" end|},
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
        # Cross-function and module-attribute SQL fragment helpers (no SQL verb in helper)
        {:unqualified_hijackable_function,
         ~S|defmodule M do def q(t), do: "SELECT * FROM #{t} WHERE #{where_frag()}" ; defp where_frag, do: "lower(name) = $1" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def q(t), do: "SELECT * FROM #{t} WHERE #{where_frag}" ; defp where_frag, do: "lower(name) = $1" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def q(t), do: "SELECT * FROM #{t} WHERE #{step_a()}" ; defp step_a, do: step_b() ; defp step_b, do: "cardinality(tags) > 0" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do @where_frag "lower(col) = $1" ; def q(t), do: "SELECT * FROM #{t} WHERE #{@where_frag}" end|},
        # Cross-module helpers via alias, variable chaining, nested defmodule, capture, and pipe
        {:unqualified_hijackable_function,
         ~S|defmodule A.H do def frag, do: "lower(x) = $1" end; defmodule B do alias A.H; def q(t) do a = H.frag(); b = a; "SELECT * FROM #{t} WHERE #{b}" end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule Outer do defmodule Inner do def frag, do: "convert_from(b, 'UTF8')" end; def q, do: "SELECT " <> Inner.frag() end|},
        {:unqualified_hijackable_function,
         ~S|defmodule H do def col(c), do: "lower(#{c})" end; defmodule Q do def q(cs), do: "SELECT " <> Enum.map_join(cs, ", ", &H.col/1) <> " FROM t" end|},
        {:unqualified_hijackable_function,
         ~S'defmodule H do def pred, do: "upper(k) = $1" end; defmodule Q do def q, do: "SELECT 1 FROM t WHERE " <> ([H.pred()] |> Enum.join(" AND ")) end'},
        # Caller-supplied fragments passed into SQL builders (direct arg, concat, keyword, fn, multi-hop, cross-module)
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: upd(repo, "lower(x)"); defp upd(repo, set), do: repo.query("UPDATE t SET #{set}") end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: upd(repo, "lower(x)"); defp upd(repo, set), do: Ecto.Adapters.SQL.query!(repo, "UPDATE t SET " <> set, []) end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: upd(repo, set: "lower(x)"); defp upd(repo, opts) do set = Keyword.get(opts, :set); repo.query("UPDATE t SET #{set}") end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: upd(repo, fn -> "lower(x)" end); defp upd(repo, f), do: repo.query("UPDATE t SET #{f.()}") end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: wrap(repo, frag()); defp frag, do: "lower(x)"; defp wrap(repo, s), do: upd(repo, s); defp upd(repo, set), do: repo.query("UPDATE t SET #{set}") end|},
        {:unqualified_hijackable_function,
         ~S|defmodule B do def upd(repo, set), do: repo.query("UPDATE t SET #{set}") end; defmodule A do def a(repo), do: B.upd(repo, "lower(x)") end|},
        # Caller-fragment edge cases: @prefix attr, tuple unpacking, omitted default shifting arg index
        {:unqualified_hijackable_function,
         ~S|defmodule M do @prefix "SELECT "; def read(repo), do: run(repo, "lower(x)"); defp run(repo, expr), do: repo.query(@prefix <> expr) end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: run(repo, {"lower(x)", []}); defp run(repo, input) do {frag, binds} = input; Ecto.Adapters.SQL.query!(repo, "SELECT " <> frag, binds) end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: run(repo, "lower(x) = $1"); defp run(repo, binds \\ [], pred), do: Ecto.Adapters.SQL.query!(repo, "SELECT 1 FROM t WHERE #{pred}", binds) end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: upd(repo, [], "lower(x)"); defp upd(repo, opts, fallback) do set = Keyword.get(opts, :set, fallback); repo.query("UPDATE t SET #{set}") end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: upd(repo, [set: "lower(x)", set: "1"]); defp upd(repo, opts) do set = Keyword.get(opts, :set); repo.query("UPDATE t SET #{set}") end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: run(repo, [sql: "1", sql: "lower('X')"]); defp run(repo, [sql: _first, sql: expr]), do: repo.query("SELECT " <> expr) end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(repo), do: wrap(repo, predicate: "lower(x)", note: "ok"); defp wrap(repo, opts), do: run(repo, sql: opts[:predicate]); defp run(repo, opts) do s = Keyword.get(opts, :sql); repo.query("SELECT #{s}") end end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def a(conf), do: run(conf, "lower(x)"); defp run(conf, sql), do: Oban.Repo.query!(conf, sql, []) end|},
        # Numeric <op> integer (EXTRACT and explicit ::numeric casts, both orders and parenthesized)
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1000 * EXTRACT(EPOCH FROM pg_catalog.clock_timestamp())" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) >= 0" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE x::numeric <> 0" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE (x::pg_catalog.numeric(38,0)) >= -1" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE 0 < x::numeric" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT $1::numeric + $2::int4" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 5::int8 + 1::numeric" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT (5::int8) + (1::numeric)" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT x::numeric + (2)" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 9223372036854775807 + 1.0" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 1.0 + 2 * 3" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 1.0 + 5 % 2" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT vals[1]::numeric + 2 FROM t" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS numeric LANGUAGE sql AS $$ SELECT 1.0 + 2 $$" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "DO $$ BEGIN PERFORM 1.0 + 2; END $$" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "DO $e\u0301$ BEGIN PERFORM 1.0 + 2; END $e\u0301$" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "DO LANGUAGE 'plpgsql' $$ BEGIN PERFORM (SELECT lower('ABC')); END; $$" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "DO LANGUAGE \\"plpgsql\\" $$ BEGIN PERFORM (SELECT lower('ABC')); END; $$" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT \\"$$\\" FROM (SELECT 1.0 + 2 AS \\"$$\\") AS q" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT $$a--b$$,\n 1.0 + 2" end|},
        # Varchar / bpchar <op> incompatible string/text operand
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::varchar = 'a'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE payload ->> 'k' = c::varchar" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE payload #>> '{a}' = c::varchar" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE vals[1]::varchar = 'a'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::varchar = $$a$$" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE 'a'::text = c::bpchar(8)" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::bpchar = 'a'::text" end|},
        {:unqualified_varchar_text_op,
         ~S(defmodule M do def q, do: "SELECT 1 FROM t WHERE c::bpchar || 'a'::bpchar = 'aa'" end)},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::bpchar ~ 'a'::bpchar" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::bpchar ~ 'a'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE a::varchar = b::varchar" end|},
        # Ecto.Query.fragment / Ecto.Query.API.fragment (no SQL verb required)
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q(x), do: where(T, [j], fragment("lower(?) = ?", j.name, ^x)) end|},
        {:unqualified_extension_operator,
         ~s|defmodule M do def q(v), do: where(T, [j], fragment("? <=> ?", j.embedding, ^v)) end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: where(T, [j], fragment("?::numeric + 2 > 0", j.amount)) end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: where(T, [j], fragment("?::varchar = 'a'", j.name)) end|},
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: where(T, [j], fragment("? IN (SELECT unnest(ARRAY[?, ?]))", j.id, j.a, j.b)) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q(x), do: where(T, [j], Ecto.Query.API.fragment("lower(?) = ?", j.name, ^x)) end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do alias Ecto.Query.API; def q, do: where(T, [j], API.fragment("?::numeric + 2", j.amount)) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a, do: run("lower(?)"); defp run(tpl), do: where(T, [j], fragment(tpl, j.name)) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: where(T, [j], fragment(frag(), j.name)); defp frag, do: "lower(?)" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: where(T, [j], fragment("? = ?", j.name, fragment("lower(?)", j.other))) end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: where(T, [j], fragment("? = ?", j.amount, Ecto.Query.API.fragment("?::numeric + 2", j.other))) end|},
        # unnest(ARRAY[...]) bracket depth tracking
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: "SELECT * FROM unnest(ARRAY['a'::text, 'b'::text])" end|},
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: "SELECT * FROM unnest(ARRAY[ARRAY[1, 2], ARRAY[3, 4]])" end|},
        {:unqualified_single_arg_unnest,
         ~s|defmodule M do def q, do: "SELECT * FROM unnest(ARRAY[1, 2, 3]::int4[])" end|},
        # Single-quoted routine / DO bodies (plain '...' and escape E'...')
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS text LANGUAGE sql AS 'SELECT lower(''ABC'')'" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS numeric LANGUAGE sql AS 'SELECT 1.0 + 2'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "CREATE PROCEDURE p() LANGUAGE plpgsql AS 'BEGIN PERFORM ''a''::varchar = ''b''; END'" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "DO 'BEGIN PERFORM lower(''ABC''); END'" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "DO 'BEGIN PERFORM 1.0 + 2; END'" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "DO LANGUAGE plpgsql 'BEGIN PERFORM 1.0 + 2; END'" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "DO LANGUAGE 'plpgsql' 'BEGIN PERFORM lower(''ABC''); END'" end|},
        {:unqualified_hijackable_function,
         ~S|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS text LANGUAGE sql AS E'SELECT lower(\\'ABC\\')'" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "DO E'BEGIN PERFORM 1.0 + 2; END'" end|},
        # Unqualified OPERATOR(...) without schema prefix
        {:unqualified_extension_operator,
         ~s|defmodule M do def q, do: "SELECT embedding OPERATOR(<=>) $1 FROM t" end|},
        {:unqualified_extension_operator,
         ~s|defmodule M do def q, do: "SELECT embedding OPERATOR( <=> ) $1 FROM t" end|},
        {:unqualified_extension_operator,
         ~s|defmodule M do def q, do: "SELECT embedding OPERATOR(.<=>) $1 FROM t" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 1.0 OPERATOR(+) 2" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT x::numeric OPERATOR(<>) 0 FROM t" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 5::numeric OPERATOR(%) 2" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 2 OPERATOR(^) 3::numeric" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1.0 + 2 OPERATOR(^) 3" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1.0 + 2.0 OPERATOR(^) 3" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::varchar OPERATOR(=) 'a'" end|},
        {:unqualified_varchar_text_op,
         ~S{defmodule M do def q, do: "SELECT 1 FROM t WHERE c::bpchar OPERATOR(||) 'a' = 'aa'" end}},
        # % and ^ cross-type numeric/int operators (including previously inverted good_samples entry)
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1.0 + 5 % 2 ^ 3::numeric" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 5::numeric % 2" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 5 % 2::numeric" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 2::numeric ^ 3" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT 2 ^ 3::numeric" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT (2.0 ^ 3.0) + 1" end|},
        # General EXTRACT(...), char varying, dec, typed literals, and length/strpos/starts_with
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT EXTRACT(YEAR FROM ts) + 1 FROM t" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT EXTRACT('epoch' FROM ts) * 1000 FROM t" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT EXTRACT('year' FROM ts) = 2026 FROM t" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE c::char varying = 'a'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE CAST(c AS char varying(16)) = 'a'" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE x::dec <> 0" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT 1 FROM t WHERE CAST(x AS dec(10, 2)) + 1 > 0" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT NUMERIC '1' + 2" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT NUMERIC(10, 2) '1.5' + 2" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT DEC '1' + 2" end|},
        {:unqualified_numeric_int_op,
         ~s|defmodule M do def q, do: "SELECT pg_catalog.numeric '1' + 2" end|},
        {:unqualified_numeric_int_op, ~s|defmodule M do def q, do: "SELECT INT4 '2' + 1.0" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT VARCHAR 'a' = 'b'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT CHAR VARYING 'a' = 'b'" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT CHARACTER 'a' = 'b'::text" end|},
        {:unqualified_varchar_text_op,
         ~s|defmodule M do def q, do: "SELECT TEXT 'a' = c::bpchar FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT length(col) FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT strpos(col, '/') FROM t" end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def q, do: "SELECT starts_with(col, 'jobs/') FROM t" end|},
        # Runner arg-index fixes: execute/2 down_sql, local query(repo, sql), stream/prepare/prepare_execute
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a, do: run("CREATE TABLE t (id int)", "lower(x)"); defp run(u, d), do: execute(u, d) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule H do def down_sql, do: "lower(x)" end; defmodule M do def up, do: Ecto.Migration.execute("CREATE TABLE t (id int)", H.down_sql()) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a(repo), do: run(repo, "lower(x)"); defp run(repo, sql), do: query(repo, sql) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a(repo), do: run(repo, "lower(x)"); defp run(repo, sql), do: query!(repo, sql, []) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a(repo), do: run(repo, "lower(x)"); defp run(repo, sql), do: Ecto.Adapters.SQL.stream(repo, sql, []) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a(conn), do: run(conn, "lower(x)"); defp run(conn, sql), do: Postgrex.stream(conn, sql, []) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a(conn), do: run(conn, "lower(x)"); defp run(conn, sql), do: Postgrex.prepare(conn, "s", sql) end|},
        {:unqualified_hijackable_function,
         ~s|defmodule M do def a(conn), do: run(conn, "lower(x)"); defp run(conn, sql), do: Postgrex.prepare_execute!(conn, "s", sql, []) end|}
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
        ~s|defmodule M do def q, do: "SELECT * FROM unnest(ARRAY['a'::pg_catalog.text, 'b'::pg_catalog.text], ARRAY[1, 2]) AS u(a, b)" end|,
        ~s|defmodule M do def q, do: "SELECT * FROM pg_catalog.unnest($1::pg_catalog.text[])" end|,
        ~s|defmodule M do def q, do: "SELECT * FROM pg_catalog.unnest(ARRAY['a'::pg_catalog.text, 'b'::pg_catalog.text])" end|,
        ~s|defmodule M do def q, do: "SELECT pg_catalog.convert_from(payload, 'UTF8'::pg_catalog.name) FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT embedding OPERATOR(public.<=>) $1 FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT embedding OPERATOR(\\"public\\".<=>) $1 FROM t" end|,
        ~S|defmodule M do def q(ext), do: "SELECT embedding OPERATOR(#{ext}.<=>) $1 FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) OPERATOR(pg_catalog.*) 1000::pg_catalog.numeric" end|,
        ~s|defmodule M do def q, do: "SELECT EXTRACT(YEAR FROM ts) OPERATOR(pg_catalog.=) 2026::pg_catalog.numeric FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT EXTRACT('epoch' FROM ts) OPERATOR(pg_catalog.*) 1000::pg_catalog.numeric FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT 1.5 + $1::numeric" end|,
        ~s|defmodule M do def q, do: "SELECT x::numeric + 2." end|,
        ~s|defmodule M do def q, do: "SELECT 2.5e-3 + x::numeric" end|,
        ~s|defmodule M do def q, do: "SELECT x::numeric + 2.5E+3" end|,
        ~s|defmodule M do def q, do: "SELECT .5 + x::numeric" end|,
        ~s|defmodule M do def q, do: "SELECT 9223372036854775808 + 1.0" end|,
        ~s|defmodule M do def q, do: "SELECT $$1.0 + 2$$" end|,
        ~s|defmodule M do def q, do: "SELECT $tag$1.0 + 2$tag$" end|,
        ~s|defmodule M do def q, do: "SELECT $$lower(x)$$" end|,
        ~s|defmodule M do def q, do: "SELECT $tag$a <=> b$tag$" end|,
        ~s|defmodule M do def q, do: "SELECT $é$ 1.0 + 2 $é$" end|,
        ~s|defmodule M do def q, do: "SELECT 1 AS \\"cost$$\\", $$lower(x)$$" end|,
        ~s|defmodule M do def q, do: "SELECT 1 AS \\"cost$é$\\", $é$a <=> b$é$" end|,
        ~s|defmodule M do def q, do: "SELECT 1 AS cost$$, $$1.0 + 2$$" end|,
        ~s|defmodule M do def q, do: "SELECT 1 AS cost$$, $$c::varchar = $q$a$q$ $$" end|,
        ~s|defmodule M do def q, do: "SELECT 1 AS \\"$$lower(x)$$\\"" end|,
        ~s|defmodule M do def q, do: "SELECT 1 AS \\"a$$<=>$$\\"" end|,
        ~s|defmodule M do def q, do: "How do $5 credits affect 1.0 + 2?" end|,
        ~s|defmodule M do def q, do: "SELECT 1.0 + 2 * 3::float8" end|,
        ~s|defmodule M do def q, do: "SELECT 1.0 + 2 * 3.0::float8" end|,
        ~s|defmodule M do def q, do: "SELECT 5.0 % 2.0, 2.0 ^ 3.0, 5 % 2" end|,
        ~s|defmodule M do def q, do: "SELECT 5::pg_catalog.numeric OPERATOR(pg_catalog.%) 2::pg_catalog.numeric" end|,
        ~s|defmodule M do def q, do: "SELECT 2::pg_catalog.numeric OPERATOR(pg_catalog.^) 3::pg_catalog.numeric" end|,
        ~s|defmodule M do def q, do: "SELECT 1.0 OPERATOR(pg_catalog.+) 2::pg_catalog.numeric" end|,
        ~s|defmodule M do def q, do: "SELECT 5.0 OPERATOR(*) 2 + 1::double precision" end|,
        ~s|defmodule M do def q, do: "SELECT payload OPERATOR(pg_catalog.?) 'k' FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT $1::numeric + $2" end|,
        ~s|defmodule M do def q, do: "SELECT x::pg_catalog.numeric OPERATOR(pg_catalog.<>) 0::pg_catalog.numeric" end|,
        ~s|defmodule M do def q, do: "SELECT NUMERIC '1' OPERATOR(pg_catalog.+) 2::pg_catalog.numeric" end|,
        ~s|defmodule M do def q, do: "SELECT NUMERIC '1' + NUMERIC '2'" end|,
        ~s|defmodule M do def q, do: "SELECT CHAR 'a' = 'b'" end|,
        ~s|defmodule M do def q, do: "SELECT c::bpchar = 'a'::bpchar FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT c::bpchar = 'a' FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT c::bpchar ~ 'a'::text FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT c::varchar::pg_catalog.text OPERATOR(pg_catalog.=) 'a'::pg_catalog.text" end|,
        ~s|defmodule M do def q, do: "SELECT c::char varying::pg_catalog.text OPERATOR(pg_catalog.=) 'a'::pg_catalog.text FROM t" end|,
        ~s|defmodule M do def q, do: "SELECT pg_catalog.length(col), pg_catalog.strpos(col, '/'), pg_catalog.starts_with(col, 'jobs/'), octet_length(col) FROM t" end|,
        ~s|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS text LANGUAGE sql AS 'SELECT ''lower(x)'''" end|,
        ~S|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS text LANGUAGE sql AS E'SELECT \\'lower(x)\\''" end|,
        ~s|defmodule M do def q, do: "CREATE FUNCTION f() RETURNS text LANGUAGE sql AS 'SELECT pg_catalog.lower(''ABC'')'" end|,
        ~s|defmodule M do def q, do: "DO 'BEGIN PERFORM pg_catalog.lower(''ABC''); END'" end|,
        ~s|defmodule M do def q, do: "DO LANGUAGE plpgsql 'BEGIN PERFORM ''1.0 + 2''; END'" end|,
        ~s|defmodule M do def q(v), do: where(T, [j], fragment("? @> ?", j.args, ^%{"k" => v})) end|,
        ~s|defmodule M do def q(v), do: where(T, [j], fragment("pg_catalog.lower(?) = ?", j.name, ^v)) end|,
        ~s|defmodule M do def q, do: where(T, [j], Ecto.Query.API.fragment("?::pg_catalog.numeric OPERATOR(pg_catalog.+) 2::pg_catalog.numeric", j.amount)) end|,
        ~s|defmodule M do def q, do: where(T, [j], fragment("? = ?", j.name, "lower(x)")) end|,
        ~s|defmodule M do def q, do: where(T, [j], fragment("? @> ?", j.args, ^%{"k" => "lower(x)"})) end|,
        ~s|defmodule M do def q, do: where(T, [j], Ecto.Query.API.fragment("? = ?", j.name, "lower(x)")) end|,
        ~s|defmodule M do alias Ecto.Query.API; def q, do: where(T, [j], API.fragment("? = ?", j.name, "lower(x)")) end|,
        ~s|defmodule M do def q, do: where(T, [j], fragment("? = ?", j.name, fragment("? = ?", j.other, "lower(x)"))) end|,
        ~s|defmodule M do def a, do: run("lower(x) failed"); defp run(msg), do: where(T, [j], fragment("? = ?", j.col, ^msg)) end|,
        ~s|defmodule H do def err, do: "lower(x) failed" end; defmodule M do def q, do: where(T, [j], fragment("? = ?", j.col, ^H.err())) end|,
        ~s|defmodule M do @doc "SELECT unnest($1) and lower(x)"; def ok, do: :ok end|,
        ~s|defmodule H do def err, do: "lower(x) failed" end; defmodule Q do def q do _ = H.err(); "SELECT 1" end end|,
        ~s|defmodule M do def a(repo), do: ins(repo, "lower(x) failed"); defp ins(repo, msg), do: Ecto.Adapters.SQL.query!(repo, "INSERT INTO t VALUES ($1)", [msg]) end|,
        ~s|defmodule M do alias MyApp.Repo; def a, do: ins("lower(x) failed"); defp ins(msg), do: Repo.query!("INSERT INTO notes VALUES ($1)", [msg]) end|,
        ~S'defmodule M do alias Ecto.Adapters.SQL; def a(repo), do: ins(repo, "lower(x) failed"); defp ins(repo, msg), do: repo |> SQL.query!("INSERT INTO notes VALUES ($1)", [msg]) end',
        ~S|defmodule M do def a(repo), do: upd(repo, set: "status = $1", note: "lower(x) failed"); defp upd(repo, opts) do set = Keyword.get(opts, :set); note = Keyword.get(opts, :note); Ecto.Adapters.SQL.query!(repo, "UPDATE t SET #{set}", [note]) end end|,
        ~s|defmodule M do def a(repo), do: run(repo, {"1", ["lower(x) failed"]}); defp run(repo, input) do {frag, binds} = input; Ecto.Adapters.SQL.query!(repo, "SELECT " <> frag, binds) end end|,
        ~s|defmodule M do def a(conf), do: run(conf, "lower(x) failed"); defp run(conf, msg), do: Oban.Repo.query!(conf, "SELECT $1", [msg]) end|,
        ~s|defmodule M do def a(repo), do: run(repo, [sql: "lower('X') failed", sql: "1"]); defp run(repo, [sql: _first, sql: expr]), do: repo.query("SELECT " <> expr) end|,
        ~s|defmodule M do def a(repo), do: run(repo, note: "lower(x) failed"); defp run(repo, [sql: expr]), do: repo.query("SELECT " <> expr); defp run(repo, [note: note]), do: Ecto.Adapters.SQL.query!(repo, "SELECT $1", [note]) end|,
        ~s|defmodule M do def a, do: run("lower(x) failed", "1"); defp run(repo, expr), do: query(repo, "SELECT " <> expr) end|,
        ~s|defmodule M do def a, do: run("lower(x) failed"); defp run(msg), do: query("SELECT $1", [msg]) end|,
        ~s|defmodule M do def a, do: run(["lower(x) failed"]); defp run(binds), do: query("SELECT $1", binds) end|,
        ~s|defmodule M do def a(conn), do: run(conn, "lower(x) failed", "lower(y) failed"); defp run(conn, name, msg), do: Postgrex.prepare_execute(conn, name, "SELECT $1", [msg]) end|,
        ~s|defmodule M do def a(repo), do: run(repo, "lower(x) failed"); defp run(repo, msg), do: Ecto.Adapters.SQL.stream(repo, "SELECT $1", [msg]) end|,
        ~s|defmodule M do def a, do: prepare("lower(x) failed"); defp prepare(x), do: {:ok, x} end|,
        ~s|defmodule M do def a, do: execute(:c, "lower(x) failed", :ok); defp execute(_c, x, _d), do: x end|
      ]

      for src <- good_samples do
        assert SqlSearchPathGuard.scan_source(src, "synthetic_ok.ex") == [],
               "expected zero violations for #{src}"
      end
    end

    test "scan_root/1 catches cross-file SQL fragment helpers across separate Piece files" do
      tmp_root =
        Path.join(
          System.tmp_dir!(),
          "elzoo_sql_guard_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
        )

      lib_dir = Path.join(tmp_root, "pieces/test/demo/lib")
      File.mkdir_p!(lib_dir)
      on_exit(fn -> File.rm_rf!(tmp_root) end)

      File.write!(
        Path.join(lib_dir, "helper.ex"),
        """
        defmodule Demo.SqlHelper do
          def filter_clause, do: "lower(email) = $1"
        end
        """
      )

      File.write!(
        Path.join(lib_dir, "query.ex"),
        """
        defmodule Demo.Query do
          alias Demo.SqlHelper
          def fetch(t), do: "SELECT id FROM \#{t} WHERE \#{SqlHelper.filter_clause()}"
        end
        """
      )

      assert [
               %{
                 file: "pieces/test/demo/lib/helper.ex",
                 line: 2,
                 rule: :unqualified_hijackable_function
               }
             ] = SqlSearchPathGuard.scan_root(tmp_root)
    end

    test "scan_root/1 requires SET LOCAL search_path pin in executable AST (not comments or @doc)" do
      tmp_root =
        Path.join(
          System.tmp_dir!(),
          "elzoo_sql_pin_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
        )

      audit_dir = Path.join(tmp_root, "pieces/state/audit-log/lib/elzoo")
      tenant_dir = Path.join(tmp_root, "pieces/state/tenant-isolation/lib/elzoo")
      File.mkdir_p!(audit_dir)
      File.mkdir_p!(tenant_dir)
      on_exit(fn -> File.rm_rf!(tmp_root) end)

      # Only comments and @doc/@moduledoc mention the pin — must fail with :missing_search_path_pin.
      File.write!(
        Path.join(audit_dir, "audit_log.ex"),
        """
        defmodule Elzoo.AuditLog do
          @moduledoc "Runs under SET LOCAL search_path = pg_catalog, pg_temp"
          @doc "SET LOCAL search_path = pg_catalog, pg_temp"
          # SET LOCAL search_path = pg_catalog, pg_temp
          defp catalog(_repo, _s, _c), do: "SELECT lower(x)"
        end
        """
      )

      File.write!(
        Path.join(tenant_dir, "tenant_isolation.ex"),
        """
        defmodule Elzoo.TenantIsolation do
          # SET LOCAL search_path = pg_catalog, pg_temp
          defp reader_facts(_repo, _p), do: "SELECT lower(x)"
        end
        """
      )

      violations = SqlSearchPathGuard.scan_root(tmp_root)

      assert [
               %{
                 file: "pieces/state/audit-log/lib/elzoo/audit_log.ex",
                 rule: :missing_search_path_pin
               },
               %{
                 file: "pieces/state/tenant-isolation/lib/elzoo/tenant_isolation.ex",
                 rule: :missing_search_path_pin
               }
             ] = Enum.sort_by(violations, & &1.file)

      # Executable AST pin satisfies the pin check while still checking non-exempt functions.
      File.write!(
        Path.join(audit_dir, "audit_log.ex"),
        """
        defmodule Elzoo.AuditLog do
          defp read_only(repo), do: Ecto.Adapters.SQL.query!(repo, "SET LOCAL search_path = pg_catalog, pg_temp", [])
          defp catalog(_repo, _s, _c), do: "SELECT lower(x)"
          def unpinned_read(repo), do: Ecto.Adapters.SQL.query!(repo, "SELECT lower(x)", [])
        end
        """
      )

      File.write!(
        Path.join(tenant_dir, "tenant_isolation.ex"),
        """
        defmodule Elzoo.TenantIsolation do
          defp read_facts(repo), do: Ecto.Adapters.SQL.query!(repo, "SET LOCAL search_path = pg_catalog, pg_temp", [])
          defp reader_facts(_repo, _p), do: "SELECT lower(x)"
        end
        """
      )

      assert [
               %{
                 file: "pieces/state/audit-log/lib/elzoo/audit_log.ex",
                 line: 4,
                 rule: :unqualified_hijackable_function
               }
             ] = SqlSearchPathGuard.scan_root(tmp_root)
    end

    test "a helper reached through import, a __MODULE__ alias, an outer alias or an alias in a function body is checked" do
      helper = """
      defmodule Fix.H do
        def clause, do: "lower(name) = $1"
      end
      """

      query = ~S|Ecto.Adapters.SQL.query!(repo, "SELECT id FROM t WHERE " <> |

      callers = [
        # Positive control: the form that was already followed.
        "defmodule Fix.A do\n  alias Fix.H\n  def run(repo), do: #{query}H.clause(), [])\nend\n",
        "defmodule Fix.A do\n  import Fix.H\n  def run(repo), do: #{query}clause(), [])\nend\n",
        "defmodule Fix.A do\n  import Fix.H, only: [clause: 0]\n" <>
          "  def run(repo), do: #{query}clause(), [])\nend\n",
        "defmodule Fix.A do\n  alias Fix.H\n  defmodule Inner do\n" <>
          "    def run(repo), do: #{query}H.clause(), [])\n  end\nend\n",
        "defmodule Fix.A do\n  def run(repo) do\n    alias Fix.H\n" <>
          "    #{query}H.clause(), [])\n  end\nend\n"
      ]

      local_imports =
        for directives <- [
              "alias Fix.H\nimport H, only: [clause: 0]",
              "alias Fix.H, as: X\nimport X",
              "alias Fix.{H, J}\nimport H",
              "alias Fix, as: X\nimport X.H",
              "alias Fix.H\nimport H\nalias Other.H",
              "alias Fix.H\nif true do\n  alias Other.H\nend\nimport H"
            ] do
          """
          defmodule Fix.A do
            def run(repo) do
              #{directives}
              #{query}clause(), [])
            end
          end
          """
        end

      for caller <- callers ++ local_imports do
        assert [%{line: 2, rule: :unqualified_hijackable_function}] =
                 SqlSearchPathGuard.scan_source(helper <> caller, "fix.ex"),
               caller
      end

      child = "  defmodule K do\n    def clause, do: \"lower(name) = $1\"\n  end\n"

      for caller <- [
            "defmodule Fix.A do\n  alias __MODULE__.K\n#{child}" <>
              "  def run(repo), do: #{query}K.clause(), [])\nend\n",
            "defmodule Fix.A do\n#{child}" <>
              "  def run(repo), do: #{query}__MODULE__.K.clause(), [])\nend\n"
          ] do
        assert [%{rule: :unqualified_hijackable_function}] =
                 SqlSearchPathGuard.scan_source(caller, "fix.ex"),
               caller
      end

      # An import alone adds no edge: the helper is checked only where it is called.
      assert [] =
               SqlSearchPathGuard.scan_source(
                 helper <>
                   "defmodule Fix.A do\n  import Fix.H\n" <>
                   "  def run(repo), do: #{query}\"id = $1\", [])\nend\n",
                 "fix.ex"
               )
    end

    test "an alias inside one function does not hide a helper that another function calls" do
      source = """
      defmodule H do
        def clause, do: "lower(name) = $1"
      end

      defmodule Fix.A do
        def run(repo), do: Ecto.Adapters.SQL.query!(repo, "SELECT id FROM t WHERE " <> H.clause(), [])

        def other do
          alias Elsewhere.H
          H.other()
        end
      end
      """

      assert [%{line: 2, rule: :unqualified_hijackable_function}] =
               SqlSearchPathGuard.scan_source(source, "fix.ex")
    end

    test "an exemption names a function of the outer module, not one in a nested module" do
      source = """
      defmodule Fix.Outer do
        def catalog(repo, a, b), do: Ecto.Adapters.SQL.query!(repo, "SELECT lower(x) FROM pg_class", [a, b])
        defmodule Inner do
          def catalog(repo, a, b), do: Ecto.Adapters.SQL.query!(repo, "SELECT lower(x) FROM user_table", [a, b])
        end
      end
      """

      assert [%{line: 4, rule: :unqualified_hijackable_function}] =
               SqlSearchPathGuard.scan_source(source, "fix.ex",
                 exempt_functions: MapSet.new([{:catalog, 3}])
               )
    end

    test "scan_root/1 does not take a search_path that goes on after pg_temp for the pin" do
      tmp_root =
        Path.join(
          System.tmp_dir!(),
          "elzoo_sql_wide_pin_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
        )

      tenant_dir = Path.join(tmp_root, "pieces/state/tenant-isolation/lib/elzoo")
      File.mkdir_p!(tenant_dir)
      on_exit(fn -> File.rm_rf!(tmp_root) end)

      write = fn statement ->
        File.write!(
          Path.join(tenant_dir, "tenant_isolation.ex"),
          """
          defmodule Elzoo.TenantIsolation do
            defp pin(repo), do: Ecto.Adapters.SQL.query!(repo, #{inspect(statement)}, [])
            defp reader_facts(_repo, _p), do: "SELECT lower(x)"
          end
          """
        )
      end

      for wide <- [
            "SET LOCAL search_path = pg_catalog, pg_temp, public",
            "SET LOCAL search_path = pg_catalog, pg_temp , \"$user\"",
            "SET LOCAL search_path = pg_catalog, pg_temp /* note */, public",
            "SET LOCAL search_path = pg_catalog, pg_temp_other",
            "SET LOCAL search_path = pg_catalog, pg_temp; SET LOCAL search_path = public"
          ] do
        write.(wide)

        assert [%{rule: :missing_search_path_pin}] = SqlSearchPathGuard.scan_root(tmp_root),
               wide
      end

      # A pin that is only the first part of a built string is not the pin either.
      for built <- [
            ~S|"SET LOCAL search_path = pg_catalog, pg_temp" <> ", public"|,
            ~S|"SET LOCAL search_path = pg_catalog, pg_temp#{extra}"|
          ] do
        File.write!(
          Path.join(tenant_dir, "tenant_isolation.ex"),
          """
          defmodule Elzoo.TenantIsolation do
            defp pin(repo, extra), do: {extra, Ecto.Adapters.SQL.query!(repo, #{built}, [])}
            defp reader_facts(_repo, _p), do: "SELECT lower(x)"
          end
          """
        )

        assert [%{rule: :missing_search_path_pin}] = SqlSearchPathGuard.scan_root(tmp_root),
               built
      end

      for exact <- [
            "SET LOCAL search_path = pg_catalog, pg_temp",
            "SET LOCAL search_path = pg_catalog, pg_temp;"
          ] do
        write.(exact)
        assert [] = SqlSearchPathGuard.scan_root(tmp_root), exact
      end
    end

    test "scan_root/1 narrows audit_log/definitions.ex exemption to listed DDL functions only" do
      tmp_root =
        Path.join(
          System.tmp_dir!(),
          "elzoo_sql_ddl_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
        )

      defs_dir = Path.join(tmp_root, "pieces/state/audit-log/lib/elzoo/audit_log")
      File.mkdir_p!(defs_dir)
      on_exit(fn -> File.rm_rf!(tmp_root) end)

      File.write!(
        Path.join(defs_dir, "definitions.ex"),
        """
        defmodule Elzoo.AuditLog.Definitions do
          defp attribution(_c), do: "CREATE FUNCTION f() RETURNS trigger AS $$ BEGIN PERFORM current_setting('x', true); END $$ LANGUAGE plpgsql"
          def extra_unpinned(repo), do: Ecto.Adapters.SQL.query!(repo, "SELECT lower(x)", [])
        end
        """
      )

      assert [
               %{
                 file: "pieces/state/audit-log/lib/elzoo/audit_log/definitions.ex",
                 line: 3,
                 rule: :unqualified_hijackable_function
               }
             ] = SqlSearchPathGuard.scan_root(tmp_root)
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

    test "PostgreSQL Piece inventory matches every SQL/Ecto/Postgrex-backed Piece on disk" do
      assert discover_pg_pieces(File.cwd!()) == @covered_pg_pieces

      # Negative control: a Piece using Postgrex.query/stream/prepare directly is discovered.
      tmp_root =
        Path.join(
          System.tmp_dir!(),
          "elzoo_pg_disc_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
        )

      lib_dir = Path.join(tmp_root, "pieces/test/direct-pg/lib")
      File.mkdir_p!(lib_dir)
      on_exit(fn -> File.rm_rf!(tmp_root) end)

      File.write!(
        Path.join(lib_dir, "direct.ex"),
        """
        defmodule DirectPg do
          def run(conn), do: Postgrex.query!(conn, "SELECT 1", [])
        end
        """
      )

      assert discover_pg_pieces(tmp_root) == ["pieces/test/direct-pg"]
    end
  end

  defp discover_pg_pieces(root) do
    SqlSearchPathGuard.piece_lib_files(root)
    |> Enum.reduce(MapSet.new(), fn abs_path, acc ->
      source = File.read!(abs_path)

      if Enum.any?(
           [
             "Ecto.Adapters.SQL",
             "Ecto.Migration",
             "Oban.Repo",
             "Ecto.Query",
             "SQL.query",
             "SQL.stream",
             "repo.query",
             "Postgrex.query",
             "Postgrex.stream",
             "Postgrex.prepare"
           ],
           &String.contains?(source, &1)
         ) do
        rel = Path.relative_to(abs_path, root)
        piece = rel |> Path.split() |> Enum.take(3) |> Path.join()
        MapSet.put(acc, piece)
      else
        acc
      end
    end)
    |> Enum.sort()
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

  describe "live PG19 CVE-2018-1058 DDL and runtime checks across all 22 PostgreSQL Pieces" do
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

      on_exit(fn ->
        :persistent_term.erase({Elzoo.SearchData, :vector_schema, GuardRepo})
        if Process.alive?(repo), do: Supervisor.stop(repo)
      end)

      # Random 32-bit hex suffix avoids collisions even across independent BEAM VMs on one DB.
      tag = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      shadow = "elzoo_r15_sh_#{tag}"
      q!("CREATE SCHEMA #{qi(shadow)}")
      on_exit(fn -> q!("DROP SCHEMA IF EXISTS #{qi(shadow)} CASCADE") end)

      # Populate the untrusted shadow schema systematically with IMMUTABLE PL/pgSQL traps
      # raising `ELZOO_SHADOW_HIJACK:<sig>` for every cross-type operator lacking an exact
      # pg_catalog match, the pgvector `<=>` extension operator, and polymorphic/implicit-cast
      # functions.
      counts = populate_shadow_schema!(shadow)
      assert counts.operators >= 132
      assert counts.functions >= 40

      # Positive control: representative bare expressions from every shadow family MUST raise
      # ELZOO_SHADOW_HIJACK under `search_path = pg_catalog, "<shadow>", public`.
      assert {:ok, :verified} =
               GuardRepo.transaction(fn ->
                 q!("SET LOCAL search_path = pg_catalog, #{qi(shadow)}, public")

                 for {label, sql} <- [
                       {"varchar = text", "SELECT 'a'::varchar = 'b'::text"},
                       {"text = varchar", "SELECT 'a'::text = 'b'::varchar"},
                       {"varchar = unknown", "SELECT 'a'::varchar = 'b'"},
                       {"bpchar = text", "SELECT 'a'::bpchar = 'b'::text"},
                       {"text = bpchar", "SELECT 'a'::text = 'b'::bpchar"},
                       {"numeric <> int4", "SELECT 0::numeric <> 0"},
                       {"numeric >= int4", "SELECT (-1)::numeric >= 0"},
                       {"numeric > int4", "SELECT 0::numeric > 0"},
                       {"numeric * int4", "SELECT 5::numeric * 1000"},
                       {"int8 + numeric", "SELECT 5::int8 + 1::numeric"},
                       {"numeric % int4", "SELECT 5::numeric % 2"},
                       {"int4 % numeric", "SELECT 5 % 2::numeric"},
                       {"numeric ^ int4", "SELECT 2::numeric ^ 3"},
                       {"int4 ^ numeric", "SELECT 2 ^ 3::numeric"},
                       {"1.0 + 5 % 2 ^ 3::numeric", "SELECT 1.0 + 5 % 2 ^ 3::numeric"},
                       {"unqualified OPERATOR(+)", "SELECT 1.0 OPERATOR(+) 2"},
                       {"1.0 + 2 OPERATOR(^) 3", "SELECT 1.0 + 2 OPERATOR(^) 3"},
                       {"unnest(text[])",
                        "SELECT x FROM unnest(ARRAY['ok'::text, 'b'::text]) AS u(x)"},
                       {"convert_from", "SELECT convert_from('\\x61'::bytea, 'UTF8')"},
                       {"cardinality(oid[])", "SELECT cardinality(ARRAY[1::oid])"},
                       {"lower(varchar)", "SELECT lower('OK'::varchar)"},
                       {"upper(varchar)", "SELECT upper('ok'::varchar)"},
                       {"length(varchar)", "SELECT length('abc'::varchar)"},
                       {"strpos(varchar,text)", "SELECT strpos('a/b'::varchar, '/'::text)"},
                       {"starts_with(varchar,text)",
                        "SELECT starts_with('abc'::varchar, 'a'::text)"},
                       {"to_tsvector(text,text)",
                        "SELECT to_tsvector('english'::text, 'hello'::text)"},
                       {"pg_advisory_xact_lock(int4)", "SELECT pg_advisory_xact_lock(42)"},
                       {"to_jsonb(text)", "SELECT to_jsonb('ok'::text)"},
                       {"jsonb_build_object(text,text)",
                        "SELECT jsonb_build_object('a'::text, 'b'::text)"},
                       {"has_function_privilege",
                        "SELECT has_function_privilege('public'::text, 'pg_catalog.now()'::text, 'EXECUTE'::text)"}
                     ] do
                   assert_raises_shadow_hijack!(label, sql)
                 end

                 :verified
               end)

      %{url: url, tag: tag, shadow: shadow}
    end

    test "installing all 23 migration modules and exercising runtime SQL across all 22 PostgreSQL Pieces triggers zero shadow hits",
         %{url: url, tag: tag, shadow: shadow} do
      app_role = System.get_env("ELZOO_TEST_APP_ROLE") || "elzoo_app"
      schemas = []

      mk_schema = fn kind ->
        s = "elzoo_r15_#{kind}_#{tag}"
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
          run_shadow_mig!(s, 915_000 + idx, shadow, fn -> fun.(s) end)
          {[s | acc], Map.put(map, kind, s)}
        end)

      # Exercise DeadLetterStore concurrent upgrade helper under session-level shadow search_path.
      dls_s = Map.fetch!(by_kind, "dls")
      q!("DROP INDEX #{qi(dls_s)}.elzoo_dead_letters_resolved")

      run_shadow_concurrent_mig!(dls_s, 915_090, shadow, fn ->
        Elzoo.DeadLetterStore.Migration.add_resolved_index(dls_s)
      end)

      # 2. TenantIsolation.Migration.install + protect on varchar/bpchar columns
      ti_s = mk_schema.("ti")

      run_shadow_mig!(ti_s, 915_101, shadow, fn ->
        Elzoo.TenantIsolation.Migration.install(ti_s)

        Ecto.Migration.execute("""
        CREATE TABLE #{qi(ti_s)}.r15_guarded (
          id pg_catalog.int4 PRIMARY KEY,
          tenant pg_catalog.varchar(64) NOT NULL,
          space pg_catalog.bpchar(16) NOT NULL
        )
        """)

        Elzoo.TenantIsolation.Migration.protect({ti_s, "r15_guarded"},
          prefix: ti_s,
          tenant_column: "tenant",
          space_column: "space"
        )
      end)

      schemas = [ti_s | schemas]

      # 3. integration/sql (Migration + LookupMigration + PrefixIdentityMigration) + durable-job LookupBackfill
      sql_s = mk_schema.("sql")

      run_shadow_mig!(sql_s, 915_201, shadow, fn -> Elzoo.DurableLog.Postgres.Migration.up() end)

      run_shadow_mig!(sql_s, 915_202, shadow, fn ->
        Elzoo.DurableLog.Postgres.LookupMigration.up()
      end)

      run_shadow_mig!(sql_s, 915_203, shadow, fn ->
        Elzoo.DurableLog.Postgres.PrefixIdentityMigration.up(app_role)
      end)

      run_shadow_mig!(sql_s, 915_204, shadow, fn -> Elzoo.DurableJob.LookupBackfill.up() end)
      schemas = [sql_s | schemas]

      # 4. state/audit-log (up + secure + concurrent add_stream_index)
      aud_s = mk_schema.("aud")
      aud_store_s = mk_schema.("auds")

      run_shadow_mig!(aud_store_s, 915_301, shadow, fn ->
        Elzoo.DurableLog.Postgres.Migration.up()
      end)

      run_shadow_mig!(aud_s, 915_302, shadow, fn ->
        Elzoo.AuditLog.Migration.up(store_prefix: aud_store_s, carbonite_prefix: aud_s)
        Elzoo.AuditLog.Migration.secure(aud_s)
      end)

      # Also verify AuditLog.Migration.down/1 under the same shadow search_path on a scratch schema.
      aud_down_s = mk_schema.("audd")
      aud_down_store_s = mk_schema.("audds")

      run_shadow_mig!(aud_down_store_s, 915_304, shadow, fn ->
        Elzoo.DurableLog.Postgres.Migration.up()
      end)

      run_shadow_mig!(aud_down_s, 915_305, shadow, fn ->
        Elzoo.AuditLog.Migration.up(store_prefix: aud_down_store_s, carbonite_prefix: aud_down_s)
      end)

      run_shadow_mig!(aud_down_s, 915_306, shadow, fn ->
        Elzoo.AuditLog.Migration.down(store_prefix: aud_down_store_s, carbonite_prefix: aud_down_s)
      end)

      q!("DROP INDEX #{qi(aud_s)}.elzoo_audit_changes_stream")

      run_shadow_concurrent_mig!(aud_s, 915_303, shadow, fn ->
        Elzoo.AuditLog.Migration.add_stream_index(carbonite_prefix: aud_s)
      end)

      schemas = [aud_s, aud_store_s | schemas]

      # 5. integration/search-data (install with text_search + protect)
      sd_s = mk_schema.("sd")

      run_shadow_mig!(sd_s, 915_401, shadow, fn -> Elzoo.TenantIsolation.Migration.install(sd_s) end)

      sd_decl = %{
        index_identity: "r15_guard_idx",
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

      {:ok, sd_install_binding} =
        Elzoo.SearchData.new(GuardRepo, sd_decl, prefix: sd_s, tenant_isolation: %{prefix: sd_s})

      assert {:ok, ^sd_install_binding} =
               GuardRepo.checkout(fn ->
                 q!("SET search_path = pg_catalog, #{qi(shadow)}, public")

                 try do
                   Elzoo.SearchData.Migration.install(sd_install_binding)
                 after
                   q!("RESET search_path")
                 end
               end)

      run_shadow_mig!(sd_s, 915_402, shadow, fn ->
        Elzoo.SearchData.Migration.protect(sd_install_binding)
      end)

      # 5b. Extension operator `<=>` shadow trap: in a dedicated shadow schema placed ahead of
      # `public`, prove bare `vector <=> vector` raises ELZOO_SHADOW_HIJACK AND prove
      # `SearchData.Migration.install/1` fails closed (`{:error, :extension_missing}`) via
      # `pg_catalog.pg_operator_is_visible(o.oid)` rather than binding the shadowed operator.
      shadow_vec = "elzoo_r15_shv_#{tag}"
      q!("CREATE SCHEMA #{qi(shadow_vec)}")
      on_exit(fn -> q!("DROP SCHEMA IF EXISTS #{qi(shadow_vec)} CASCADE") end)

      q!("""
      CREATE FUNCTION #{qi(shadow_vec)}.hijack_vector_cosine(public.vector, public.vector)
      RETURNS pg_catalog.float8
      LANGUAGE plpgsql IMMUTABLE AS $$
      BEGIN
        RAISE EXCEPTION 'ELZOO_SHADOW_HIJACK:%', 'op:vector <=> vector';
      END;
      $$
      """)

      q!(
        "CREATE OPERATOR #{qi(shadow_vec)}.<=> (LEFTARG = public.vector, RIGHTARG = public.vector, FUNCTION = #{qi(shadow_vec)}.hijack_vector_cosine)"
      )

      assert {:ok, :verified} =
               GuardRepo.transaction(fn ->
                 q!("SET LOCAL search_path = pg_catalog, #{qi(shadow_vec)}, public")

                 assert_raises_shadow_hijack!(
                   "vector <=>",
                   "SELECT '[1,0,0]'::public.vector <=> '[1,0,0]'::public.vector"
                 )

                 :verified
               end)

      sd_blocked_s = mk_schema.("sdb")

      {:ok, sd_blocked_binding} =
        Elzoo.SearchData.new(GuardRepo, sd_decl, prefix: sd_blocked_s)

      assert {:error, :extension_missing} =
               GuardRepo.checkout(fn ->
                 :persistent_term.erase({Elzoo.SearchData, :vector_schema, GuardRepo})
                 q!("SET search_path = pg_catalog, #{qi(shadow_vec)}, public")

                 try do
                   Elzoo.SearchData.Migration.install(sd_blocked_binding)
                 after
                   :persistent_term.erase({Elzoo.SearchData, :vector_schema, GuardRepo})
                   q!("RESET search_path")
                 end
               end)

      schemas = [sd_s | schemas]

      # --- Non-vacuity negative control using the EXACT SAME catalog query helpers ---
      assert {:error, :nc_verified} =
               GuardRepo.transaction(fn ->
                 nc_s = "elzoo_r15_nc_#{tag}"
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

                 q!("SET LOCAL search_path = pg_catalog")

                 assert shadow_dependencies([nc_s], shadow) != []
                 assert deparsed_shadow_hits([nc_s], shadow) != []
                 assert unpinned_procs([nc_s]) != []

                 GuardRepo.rollback(:nc_verified)
               end)

      # --- Positive object-count and catalog assertions across ALL installed schemas ---
      counts = inspected_object_counts(schemas)
      assert counts.constraints > 0
      assert counts.policies > 0
      assert counts.indexes > 0
      assert counts.triggers > 0
      assert counts.procs > 0

      assert shadow_dependencies(schemas, shadow) == []
      assert deparsed_shadow_hits(schemas, shadow) == []
      assert unpinned_procs(schemas) == []

      # --- Live runtime SQL execution across ALL 22 PostgreSQL-backed Pieces ---
      # Start ShadowRuntimeRepo AFTER all Piece schema `on_exit` registrations so ExUnit's LIFO
      # teardown stops runtime consumers (Oban/memory stores) first, then ShadowRuntimeRepo and
      # its persistent_term cache, before GuardRepo drops Piece and shadow schemas.
      query_counter = :atomics.new(1, signed: false)
      telemetry_prefix = [:elzoo_r15_shadow_rt]
      telemetry_id = "elzoo-r15-shadow-rt-#{tag}"

      :ok =
        :telemetry.attach(
          telemetry_id,
          telemetry_prefix ++ [:query],
          &__MODULE__.count_shadow_query/4,
          query_counter
        )

      on_exit(fn -> :telemetry.detach(telemetry_id) end)

      {:ok, rt_repo} =
        ShadowRuntimeRepo.start_link(
          url: url,
          types: Elzoo.SqlSearchPathCompletenessTypes,
          pool_size: 4,
          log: false,
          telemetry_prefix: telemetry_prefix,
          after_connect:
            {Postgrex, :query!, [~s|SET search_path = pg_catalog, #{qi(shadow)}, public|, []]}
        )

      Process.unlink(rt_repo)

      on_exit(fn ->
        :persistent_term.erase({Elzoo.SearchData, :vector_schema, ShadowRuntimeRepo})
        if Process.alive?(rt_repo), do: Supervisor.stop(rt_repo)
      end)

      # Non-vacuity check on ShadowRuntimeRepo itself.
      [[rt_path]] = SQL.query!(ShadowRuntimeRepo, "SHOW search_path", [], log: false).rows
      assert String.contains?(rt_path, shadow)

      assert_raise Postgrex.Error, ~r/ELZOO_SHADOW_HIJACK:/, fn ->
        SQL.query!(ShadowRuntimeRepo, "SELECT 5::numeric * 1000", [], log: false)
      end

      exercised =
        exercise_all_pg_pieces!(%{
          by_kind: by_kind,
          ti_s: ti_s,
          sql_s: sql_s,
          aud_s: aud_s,
          aud_store_s: aud_store_s,
          sd_s: sd_s,
          sd_decl: sd_decl,
          tag: tag,
          query_counter: query_counter
        })

      assert length(exercised) == length(Enum.uniq(exercised))
      assert Enum.sort(exercised) == @covered_pg_pieces
    end
  end

  # --- Comprehensive live runtime exercise of all 22 PostgreSQL-backed Pieces ---

  @doc false
  def count_shadow_query(_event, _measurements, _metadata, counter) do
    :atomics.add(counter, 1, 1)
  end

  defp record_piece!(exercised, piece, query_counter, prev_count) do
    current = :atomics.get(query_counter, 1)

    assert current > prev_count,
           "expected #{piece} exercise to execute at least one live query on ShadowRuntimeRepo"

    {[piece | exercised], current}
  end

  defp exercise_all_pg_pieces!(env) do
    %{
      by_kind: by_kind,
      ti_s: ti_s,
      sql_s: sql_s,
      aud_s: aud_s,
      aud_store_s: aud_store_s,
      sd_s: sd_s,
      sd_decl: sd_decl,
      query_counter: query_counter
    } = env

    t = "tenant-r15"
    now_ms = 1_800_000_000_000
    {:ok, eur} = Elzoo.Money.parse("EUR")
    {:ok, eur100} = Elzoo.Money.from_minor_units(eur, 100)
    {:ok, eur_neg100} = Elzoo.Money.from_minor_units(eur, -100)
    exercised = []
    q_mark = :atomics.get(query_counter, 1)

    # 1. state/tenant-isolation
    assert :ok ==
             Elzoo.TenantIsolation.verify(ShadowRuntimeRepo, {ti_s, "r15_guarded"},
               prefix: ti_s,
               tenant_column: "tenant",
               space_column: "space"
             )

    assert {:ok, :inserted} =
             Elzoo.TenantIsolation.transact(
               ShadowRuntimeRepo,
               %{tenant: t, spaces: ["sp1"]},
               fn ->
                 SQL.query!(
                   ShadowRuntimeRepo,
                   "INSERT INTO #{qi(ti_s)}.r15_guarded (id, tenant, space) VALUES (1, $1, $2)",
                   [t, "sp1"],
                   log: false
                 )

                 assert [[1]] =
                          SQL.query!(
                            ShadowRuntimeRepo,
                            "SELECT count(*) FROM #{qi(ti_s)}.r15_guarded",
                            [],
                            log: false
                          ).rows

                 {:ok, :inserted}
               end
             )

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/state/tenant-isolation", query_counter, q_mark)

    # 2. state/lease
    [[now_us]] =
      SQL.query!(ShadowRuntimeRepo, Elzoo.Lease.Clock.postgres_sql(), [], log: false).rows

    assert is_integer(now_us) and now_us > 1_000_000_000_000_000

    sql_fold = %{
      initial: 0,
      kinds: %{"requested" => :state_bearing},
      versions: [1],
      destinations: ["sink"],
      reduce: fn n, _, _, _ -> n + 1 end
    }

    sql_limits = %{max_record_bytes: 256, max_batch_size: 8, max_checkpoint_bytes: 10_000}

    sql_store =
      Elzoo.DurableLog.Postgres.store(ShadowRuntimeRepo,
        prefix: sql_s,
        fold: sql_fold,
        limits: sql_limits
      )

    assert {:ok, lease_backend} = Elzoo.Lease.Postgres.new(sql_store, [])
    assert :ok == Elzoo.Lease.Postgres.schema_check(lease_backend)

    assert {:ok, %{key: "missing-lease", latest: nil}} =
             Elzoo.Lease.Postgres.read(lease_backend, "missing-lease")

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/state/lease", query_counter, q_mark)

    # 3. integration/sql
    stream = "jobs/r15-queue"
    payload = ~s|{"job_key":"jk-r15-1"}|

    rec0 = %Elzoo.DurableLog.Record{
      stream: stream,
      sequence: 1,
      kind: "requested",
      schema_version: 1,
      payload: payload,
      nonce: <<1::128>>
    }

    rec = %{rec0 | digest: Elzoo.DurableLog.digest(rec0)}
    item = Elzoo.Outbox.new(stream, 1, 1, "sink", "effect", rec.nonce)

    assert {:committed, 1} = Elzoo.DurableLog.Postgres.append(sql_store, stream, 0, [rec], [item])
    assert {:ok, %{revision: 1}} = Elzoo.DurableLog.Postgres.head(sql_store, stream)
    assert {:ok, [_], _} = Elzoo.DurableLog.Postgres.read(sql_store, stream, 1, 10)

    assert {:ok, [_], _, _} =
             Elzoo.DurableLog.Postgres.read_with_prefix_identity(sql_store, stream, 1, 10)

    assert :ok == Elzoo.DurableLog.Postgres.verify_prefix_identity(ShadowRuntimeRepo, sql_s)
    assert {:ok, :absent} = Elzoo.DurableLog.Postgres.lookup(sql_store, stream, "jk-r15-1")
    item_key = item.idempotency_key
    assert {:ok, _} = Elzoo.DurableLog.Postgres.read_acks(sql_store, [item_key])

    assert %{^item_key => {:committed, 1}} =
             Elzoo.Outbox.ack_batch(sql_store, [{item_key, <<2::128>>}])

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/integration/sql", query_counter, q_mark)

    # 4. assembly/durable-job (live backfill statement on real requested record + lookup)
    SQL.query!(ShadowRuntimeRepo, Elzoo.DurableJob.LookupBackfill.statement(sql_s), [], log: false)

    assert {:ok, %Elzoo.DurableLog.Record{sequence: 1}} =
             Elzoo.DurableLog.Postgres.lookup(sql_store, stream, "jk-r15-1")

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/assembly/durable-job", query_counter, q_mark)

    # 5. state/audit-log (verify + read + Retention.expired)
    assert {:error, :not_secured} ==
             Elzoo.AuditLog.verify(ShadowRuntimeRepo, aud_store_s, aud_s)

    assert {:ok, _} = Elzoo.AuditLog.read(ShadowRuntimeRepo, aud_s, limit: 10)

    assert {:ok, []} =
             Elzoo.AuditLog.Retention.expired(
               ShadowRuntimeRepo,
               aud_s,
               %{keep_days: 30, effective_from: ~D[2026-01-01]},
               ~U[2026-06-01 00:00:00Z],
               10
             )

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/state/audit-log", query_counter, q_mark)

    # 6. integration/jobs (Ecto fragment ? @> ? query executed live under ShadowRuntimeRepo)
    job_s = Map.fetch!(by_kind, "job")
    q_jobs = Elzoo.Jobs.query("r15-q", "jk-1") |> Ecto.Query.put_query_prefix(job_s)
    assert [] == ShadowRuntimeRepo.all(q_jobs, log: false)

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/integration/jobs", query_counter, q_mark)

    # 7. integration/search-data (put_source + cosine query OPERATOR(public.<=>) + query_text + delete_source)
    {:ok, sd} =
      Elzoo.SearchData.new(ShadowRuntimeRepo, sd_decl,
        prefix: sd_s,
        tenant_isolation: %{prefix: sd_s}
      )

    assert :ok == Elzoo.SearchData.verify(sd)

    sd_prov = %{
      model_ref: %{provider: "openai", model_id: "test-embedding", wire_surface: "embeddings"},
      provider_model: "test-embedding",
      response_id: :absent,
      request_id: "req-r15",
      provider_piece: "integration/ai-embedding-openai"
    }

    sd_emb = %{
      index: 0,
      vector: [1.0, 0.0, 0.0],
      descriptor: sd_decl.descriptor,
      provenance: sd_prov
    }

    sd_text = "postgresql search path guard"

    sd_chunk = %{
      index: 0,
      start_byte: 0,
      end_byte: byte_size(sd_text),
      content: sd_text,
      content_digest: :crypto.hash(:sha256, sd_text),
      embedding: sd_emb
    }

    assert {:committed, 1} =
             Elzoo.SearchData.put_source(
               sd,
               t,
               {"doc-1", 1, :crypto.hash(:sha256, sd_text)},
               [sd_chunk]
             )

    assert {:ok, [%{source: "doc-1"}]} =
             Elzoo.SearchData.query(sd, %{
               tenant: t,
               allowed_sources: ["doc-1"],
               k: 5,
               principal: "reader",
               checked_at: 10,
               query_embedding: sd_emb
             })

    assert {:ok, [%{source: "doc-1"}]} =
             Elzoo.SearchData.query_text(sd, %{
               tenant: t,
               allowed_sources: ["doc-1"],
               k: 5,
               principal: "reader",
               checked_at: 10,
               text: "postgresql guard"
             })

    assert {:committed, 1} = Elzoo.SearchData.delete_source(sd, t, "doc-1", 2)

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/integration/search-data", query_counter, q_mark)

    # 8. delivery/dead-letter-store
    dls = Elzoo.DeadLetterStore.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "dls"))

    dl_rec = %{
      "version" => 1,
      "message_id" => "msg-r15-1",
      "correlation_id" => "msg-r15-1",
      "attempts" => 3,
      "reason" => "permanent"
    }

    assert {:ok, :applied} =
             Elzoo.DeadLetterStore.put(dls, t, %{
               source: "src-1",
               record: dl_rec,
               work_ref: "w-1",
               at_ms: now_ms
             })

    assert {:ok, %{entries: [_]}} =
             Elzoo.DeadLetterStore.list(dls, t, %{source: "src-1", after: nil, limit: 10})

    assert {:ok, _} = Elzoo.DeadLetterStore.count(dls, t)

    assert {:ok, :applied} =
             Elzoo.DeadLetterStore.resolve(dls, t, %{
               source: "src-1",
               message_id: "msg-r15-1",
               resolution: :discarded,
               actor_ref: "op-1",
               at_ms: now_ms + 10
             })

    assert {:ok, 1} =
             Elzoo.DeadLetterStore.purge(dls, t, %{before_ms: now_ms + 100, limit: 10})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/delivery/dead-letter-store", query_counter, q_mark)

    # 9. delivery/durable-mailbox
    dm_decl = %{
      id: "r15.mail",
      version: 1,
      max_pending: 16,
      messages: %{"ping" => %{schema_version: 1, schema: %{"type" => "object"}}}
    }

    {:ok, dm} =
      Elzoo.DurableMailbox.new(
        [repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "dm")],
        dm_decl
      )

    assert :ok == Elzoo.DurableMailbox.verify(dm)

    assert {:ok, :applied} =
             Elzoo.DurableMailbox.open(dm, t, %{
               chain_id: "chain-1",
               run_id: "chain-1/run-1",
               unit_identity: "chain-1/unit-1",
               pin: "pin-a",
               carry: %{"start" => 1}
             })

    assert {:ok, :applied} =
             Elzoo.DurableMailbox.put(dm, t, %{
               sender: %{kind: :human, id: "user-1"},
               address: {:chain, "chain-1"},
               message: %{message_id: "m-1", name: "ping", schema_version: 1, payload: %{}}
             })

    assert {:ok, %{link_seq: lseq, claim_seq: cseq}} =
             Elzoo.DurableMailbox.claim(dm, t, %{chain_id: "chain-1"})

    assert {:ok, :applied} =
             Elzoo.DurableMailbox.settle(dm, t, %{
               chain_id: "chain-1",
               message_id: "m-1",
               link_seq: lseq,
               claim_seq: cseq,
               result: :applied
             })

    assert {:ok, _} = Elzoo.DurableMailbox.status(dm, t, %{chain_id: "chain-1", message_id: "m-1"})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/delivery/durable-mailbox", query_counter, q_mark)

    # 10. domain/journal (exercises numeric(38,0) columns, CHECKs, multi-arg unnest INSERT/UPDATE)
    jrn = Elzoo.Journal.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "jrn"))

    assert {:ok, :applied} =
             Elzoo.Journal.open_account(jrn, t, %{
               account_id: "cash",
               currency: eur,
               allow_negative: false
             })

    assert {:ok, :applied} =
             Elzoo.Journal.open_account(jrn, t, %{
               account_id: "receivable",
               currency: eur,
               allow_negative: true
             })

    assert {:ok, _} =
             Elzoo.Journal.post(jrn, t, %{
               operation_id: "op-r15-1",
               actor_ref: "actor-r15",
               reason: "r15-guard",
               postings: [
                 %{account_id: "cash", amount: eur100},
                 %{account_id: "receivable", amount: eur_neg100}
               ]
             })

    assert {:ok, _} = Elzoo.Journal.balance(jrn, t, "cash")

    assert {:ok, %{entries: [_]}} =
             Elzoo.Journal.history(jrn, t, %{account_id: "cash", after: nil, limit: 10})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/domain/journal", query_counter, q_mark)

    # 11. domain/quota (exercises numeric(38,0) counters/units, CHECKs, UPDATE ... AS t FROM unnest)
    qta = Elzoo.Quota.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "qta"))

    q_body = %{
      plan_id: "plan-r15",
      version: 1,
      features: [],
      allowances: [%{unit: :output_tokens, amount: 100, period_kind: :utc_month}]
    }

    {:ok, q_hash} = Elzoo.Entitlement.content_hash(q_body)
    q_plan = Map.put(q_body, :content_hash, q_hash)

    q_grant = %{
      grant_id: "g-1",
      tenant: t,
      plan_id: "plan-r15",
      version: 1,
      valid_from_ms: 0,
      valid_to_ms: 10_000,
      grace_until_ms: 20_000,
      revoked_at_ms: nil
    }

    {:entitled, q_res} = Elzoo.Entitlement.resolve(%{plans: [q_plan], grants: [q_grant]}, t, 1_000)

    assert {:ok, :applied} =
             Elzoo.Quota.reserve(qta, t, %{
               run_id: "run-r15-1",
               window: {:period, "2026-12"},
               resolution: q_res,
               estimates: [%{unit: :output_tokens, amount: 10}],
               expiry_ms: now_ms + 60_000,
               now_ms: now_ms
             })

    assert {:ok, :applied} =
             Elzoo.Quota.settle(qta, t, %{
               run_id: "run-r15-1",
               actuals: [%{unit: :output_tokens, actual: 7}]
             })

    assert {:ok, [_]} =
             Elzoo.Quota.status(qta, t, %{
               window: {:period, "2026-12"},
               resolution: q_res
             })

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/domain/quota", query_counter, q_mark)

    # 12. domain/invoice
    {:ok, inv} = Elzoo.Invoice.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "inv"))
    assert :ok == Elzoo.Invoice.verify(inv)

    assert {:ok, :applied} =
             Elzoo.Invoice.create(inv, t, %{
               invoice_id: "inv-r15-1",
               billing_account: "ba-1",
               currency: eur,
               series: "S1"
             })

    assert {:ok, _} =
             Elzoo.Invoice.add_line(inv, t, %{
               invoice_id: "inv-r15-1",
               line: {:adjustment, "l-1", eur100, "fee", "src-1"}
             })

    assert {:ok, _} = Elzoo.Invoice.get(inv, t, %{invoice_id: "inv-r15-1"})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/domain/invoice", query_counter, q_mark)

    # 13. domain/metering
    met = Elzoo.Metering.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "met"))

    assert {:ok, :applied} =
             Elzoo.Metering.record(met, t, %{
               usage_id: "u-r15-1",
               run_id: "run-1",
               operation_id: "op-1",
               attempt_id: "attempt-1",
               provider_id: "anthropic",
               model_id: "m-1",
               unit: :output_tokens,
               amount: 42,
               source: :provider_reported,
               period: "2026-12",
               observed_at_ms: now_ms
             })

    assert {:ok, _} = Elzoo.Metering.observation(met, t, "u-r15-1")
    assert {:ok, [_]} = Elzoo.Metering.totals(met, t, %{period: "2026-12", max_rows: 100})
    assert {:ok, [_]} = Elzoo.Metering.model_totals(met, t, %{period: "2026-12", max_rows: 100})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/domain/metering", query_counter, q_mark)

    # 14. domain/plan
    {:ok, pln} = Elzoo.Plan.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "pln"))

    assert {:ok, _} =
             Elzoo.Plan.create(pln, t, %{
               subscription_id: "sub-r15-1",
               plan: %{plan_id: "pro", version: 1},
               fee: eur100,
               interval: :month,
               start_ms: now_ms,
               trial_end_ms: nil
             })

    assert {:ok, _} = Elzoo.Plan.get(pln, t, %{subscription_id: "sub-r15-1"})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/domain/plan", query_counter, q_mark)

    # 15. domain/payment-lifecycle
    {:ok, pl} =
      Elzoo.PaymentLifecycle.new(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "pl"),
        provider: FakePaymentProvider,
        provider_account: "acct-r15",
        deadline_ms: 60_000,
        clock: fn -> now_ms end
      )

    assert :ok == Elzoo.PaymentLifecycle.verify(pl)

    assert {:ok, :applied} =
             Elzoo.PaymentLifecycle.create(pl, t, %{
               payment_id: "pay-r15-1",
               approved: %{amount: eur100, recipient: "merchant-1"},
               approval_ref: "app-r15-1"
             })

    assert {:ok, _} = Elzoo.PaymentLifecycle.get(pl, t, %{payment_id: "pay-r15-1"})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/domain/payment-lifecycle", query_counter, q_mark)

    # 16. integration/oauth-client
    oau_key = %Elzoo.Secrets.Credential{
      value: :crypto.strong_rand_bytes(32),
      version: 1,
      expires_at_unix_ms: now_ms * 2
    }

    oau_policy = Elzoo.EgressPolicy.policy(hosts: ["auth.example.com"], ports: [443])

    {:ok, oau} =
      Elzoo.OauthClient.new(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "oau"),
        providers: [
          %{
            provider_id: "acme",
            authorization_endpoint: "https://auth.example.com/authorize",
            token_endpoint: "https://auth.example.com/token",
            revocation_endpoint: "https://auth.example.com/revoke",
            redirect_uri: "https://app.example.org/cb",
            client_id: "cid-1",
            client_secret_ref: nil,
            client_auth: :none,
            scopes_allowed: ["read"],
            refresh_rotation: false,
            default_lifetime_s: nil
          }
        ],
        policy: oau_policy,
        resolver: fn "auth.example.com" -> {:ok, [{93, 184, 216, 34}]} end,
        transport: fn _ -> {:error, :unavailable} end,
        secrets: fn req -> %{grant: req, resolver: fn _, _ -> {:error, :not_found} end} end,
        sealing: %{
          key_id: "k1",
          key: fn -> {:ok, oau_key} end,
          keys: fn "k1", 1 -> {:ok, oau_key} end
        },
        clock: fn -> now_ms end
      )

    assert :ok == Elzoo.OauthClient.verify(oau)

    assert {:ok, %{authorization_url: _}} =
             Elzoo.OauthClient.begin_authorization(oau, t, %{
               connection_id: "conn-r15-1",
               provider_id: "acme",
               scopes: ["read"]
             })

    assert {:ok, %{connection_id: "conn-r15-1", state: :pending}} =
             Elzoo.OauthClient.get(oau, t, %{connection_id: "conn-r15-1"})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/integration/oauth-client", query_counter, q_mark)

    # 17. integration/webhook-out
    {:ok, wh_retry} =
      Elzoo.RetryTimeout.policy(max_attempts: 2, base_backoff_ms: 1000, max_backoff_ms: 4000)

    wh_policy = Elzoo.EgressPolicy.policy(hosts: ["hooks.example.com"], ports: [443])

    {:ok, who} =
      Elzoo.WebhookOut.new(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "who"),
        policy: fn _ -> {:ok, wh_policy} end,
        resolver: fn "hooks.example.com" -> {:ok, [{93, 184, 215, 14}]} end,
        transport: fn _ -> {:error, :unavailable} end,
        secrets: fn req ->
          %{
            grant: req,
            resolver: fn ref, scope ->
              {:ok,
               %{ref: ref, scope: scope, value: "sec", version: 1, expires_at_unix_ms: now_ms * 2}}
            end,
            clock: fn -> now_ms end
          }
        end,
        clock: fn -> now_ms end,
        retry: wh_retry,
        max_tries: 2,
        send_timeout_ms: 2_000,
        try_deadline_ms: 60_000,
        dead_letters: dls,
        effect: %{binding: FakeWebhookBinding, provider_account: "wh:r15"}
      )

    assert {:ok, _} =
             Elzoo.WebhookOut.register(who, t, %{
               endpoint_id: "ep-1",
               url: "https://hooks.example.com/in",
               secret_ref: %{ref: "s/1", scope: "wh"},
               events: ["evt.a"],
               dedup: false
             })

    assert {:ok, %{deliveries: 1}} =
             Elzoo.WebhookOut.enqueue(who, t, %{
               event_id: "ev-1",
               name: "evt.a",
               payload: %{"ok" => true}
             })

    assert {:ok, [_]} = Elzoo.WebhookOut.claim_due(who, t, %{limit: 5, lease_ms: 5_000})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/integration/webhook-out", query_counter, q_mark)

    # 18. state/memory-record
    mem = Elzoo.MemoryRecord.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "mem"))

    {:ok, mem_marked} =
      Elzoo.UntrustedContent.decode(%{
        "schema_id" => "elzoo.untrusted-content.marked",
        "schema_version" => 1,
        "sources" => ["run:1"],
        "trust" => "untrusted",
        "max_bytes" => 4096,
        "content" => "remember me"
      })

    mem_policy = %{
      {:subject, :fact, :agent} => :allow
    }

    assert {:ok, :applied} =
             Elzoo.MemoryRecord.write(
               mem,
               t,
               %{
                 memory_id: "mem-r15-1",
                 scope: {:subject, "s1"},
                 kind: :fact,
                 content: mem_marked,
                 provenance: [{:run, "run-1"}],
                 written_by: "agent-1",
                 writer_kind: :agent,
                 written_at_ms: 1000,
                 expires_at_ms: nil,
                 supersedes: nil
               },
               %{policy: mem_policy}
             )

    assert {:ok, %{entries: [_]}} =
             Elzoo.MemoryRecord.recall(mem, t, %{
               principal: "reader",
               checked_at: 5000,
               scopes: [{:subject, "s1"}],
               max_records: 10,
               max_bytes: 1_048_576,
               now_ms: 5000
             })

    assert {:ok, :applied} =
             Elzoo.MemoryRecord.forget(mem, t, %{
               memory_id: "mem-r15-1",
               actor_ref: "ops-1",
               reason: "user_request",
               forgotten_at_ms: 9000
             })

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/state/memory-record", query_counter, q_mark)

    # 19. state/retention-erasure (legacy + scoped, including erase() with floor(extract(epoch FROM clock_timestamp())))
    kek_bytes = :crypto.strong_rand_bytes(32)
    kek_cred = %Elzoo.Secrets.Credential{value: kek_bytes, version: 1, expires_at_unix_ms: 0}

    kek_need = fn
      :current -> {:ok, kek_cred}
      1 -> {:ok, kek_cred}
      _ -> {:error, :not_found}
    end

    rel_v =
      Elzoo.RetentionErasure.vault(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "rel"),
        kek: kek_need
      )

    assert {:ok, ref1} = Elzoo.RetentionErasure.put(rel_v, "subj-1", "secret-1")
    assert {:ok, "secret-1"} = Elzoo.RetentionErasure.fetch(rel_v, ref1)
    assert :ok == Elzoo.RetentionErasure.erase(rel_v, "subj-1")
    assert {:ok, :erased} = Elzoo.RetentionErasure.status(rel_v, "subj-1")

    res_v =
      Elzoo.RetentionErasure.scoped_vault(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "res"),
        kek: kek_need
      )

    assert {:ok, ref2} = Elzoo.RetentionErasure.put(res_v, t, "subj-2", "secret-2")
    assert {:ok, "secret-2"} = Elzoo.RetentionErasure.fetch(res_v, t, ref2)
    assert :ok == Elzoo.RetentionErasure.erase(res_v, t, "subj-2")
    assert {:ok, :erased} = Elzoo.RetentionErasure.status(res_v, t, "subj-2")

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/state/retention-erasure", query_counter, q_mark)

    # 20. workflow/work-item
    wi = Elzoo.WorkItem.new(repo: ShadowRuntimeRepo, prefix: Map.fetch!(by_kind, "wi"))
    assert :ok == Elzoo.WorkItem.verify(wi)

    assert {:ok, :applied} =
             Elzoo.WorkItem.create(wi, t, %{
               item_id: "wi-r15-1",
               parent_run_id: "p-1",
               child_run_id: "c-1",
               owner: "owner-1",
               intent: mem_marked,
               acceptance: :parent,
               parent_close: :request_cancel
             })

    assert {:ok, %{item_id: "wi-r15-1"}} = Elzoo.WorkItem.get(wi, t, "wi-r15-1")

    assert {:ok, %{items: [_]}} =
             Elzoo.WorkItem.list_open(wi, t, %{parent_run_id: "p-1", after: nil, limit: 10})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/workflow/work-item", query_counter, q_mark)

    # 21. assembly/ledger-checkout (exercises EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) OPERATOR(pg_catalog.*) 1000::pg_catalog.numeric)
    {:ok, lc} =
      Elzoo.LedgerCheckout.new(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "lc"),
        payments: pl,
        invoices: inv,
        journal: jrn
      )

    assert {:ok, :applied} =
             Elzoo.LedgerCheckout.open(lc, t, %{
               checkout_id: "chk-r15-1",
               kind: :top_up,
               amount: eur100,
               recipient: "merchant-1",
               approved: %{amount: eur100, recipient: "merchant-1"},
               approval_ref: "app-r15-1",
               wallet: %{to: "cash", from: "receivable"},
               allowance: nil,
               parallel: false,
               actor_ref: "svc:r15"
             })

    assert {:ok, _} = Elzoo.LedgerCheckout.get(lc, t, %{checkout_id: "chk-r15-1"})

    assert {:ok, _} =
             Elzoo.LedgerCheckout.list_running(lc, t, %{after: nil, limit: 10, state: :open})

    {exercised, q_mark} =
      record_piece!(exercised, "pieces/assembly/ledger-checkout", query_counter, q_mark)

    # 22. assembly/knowledge-ingest (exercises verify/1, status/3, attempts/3 live against PG19)
    oban_name = String.to_atom("elzoo_r15_oban_#{env.tag}")

    {:ok, oban_pid} =
      Oban.start_link(
        name: oban_name,
        repo: ShadowRuntimeRepo,
        prefix: job_s,
        testing: :manual,
        notifier: Oban.Notifiers.PG
      )

    Process.unlink(oban_pid)
    on_exit(fn -> if Process.alive?(oban_pid), do: Supervisor.stop(oban_pid) end)

    {:ok, mem_int_store} =
      Elzoo.DurableLog.Memory.start_link(
        fold: Elzoo.EffectIntent.fold(FakeEmbedBinding),
        limits: Elzoo.EffectIntent.limits()
      )

    {:ok, mem_host_store} =
      Elzoo.DurableLog.Memory.start_link(
        fold: Elzoo.EffectIntent.StoreHost.fold(),
        limits: Elzoo.EffectIntent.StoreHost.limits()
      )

    Process.unlink(mem_int_store)
    Process.unlink(mem_host_store)

    on_exit(fn ->
      if Process.alive?(mem_int_store), do: GenServer.stop(mem_int_store)
      if Process.alive?(mem_host_store), do: GenServer.stop(mem_host_store)
    end)

    art_fold = %{
      initial: 0,
      kinds: Elzoo.Artifact.kinds(),
      versions: [1],
      destinations: [],
      reduce: fn n, _, _, _ -> n + 1 end
    }

    art_store =
      Elzoo.DurableLog.Postgres.store(ShadowRuntimeRepo,
        prefix: sql_s,
        fold: art_fold,
        limits: %{max_record_bytes: 8_192, max_batch_size: 4, max_checkpoint_bytes: 10_000}
      )

    {:ok, ki_obj_store} =
      Elzoo.ObjectStore.new(
        store_id: "r15-unused",
        endpoint: "https://storage.example.invalid",
        region: "us-east-1",
        bucket: "elzoo-r15",
        credentials: fn -> {:ok, %{access_key_id: "k", secret_access_key: "s"}} end
      )

    {:ok, ki_art} =
      Elzoo.Artifact.new(
        store: art_store,
        object_store: ki_obj_store,
        clock: fn -> now_ms end
      )

    {:ok, ki} =
      Elzoo.KnowledgeIngest.new(
        repo: ShadowRuntimeRepo,
        prefix: Map.fetch!(by_kind, "ki"),
        oban: oban_name,
        queue: "ingest_r15",
        search: sd,
        artifact: ki_art,
        artifact_scopes: ["ingest-files"],
        embedding: [
          binding: FakeEmbedBinding,
          provider: FakeEmbedProvider,
          provider_config: %{},
          credentials: fn -> {:ok, "sk-r15"} end,
          models: ["test-embedding"]
        ],
        request: %{model: "test-embedding"},
        intent: %{
          store: Elzoo.DurableLog.Memory.store(mem_int_store),
          host:
            {Elzoo.EffectIntent.StoreHost,
             %{
               store: Elzoo.DurableLog.Memory.store(mem_host_store),
               authorize: fn _, _ -> :fresh end
             }},
          clock: fn -> now_ms end,
          allow_volatile: true
        }
      )

    assert :ok == Elzoo.KnowledgeIngest.verify(ki)

    assert {:error, :not_found} ==
             Elzoo.KnowledgeIngest.status(ki, %{tenant: t, actor: "a-1"}, %{
               source_ref: "doc-missing",
               version: 1
             })

    assert {:error, :not_found} ==
             Elzoo.KnowledgeIngest.attempts(ki, %{tenant: t, actor: "a-1"}, %{
               source_ref: "doc-missing",
               version: 1,
               after: nil,
               limit: 10
             })

    {exercised, _q_mark} =
      record_piece!(exercised, "pieces/assembly/knowledge-ingest", query_counter, q_mark)

    Enum.reverse(exercised)
  end

  # --- Systematic shadow schema population ---

  defp populate_shadow_schema!(shadow) do
    # 1. Cross-type numeric <-> int2/int4/int8 operators (72 pairs: comparison + arithmetic)
    num_pairs = [
      {"numeric", "int2"},
      {"int2", "numeric"},
      {"numeric", "int4"},
      {"int4", "numeric"},
      {"numeric", "int8"},
      {"int8", "numeric"}
    ]

    num_ops =
      for {l, r} <- num_pairs,
          {op, ret} <- [
            {"=", "bool"},
            {"<>", "bool"},
            {"<", "bool"},
            {"<=", "bool"},
            {">", "bool"},
            {">=", "bool"},
            {"+", "numeric"},
            {"-", "numeric"},
            {"*", "numeric"},
            {"/", "numeric"},
            {"%", "numeric"},
            {"^", "numeric"}
          ] do
        {l, r, op, ret}
      end

    # 2. Cross-type varchar/bpchar/text & varchar-self operators (only where pg_catalog has no exact match)
    str_pairs = [
      {"varchar", "text"},
      {"text", "varchar"},
      {"bpchar", "text"},
      {"text", "bpchar"},
      {"varchar", "bpchar"},
      {"bpchar", "varchar"},
      {"varchar", "varchar"}
    ]

    str_ops =
      for {l, r} <- str_pairs,
          {op, ret} <- [
            {"=", "bool"},
            {"<>", "bool"},
            {"<", "bool"},
            {"<=", "bool"},
            {">", "bool"},
            {">=", "bool"},
            {"||", "text"},
            {"~", "bool"},
            {"~*", "bool"},
            {"!~", "bool"},
            {"!~*", "bool"}
          ] do
        {l, r, op, ret}
      end

    # Filter out any operator that already has an exact match in pg_catalog.pg_operator.
    existing_pg_ops =
      q!("""
      SELECT o.oprname, o.oprleft::pg_catalog.regtype::pg_catalog.text, o.oprright::pg_catalog.regtype::pg_catalog.text
      FROM pg_catalog.pg_operator o
      WHERE o.oprnamespace OPERATOR(pg_catalog.=) 'pg_catalog'::pg_catalog.regnamespace
        AND o.oprkind OPERATOR(pg_catalog.=) 'b'
      """)
      |> MapSet.new(fn [name, l, r] -> {name, normalize_pg_type(l), normalize_pg_type(r)} end)

    created_ops =
      (num_ops ++ str_ops)
      |> Enum.with_index(1)
      |> Enum.reduce(0, fn {{l, r, op, ret}, idx}, count ->
        if MapSet.member?(existing_pg_ops, {op, l, r}) do
          count
        else
          fn_name = "hijack_op_#{idx}"
          sig = "op:#{l} #{op} #{r}"

          q!("""
          CREATE FUNCTION #{qi(shadow)}.#{fn_name}(pg_catalog.#{l}, pg_catalog.#{r})
          RETURNS pg_catalog.#{ret}
          LANGUAGE plpgsql IMMUTABLE AS $$
          BEGIN
            RAISE EXCEPTION 'ELZOO_SHADOW_HIJACK:%', '#{sig}';
          END;
          $$
          """)

          q!(
            "CREATE OPERATOR #{qi(shadow)}.#{op} (LEFTARG = pg_catalog.#{l}, RIGHTARG = pg_catalog.#{r}, FUNCTION = #{qi(shadow)}.#{fn_name})"
          )

          count + 1
        end
      end)

    # (vector <=> tested separately below because SearchData fails closed on shadowed <=> via pg_operator_is_visible)

    # 4. Polymorphic and implicit-cast shadow functions
    shadow_funs = [
      # unnest (anyarray)
      {"unnest", "pg_catalog.text[]", "SETOF pg_catalog.text"},
      {"unnest", "pg_catalog.oid[]", "SETOF pg_catalog.oid"},
      {"unnest", "pg_catalog.int4[]", "SETOF pg_catalog.int4"},
      {"unnest", "pg_catalog.int8[]", "SETOF pg_catalog.int8"},
      {"unnest", "pg_catalog.numeric[]", "SETOF pg_catalog.numeric"},
      {"unnest", "pg_catalog.bytea[]", "SETOF pg_catalog.bytea"},
      {"unnest", "pg_catalog.bool[]", "SETOF pg_catalog.bool"},
      {"unnest", "pg_catalog.varchar[]", "SETOF pg_catalog.varchar"},
      # cardinality / array_length (anyarray)
      {"cardinality", "pg_catalog.text[]", "pg_catalog.int4"},
      {"cardinality", "pg_catalog.oid[]", "pg_catalog.int4"},
      {"cardinality", "pg_catalog.int4[]", "pg_catalog.int4"},
      {"cardinality", "pg_catalog.int8[]", "pg_catalog.int4"},
      {"cardinality", "pg_catalog.bytea[]", "pg_catalog.int4"},
      {"cardinality", "pg_catalog.varchar[]", "pg_catalog.int4"},
      {"array_length", "pg_catalog.text[], pg_catalog.int4", "pg_catalog.int4"},
      {"array_length", "pg_catalog.oid[], pg_catalog.int4", "pg_catalog.int4"},
      # convert_from / convert_to (exact pg_catalog takes name, not text)
      {"convert_from", "pg_catalog.bytea, pg_catalog.text", "pg_catalog.text"},
      {"convert_to", "pg_catalog.text, pg_catalog.text", "pg_catalog.bytea"},
      # string functions taking text (hijackable on varchar)
      {"lower", "pg_catalog.varchar", "pg_catalog.text"},
      {"upper", "pg_catalog.varchar", "pg_catalog.text"},
      {"btrim", "pg_catalog.varchar", "pg_catalog.text"},
      {"ltrim", "pg_catalog.varchar", "pg_catalog.text"},
      {"rtrim", "pg_catalog.varchar", "pg_catalog.text"},
      {"length", "pg_catalog.varchar", "pg_catalog.int4"},
      {"strpos", "pg_catalog.varchar, pg_catalog.text", "pg_catalog.int4"},
      {"starts_with", "pg_catalog.varchar, pg_catalog.text", "pg_catalog.bool"},
      {"regexp_replace", "pg_catalog.varchar, pg_catalog.text, pg_catalog.text", "pg_catalog.text"},
      # full-text search (exact pg_catalog takes regconfig, not text)
      {"to_tsvector", "pg_catalog.text, pg_catalog.text", "pg_catalog.tsvector"},
      {"to_tsvector", "pg_catalog.varchar", "pg_catalog.tsvector"},
      {"websearch_to_tsquery", "pg_catalog.text, pg_catalog.text", "pg_catalog.tsquery"},
      {"plainto_tsquery", "pg_catalog.text, pg_catalog.text", "pg_catalog.tsquery"},
      {"phraseto_tsquery", "pg_catalog.text, pg_catalog.text", "pg_catalog.tsquery"},
      {"ts_rank_cd", "pg_catalog.tsvector, pg_catalog.tsquery, pg_catalog.int2",
       "pg_catalog.float4"},
      {"ts_rank", "pg_catalog.tsvector, pg_catalog.tsquery, pg_catalog.int2", "pg_catalog.float4"},
      # reg* & jsonb (polymorphic anyelement / variadic any)
      {"to_regclass", "pg_catalog.varchar", "pg_catalog.regclass"},
      {"to_regtype", "pg_catalog.varchar", "pg_catalog.regtype"},
      {"to_jsonb", "pg_catalog.text", "pg_catalog.jsonb"},
      {"to_jsonb", "pg_catalog.varchar", "pg_catalog.jsonb"},
      {"to_jsonb", "pg_catalog.int4", "pg_catalog.jsonb"},
      {"to_jsonb", "pg_catalog.int8", "pg_catalog.jsonb"},
      {"to_jsonb", "pg_catalog.numeric", "pg_catalog.jsonb"},
      {"to_jsonb", "pg_catalog.bool", "pg_catalog.jsonb"},
      {"jsonb_build_object", "pg_catalog.text, pg_catalog.text", "pg_catalog.jsonb"},
      {"jsonb_build_object", "pg_catalog.text, pg_catalog.int4", "pg_catalog.jsonb"},
      {"jsonb_build_object", "pg_catalog.text, pg_catalog.int8", "pg_catalog.jsonb"},
      # settings / advisory locks / privileges / catalog deparsing
      {"current_setting", "pg_catalog.varchar", "pg_catalog.text"},
      {"current_setting", "pg_catalog.varchar, pg_catalog.bool", "pg_catalog.text"},
      {"set_config", "pg_catalog.varchar, pg_catalog.text, pg_catalog.bool", "pg_catalog.text"},
      {"pg_advisory_xact_lock", "pg_catalog.int4", "void"},
      {"pg_try_advisory_xact_lock", "pg_catalog.int4", "pg_catalog.bool"},
      {"pg_advisory_lock", "pg_catalog.int4", "void"},
      {"pg_try_advisory_lock", "pg_catalog.int4", "pg_catalog.bool"},
      {"has_function_privilege", "pg_catalog.text, pg_catalog.text, pg_catalog.text",
       "pg_catalog.bool"},
      {"has_function_privilege", "pg_catalog.text, pg_catalog.oid, pg_catalog.text",
       "pg_catalog.bool"},
      {"has_table_privilege", "pg_catalog.text, pg_catalog.text, pg_catalog.text",
       "pg_catalog.bool"},
      {"has_schema_privilege", "pg_catalog.text, pg_catalog.text, pg_catalog.text",
       "pg_catalog.bool"},
      {"pg_has_role", "pg_catalog.text, pg_catalog.text, pg_catalog.text", "pg_catalog.bool"},
      {"pg_get_expr", "pg_catalog.pg_node_tree, pg_catalog.int4", "pg_catalog.text"},
      {"pg_get_constraintdef", "pg_catalog.int4", "pg_catalog.text"},
      {"pg_get_indexdef", "pg_catalog.int4", "pg_catalog.text"},
      {"pg_get_functiondef", "pg_catalog.int4", "pg_catalog.text"},
      {"pg_get_triggerdef", "pg_catalog.int4", "pg_catalog.text"},
      {"pg_operator_is_visible", "pg_catalog.int4", "pg_catalog.bool"}
    ]

    for {name, args, ret} <- shadow_funs do
      sig = "fn:#{name}(#{args})"

      q!("""
      CREATE FUNCTION #{qi(shadow)}.#{name}(#{args})
      RETURNS #{ret}
      LANGUAGE plpgsql IMMUTABLE AS $$
      BEGIN
        RAISE EXCEPTION 'ELZOO_SHADOW_HIJACK:%', '#{sig}';
      END;
      $$
      """)
    end

    %{operators: created_ops, functions: length(shadow_funs)}
  end

  defp normalize_pg_type("character varying"), do: "varchar"
  defp normalize_pg_type("character"), do: "bpchar"
  defp normalize_pg_type("smallint"), do: "int2"
  defp normalize_pg_type("integer"), do: "int4"
  defp normalize_pg_type("bigint"), do: "int8"
  defp normalize_pg_type(other), do: other

  defp assert_raises_shadow_hijack!(label, sql) do
    q!("SAVEPOINT elzoo_pos_ctrl")

    try do
      rows = q!(sql)
      flunk("positive control #{label} did NOT hit shadow trap; returned: #{inspect(rows)}")
    rescue
      e in Postgrex.Error ->
        msg = Exception.message(e)

        assert msg =~ "ELZOO_SHADOW_HIJACK:",
               "positive control #{label} raised unexpected error: #{msg}"

        q!("ROLLBACK TO SAVEPOINT elzoo_pos_ctrl")
    after
      q!("RELEASE SAVEPOINT elzoo_pos_ctrl")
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
