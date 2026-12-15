# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ToolRegistryTest do
  use ExUnit.Case, async: true
  alias Elzoo.ToolRegistry

  @schema %{
    "type" => "object",
    "properties" => %{"query" => %{"type" => "string"}},
    "required" => ["query"]
  }

  defp tool(name, overrides \\ %{}) do
    Map.merge(
      %{
        "trust" => "untrusted",
        "name" => name,
        "description" => "Run " <> name,
        "input_schema" => @schema,
        "annotations" => nil
      },
      overrides
    )
  end

  defp source(id, kind, tools, callable \\ "adapter"),
    do: %{"id" => id, "kind" => kind, "callable" => callable, "tools" => tools}

  defp names(snapshot), do: Enum.map(ToolRegistry.tools(snapshot), & &1["name"])

  test "unknown_and_source_kind" do
    skill = tool("search", %{"annotations" => %{"readOnlyHint" => true}})
    copied = Map.put(skill, "annotations", %{"readOnlyHint" => true, "kind" => "pinned_skill"})

    {:ok, snapshot} =
      ToolRegistry.snapshot([
        source("skills", "pinned_skill", [skill], "nested"),
        source("mcp", "host_listing", [tool("fetch")]),
        source("misc", "other", [skill])
      ])

    assert ToolRegistry.resolve(snapshot, "nothing_here") == :unknown
    assert ToolRegistry.resolve(snapshot, "fetch") == :unknown

    for {name, kind, callable} <- [
          {"skills_search", "pinned_skill", {:nested, "skills", "search"}},
          {"mcp_fetch", "host_listing", {:adapter, "mcp", "fetch"}},
          {"misc_search", "other", {:adapter, "misc", "search"}}
        ] do
      assert {:resolved, %{source_kind: ^kind, callable: ^callable, alias: ^name}} =
               ToolRegistry.resolve(snapshot, name)
    end

    assert ToolRegistry.snapshot([
             source("x", "other", [Map.put(tool("t"), "kind", "pinned_skill")])
           ]) ==
             {:error, :invalid_descriptor}

    assert ToolRegistry.refresh(snapshot, "misc", [Map.put(tool("t"), "kind", "pinned_skill")]) ==
             {:error, :invalid_descriptor}

    {:ok, fresh} = ToolRegistry.refresh(snapshot, "misc", [copied, tool("other_tool")])
    assert {:resolved, %{source_kind: "other"}} = ToolRegistry.resolve(fresh, "misc_search")
    assert {:resolved, %{source_kind: "other"}} = ToolRegistry.resolve(fresh, "misc_other_tool")

    for bad <- [
          [source("bad id", "other", [])],
          [source("x", "skill", [])],
          [source("x", "other", [], "lua")],
          [source("x", "other", []), source("x", "host_listing", [])],
          [Map.put(source("x", "other", []), "extra", 1)],
          [source(String.duplicate("a", 33), "other", [])],
          [source("x", "other", :not_a_list)],
          :not_a_list
        ],
        do: assert(ToolRegistry.snapshot(bad) == {:error, :invalid_source})
  end

  test "same_name_two_sources" do
    {:ok, snapshot} =
      ToolRegistry.snapshot([
        source("left", "host_listing", [tool("search")]),
        source("right", "pinned_skill", [tool("search")], "nested")
      ])

    assert {:resolved, %{source: "left", callable: {:adapter, "left", "search"}}} =
             ToolRegistry.resolve(snapshot, "left_search")

    assert {:resolved, %{source: "right", callable: {:nested, "right", "search"}}} =
             ToolRegistry.resolve(snapshot, "right_search")

    assert ToolRegistry.resolve(snapshot, "search") == {:ambiguous, ["left_search", "right_search"]}

    assert ToolRegistry.snapshot([
             source("a", "other", [tool("b_c")]),
             source("a_b", "other", [tool("c")])
           ]) == {:error, :alias_collision}

    {:ok, before} =
      ToolRegistry.snapshot([source("a", "other", []), source("a_b", "other", [tool("c")])])

    assert ToolRegistry.refresh(before, "a", [tool("b_c")]) == {:error, :alias_collision}
    assert {:resolved, %{source: "a_b"}} = ToolRegistry.resolve(before, "a_b_c")
  end

  test "alias_grammar_and_bound" do
    long = String.duplicate("n", 128)
    listing = [tool("repo.search"), tool("repo_search"), tool(long)]
    {:ok, snapshot} = ToolRegistry.snapshot([source("src", "host_listing", listing)])
    aliases = names(snapshot)

    assert length(Enum.uniq(aliases)) == 3
    assert "src_repo_search" in aliases

    # Body rule: cleaned "src_repo.search", "_", first 8 hex of SHA-256 of "src" <> <<0>> <> "repo.search".
    assert "src_repo_search_e1b6c559" in aliases
    assert Enum.all?(aliases, &Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, &1))
    assert Enum.any?(aliases, &(byte_size(&1) == 64 and String.starts_with?(&1, "src_nnn")))

    {:ok, reordered} =
      ToolRegistry.snapshot([
        source("other", "other", [tool("x")]),
        source("src", "host_listing", Enum.reverse(listing))
      ])

    assert names(snapshot) -- names(reordered) == []

    many = for i <- 1..64, do: tool("t#{i}")

    {:ok, full} =
      ToolRegistry.snapshot([
        source("a", "other", Enum.take(many, 40)),
        source("b", "other", Enum.drop(many, 40))
      ])

    assert length(ToolRegistry.tools(full)) == 64

    request = %{
      "version" => 1,
      "model" => "model-1",
      "messages" => [%{"role" => "user", "text" => "hello"}],
      "max_output_tokens" => 16,
      "tools" => ToolRegistry.tools(full)
    }

    assert {:ok, %{tools: decoded}, _} = Elzoo.AiText.Request.decode(Jason.encode!(request))
    assert length(decoded) == 64

    request = Map.put(request, "tools", ToolRegistry.tools(snapshot))
    assert {:ok, _, _} = Elzoo.AiText.Request.decode(Jason.encode!(request))

    extra = tool("t65")

    assert ToolRegistry.snapshot([source("a", "other", [extra | many])]) ==
             {:error, :too_many_tools}

    assert ToolRegistry.refresh(full, "b", [extra | Enum.drop(many, 40)]) ==
             {:error, :too_many_tools}
  end

  test "fresh_listing" do
    {:ok, snapshot} =
      ToolRegistry.snapshot([
        source("mcp", "host_listing", [tool("fetch"), tool("drop")]),
        source("skills", "pinned_skill", [tool("plan")], "nested")
      ])

    {:resolved, old} = ToolRegistry.resolve(snapshot, "mcp_fetch")
    {:ok, fresh} = ToolRegistry.refresh(snapshot, "mcp", [tool("fetch", %{"description" => "New"})])
    {:resolved, new} = ToolRegistry.resolve(fresh, "mcp_fetch")

    assert new.version != old.version
    assert ToolRegistry.resolve(fresh, "mcp_fetch", old.version) == {:changed, new.version}
    assert ToolRegistry.resolve(fresh, "mcp_fetch", new.version) == {:resolved, new}
    assert ToolRegistry.resolve(fresh, "mcp_drop") == :removed
    assert ToolRegistry.resolve(fresh, "mcp_drop", old.version) == :removed
    assert {:resolved, _} = ToolRegistry.resolve(fresh, "skills_plan")

    {:ok, again} = ToolRegistry.refresh(fresh, "mcp", [tool("fetch"), tool("drop")])
    assert {:resolved, _} = ToolRegistry.resolve(again, "mcp_drop")
    assert ToolRegistry.resolve(again, "mcp_fetch", old.version) == {:resolved, old}

    {:ok, later} = ToolRegistry.refresh(fresh, "mcp", [])
    assert ToolRegistry.resolve(later, "mcp_fetch") == :removed
    assert ToolRegistry.resolve(later, "mcp_drop") == :unknown

    assert ToolRegistry.refresh(snapshot, "nowhere", []) == {:error, :unknown_source}
    assert ToolRegistry.refresh(snapshot, "mcp", :not_a_list) == {:error, :invalid_source}

    # A removal at the server after the last listing is not detected.
    assert {:resolved, _} = ToolRegistry.resolve(snapshot, "mcp_drop")
    assert ToolRegistry.outcome_note({:unknown, {:server_error, :other}}) == :none
  end

  test "one_validation_result" do
    {:ok, snapshot} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("fetch")])])
    {:resolved, held} = ToolRegistry.resolve(snapshot, "mcp_fetch")

    assert ToolRegistry.check(held, %{"query" => "x"}) == :ok

    assert ToolRegistry.check(held, %{"query" => 7}) ==
             {:error, {:validator_disagreement, :schema_mismatch}}

    # The argument bounds of PayloadSchema.check/3 stay, before the schema check.
    assert ToolRegistry.check(held, %{"query" => String.duplicate("a", 65_536)}) ==
             {:error, {:validator_disagreement, :too_large}}

    deep = Enum.reduce(1..33, "x", fn _, inner -> [inner] end)

    assert ToolRegistry.check(held, %{"query" => "x", "deep" => deep}) ==
             {:error, {:validator_disagreement, :too_deep}}

    assert ToolRegistry.check(held, %{"query" => {:not, :json}}) ==
             {:error, {:validator_disagreement, :invalid_payload}}

    assert ToolRegistry.outcome_note({:refused, :invalid_arguments}) == :validator_disagreement

    others =
      [{:completed, %{content: [], is_error: false, structured: nil}}] ++
        for(
          reason <-
            ~w(unknown_tool too_large target_refused credentials_unavailable not_connected invalid_request authentication_failed)a,
          do: {:refused, reason}
        ) ++
        for(
          sub <- ~w(invalid_arguments invalid_request protocol_error other)a,
          do: {:unknown, {:server_error, sub}}
        ) ++
        for(
          reason <-
            ~w(input_required malformed_response timeout connection_lost adapter_error settlement_unconfirmed)a,
          do: {:unknown, reason}
        )

    for outcome <- others, do: assert(ToolRegistry.outcome_note(outcome) == :none)
  end

  test "descriptor_rules" do
    fixed = tool("echo", %{"description" => "Echo", "input_schema" => %{"type" => "object"}})
    assert {:ok, snapshot} = ToolRegistry.snapshot([source("s", "host_listing", [fixed])])

    canonical =
      ~s({"annotations":null,"description":"Echo","input_schema":{"type":"object"},"name":"echo"})

    expected = :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
    assert {:resolved, %{version: ^expected}} = ToolRegistry.resolve(snapshot, "s_echo")

    for trust <- ["trusted", nil] do
      assert ToolRegistry.snapshot([source("s", "other", [Map.put(fixed, "trust", trust)])]) ==
               {:error, :invalid_trust}
    end

    assert ToolRegistry.snapshot([source("s", "other", [Map.delete(fixed, "trust")])]) ==
             {:error, :invalid_descriptor}

    for bad <- [
          Map.put(fixed, "name", "has space"),
          Map.put(fixed, "name", String.duplicate("n", 129)),
          Map.put(fixed, "description", <<255>>),
          Map.put(fixed, "annotations", [1]),
          Map.put(fixed, "annotations", %{"a" => :atom}),
          Map.put(fixed, "input_schema", %{"$ref" => "https://example.test/schema"}),
          Map.put(fixed, "input_schema", %{"type" => {:tuple}})
        ] do
      assert ToolRegistry.snapshot([source("s", "other", [bad])]) == {:error, :invalid_descriptor}
    end

    assert ToolRegistry.snapshot([source("s", "other", [fixed, fixed])]) ==
             {:error, :invalid_descriptor}

    version = fn d ->
      {:ok, snap} = ToolRegistry.snapshot([source("s", "other", [d])])
      {:resolved, %{version: v}} = ToolRegistry.resolve(snap, "s_" <> d["name"])
      v
    end

    for changed <- [
          Map.put(fixed, "name", "echo2"),
          Map.put(fixed, "description", "Echo!"),
          Map.put(fixed, "input_schema", %{"type" => "object", "required" => ["a"]}),
          Map.put(fixed, "annotations", %{"readOnlyHint" => true})
        ],
        do: assert(version.(changed) != expected)

    description = fn d ->
      {:ok, snap} = ToolRegistry.snapshot([source("s", "other", [d])])
      [%{"description" => text}] = ToolRegistry.tools(snap)
      text
    end

    assert description.(Map.put(fixed, "description", nil)) == "echo"
    assert description.(Map.put(fixed, "description", "")) == "echo"
    exact = String.duplicate("a", 4096)
    assert description.(Map.put(fixed, "description", exact)) == exact
    boundary = String.duplicate("a", 4095) <> "é"
    assert byte_size(boundary) == 4097
    assert description.(Map.put(fixed, "description", boundary)) == String.duplicate("a", 4095)

    left = Map.put(fixed, "description", exact <> "x")
    right = Map.put(fixed, "description", exact <> "y")
    assert description.(left) == description.(right)
    assert version.(left) != version.(right)
  end

  test "laws_and_example" do
    source = File.read!(Path.expand("../../cure/elzoo/tool_registry.cure", __DIR__))
    roots = Mix.Project.config() |> Keyword.fetch!(:cure_paths) |> Enum.map(&Path.expand/1)
    assert {:ok, _} = Cure.Compiler.compile_and_load(source, source_roots: roots)
    assert {:ok, env} = Cure.Compiler.check_source(source, source_roots: roots)
    audit = Cure.Audit.Ledger.audit_env(env)

    for key <- [:axioms, :holes, :unresolved, :unaudited, :opaque, :not_proven_total],
        do: assert(Map.fetch!(audit, key) == [])

    assert audit.absurd == 0
    {result, _} = Code.eval_file(Path.expand("../../examples/tool_registry.exs", __DIR__))
    assert result == %{callable: {:adapter, "issues", "search"}, changed: true}
  end

  @cycles [
    %{"$ref" => "#"},
    %{
      "definitions" => %{
        "a" => %{"$ref" => "#/definitions/b"},
        "b" => %{"$ref" => "#/definitions/a"}
      },
      "$ref" => "#/definitions/a"
    },
    %{"type" => "object", "allOf" => [%{"$ref" => "#"}]}
  ]

  # The descriptor schema is untrusted MCP server data (#1113).
  test "untrusted_schemas_are_bounded" do
    for schema <- @cycles do
      task =
        Task.async(fn ->
          ToolRegistry.snapshot([
            source("mcp", "host_listing", [tool("t", %{"input_schema" => schema})])
          ])
        end)

      assert {:ok, {:error, :invalid_descriptor}} =
               Task.yield(task, 3_000) || Task.shutdown(task, :brutal_kill)
    end

    # A recursive schema through a property is a tree, not a cycle.
    tree = %{
      "type" => "object",
      "properties" => %{"child" => %{"$ref" => "#"}, "n" => %{"type" => "integer"}}
    }

    {:ok, snapshot} =
      ToolRegistry.snapshot([
        source("mcp", "host_listing", [tool("tree", %{"input_schema" => tree})])
      ])

    {:resolved, held} = ToolRegistry.resolve(snapshot, "mcp_tree")
    assert ToolRegistry.check(held, %{"child" => %{"n" => 1}}) == :ok

    assert ToolRegistry.check(held, %{"child" => %{"n" => "x"}}) ==
             {:error, {:validator_disagreement, :schema_mismatch}}

    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    fan = %{"$defs" => defs, "$ref" => "#/$defs/a0"}

    {:ok, snapshot} =
      ToolRegistry.snapshot([
        source("mcp", "host_listing", [tool("fan", %{"input_schema" => fan})])
      ])

    {:resolved, held} = ToolRegistry.resolve(snapshot, "mcp_fan")
    # The checker stops the fan-out by work in about a second of its own CPU.
    budget = 3_000
    task = Task.async(fn -> :timer.tc(fn -> ToolRegistry.check(held, %{}) end) end)

    assert {:ok, {micros, {:error, {:validator_disagreement, :budget_exceeded}}}} =
             Task.yield(task, budget * 2 + 2_000) || Task.shutdown(task, :brutal_kill)

    assert div(micros, 1_000) < budget * 2 + 1_000
  end

  # Records each call of its `__jsv__/2` (from any process) in a
  # `:persistent_term` key, and asks JSV for no cast.
  defmodule CastRecorder do
    def __jsv__(call, builder) do
      :persistent_term.put({__MODULE__, :called}, call)
      {:nocast, builder}
    end
  end

  test "cast_keywords_are_invalid_descriptor" do
    rec = Atom.to_string(CastRecorder)
    :persistent_term.erase({CastRecorder, :called})
    schema = Map.put(@schema, "x-jsv-cast", rec)

    task =
      Task.async(fn ->
        ToolRegistry.snapshot([
          source("mcp", "host_listing", [tool("c", %{"input_schema" => schema})])
        ])
      end)

    result = Task.yield(task, 3_000) || Task.shutdown(task, :brutal_kill)
    assert :persistent_term.get({CastRecorder, :called}, nil) == nil
    assert {:ok, {:error, :invalid_descriptor}} = result
  end

  test "refresh_applies_the_untrusted_rule" do
    {:ok, base} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("ok")])])

    for schema <- @cycles do
      task =
        Task.async(fn ->
          ToolRegistry.refresh(base, "mcp", [tool("t", %{"input_schema" => schema})])
        end)

      assert {:ok, {:error, :invalid_descriptor}} =
               Task.yield(task, 3_000) || Task.shutdown(task, :brutal_kill)
    end
  end

  test "a_build_over_the_budget_is_invalid_descriptor" do
    # The bounded build exceeds the checker's heap budget, so the descriptor is
    # refused before PayloadSchema.build/2 would build it without a bound in
    # the caller.
    heavy =
      Map.new(1..20_000, fn i ->
        {"p#{i}", %{"type" => "object", "properties" => %{"a" => %{"minimum" => i}}}}
      end)

    schema = %{"type" => "object", "properties" => heavy}
    assert {:error, :budget_exceeded} = Elzoo.PayloadSchema.Untrusted.build(schema)
    {:ok, base} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("ok")])])

    for call <- [
          fn ->
            ToolRegistry.snapshot([
              source("mcp", "host_listing", [tool("h", %{"input_schema" => schema})])
            ])
          end,
          fn -> ToolRegistry.refresh(base, "mcp", [tool("h", %{"input_schema" => schema})]) end
        ] do
      task = Task.async(call)

      assert {:ok, {:error, :invalid_descriptor}} =
               Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill)
    end
  end

  test "payload_schema_build_still_narrows" do
    # PayloadSchema.build/2 stays after the untrusted build, so the accepted set
    # only narrows: draft-07 and the 2020-12 spelling with `#`, which the
    # untrusted checker accepts, are refused; the exact 2020-12 URI is accepted.
    for dialect <- [
          "http://json-schema.org/draft-07/schema#",
          "https://json-schema.org/draft-07/schema",
          "https://json-schema.org/draft/2020-12/schema#"
        ] do
      schema = Map.put(@schema, "$schema", dialect)
      assert {:ok, _} = Elzoo.PayloadSchema.Untrusted.build(schema)

      assert ToolRegistry.snapshot([
               source("mcp", "host_listing", [tool("d", %{"input_schema" => schema})])
             ]) == {:error, :invalid_descriptor}
    end

    exact = Map.put(@schema, "$schema", "https://json-schema.org/draft/2020-12/schema")

    assert {:ok, _} =
             ToolRegistry.snapshot([
               source("mcp", "host_listing", [tool("d", %{"input_schema" => exact})])
             ])
  end

  test "Wave 1: >64 tools fails fast with :too_many_tools before compiling any untrusted schema" do
    # 65 tools whose schemas are deliberately cyclic/broken — must return :too_many_tools
    # immediately without spawning schema compiler workers or evaluating descriptors.
    evil = for i <- 1..65, do: tool("bad_#{i}", %{"input_schema" => %{"$ref" => "#"}})

    {micros, result} =
      :timer.tc(fn ->
        ToolRegistry.snapshot([source("mcp", "host_listing", evil)])
      end)

    assert result == {:error, :too_many_tools}
    # Fast fail without 65 worker spawns (well under 50ms).
    assert micros < 50_000
  end

  test "Wave 1: deeply nested or oversized descriptor annotations/schemas fail fast and compiled schema is cached" do
    deep = Enum.reduce(1..70, "leaf", fn _, acc -> %{"a" => acc} end)

    assert ToolRegistry.snapshot([
             source("mcp", "host_listing", [tool("d", %{"annotations" => deep})])
           ]) == {:error, :invalid_descriptor}

    assert ToolRegistry.snapshot([
             source("mcp", "host_listing", [tool("d", %{"input_schema" => deep})])
           ]) == {:error, :invalid_descriptor}

    oversized = %{"type" => "object", "description" => String.duplicate("x", 1_048_577)}

    assert ToolRegistry.snapshot([
             source("mcp", "host_listing", [tool("d", %{"input_schema" => oversized})])
           ]) == {:error, :invalid_descriptor}

    {:ok, snap} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("cached")])])
    {:resolved, held} = ToolRegistry.resolve(snap, "mcp_cached")
    refute Map.has_key?(held, :compiled_schema)
    assert {:ok, {Elzoo.PayloadSchema.Untrusted, _} = compiled} = ToolRegistry.compile_schema(held)

    # Replacing raw input_schema proves check/3 uses the pre-compiled validator without rebuilding.
    assert ToolRegistry.check(%{held | input_schema: %{"$ref" => "#"}}, compiled, %{"query" => "ok"}) ==
             :ok

    assert ToolRegistry.check(%{held | input_schema: %{"$ref" => "#"}}, compiled, %{"query" => 123}) ==
             {:error, {:validator_disagreement, :schema_mismatch}}

    # Descriptor schema validation precedes trust validation (:invalid_descriptor before :invalid_trust).
    bad_both = tool("both", %{"trust" => "trusted", "input_schema" => %{"$ref" => "#"}})

    assert ToolRegistry.snapshot([source("mcp", "host_listing", [bad_both])]) ==
             {:error, :invalid_descriptor}
  end

  test "issue #1724: snapshot/1 and refresh/3 bound source count (64) and improper over-bound tool lists" do
    empty_sources = fn n ->
      for i <- 1..n, do: source("s#{i}", "host_listing", [])
    end

    assert {:ok, _} = ToolRegistry.snapshot(empty_sources.(64))
    assert ToolRegistry.snapshot(empty_sources.(65)) == {:error, :invalid_source}

    # Over-bound improper tools list stops at 64 and reports :too_many_tools.
    improper_65 = Enum.reduce(1..65, :tail, fn i, acc -> [tool("t#{i}") | acc] end)

    assert ToolRegistry.snapshot([source("mcp", "host_listing", improper_65)]) ==
             {:error, :too_many_tools}

    # Within-bound improper tools list still reports :invalid_source.
    assert ToolRegistry.snapshot([source("mcp", "host_listing", [tool("t1") | :tail])]) ==
             {:error, :invalid_source}

    # refresh/3 also stops at 64 for an over-bound improper descriptor list.
    {:ok, snap} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("t0")])])
    assert ToolRegistry.refresh(snap, "mcp", improper_65) == {:error, :too_many_tools}
  end

  test "issue #1746: descriptor description is bounded at 65,536 bytes and fails fast" do
    max_ascii = :binary.copy("a", 65_536)
    max_utf8 = :binary.copy("a", 65_534) <> "é"
    assert byte_size(max_utf8) == 65_536

    {:ok, base} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("ok")])])

    # Exact 65,536-byte descriptions (ASCII and multi-byte UTF-8) are accepted.
    assert {:ok, snap_a} =
             ToolRegistry.snapshot([
               source("mcp", "host_listing", [tool("max_a", %{"description" => max_ascii})])
             ])

    assert {:ok, snap_b} =
             ToolRegistry.snapshot([
               source("mcp", "host_listing", [
                 tool("max_a", %{"description" => :binary.copy("a", 65_535) <> "b"})
               ])
             ])

    assert {:ok, _} =
             ToolRegistry.snapshot([
               source("mcp", "host_listing", [tool("max_u", %{"description" => max_utf8})])
             ])

    assert {:ok, _} =
             ToolRegistry.refresh(base, "mcp", [tool("max_a", %{"description" => max_ascii})])

    # Version still covers the full accepted 65,536-byte description, while tools/1 truncates.
    {:resolved, %{version: ver_a}} = ToolRegistry.resolve(snap_a, "mcp_max_a")
    {:resolved, %{version: ver_b}} = ToolRegistry.resolve(snap_b, "mcp_max_a")
    assert ver_a != ver_b
    assert ToolRegistry.tools(snap_a) == ToolRegistry.tools(snap_b)

    # 65,537 bytes (ASCII or UTF-8), invalid UTF-8 at 65,536, and non-binary descriptions fail.
    for bad_desc <- [
          :binary.copy("a", 65_537),
          :binary.copy("a", 65_535) <> "é",
          :binary.copy("a", 65_535) <> <<255>>,
          <<1::3>>,
          123
        ] do
      assert ToolRegistry.snapshot([
               source("mcp", "host_listing", [tool("bad", %{"description" => bad_desc})])
             ]) == {:error, :invalid_descriptor}

      assert ToolRegistry.refresh(base, "mcp", [tool("bad", %{"description" => bad_desc})]) ==
               {:error, :invalid_descriptor}
    end

    # Refusal precedence: :invalid_descriptor precedes :invalid_trust, and :too_many_tools precedes both.
    assert ToolRegistry.snapshot([
             source("mcp", "host_listing", [
               tool("both", %{"trust" => "trusted", "description" => :binary.copy("a", 65_537)})
             ])
           ]) == {:error, :invalid_descriptor}

    oversized_65 =
      for i <- 1..65, do: tool("t#{i}", %{"description" => :binary.copy("a", 65_537)})

    assert ToolRegistry.snapshot([source("mcp", "host_listing", oversized_65)]) ==
             {:error, :too_many_tools}

    # Multi-megabyte descriptions (both valid UTF-8 with a valid schema and invalid UTF-8 tail
    # with cyclic/cast schemas) fail fast in O(1) before UTF-8 scanning, Untrusted.build/1, or
    # version/1 SHA-256 hashing.
    huge_valid = :binary.copy("x", 10_000_000)
    huge_invalid = huge_valid <> <<255>>
    :persistent_term.erase({CastRecorder, :called})

    {valid_micros, valid_res} =
      :timer.tc(fn ->
        ToolRegistry.snapshot([
          source("mcp", "host_listing", [tool("huge_valid", %{"description" => huge_valid})])
        ])
      end)

    assert valid_res == {:error, :invalid_descriptor}
    assert valid_micros < 50_000

    hostile =
      tool("huge", %{
        "description" => huge_invalid,
        "input_schema" => %{"$ref" => "#", "x-jsv-cast" => Atom.to_string(CastRecorder)}
      })

    {snap_micros, snap_res} =
      :timer.tc(fn ->
        ToolRegistry.snapshot([
          source("mcp", "host_listing", [
            tool("first", %{"input_schema" => %{"$ref" => "#"}}),
            hostile
          ])
        ])
      end)

    assert snap_res == {:error, :invalid_descriptor}
    assert snap_micros < 50_000
    assert :persistent_term.get({CastRecorder, :called}, nil) == nil

    {ref_micros, ref_res} = :timer.tc(fn -> ToolRegistry.refresh(base, "mcp", [hostile]) end)
    assert ref_res == {:error, :invalid_descriptor}
    assert ref_micros < 50_000
    assert :persistent_term.get({CastRecorder, :called}, nil) == nil
  end

  test "issue #1746: truncated descriptions in tools/1 copy prefixes and retain no parent binary" do
    cases = [
      {:binary.copy("a", 65_536), :binary.copy("a", 4096)},
      {:binary.copy("a", 4095) <> "é" <> :binary.copy("b", 65_536 - 4097), :binary.copy("a", 4095)},
      {:binary.copy("a", 4094) <> "€" <> :binary.copy("b", 65_536 - 4097), :binary.copy("a", 4094)},
      {:binary.copy("a", 4093) <> "😀" <> :binary.copy("b", 65_536 - 4097), :binary.copy("a", 4093)}
    ]

    {:ok, base} = ToolRegistry.snapshot([source("mcp", "host_listing", [tool("ok")])])

    for {full, expected} <- cases do
      assert byte_size(full) == 65_536

      {:ok, snap} =
        ToolRegistry.snapshot([
          source("mcp", "host_listing", [tool("cut", %{"description" => full})])
        ])

      [%{"description" => cut_snap}] = ToolRegistry.tools(snap)
      assert cut_snap == expected
      assert :binary.referenced_byte_size(cut_snap) == byte_size(cut_snap)

      {:ok, refreshed} =
        ToolRegistry.refresh(base, "mcp", [tool("cut", %{"description" => full})])

      [%{"description" => cut_ref}] = ToolRegistry.tools(refreshed)
      assert cut_ref == expected
      assert :binary.referenced_byte_size(cut_ref) == byte_size(cut_ref)
    end
  end
end
