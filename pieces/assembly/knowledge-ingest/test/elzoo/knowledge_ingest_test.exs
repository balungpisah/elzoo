# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/knowledge_ingest_test_helper.exs", __DIR__)

defmodule Elzoo.KnowledgeIngestTest do
  # Groups 1-5, 7 and 9 of the task Contract on the worker's own PostgreSQL 19 with pgvector,
  # a real Oban 2.24.2 instance (drained, so no real backoff, snooze or wait runs), a scripted
  # provider and a real state/artifact store over the disposable MinIO. Groups 3 and 6 run the
  # intent Store on integration/sql, except the one Memory case. Expected values are written
  # out by hand.
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias Elzoo.{DocumentParse, TextChunking}
  alias Elzoo.DurableLog.Store
  alias Elzoo.EffectIntent.Model
  alias Elzoo.Jobs.Worker
  alias Elzoo.KnowledgeIngest, as: KI
  alias Elzoo.KnowledgeIngest.{Harness, Hooks, Script, ShadowRepo, Steps, TestRepo}
  import Elzoo.KnowledgeIngest.Cases

  @v1 [0.6, 0.8, 0.0, 0.0]
  @v2 [0.0, 0.0, 0.28, 0.96]

  setup_all do
    %{ap: Harness.module_setup!()}
  end

  ## helpers

  ## 1 Submit and config

  test "1 new/1 refuses each bad field and bound; accepts the edges", ctx do
    env = env(ctx)
    o = Harness.opts(env)
    ok = fn opts -> match?({:ok, _}, KI.new(opts)) end
    bad = fn opts -> KI.new(opts) == {:error, :invalid} end
    e = fn extra -> Harness.embedding(env.script, extra) end

    assert ok.(o)
    assert bad.(o ++ [extra: 1])
    assert bad.(Keyword.delete(o, :queue))
    assert bad.(o ++ [queue: "q"])
    assert bad.(:not_a_list)
    assert bad.(Keyword.put(o, :prefix, "Bad"))
    assert bad.(Keyword.put(o, :repo, nil))
    assert bad.(Keyword.put(o, :queue, ""))
    assert bad.(Keyword.put(o, :queue, String.duplicate("q", 65)))
    assert ok.(Keyword.put(o, :queue, String.duplicate("q", 64)))
    assert bad.(Keyword.put(o, :search, Map.put(env.search, :extra, 1)))
    assert bad.(Keyword.put(o, :artifact, %{}))
    assert bad.(Keyword.put(o, :artifact_scopes, List.duplicate("s", 17)))
    assert ok.(Keyword.put(o, :artifact_scopes, List.duplicate("s", 16)))
    assert bad.(Keyword.put(o, :artifact_scopes, ["a\0"]))
    assert bad.(Keyword.put(o, :intent, Map.put(env.intent, :allow_volatile, true)))
    assert bad.(Keyword.put(o, :intent, Map.delete(Harness.memory_intent(), :allow_volatile)))
    assert ok.(Keyword.put(o, :intent, Harness.memory_intent()))
    assert bad.(Keyword.put(o, :intent, Map.delete(env.intent, :clock)))
    assert bad.(Keyword.put(o, :max_attempts, 0))
    assert bad.(Keyword.put(o, :max_attempts, 6))
    assert ok.(Keyword.put(o, :max_attempts, 1)) and ok.(Keyword.put(o, :max_attempts, 5))
    assert bad.(Keyword.put(o, :embedding, e.(tenant: "t")))
    assert bad.(Keyword.put(o, :embedding, e.(sink: fn _, _ -> :ok end)))
    assert bad.(Keyword.put(o, :embedding, e.(max_inputs: 0)))
    assert bad.(Keyword.put(o, :embedding, e.(max_input_bytes: 7_999)))
    assert ok.(Keyword.put(o, :embedding, e.(max_input_bytes: 8_000)))
    # the request model and dimension must be the index descriptor's (test-embed, 4)
    assert bad.(Keyword.put(o, :request, %{model: "test-other"}))
    assert bad.(Keyword.put(o, :request, %{model: "test-embed", dimensions: 2}))
    assert ok.(Keyword.put(o, :request, %{model: "test-embed", dimensions: 4}))
    assert bad.(Keyword.put(o, :request, %{model: "test-embed", input_type: :query}))
    assert ok.(Keyword.put(o, :request, %{model: "test-embed", input_type: :document}))
    assert bad.(Keyword.put(o, :request, %{model: "test-embed", version: 1}))
    assert bad.(Keyword.put(o, :request, %{model: "unknown"}))
  end

  test "1 submit and the other calls refuse each bad field before any query", ctx do
    env = env(ctx)
    t = tenant()
    r = Harness.request("a1")
    c = env.c

    bad_callers = [
      %{tenant: String.duplicate("t", 65), actor: "a"},
      %{tenant: "a/b", actor: "a"},
      %{tenant: "..", actor: "a"},
      %{tenant: t, actor: "a\u0085b"},
      %{tenant: t, actor: "a\u0001"},
      %{tenant: t, actor: ""},
      %{tenant: t, actor: String.duplicate("a", 129)},
      %{tenant: t, actor: "a", extra: 1},
      %{tenant: t}
    ]

    bad_requests = [
      put_in(r.artifact.version, :head),
      put_in(r.artifact.version, 0),
      put_in(r.artifact.version, Bitwise.bsl(1, 63)),
      put_in(r.artifact.artifact_id, "a/b"),
      Map.put(r, :index, "handbook"),
      Map.delete(r, :chunking),
      %{r | version: 0},
      %{r | version: 2_147_483_648},
      %{r | source_ref: ""},
      %{r | source_ref: "a\u0001"},
      %{r | source_ref: String.duplicate("s", 1025)},
      %{r | media_type: "application/pdf"},
      %{r | chunking: [unknown: 1]},
      %{r | chunking: [chunk_size: 2_000, chunk_size: 2_000]},
      %{r | chunking: [format: :markdown]},
      %{r | chunking: [max_source_bytes: 10]},
      %{r | chunking: [chunk_size: 1_999]},
      %{r | chunking: [chunk_size: 8_193]},
      %{r | chunking: [chunk_overlap: 201]},
      %{r | chunking: [max_chunks: 0]},
      %{r | chunking: :none}
    ]

    for bad <- bad_callers do
      assert {{:error, :invalid}, 0} = queries(fn -> KI.submit(c, bad, r) end), inspect(bad)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.status(c, bad, key(r)) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.cancel(c, bad, key(r)) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.resubmit(c, bad, key(r)) end)
    end

    for bad <- bad_requests,
        do: assert({{:error, :invalid}, 0} = queries(fn -> KI.submit(c, caller(t), bad) end))

    for bad <- [
          %{source_ref: "s", version: 0},
          %{source_ref: "s"},
          %{source_ref: "s", version: 1, x: 1}
        ] do
      assert {{:error, :invalid}, 0} = queries(fn -> KI.status(c, caller(t), bad) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.cancel(c, caller(t), bad) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.resubmit(c, caller(t), bad) end)
    end

    page = Map.merge(key(r), %{after: nil, limit: 1})

    for bad <- [
          %{page | limit: 0},
          %{page | limit: 257},
          %{page | after: :x},
          Map.delete(page, :after),
          :not_a_map,
          {:ok, {{r.source_ref, r.version}, 1_000_000, {-5, -5}}}
        ],
        do: assert({{:error, :invalid}, 0} = queries(fn -> KI.attempts(c, caller(t), bad) end))

    # the counter sees the queries of a valid call
    assert {{:error, :not_found}, n} = queries(fn -> KI.status(c, caller(t), key(r)) end)
    assert n > 0

    # a live Oban instance bound to another Repo is :invalid before any query
    Harness.start!(Elzoo.KnowledgeIngest.AppRepo, pool_size: 1)
    other_oban = :"ki_other_oban_#{env.p}"
    other_oban_pid = Harness.oban!(other_oban, env.p, repo: Elzoo.KnowledgeIngest.AppRepo)
    on_exit(fn -> Harness.stop_oban(other_oban_pid) end)

    # a config whose repo or prefix did not come from new/1 is :invalid before any query
    p = c.prefix

    forged =
      for(
        prefix <- [~s|"#{p}"|, ~s|#{p}"; DROP SCHEMA "#{p}" CASCADE; --|, "Bad", "", nil, :atom],
        do: %{c | prefix: prefix}
      ) ++
        for(repo <- [nil, true, false, "TestRepo"], do: %{c | repo: repo}) ++
        [
          %{c | search: nil},
          %{c | limits: nil},
          %{c | limits: %{max_input_bytes: 8_000}},
          %{c | limits: %{c.limits | max_inputs: c.limits.max_inputs + 1}},
          %{c | limits: %{c.limits | max_inputs: c.limits.max_inputs * 1.0}},
          %{c | artifact: nil},
          %{c | artifact_scopes: ["a" | "b"]},
          %{c | intent: nil},
          %{c | oban: nil},
          %{c | oban: other_oban},
          %{c | queue: ""},
          %{c | max_attempts: 0},
          %{c | embedding: []},
          %{c | request: %{}},
          %{c | seam: nil}
        ]

    for f <- forged do
      assert {{:error, :invalid}, 0} = queries(fn -> KI.submit(f, caller(t), r) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.status(f, caller(t), key(r)) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.cancel(f, caller(t), key(r)) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.resubmit(f, caller(t), key(r)) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.attempts(f, caller(t), page) end)
      assert {{:error, :invalid}, 0} = queries(fn -> KI.verify(f) end)
    end

    # a stopped/non-running Oban instance is :unavailable (not :invalid) before any query
    stopped_oban = %{c | oban: :nonexistent_oban_instance}
    assert {{:error, :unavailable}, 0} = queries(fn -> KI.submit(stopped_oban, caller(t), r) end)

    assert {{:error, :unavailable}, 0} =
             queries(fn -> KI.status(stopped_oban, caller(t), key(r)) end)

    assert {{:error, :unavailable}, 0} =
             queries(fn -> KI.cancel(stopped_oban, caller(t), key(r)) end)

    assert {{:error, :unavailable}, 0} =
             queries(fn -> KI.resubmit(stopped_oban, caller(t), key(r)) end)

    assert {{:error, :unavailable}, 0} =
             queries(fn -> KI.attempts(stopped_oban, caller(t), page) end)

    assert {{:error, :unavailable}, 0} = queries(fn -> KI.verify(stopped_oban) end)

    # any non-nil Oban Registry key (including binaries) is accepted when running on the Repo
    bin_oban = "ki_bin_oban_#{env.p}"
    bin_oban_pid = Harness.oban!(bin_oban, env.p)
    on_exit(fn -> Harness.stop_oban(bin_oban_pid) end)
    assert {:ok, bin_c} = KI.new(Harness.opts(env, oban: bin_oban))
    assert :ok = KI.verify(bin_c)
    assert {:ok, %{state: :requested}} = KI.submit(bin_c, caller(t), %{r | source_ref: "bin-oban"})

    assert {:error, :invalid} = KI.submit(:not_a_config, caller(t), r)
    assert {:error, :invalid} = KI.status(%{}, caller(t), key(r))

    # the edges: a 64-byte tenant, versions 1 and 2^31-1, artifact.version 2^63-1, chunk_size
    # 2,000 and 8,192 (a quarter of max_input_bytes 32,768), chunk_overlap 200
    long = String.duplicate("t", 64)
    assert {:ok, %{state: :requested}} = KI.submit(c, caller(long), r)
    assert {:ok, _} = KI.submit(c, caller(t), %{r | version: 2_147_483_647})

    assert {:ok, _} =
             KI.submit(
               c,
               caller(t),
               %{r | source_ref: "s-int8"}
               |> put_in([:artifact, :version], 9_223_372_036_854_775_807)
             )

    assert {:ok, _} =
             KI.submit(c, caller(t), %{r | source_ref: "s2", chunking: [chunk_size: 2_000]})

    assert {:ok, _} =
             KI.submit(c, caller(t), %{
               r
               | source_ref: "s3",
                 chunking: [chunk_size: 8_192, chunk_overlap: 200]
             })

    # a chunk_size over a quarter of max_input_bytes is invalid
    {:ok, narrow} =
      Harness.config(env, embedding: Harness.embedding(env.script, max_input_bytes: 8_000))

    assert {:ok, _} =
             KI.submit(narrow, caller(t), %{r | source_ref: "s4", chunking: [chunk_size: 2_000]})

    assert {:error, :invalid} =
             KI.submit(narrow, caller(t), %{r | source_ref: "s5", chunking: [chunk_size: 2_001]})
  end

  test "1 equal, other and versioned submits; two at once store one ingest and one job", ctx do
    env = env(ctx)
    t = tenant()
    r = Harness.request("a1")
    assert {:ok, %{state: :requested} = s} = KI.submit(env.c, caller(t, "first"), r)
    assert {:ok, ^s} = KI.submit(env.c, caller(t, "second"), r)

    assert {:ok, ^s} =
             KI.submit(env.c, caller(t), %{r | chunking: [chunk_size: 2_000, chunk_overlap: 200]})

    assert {:error, :conflict} = KI.submit(env.c, caller(t), put_in(r.artifact.version, 2))
    assert {:error, :conflict} = KI.submit(env.c, caller(t), %{r | media_type: "text/html"})
    assert {:error, :conflict} = KI.submit(env.c, caller(t), %{r | chunking: [chunk_overlap: 100]})

    # the second actor is not recorded
    assert [["first"]] =
             Harness.scoped!(
               t,
               ~s[SELECT actor FROM "#{env.p}".elzoo_knowledge_ingests WHERE tenant = $1]
             )

    assert length(jobs(env, "prepare")) == 1

    # versions 1 and 2 are two ingests
    assert {:ok, %{version: 2, state: :requested}} = KI.submit(env.c, caller(t), %{r | version: 2})
    assert length(jobs(env, "prepare")) == 2

    # two equal submits behind a barrier
    t2 = tenant()
    b = Harness.barrier(2)
    Hooks.on(env.hooks, :submit, fn _ -> Harness.arrive(b) end)
    tasks = for _ <- 1..2, do: Task.async(fn -> KI.submit(env.c, caller(t2), r) end)
    assert [{:ok, s1}, {:ok, s1}] = Task.await_many(tasks, 15_000)
    assert s1.state == :requested

    assert [[1]] =
             Harness.scoped!(
               t2,
               ~s[SELECT count(*) FROM "#{env.p}".elzoo_knowledge_ingests WHERE tenant = $1]
             )

    assert length(jobs(env, "prepare")) == 3
  end

  test "1 an enqueue failure, a caller transaction and REPEATABLE READ write nothing", ctx do
    env = env(ctx)
    t = tenant()
    r = Harness.request("a1")
    Hooks.on(env.hooks, :enqueue, fn _ -> {:override, {:error, :injected}} end)
    assert {:error, :unavailable} = KI.submit(env.c, caller(t), r)
    Hooks.off(env.hooks, :enqueue)
    rows = ~s[SELECT count(*) FROM "#{env.p}".elzoo_knowledge_ingests WHERE tenant = $1]
    assert [[0]] = Harness.scoped!(t, rows)
    assert Harness.jobs(env) == []

    assert {:ok, {:error, :in_transaction}} =
             TestRepo.transaction(fn -> KI.submit(env.c, caller(t), r) end)

    assert [[0]] = Harness.scoped!(t, rows)

    Harness.start!(Elzoo.KnowledgeIngest.RepeatableRepo,
      pool_size: 2,
      after_connect:
        {Postgrex, :query!, ["SET default_transaction_isolation = 'repeatable read'", []]}
    )

    rr = :"rr_oban_#{env.p}"
    pid = Harness.oban!(rr, env.p, repo: Elzoo.KnowledgeIngest.RepeatableRepo)
    on_exit(fn -> Harness.stop_oban(pid) end)
    {:ok, c} = Harness.config(env, repo: Elzoo.KnowledgeIngest.RepeatableRepo, oban: rr)
    assert {:error, :isolation} = KI.submit(c, caller(t), r)
    assert {:error, :isolation} = KI.cancel(c, caller(t), key(r))
    assert {:error, :isolation} = KI.resubmit(c, caller(t), key(r))
    assert [[0]] = Harness.scoped!(t, rows)
    assert Harness.jobs(env) == []
  end

  # A search_path that names a schema with its own current_setting(text) ahead of pg_catalog:
  # inside a REPEATABLE READ transaction the unqualified call reads that schema's answer. The
  # isolation check reads pg_catalog.current_setting and still refuses the write.
  test "1 a current_setting ahead of pg_catalog does not pass the isolation check", ctx do
    shadow = "elzoo_shadow_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    Harness.query!(TestRepo, ~s(CREATE SCHEMA "#{shadow}"))
    on_exit(fn -> Harness.query!(TestRepo, ~s(DROP SCHEMA "#{shadow}" CASCADE)) end)

    Harness.query!(
      TestRepo,
      ~s|CREATE FUNCTION "#{shadow}".current_setting(text) RETURNS text LANGUAGE sql AS $$SELECT 'read committed'::text$$|
    )

    env = env(ctx)
    t = tenant()
    r = Harness.request("a1")

    Harness.start!(ShadowRepo,
      pool_size: 2,
      parameters: [search_path: ~s("#{shadow}", pg_catalog)],
      after_connect:
        {Postgrex, :query!, ["SET default_transaction_isolation = 'repeatable read'", []]}
    )

    levels =
      "SELECT current_setting('transaction_isolation'), pg_catalog.current_setting('transaction_isolation')"

    # The control: the shadow answers the unqualified call; the level is REPEATABLE READ.
    assert {:ok, [["read committed", "repeatable read"]]} =
             ShadowRepo.transaction(fn -> Harness.query!(ShadowRepo, levels).rows end)

    name = :"shadow_oban_#{env.p}"
    pid = Harness.oban!(name, env.p, repo: ShadowRepo)
    on_exit(fn -> Harness.stop_oban(pid) end)
    {:ok, c} = Harness.config(env, repo: ShadowRepo, oban: name)
    assert {:error, :isolation} = KI.submit(c, caller(t), r)
    rows = ~s[SELECT count(*) FROM "#{env.p}".elzoo_knowledge_ingests WHERE tenant = $1]
    assert [[0]] = Harness.scoped!(t, rows)
    assert Harness.jobs(env) == []
  end

  test "1 a step under a search binding with another index_identity fails :index_mismatch", ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "some text"))
    {:ok, other} = Harness.config(env, search: Harness.search!(env.p, index_identity: "other"))
    Harness.register(env, other)
    Harness.drain(env)
    assert %{state: :failed, reason: :index_mismatch} = status(env, t, r)
    assert Script.calls(env.script) == []
  end

  ## 2 Prepare

  test "2 HTML and Markdown reach embedding with the chunker's staged chunks", ctx do
    env = env(ctx)
    t = tenant()
    html = "<html><body><h1>Title</h1><p>" <> String.duplicate("word ", 900) <> "</p></body></html>"
    md = "# Title\n\n" <> String.duplicate("para text. ", 400)
    rh = submit!(env, t, doc(env, t, html, media_type: "text/html", source_ref: "h"))
    rm = submit!(env, t, doc(env, t, md, media_type: "text/markdown", source_ref: "m"))
    Harness.drain_once(env)

    for {r, bytes, media, library} <- [
          {rh, html, "text/html", "floki 0.38.5"},
          {rm, md, "text/markdown", nil}
        ] do
      {:ok, parsed} = DocumentParse.parse(bytes, media)

      {:ok, %{chunks: expected}} =
        TextChunking.chunk(parsed.text, parsed.text_sha256, r.source_ref, format: parsed.format)

      s = status(env, t, r)
      assert s.state == :embedding
      assert s.text_sha256 == :crypto.hash(:sha256, parsed.text)
      assert s.parser == %{id: "integration/document-parse", version: 1, library: library}
      assert s.batches.total >= 1 and s.batches.done == 0
      id = ingest_id(env.p, "handbook", t, r.source_ref, 1)

      staged =
        Harness.scoped!(
          t,
          ~s[SELECT chunk_index, start_byte, end_byte, content, content_digest FROM "#{env.p}".elzoo_knowledge_chunks WHERE tenant = $1 AND ingest_id = $2 ORDER BY chunk_index],
          [id]
        )

      assert staged ==
               Enum.map(
                 expected,
                 &[&1.index, &1.start_byte, &1.end_byte, &1.content, &1.content_digest]
               )

      assert length(staged) >= 2
    end
  end

  test "2 artifact integrity mismatch, deleted and access denied fail at once", ctx do
    env = env(ctx)
    t = tenant()
    r1 = doc(env, t, "tampered " <> t, source_ref: "r1")
    [rec] = artifact_records(env, t, r1)
    assert %{status: :committed} = Elzoo.ObjectStore.put(Harness.s3!(), rec.object_key, "evil")
    r2 = doc(env, t, "deleted " <> t, source_ref: "r2")

    {:ok, _} =
      Elzoo.Artifact.delete(
        env.art,
        %{tenant: t, principal: "svc-ingest", scopes: ["read"]},
        r2.artifact.artifact_id,
        1
      )

    r3 =
      doc(env, t, "denied " <> t,
        source_ref: "r3",
        access: %{tenant: t, principals: ["someone-else"], scopes: :any}
      )

    Enum.each([r1, r2, r3], &submit!(env, t, &1))
    Harness.drain(env)
    assert %{state: :failed, reason: {:artifact, :integrity_mismatch}} = status(env, t, r1)
    assert %{state: :failed, reason: {:artifact, :deleted}} = status(env, t, r2)
    assert %{state: :failed, reason: {:artifact, :access_denied}} = status(env, t, r3)
    # each failed on its first job attempt
    assert Enum.all?(jobs(env, "prepare"), fn [_, state, _, attempt] ->
             state == "completed" and attempt == 1
           end)

    assert Script.calls(env.script) == []
  end

  defp artifact_records(env, t, r) do
    {:ok, %{record: rec}} =
      Elzoo.Artifact.get(
        env.art,
        %{tenant: t, principal: "svc-ingest", scopes: ["read"]},
        r.artifact.artifact_id,
        1
      )

    [rec]
  end

  test "2 store_unavailable is retried, and fails on the last attempt", ctx do
    env = env(ctx)
    t = tenant()
    r1 = submit!(env, t, doc(env, t, "retried " <> t, source_ref: "r1"))

    Hooks.on(env.hooks, :artifact, fn %{attempt: a} ->
      if a <= 2, do: {:override, {:error, :store_unavailable}}, else: :ok
    end)

    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r1)
    assert [[_, "completed", _, 3]] = jobs(env, "prepare")

    r2 = submit!(env, t, doc(env, t, "never " <> t, source_ref: "r2"))

    Hooks.on(env.hooks, :artifact, fn _ ->
      {:override, {:error, {:object_store_unknown, :timeout}}}
    end)

    Harness.drain(env)
    assert %{state: :failed, reason: {:artifact, :object_store_unknown}} = status(env, t, r2)
    r3 = submit!(env, t, doc(env, t, "never3 " <> t, source_ref: "r3"))
    Hooks.on(env.hooks, :artifact, fn _ -> {:override, {:error, :store_unavailable}} end)
    Harness.drain(env)
    assert %{state: :failed, reason: {:artifact, :store_unavailable}} = status(env, t, r3)
    assert [_, [_, "cancelled", _, 3], [_, "cancelled", _, 3]] = jobs(env, "prepare")
  end

  test "2 parse and chunk errors, oversized chunks and NUL fail before any provider call", ctx do
    env = env(ctx)
    t = tenant()
    r1 = submit!(env, t, doc(env, t, <<"ok", 0xFF, "x">>, source_ref: "r1"))

    r2 =
      submit!(
        env,
        t,
        doc(env, t, "<p></p><script>x()</script>", media_type: "text/html", source_ref: "r2")
      )

    r3 = submit!(env, t, doc(env, t, xs(2), source_ref: "r3", chunking: [max_chunks: 1]))
    # 2,000 grapheme clusters of 21 bytes (a and ten U+0301): one chunk of 42,000 bytes
    clusters = String.duplicate("a" <> String.duplicate("\u0301", 10), 2_000)
    assert byte_size(clusters) == 42_000
    r4 = submit!(env, t, doc(env, t, clusters, source_ref: "r4"))
    Harness.drain(env)
    assert %{state: :failed, reason: {:parse, :invalid_utf8}} = status(env, t, r1)
    assert %{state: :failed, reason: {:parse, :empty_text}} = status(env, t, r2)
    assert %{state: :failed, reason: {:chunk, :too_many_chunks}} = status(env, t, r3)
    assert %{state: :failed, reason: :chunk_too_large} = status(env, t, r4)

    # 500 quotes fit max_input_bytes, but the escaped one-input request passes 1,000 bytes
    {:ok, narrow} =
      Harness.config(env, embedding: Harness.embedding(env.script, max_request_bytes: 1_000))

    Harness.register(env, narrow)
    r5 = doc(env, t, String.duplicate("\"", 500), source_ref: "r5")
    assert {:ok, _} = KI.submit(narrow, caller(t), r5)
    Harness.drain(env)
    assert %{state: :failed, reason: :chunk_too_large} = status(env, t, r5)
    assert Script.calls(env.script) == []
  end

  test "2 text with a NUL on a text_search index fails {:index, :invalid_chunk}", ctx do
    env = env(ctx, text_search: %{config: "simple"})
    t = tenant()
    r = submit!(env, t, doc(env, t, "before\0after"))
    Harness.drain(env)
    assert %{state: :failed, reason: {:index, :invalid_chunk}} = status(env, t, r)
    assert Script.calls(env.script) == []
  end

  test "2 batches are greedy within max_request_bytes and max_inputs", ctx do
    env = env(ctx)
    t = tenant()
    exact = [chunk_overlap: 0]
    # chunks of 2,000 graphemes; a batch of k plain inputs of b bytes is 45 + k × (b + 3)
    # bytes with the model test-embed: 32 ASCII (64,141), 10 three-byte (60,075), 8 four-byte
    # (64,069), 16 of newlines only (4,000 escaped bytes: 64,093); one more passes 65,536.
    cases = [
      {"ascii", xs(33), [32, 1]},
      {"cjk", xs(11, "語"), [10, 1]},
      {"emoji", xs(9, "😀"), [8, 1]},
      {"newline", String.duplicate("\n", 2_000 * 22), [16, 6]}
    ]

    rs =
      for {ref, text, _} <- cases,
          do: submit!(env, t, doc(env, t, text, source_ref: ref, chunking: exact))

    Harness.drain_once(env)

    for {{ref, _, counts}, r} <- Enum.zip(cases, rs) do
      assert %{state: :embedding} = status(env, t, r)
      assert batch_counts(env, t, ref) == counts, ref
    end

    # max_inputs 4 bounds the count: 9 ASCII chunks give 4, 4, 1
    {:ok, four} = Harness.config(env, embedding: Harness.embedding(env.script, max_inputs: 4))
    r = doc(env, t, xs(9), source_ref: "four", chunking: exact)
    assert {:ok, _} = KI.submit(four, caller(t), r)
    Harness.register(env, four)
    Harness.drain_once(env)
    assert batch_counts(env, t, "four") == [4, 4, 1]
  end

  defp batch_counts(env, t, ref) do
    id = ingest_id(env.p, "handbook", t, ref, 1)

    Harness.scoped!(
      t,
      ~s[SELECT chunk_count FROM "#{env.p}".elzoo_knowledge_batches WHERE tenant = $1 AND ingest_id = $2 ORDER BY batch],
      [id]
    )
    |> List.flatten()
  end

  test "2 two prepare runs leave one set of staged chunks and one batch-0 job", ctx do
    env = env(ctx)
    t = tenant()
    # a second run after the first committed
    r1 = submit!(env, t, doc(env, t, xs(3), source_ref: "r1", chunking: [chunk_overlap: 0]))
    [[job1 | _]] = jobs(env, "prepare")
    first = Harness.job!(env, job1)
    assert :ok = Worker.perform(first)
    assert :ok = Worker.perform(first)
    assert %{state: :embedding} = status(env, t, r1)
    assert Harness.staged(env, t) == 3
    assert length(jobs(env, "embed")) == 1

    # two runs behind a barrier at the commit
    t2 = tenant()
    r2 = submit!(env, t2, doc(env, t2, xs(3), source_ref: "r2", chunking: [chunk_overlap: 0]))
    [_, [job2 | _]] = jobs(env, "prepare")
    b = Harness.barrier(2)
    Hooks.on(env.hooks, :prepare_commit, fn _ -> Harness.arrive(b) end)
    job = Harness.job!(env, job2)
    tasks = for _ <- 1..2, do: Task.async(fn -> Worker.perform(job) end)
    assert [:ok, :ok] = Task.await_many(tasks, 15_000)
    assert %{state: :embedding, batches: %{total: 1}} = status(env, t2, r2)
    assert Harness.staged(env, t2) == 3
    assert length(jobs(env, "embed")) == 2
  end

  test "2 a prepare run held at its commit while the ingest fails and is resubmitted writes nothing",
       ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, xs(3), chunking: [chunk_overlap: 0]))
    [[id, _, old_key, _]] = jobs(env, "prepare")
    me = self()

    Hooks.on(env.hooks, :prepare_commit, fn _ ->
      send(me, {:at_commit, self()})
      receive(do: (:go -> :ok))
    end)

    # run A of the job waits at its commit
    a = Task.async(fn -> Worker.perform(Harness.job!(env, id)) end)
    assert_receive {:at_commit, pid_a}, 30_000
    # run B of the same job fails the ingest; resubmit/3 makes a new prepare job current
    Hooks.on(env.hooks, :artifact, fn _ -> {:override, {:error, :deleted}} end)
    assert :ok = Worker.perform(Harness.job!(env, id))
    Hooks.off(env.hooks, :artifact)
    assert %{state: :failed, reason: {:artifact, :deleted}} = status(env, t, r)
    assert {:ok, %{state: :requested}} = KI.resubmit(env.c, caller(t), key(r))
    [_, [new_id, "available", new_key, _]] = jobs(env, "prepare")
    assert new_key != old_key
    # run C, the current job, begins (preparing) and waits at its commit
    c = Task.async(fn -> Worker.perform(Harness.job!(env, new_id)) end)
    assert_receive {:at_commit, pid_c}, 30_000
    assert %{state: :preparing} = status(env, t, r)
    # A is no longer the current job: its commit writes nothing
    send(pid_a, :go)
    assert :ok = Task.await(a, 15_000)
    assert %{state: :preparing} = status(env, t, r)
    assert Harness.staged(env, t) == 0
    assert jobs(env, "embed") == []
    send(pid_c, :go)
    assert :ok = Task.await(c, 15_000)
    Hooks.off(env.hooks, :prepare_commit)
    assert %{state: :embedding} = status(env, t, r)
    assert Harness.staged(env, t) == 3
    assert length(jobs(env, "embed")) == 1
    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r)
  end

  test "2 a prepare job that committed and then errors on its last attempt writes nothing", ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "committed then error"))
    Hooks.on(env.hooks, :prepare_committed, fn _ -> raise "injected" end)
    assert {:cancel, :raised} = run(env, "prepare", %{attempt: 3, max_attempts: 3})
    assert %{state: :embedding, reason: nil} = status(env, t, r)
    Hooks.off(env.hooks, :prepare_committed)
    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r)
  end

  test "2 1 MiB of four-byte emoji at the default options prepares within the real deadline",
       ctx do
    env = env(ctx)
    t = tenant()
    text = String.duplicate("😀", 262_144)
    assert byte_size(text) == 1_048_576
    r = submit!(env, t, doc(env, t, text))
    assert KI.__deadlines__(env.c) == %{prepare: 120_000, embed: 90_000, index: 120_000}
    {us, _} = :timer.tc(fn -> Harness.drain_once(env) end)
    IO.puts("\n[observation] prepare of 1 MiB of four-byte emoji: #{div(us, 1000)} ms")
    assert %{state: :embedding, batches: %{total: total}} = status(env, t, r)
    assert total > 0
  end

  ## 3 Embed

  test "3 completed batches give put_source the provider's floats element for element", ctx do
    env = env(ctx)
    {:ok, c} = Harness.config(env, embedding: Harness.embedding(env.script, max_inputs: 2))
    Harness.register(env, c)
    env = %{env | c: c}
    t = tenant()
    r = submit!(env, t, doc(env, t, xs(3), chunking: [chunk_overlap: 0]))
    {:ok, seen} = Agent.start(fn -> nil end)

    Hooks.on(env.hooks, :put_source, fn %{chunks: chunks} ->
      Agent.update(seen, fn _ -> chunks end)
    end)

    Harness.drain(env)
    assert %{state: :indexed, batches: %{done: 2, total: 2}, attempts: 2} = status(env, t, r)
    chunks = Agent.get(seen, & &1)
    assert Enum.map(chunks, & &1.index) == [0, 1, 2]
    assert Enum.map(chunks, & &1.embedding.index) == [0, 1, 0]
    assert Enum.map(chunks, & &1.embedding.vector) == [@v1, @v2, @v1]
    assert Enum.all?(chunks, &(&1.embedding.descriptor == Harness.descriptor()))
    assert [[_], [_]] = Script.calls(env.script) |> Enum.map(&Enum.take(&1, 1))
  end

  test "3 a throttle with retry_after 7 snoozes 7 s; an overload without it snoozes 5 s", ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "throttled"))
    Script.script(env.script, [{:status, :throttled, %{retry_after: 7}}, {:status, :overloaded}])
    Harness.drain_once(env)
    Harness.drain_once(env)
    assert snooze(env) == 7
    # the second attempt: 5 × 2^(2 − 1) s
    Oban.drain_queue(env.oban, queue: env.queue, with_scheduled: true)
    assert snooze(env) == 10
    Harness.drain(env)
    assert %{state: :indexed, attempts: 3} = status(env, t, r)
    r2 = submit!(env, t, doc(env, t, "overloaded", source_ref: "o"))
    Script.script(env.script, [{:status, :overloaded}])
    Harness.drain_once(env)
    Harness.drain_once(env)
    assert snooze(env) == 5
    Harness.drain(env)
    assert %{state: :indexed, attempts: 2} = status(env, t, r2)
    # after resubmit/3 the numbers continue: attempt 2 overloaded snoozes 5 × 2^(2 − 1) = 10 s
    r3 = submit!(env, t, doc(env, t, "after resubmit", source_ref: "rs"))
    Script.script(env.script, [:timeout, {:status, :overloaded}])
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown} = status(env, t, r3)
    assert {:ok, _} = KI.resubmit(env.c, caller(t), key(r3))
    Harness.drain_once(env)
    assert snooze(env) == 10
    Harness.drain(env)
    assert %{state: :indexed, attempts: 3} = status(env, t, r3)
    id = ingest_id(env.p, "handbook", t, "doc-1", 1)

    assert [
             %{ref: ref1, batch: 0, number: 1, outcome: {:refused, :throttled}, usage: nil},
             %{ref: ref2, number: 2, outcome: {:refused, :overloaded}},
             %{ref: ref3, number: 3, outcome: :completed, usage: %{}}
           ] = attempts(env, t, r)

    assert [ref1, ref2, ref3] == ["#{id}/0/1", "#{id}/0/2", "#{id}/0/3"]
    assert length(Script.calls(env.script)) == 8
  end

  test "3 the backoff without retry_after is clamped: attempt 10 snoozes 2,560 s, 11 3,600 s",
       ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "clamped"))
    # max_attempts 3: attempts 1-3, 4-6 and 7-9 overloaded fail :embedding_exhausted, and each
    # resubmit/3 continues the numbers; 10 and 11 overloaded snooze, 12 completes
    Script.script(env.script, List.duplicate({:status, :overloaded}, 11))

    for last <- [3, 6, 9] do
      Harness.drain(env)
      assert %{state: :failed, reason: :embedding_exhausted, attempts: ^last} = status(env, t, r)
      assert {:ok, _} = KI.resubmit(env.c, caller(t), key(r))
    end

    Harness.drain_once(env)
    # attempt 10: 5 × 2^9 = 2,560 s, below the cap
    assert snooze(env) == 2_560
    Oban.drain_queue(env.oban, queue: env.queue, with_scheduled: true)
    # attempt 11: 5 × 2^10 = 5,120 s unclamped, clamped to 3,600 s
    assert snooze(env) == 3_600
    Harness.drain(env)
    assert %{state: :indexed, attempts: 12} = status(env, t, r)
  end

  defp snooze(env) do
    [[s]] =
      Harness.query!(
        TestRepo,
        ~s[SELECT round(extract(epoch FROM scheduled_at - attempted_at)) FROM "#{env.p}".oban_jobs WHERE state = 'scheduled']
      ).rows

    s |> Decimal.to_integer()
  end

  test "3 throttles on every attempt fail :embedding_exhausted at max_attempts 1 and 5", ctx do
    env = env(ctx)

    for max <- [1, 5] do
      {:ok, c} = Harness.config(env, max_attempts: max)
      Harness.register(env, c)
      t = tenant()
      r = doc(env, t, "exhausted #{max}")
      assert {:ok, _} = KI.submit(c, caller(t), r)
      Script.script(env.script, List.duplicate({:status, :throttled}, 5))
      before = length(Script.calls(env.script))
      Harness.drain(env)
      assert %{state: :failed, reason: :embedding_exhausted, attempts: ^max} = status(env, t, r)
      assert length(Script.calls(env.script)) - before == max
    end
  end

  test "3 credentials_unavailable starts a new attempt; authentication_failed fails", ctx do
    env = env(ctx)
    {:ok, gate} = Agent.start(fn -> :closed end)

    credentials = fn ->
      if Agent.get_and_update(gate, &{&1, :open}) == :closed, do: :error, else: {:ok, "sk-test-key"}
    end

    {:ok, c} =
      Harness.config(env, embedding: Harness.embedding(env.script, credentials: credentials))

    Harness.register(env, c)
    t = tenant()
    r = doc(env, t, "credentials")
    assert {:ok, _} = KI.submit(c, caller(t), r)
    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r)

    assert [%{outcome: {:refused, :credentials_unavailable}}, %{outcome: :completed}] =
             attempts(env, t, r)

    assert length(Script.calls(env.script)) == 1

    r2 = doc(env, t, "auth", source_ref: "auth")
    assert {:ok, _} = KI.submit(c, caller(t), r2)
    Script.script(env.script, [{:status, :authentication_failed}])
    Harness.drain(env)

    assert %{state: :failed, reason: {:embedding_refused, :authentication_failed}} =
             status(env, t, r2)
  end

  test "3 an unknown outcome and a provider that never answers fail :embedding_unknown", ctx do
    env = env(ctx, seam: %{wait_ms: 300})
    t = tenant()
    r = submit!(env, t, doc(env, t, "unknown"))
    Script.script(env.script, [:timeout])
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown, attempts: 1} = status(env, t, r)
    assert [%{outcome: :unknown}] = attempts(env, t, r)
    assert length(Script.calls(env.script)) == 1

    # no delivery within the (shortened) wait: the call ends with the job
    r2 = submit!(env, t, doc(env, t, "hang", source_ref: "hang"))
    Script.script(env.script, [:hang])
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown} = status(env, t, r2)
    assert [%{outcome: :unknown}] = attempts(env, t, r2)
    assert length(Script.calls(env.script)) == 2
    Enum.each(Script.pids(env.script), &assert_down/1)
  end

  # The call process ends within @down_ms: a bounded wait for its :DOWN (a
  # process that has already ended gives :noproc at once).
  @down_ms 5_000
  defp assert_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, @down_ms
  end

  test "3 resubmit after an unknown or an exhausted batch starts the next attempt", ctx do
    env = env(ctx)

    {:ok, c} =
      Harness.config(env, embedding: Harness.embedding(env.script, max_inputs: 1), max_attempts: 1)

    Harness.register(env, c)
    env = %{env | c: c}
    t = tenant()
    r = submit!(env, t, doc(env, t, blocks(2), chunking: [chunk_overlap: 0]))
    Script.script(env.script, [:ok, :timeout])
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown, batches: %{done: 1}} = status(env, t, r)
    assert {:ok, %{state: :embedding}} = KI.resubmit(env.c, caller(t), key(r))
    Script.script(env.script, [{:status, :throttled}])
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_exhausted} = status(env, t, r)
    assert {:ok, %{state: :embedding}} = KI.resubmit(env.c, caller(t), key(r))
    Harness.drain(env)
    assert %{state: :indexed, attempts: 4} = status(env, t, r)

    assert [
             %{batch: 0, number: 1, outcome: :completed},
             %{batch: 1, number: 1, outcome: :unknown},
             %{batch: 1, number: 2, outcome: {:refused, :throttled}},
             %{batch: 1, number: 3, outcome: :completed}
           ] = attempts(env, t, r)

    # batch 0 was called once: calls 2..4 are batch 1's
    assert [c0, c1, c1, c1] = Script.calls(env.script)
    assert c0 != c1
  end

  test "3 a crash after the intent confirmed and before the vectors persist", ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "lost"))
    once(env, :outcome, fn _ -> raise "injected" end)
    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r)

    assert [%{ref: ref1, outcome: :completed_lost}, %{ref: ref2, outcome: :completed}] =
             attempts(env, t, r)

    assert ref1 != ref2
    assert length(Script.calls(env.script)) == 2
    assert stored(env, t, "doc-1") == [1]

    # the same crash on the last attempt
    {:ok, c} = Harness.config(env, max_attempts: 1)
    Harness.register(env, c)
    r2 = doc(env, t, "lost last", source_ref: "last")
    assert {:ok, _} = KI.submit(c, caller(t), r2)
    once(env, :outcome, fn _ -> raise "injected" end)
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_exhausted} = status(env, t, r2)
    assert [%{outcome: :completed_lost}] = attempts(env, t, r2)
  end

  test "3 a crash after :pending and before admission records :not_dispatched", ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "pending"))
    once(env, :pending, fn _ -> raise "injected" end)
    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r)
    assert [%{ref: ref1, outcome: :not_dispatched}, %{outcome: :completed}] = attempts(env, t, r)
    assert length(Script.calls(env.script)) == 1
    # the recovery owner admitted no intent for the first reference
    key = Model.key([t, "test:account", "knowledge-ingest-test", "embed", ref1])
    assert {:ok, %{revision: 0}} = Store.read(env.intent.store, :head, [Model.stream(key)])
  end

  test "3 under a Memory Store emptied by a restart the same crash is :unknown", ctx do
    env = env(ctx, intent: Harness.memory_intent())
    t = tenant()
    r = submit!(env, t, doc(env, t, "memory"))
    Hooks.on(env.hooks, :pending, fn _ -> raise "injected" end)
    Harness.drain_once(env)
    Harness.drain_once(env)
    Hooks.off(env.hooks, :pending)
    {:ok, c} = Harness.config(env, intent: Harness.memory_intent())
    Harness.register(env, c)
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown} = status(env, t, r)
    assert [%{outcome: :unknown}] = attempts(env, t, r)
    assert Script.calls(env.script) == []
  end

  test "3 a send still running when the step's deadline kills the work is killed with it", ctx do
    # The step's deadline leaves room for the step's database work before the
    # provider call (issue #1380: a 500 ms deadline could expire first).
    deadline = 2_000
    env = env(ctx, seam: %{deadlines: %{embed: deadline}})
    t = tenant()
    r = submit!(env, t, doc(env, t, "deadline"))
    Script.script(env.script, [:hang])
    Harness.drain_once(env)
    Harness.drain_once(env)
    # the job returned after the kill; the call ends with it and the attempt is :pending
    assert Script.pids(env.script) != [],
           "no scripted call started within the embed step deadline of #{deadline} ms"

    assert [pid] = Script.pids(env.script)
    assert_down(pid)
    assert [%{outcome: :pending}] = attempts(env, t, r)
    assert [[_, "retryable", _, 1]] = jobs(env, "embed")
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown} = status(env, t, r)
    assert [%{outcome: :unknown}] = attempts(env, t, r)
    assert {:ok, _} = KI.resubmit(env.c, caller(t), key(r))
    Harness.drain(env)
    assert %{state: :indexed} = status(env, t, r)
    refute Script.overlap?(env.script)
  end

  test "3 bounded step stops its Task.Supervisor synchronously on deadline kill and leaves no leaked mailbox messages",
       ctx do
    env = env(ctx, seam: %{deadlines: %{embed: 200}})
    parent = self()

    # 1. bounded/3 owns its Task.Supervisor (linked to the runner, not the killed worker) so a
    # child task trapping exits for 150ms is already dead the instant __bounded__/3 returns
    # {:error, :deadline}, with no leaked messages.
    assert {:error, :deadline} =
             Elzoo.KnowledgeIngest.Steps.__bounded__(env.c, :embed, fn ->
               Elzoo.KnowledgeIngest.Steps.__supervised__(fn sup ->
                 {:links, links} = Process.info(sup, :links)
                 send(parent, {:step_sup, sup, parent in links})

                 {:ok, child} =
                   Task.Supervisor.start_child(sup, fn ->
                     Process.flag(:trap_exit, true)
                     send(parent, {:step_child, self()})

                     receive do
                       {:EXIT, _, _} -> Process.sleep(150)
                     end
                   end)

                 send(parent, {:child_started, child})
                 Process.sleep(:infinity)
               end)
             end)

    assert_received {:step_sup, sup, true}
    assert_received {:step_child, child}
    assert_received {:child_started, ^child}
    refute Process.alive?(sup)
    refute Process.alive?(child)
    assert Process.info(self(), :messages) == {:messages, []}

    # 2. A 0ms deadline racing a fast return leaves no leaked {ref, result} or {ref, :supervisor, _} message.
    zero_env = env(ctx, seam: %{deadlines: %{embed: 0}})

    for _ <- 1..200 do
      result =
        Elzoo.KnowledgeIngest.Steps.__bounded__(zero_env.c, :embed, fn ->
          Elzoo.KnowledgeIngest.Steps.__supervised__(fn sup ->
            send(parent, {:zero_sup, sup})
            :fast_done
          end)
        end)

      assert result in [{:ok, :fast_done}, {:error, :deadline}]

      receive do
        {:zero_sup, zero_sup} -> refute Process.alive?(zero_sup)
      after
        0 -> :ok
      end

      assert Process.info(self(), :messages) == {:messages, []}
    end

    # 3. On normal return from __supervised__/1, child tasks are already stopped synchronously
    # BEFORE subsequent code in __bounded__/3 (such as record/4) runs.
    long_env = env(ctx, seam: %{deadlines: %{embed: 2_000}})

    assert {:ok, :after_supervised} =
             Elzoo.KnowledgeIngest.Steps.__bounded__(long_env.c, :embed, fn ->
               worker = self()

               child =
                 Elzoo.KnowledgeIngest.Steps.__supervised__(fn sup ->
                   {:ok, task} =
                     Task.Supervisor.start_child(sup, fn ->
                       Process.flag(:trap_exit, true)
                       send(worker, {:sync_barrier_child, self()})

                       receive do
                         {:EXIT, _, _} -> Process.sleep(150)
                       end
                     end)

                   receive do
                     {:sync_barrier_child, ^task} -> :ok
                   end

                   task
                 end)

               assert not Process.alive?(child)
               :after_supervised
             end)

    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "3 a host embedding list with call_supervisor is refused, whatever its value", ctx do
    env = env(ctx)
    o = Harness.opts(env)
    {:ok, sup} = Task.Supervisor.start_link()

    for v <- [nil, :owner, sup, :a_name, {:global, :x}, {:via, Registry, {:r, :x}}, {:x, node()}] do
      opts = Keyword.put(o, :embedding, Harness.embedding(env.script, call_supervisor: v))
      assert KI.new(opts) == {:error, :invalid}, inspect(v)
    end
  end

  test "3 the dispatch's embedding Config names the step's task supervisor as call_supervisor",
       ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "call supervisor"))
    {:ok, sup} = Task.Supervisor.start_link()
    Hooks.on(env.hooks, :task_supervisor, fn _ -> {:override, sup} end)
    :erlang.trace_pattern({Elzoo.AiEmbedding, :configure, 1}, true, [:local])
    :erlang.trace(:all, true, [:call])

    try do
      Harness.drain(env)
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Elzoo.AiEmbedding, :configure, 1}, false, [:local])
    end

    assert %{state: :indexed} = status(env, t, r)
    # Every trace message of the run reaches this process before the marker.
    configured = traced_configure(:erlang.trace_delivered(:all), [])
    dispatched = Enum.filter(configured, &(&1[:tenant] == t))
    assert [opts] = dispatched
    assert Keyword.get_values(opts, :call_supervisor) == [sup]
  end

  defp traced_configure(marker, acc) do
    receive do
      {:trace, _, :call, {Elzoo.AiEmbedding, :configure, [opts]}} ->
        traced_configure(marker, [opts | acc])

      {:trace_delivered, :all, ^marker} ->
        Enum.reverse(acc)
    end
  end

  test "3 a stop of the named task supervisor returns only after the provider call has ended",
       ctx do
    env = env(ctx)

    {:ok, c} =
      Harness.config(env, embedding: Harness.embedding(env.script, receive_timeout_ms: 1_000))

    Harness.register(env, c)
    env = %{env | c: c}
    t = tenant()
    r = submit!(env, t, doc(env, t, "stop"))
    {:ok, sup} = Task.Supervisor.start_link()
    Process.unlink(sup)
    Hooks.on(env.hooks, :task_supervisor, fn _ -> {:override, sup} end)
    Script.script(env.script, [:hang])
    test = self()

    drainer =
      spawn(fn -> send(test, {:drained, Harness.drain_once(env) && Harness.drain_once(env)}) end)

    drainer_ref = Process.monitor(drainer)
    assert [call] = await_pids(env.script, 5_000)
    assert Process.alive?(call)

    spawn(fn ->
      :ok = Supervisor.stop(sup)
      send(test, {:stopped, Enum.filter(Script.pids(env.script), &Process.alive?/1)})
    end)

    assert_receive {:stopped, []}, 10_000
    assert_receive {:DOWN, ^drainer_ref, :process, ^drainer, _}, 30_000
    # The send was dispatched and no delivery came: the attempt is unknown.
    assert [%{outcome: :unknown}] = attempts(env, t, r)
  end

  test "3 settlement waits for the delivered send under the selected supervisor", ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "settle the delivered send"))
    Harness.drain_once(env)

    sup = start_supervised!(Task.Supervisor)
    test = self()
    barrier = make_ref()
    trace = :trace.session_create(:knowledge_ingest_settle, test, [])

    try do
      :trace.function(trace, {Steps, :settle, 3}, true, [:local])
      :trace.function(trace, {Steps, :stop, 1}, true, [:local])

      Hooks.on(env.hooks, :task_supervisor, fn _ ->
        :trace.process(trace, self(), true, [:call, :receive])
        {:override, sup}
      end)

      Hooks.on(env.hooks, :sink, fn %{sink: deliver} ->
        step = self()

        {:override,
         fn key, {:outcome, _, {:completed, _}} = outcome ->
           sender = self()

           # Trace only the monitor of this send. Its return gives the exact DOWN
           # ref that settlement must receive before stopping the owner.
           :trace.function(
             trace,
             {:erlang, :monitor, 2},
             [{[:process, sender], [], [{:return_trace}]}],
             [:local]
           )

           :ok = deliver.(key, outcome)
           send(test, {barrier, step, sender})

           receive do
             {^barrier, :release} -> :ok
           after
             5_000 -> :error
           end
         end}
      end)

      drainer = Task.async(fn -> Harness.drain_once(env) end)

      try do
        assert_receive {^barrier, step, sender}, 5_000
        assert_receive {:trace, ^step, :call, {Steps, :settle, [_, owner, _]}}, 5_000
        owner_ref = Process.monitor(owner)

        try do
          receive do
            {:trace, ^step, :return_from, {:erlang, :monitor, 2}, send_ref} ->
              assert sender in Task.Supervisor.children(sup)
              assert Process.alive?(sender)
              assert Process.alive?(owner)
              send(sender, {barrier, :release})

              receive do
                {:trace, ^step, :receive, {:DOWN, ^send_ref, :process, ^sender, :normal}} ->
                  :ok

                {:trace, ^step, :call, {Steps, :stop, [^owner]}} ->
                  flunk("dispatch stopped its owner before receiving the send's DOWN")
              after
                5_000 -> flunk("settlement did not receive the send's normal DOWN")
              end

            {:trace, ^step, :call, {Steps, :stop, [^owner]}} ->
              flunk("dispatch stopped its owner while the delivered send was held")
          after
            5_000 -> flunk("settlement did not monitor the delivered send")
          end

          assert_receive {:trace, ^step, :call, {Steps, :stop, [^owner]}}, 5_000
          assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}, 5_000
          assert %{success: 1} = Task.await(drainer, 5_000)
          assert [%{batch: 0, number: 1, outcome: :completed}] = attempts(env, t, r)
        after
          send(sender, {barrier, :release})
          Process.demonitor(owner_ref, [:flush])
        end
      after
        Task.shutdown(drainer, :brutal_kill)
      end
    after
      :trace.session_destroy(trace)
    end
  end

  defp await_pids(script, ms) do
    case Script.pids(script) do
      [] when ms > 0 ->
        Process.sleep(10)
        await_pids(script, ms - 10)

      pids ->
        pids
    end
  end

  test "3 a dispatch reply of {:error, :task_start} after the dispatched barrier is :unknown",
       ctx do
    env = env(ctx)
    t = tenant()
    r = submit!(env, t, doc(env, t, "task start"))
    dead = spawn(fn -> :ok end)
    Hooks.on(env.hooks, :task_supervisor, fn _ -> {:override, dead} end)
    Harness.drain(env)
    assert %{state: :failed, reason: :embedding_unknown} = status(env, t, r)
    assert [%{outcome: :unknown}] = attempts(env, t, r)
    assert Script.calls(env.script) == []
  end

  test "3 two runs holding one attempt's completed outcome record one and enqueue one job", ctx do
    for {batches, next} <- [{2, "embed/1"}, {1, "index"}] do
      env = env(ctx)
      {:ok, c} = Harness.config(env, embedding: Harness.embedding(env.script, max_inputs: 1))
      Harness.register(env, c)
      env = %{env | c: c}
      t = tenant()
      r = submit!(env, t, doc(env, t, xs(batches), chunking: [chunk_overlap: 0]))
      Harness.drain_once(env)
      me = self()
      {:ok, held} = Agent.start(fn -> nil end)

      Hooks.on(env.hooks, :outcome, fn %{number: 1, outcome: o} ->
        if match?({:completed, _}, o), do: Agent.update(held, fn _ -> o end)
        send(me, {:arrived, self()})
        receive(do: (:release -> {:override, Agent.get(held, & &1)}))
      end)

      job = Harness.job!(env, jobs(env, "embed") |> hd() |> hd())
      a = Task.async(fn -> Worker.perform(job) end)
      assert_receive {:arrived, pa}, 10_000
      b = Task.async(fn -> Worker.perform(job) end)
      assert_receive {:arrived, pb}, 10_000
      send(pa, :release)
      send(pb, :release)
      assert [:ok, :ok] = Task.await_many([a, b], 15_000)
      assert [%{number: 1, outcome: :completed}] = attempts(env, t, r)
      assert length(jobs(env, next)) == 1
      assert %{batches: %{done: 1}} = status(env, t, r)
    end
  end

  test "3 a stale embed job erroring on its last attempt writes nothing", ctx do
    env = env(ctx)
    {:ok, c} = Harness.config(env, embedding: Harness.embedding(env.script, max_inputs: 1))
    Harness.register(env, c)
    env = %{env | c: c}
    t = tenant()
    r = submit!(env, t, doc(env, t, xs(2), chunking: [chunk_overlap: 0]))
    Harness.drain_once(env)
    Harness.drain_once(env)
    assert %{state: :embedding, batches: %{done: 1}, attempts: 1} = status(env, t, r)
    batch0 = Harness.job!(env, jobs(env, "embed") |> hd() |> hd())

    Hooks.on(env.hooks, :start, fn
      %{step: :embed, batch: 0} -> raise "injected"
      _ -> :ok
    end)

    assert {:cancel, :raised} = Worker.perform(%{batch0 | attempt: 3, max_attempts: 3})
    assert %{state: :embedding, reason: nil, batches: %{done: 1}, attempts: 1} = status(env, t, r)
    Hooks.off(env.hooks, :start)
    Harness.drain_once(env)
    assert %{state: :indexing} = status(env, t, r)

    Hooks.on(env.hooks, :start, fn
      %{step: :embed, batch: 0} -> raise "injected"
      _ -> :ok
    end)

    assert {:cancel, :raised} = Worker.perform(%{batch0 | attempt: 3, max_attempts: 3})
    assert %{state: :indexing, reason: nil, attempts: 2} = status(env, t, r)
    assert length(Script.calls(env.script)) == 2
  end

  test "3 attempts/3 lists every attempt with its outcome and usage, in pages", ctx do
    env = env(ctx)
    {:ok, c} = Harness.config(env, embedding: Harness.embedding(env.script, max_inputs: 1))
    Harness.register(env, c)
    env = %{env | c: c}
    t = tenant()
    r = submit!(env, t, doc(env, t, xs(2), chunking: [chunk_overlap: 0]))
    Script.script(env.script, [{:status, :throttled}])
    Harness.drain(env)
    all = attempts(env, t, r)
    assert [{0, 1}, {0, 2}, {1, 1}] == Enum.map(all, &{&1.batch, &1.number})
    assert [nil, u1, u2] = Enum.map(all, & &1.usage)
    assert {:ok, ^u1} = Elzoo.AiModel.Usage.validate(u1)
    assert {:ok, ^u2} = Elzoo.AiModel.Usage.validate(u2)

    page = fn cursor ->
      KI.attempts(env.c, caller(t), Map.merge(key(r), %{after: cursor, limit: 1}))
    end

    assert {:ok, %{entries: [e1], next: n1}} = page.(nil)
    assert {:ok, %{entries: [e2], next: n2}} = page.(n1)
    assert {:ok, %{entries: [e3], next: nil}} = page.(n2)
    assert [e1, e2, e3] == all

    assert {:ok, %{entries: two, next: n}} =
             KI.attempts(env.c, caller(t), Map.merge(key(r), %{after: nil, limit: 2}))

    assert two == Enum.take(all, 2) and n != nil

    assert {:ok, %{entries: [^e3], next: nil}} =
             KI.attempts(env.c, caller(t), Map.merge(key(r), %{after: n, limit: 256}))

    assert {:error, :not_found} =
             KI.attempts(env.c, caller(t), %{source_ref: "none", version: 1, after: nil, limit: 1})
  end

  defmodule TempStoppedKIRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  defmodule FaultKIRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    defoverridable in_transaction?: 0

    def in_transaction? do
      if :persistent_term.get({__MODULE__, :raise}, false),
        do: raise(ArgumentError, "fault repo"),
        else: super()
    end
  end

  test "R13-9.1: stopped Ecto.Repo returns {:error, :unavailable} while unrelated Repo errors still raise",
       ctx do
    env = env(ctx)
    t = tenant()
    url = System.fetch_env!("ELZOO_TEST_DATABASE_URL")
    oban_stopped = :"Elzoo.KI.StoppedOban#{System.unique_integer([:positive])}"
    oban_fault = :"Elzoo.KI.FaultOban#{System.unique_integer([:positive])}"

    start_supervised!({TempStoppedKIRepo, url: url, pool_size: 1, log: false},
      id: TempStoppedKIRepo
    )

    start_supervised!(
      {Oban,
       name: oban_stopped,
       repo: TempStoppedKIRepo,
       prefix: env.c.prefix,
       testing: :manual,
       queues: false},
      id: oban_stopped
    )

    # Stop the Repo while Oban stays up.
    :ok = stop_supervised!(TempStoppedKIRepo)

    stopped_c = %{
      env.c
      | repo: TempStoppedKIRepo,
        oban: oban_stopped,
        search: %{env.c.search | repo: TempStoppedKIRepo}
    }

    req_key = %{source_ref: "doc-1", version: 1}
    assert {:error, :unavailable} = KI.status(stopped_c, caller(t), req_key)

    assert {:error, :unavailable} =
             KI.attempts(stopped_c, caller(t), Map.merge(req_key, %{after: nil, limit: 1}))

    assert {:error, :unavailable} = KI.cancel(stopped_c, caller(t), req_key)
    assert {:error, :unavailable} = KI.resubmit(stopped_c, caller(t), req_key)
    assert {:error, :unavailable} = KI.submit(stopped_c, caller(t), doc(env, t, "stopped"))

    start_supervised!({FaultKIRepo, url: url, pool_size: 1, log: false}, id: FaultKIRepo)
    on_exit(fn -> :persistent_term.erase({FaultKIRepo, :raise}) end)

    start_supervised!(
      {Oban,
       name: oban_fault, repo: FaultKIRepo, prefix: env.c.prefix, testing: :manual, queues: false},
      id: oban_fault
    )

    :persistent_term.put({FaultKIRepo, :raise}, true)

    fault_c = %{
      env.c
      | repo: FaultKIRepo,
        oban: oban_fault,
        search: %{env.c.search | repo: FaultKIRepo}
    }

    assert_raise ArgumentError, "fault repo", fn ->
      KI.status(fault_c, caller(t), req_key)
    end

    # Stopping Oban while FaultRepo still raises ensures repo_in_transaction?/1 runs before check_oban/2.
    :ok = stop_supervised!(oban_fault)

    assert_raise ArgumentError, "fault repo", fn ->
      KI.status(fault_c, caller(t), req_key)
    end
  end

  test "#1764: stopped Oban (alone or with Repo) returns {:error, :unavailable}, while in_transaction? still runs first",
       ctx do
    env = env(ctx)
    t = tenant()
    url = System.fetch_env!("ELZOO_TEST_DATABASE_URL")
    oban_rest = :"Elzoo.KI.RestOban#{System.unique_integer([:positive])}"
    req_key = %{source_ref: "doc-1", version: 1}
    page_req = Map.merge(req_key, %{after: nil, limit: 1})

    start_supervised!({TempStoppedKIRepo, url: url, pool_size: 1, log: false},
      id: TempStoppedKIRepo
    )

    start_supervised!(
      {Oban,
       name: oban_rest,
       repo: TempStoppedKIRepo,
       prefix: env.c.prefix,
       testing: :manual,
       queues: false},
      id: oban_rest
    )

    {:ok, search} =
      Elzoo.SearchData.new(TempStoppedKIRepo, env.search.declaration, prefix: env.p)

    {:ok, rest_c} =
      Harness.config(env,
        repo: TempStoppedKIRepo,
        oban: oban_rest,
        search: search
      )

    # 1. Stop Oban while Repo stays up: repo_in_transaction?/1 still reports :in_transaction inside a tx.
    :ok = stop_supervised!(oban_rest)

    assert {:ok, :checked} =
             TempStoppedKIRepo.transaction(fn ->
               assert {:error, :in_transaction} = KI.status(rest_c, caller(t), req_key)
               :checked
             end)

    for call <- [
          fn -> KI.status(rest_c, caller(t), req_key) end,
          fn -> KI.attempts(rest_c, caller(t), page_req) end,
          fn -> KI.cancel(rest_c, caller(t), req_key) end,
          fn -> KI.resubmit(rest_c, caller(t), req_key) end,
          fn -> KI.submit(rest_c, caller(t), doc(env, t, "stopped-oban")) end,
          fn -> KI.verify(rest_c) end
        ] do
      assert {:error, :unavailable} = call.()
    end

    # 2. Stop Repo as well (:rest_for_one supervision shutdown): all calls return {:error, :unavailable}.
    :ok = stop_supervised!(TempStoppedKIRepo)

    for call <- [
          fn -> KI.status(rest_c, caller(t), req_key) end,
          fn -> KI.attempts(rest_c, caller(t), page_req) end,
          fn -> KI.cancel(rest_c, caller(t), req_key) end,
          fn -> KI.resubmit(rest_c, caller(t), req_key) end,
          fn -> KI.submit(rest_c, caller(t), doc(env, t, "stopped-both")) end,
          fn -> KI.verify(rest_c) end
        ] do
      assert {:error, :unavailable} = call.()
    end
  end

  defmodule PgTempKIRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  test "#1764: pg_temp array domain shadowing does not break stage! or apply_outcome", ctx do
    env = env(ctx)
    t = tenant()

    Harness.start!(PgTempKIRepo, pool_size: 1)

    Harness.query!(PgTempKIRepo, "CREATE DOMAIN pg_temp.int4 AS pg_catalog.int4 CHECK (false)")
    Harness.query!(PgTempKIRepo, "CREATE DOMAIN pg_temp.int8 AS pg_catalog.int8 CHECK (false)")
    Harness.query!(PgTempKIRepo, "CREATE DOMAIN pg_temp.bytea AS pg_catalog.bytea CHECK (false)")

    # Live control: unqualified array casts hit pg_temp domains on default search_path.
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Ecto.Adapters.SQL.query(PgTempKIRepo, "SELECT * FROM unnest($1::int4[])", [[1]],
               log: false
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Ecto.Adapters.SQL.query(PgTempKIRepo, "SELECT * FROM unnest($1::int8[])", [[1]],
               log: false
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Ecto.Adapters.SQL.query(
               PgTempKIRepo,
               "SELECT * FROM unnest($1::bytea[])",
               [[<<1>>]],
               log: false
             )

    pg_oban = :"ki_pg_temp_oban_#{env.p}"
    pg_oban_pid = Harness.oban!(pg_oban, env.p, repo: PgTempKIRepo)
    on_exit(fn -> Harness.stop_oban(pg_oban_pid) end)

    {:ok, search} = Elzoo.SearchData.new(PgTempKIRepo, env.search.declaration, prefix: env.p)

    {:ok, c} =
      Harness.config(env,
        repo: PgTempKIRepo,
        oban: pg_oban,
        search: search
      )

    :ok = Elzoo.Jobs.register(env.queue, KI.runner(c))
    r = doc(env, t, xs(2), chunking: [chunk_overlap: 0])
    assert {:ok, %{state: :requested}} = KI.submit(c, caller(t), r)
    Oban.drain_queue(pg_oban, queue: env.queue, with_scheduled: true, with_recursion: true)

    assert {:ok, %{state: :indexed, batches: %{done: 1, total: 1}}} =
             KI.status(c, caller(t), key(r))
  end
end
