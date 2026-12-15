defmodule Elzoo.RegistryTest do
  use ExUnit.Case, async: true
  @root File.cwd!()

  test "compiled Piece references stay in their declared dependencies and closure" do
    assert :ok =
             Elzoo.PieceReferences.check!(Elzoo.Registry.load!(@root), Mix.Project.compile_path())
  end

  defp scratch do
    path = Path.join(System.tmp_dir!(), "elzoo-registry-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp fixture do
    path = scratch()

    for file <- ["registry", "pieces", "mix.lock", ".tool-versions"] do
      File.cp_r!(Path.join(@root, file), Path.join(path, file))
    end

    workflow = ".github/workflows/symbolic-check.yml"
    File.mkdir_p!(Path.dirname(Path.join(path, workflow)))
    File.cp!(Path.join(@root, workflow), Path.join(path, workflow))

    path
  end

  defp change_json(root, path, fun) do
    file = Path.join(root, path)
    content = file |> File.read!() |> Jason.decode!() |> fun.()
    File.write!(file, Jason.encode!(content))
  end

  test "a catalogue row and its manifest must agree on every key they share" do
    root = fixture()
    catalogue = "registry/catalogue.json"
    manifest = "pieces/core/operator/piece.json"
    assert Elzoo.Registry.load!(root).entries["core/operator"]["status"] == "ready"

    change_json(root, catalogue, fn index ->
      Map.update!(index, "entries", fn entries ->
        Enum.map(entries, fn entry ->
          if entry["id"] == "core/operator", do: Map.put(entry, "status", "planned"), else: entry
        end)
      end)
    end)

    assert_raise ArgumentError, ~r/catalogue and manifest disagree on status: #{manifest}/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.cp!(Path.join(@root, catalogue), Path.join(root, catalogue))
    change_json(root, manifest, &Map.put(&1, "summary", "a different summary"))

    assert_raise ArgumentError, ~r/catalogue and manifest disagree on summary: #{manifest}/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  # A ready entry is merged with its manifest, so a catalogue key outside the closed set could add a manifest-owned
  # field that the manifest validation never sees. Every such key is refused, for ready and planned entries.
  test "a catalogue entry carries only the catalogue keys" do
    root = fixture()
    catalogue = "registry/catalogue.json"
    original = File.read!(Path.join(root, catalogue))
    assert Elzoo.Registry.load!(root).entries["core/operator"]["status"] == "ready"

    planned =
      original
      |> Jason.decode!()
      |> Map.fetch!("entries")
      |> Enum.find(&(&1["status"] == "planned"))
      |> Map.fetch!("id")

    keys = ~w(applications install_configuration files providers dependencies directory notes)

    for id <- ["core/operator", planned], key <- keys do
      File.write!(Path.join(root, catalogue), original)

      change_json(root, catalogue, fn index ->
        Map.update!(index, "entries", fn entries ->
          Enum.map(entries, fn entry ->
            if entry["id"] == id, do: Map.put(entry, key, ["x"]), else: entry
          end)
        end)
      end)

      message = "catalogue entry #{id} has keys outside the catalogue schema: #{key}"

      assert_raise ArgumentError, message, fn -> Elzoo.Registry.load!(root) end
    end

    File.write!(Path.join(root, catalogue), original)
    change_json(root, catalogue, &Map.update!(&1, "entries", fn entries -> ["row" | entries] end))

    assert_raise ArgumentError, ~r/catalogue entry must be an object/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "library-only selection stays independent of Cure; dependencies are ordered" do
    registry = Elzoo.Registry.load!(@root)

    assert Enum.map(Elzoo.Registry.select!(registry, ["integration/json"]), & &1["id"]) == [
             "integration/json"
           ]

    selected = Elzoo.Registry.select!(registry, ["assembly/ingest-dedup-accumulate"])
    ids = Enum.map(selected, & &1["id"])

    assert Enum.find_index(ids, &(&1 == "core/operator")) <
             Enum.find_index(ids, &(&1 == "delivery/idempotency"))

    refute "integration/json" in ids

    assert_raise ArgumentError, ~r/not consumable/, fn ->
      Elzoo.Registry.select!(registry, ["state/schema-evolution"])
    end
  end

  test "source-only provider flags are optional booleans and preserve lock validation" do
    root = fixture()
    file = "registry/providers.json"
    original = File.read!(Path.join(root, file))

    for flags <- [
          %{},
          %{"compile" => false, "app" => false},
          %{"compile" => true, "app" => true},
          %{"compile" => false},
          %{"app" => false}
        ] do
      File.write!(Path.join(root, file), original)

      change_json(root, file, fn data ->
        update_in(data, ["providers", "lua_source"], fn provider ->
          provider |> Map.drop(~w(compile app)) |> Map.merge(flags)
        end)
      end)

      provider = Elzoo.Registry.load!(root).providers["lua_source"]
      assert Map.take(provider, ~w(compile app)) == flags
    end

    for option <- ~w(compile app), value <- [nil, "false", "make", 0, []] do
      File.write!(Path.join(root, file), original)
      change_json(root, file, &put_in(&1, ["providers", "lua_source", option], value))

      assert_raise ArgumentError, ~r/provider #{option}: lua_source/, fn ->
        Elzoo.Registry.load!(root)
      end
    end

    File.write!(Path.join(root, file), original)

    change_json(
      root,
      file,
      &put_in(&1, ["providers", "lua_source", "revision"], String.duplicate("0", 40))
    )

    assert_raise ArgumentError, ~r/provider lock mismatch: lua_source/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "provider override is an optional Boolean" do
    root = fixture()
    file = "registry/providers.json"
    original = File.read!(Path.join(root, file))

    for flag <- [:absent, true, false] do
      File.write!(Path.join(root, file), original)

      change_json(root, file, fn data ->
        update_in(data, ["providers", "yamerl"], fn provider ->
          if flag == :absent,
            do: Map.delete(provider, "override"),
            else: Map.put(provider, "override", flag)
        end)
      end)

      provider = Elzoo.Registry.load!(root).providers["yamerl"]
      assert Map.get(provider, "override", :absent) == flag
    end

    for flag <- [nil, "true", 1, []] do
      File.write!(Path.join(root, file), original)
      change_json(root, file, &put_in(&1, ["providers", "yamerl", "override"], flag))

      assert_raise ArgumentError, ~r/provider override: yamerl/, fn ->
        Elzoo.Registry.load!(root)
      end
    end
  end

  test "provider system_env requires a map of uppercase env names to strings" do
    root = fixture()
    file = "registry/providers.json"
    original = File.read!(Path.join(root, file))

    for bad <- [
          nil,
          [],
          "REBUILD_ERLEXEC=1",
          %{"lowercase" => "1"},
          %{"1BAD" => "1"},
          %{"BAD-NAME" => "1"},
          %{"REBUILD_ERLEXEC" => 1},
          %{"REBUILD_ERLEXEC" => true}
        ] do
      File.write!(Path.join(root, file), original)
      change_json(root, file, &put_in(&1, ["providers", "erlexec", "system_env"], bad))

      assert_raise ArgumentError, ~r/provider system_env: erlexec/, fn ->
        Elzoo.Registry.load!(root)
      end
    end
  end

  test "missing source, unlisted source and fake proof cannot become ready metadata" do
    root = fixture()
    file = Path.join(root, "pieces/core/operator/cure/elzoo/composition.cure")
    bytes = File.read!(file)
    File.rm!(file)
    assert_raise ArgumentError, ~r/missing source/, fn -> Elzoo.Registry.load!(root) end
    File.write!(file, bytes)
    extra = Path.join(root, "pieces/core/operator/cure/forgotten.cure")
    File.write!(extra, "mod Forgotten\nend\n")
    assert_raise ArgumentError, ~r/unlisted/, fn -> Elzoo.Registry.load!(root) end
    File.rm!(extra)

    change_json(root, "pieces/core/operator/piece.json", fn piece ->
      Map.update!(piece, "grounding", fn claims ->
        Enum.map(claims, fn claim ->
          if claim["kind"] == "proof", do: Map.put(claim, "symbol", "invented_law"), else: claim
        end)
      end)
    end)

    assert_raise ArgumentError, ~r/missing checked equality proof/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "every proof in a shared source is checked and subsequent loads read changed declarations" do
    root = fixture()
    manifest = "pieces/core/operator/piece.json"
    original_manifest = File.read!(Path.join(root, manifest))
    source = Path.join(root, "pieces/core/operator/cure/elzoo/composition.cure")
    original_source = File.read!(source)
    assert Elzoo.Registry.load!(root).entries["core/operator"]["status"] == "ready"

    change_json(root, manifest, fn piece ->
      Map.update!(piece, "grounding", fn claims ->
        Enum.map(claims, fn claim ->
          if claim["symbol"] == "drop_keeps_downstream",
            do: Map.put(claim, "symbol", "invented_law"),
            else: claim
        end)
      end)
    end)

    assert_raise ArgumentError, ~r/missing checked equality proof invented_law/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, manifest), original_manifest)

    for changed_source <- [
          String.replace(original_source, "fn drop_keeps_downstream(", "fn renamed_law("),
          original_source
          |> String.replace(
            "Equivalent(t, right_after(compose(discard, next, state, input)), state_right(state))",
            "t"
          )
          |> String.replace("reflexive(state_right(state))", "state_right(state)")
        ] do
      File.write!(source, changed_source)

      assert_raise ArgumentError, ~r/missing checked equality proof drop_keeps_downstream/, fn ->
        Elzoo.Registry.load!(root)
      end
    end

    File.write!(source, original_source)
    assert Elzoo.Registry.load!(root).entries["core/operator"]["status"] == "ready"
  end

  test "comments and strings cannot impersonate an equality proof declaration" do
    for impostor <- [
          "\n# fn invented_law(input) -> Equivalent(Int, input, input)\n",
          "\nmod Fake\n  fn text() -> String = \"fn invented_law(input) -> Equivalent(Int, input, input)\"\nend\n"
        ] do
      root = fixture()
      file = Path.join(root, "pieces/core/operator/cure/elzoo/composition.cure")
      File.write!(file, File.read!(file) <> impostor)

      change_json(root, "pieces/core/operator/piece.json", fn piece ->
        Map.update!(piece, "grounding", fn claims ->
          Enum.map(claims, fn claim ->
            if claim["kind"] == "proof", do: Map.put(claim, "symbol", "invented_law"), else: claim
          end)
        end)
      end)

      assert_raise ArgumentError, ~r/missing checked equality proof/, fn ->
        Elzoo.Registry.load!(root)
      end
    end
  end

  test "proof claims outside cure/**/*.cure and test claims outside test/**/*_test.exs are rejected" do
    root = fixture()
    fake_cure = Path.join(root, "pieces/core/operator/examples/fake_proof.cure")
    File.mkdir_p!(Path.dirname(fake_cure))
    File.write!(fake_cure, "mod Fake\n  fn bogus(x: Int) -> Equivalent(Int, 1, 2) = 999\n")

    change_json(root, "pieces/core/operator/piece.json", fn piece ->
      piece
      |> Map.update!("files", &Enum.sort(["examples/fake_proof.cure" | &1]))
      |> Map.update!("grounding", fn claims ->
        [
          %{
            "kind" => "proof",
            "file" => "examples/fake_proof.cure",
            "symbol" => "bogus",
            "claim" => "uncompiled proof outside cure/"
          }
          | claims
        ]
      end)
    end)

    assert_raise ArgumentError, ~r/proof evidence must be a compiled Cure source/, fn ->
      Elzoo.Registry.load!(root)
    end

    root2 = fixture()
    fake_txt = Path.join(root2, "pieces/core/operator/cure/fake_proof.txt")
    File.write!(fake_txt, "mod Fake\n  fn bogus(x: Int) -> Equivalent(Int, 1, 2) = 999\n")

    change_json(root2, "pieces/core/operator/piece.json", fn piece ->
      piece
      |> Map.update!("files", &Enum.sort(["cure/fake_proof.txt" | &1]))
      |> Map.update!("grounding", fn claims ->
        [
          %{
            "kind" => "proof",
            "file" => "cure/fake_proof.txt",
            "symbol" => "bogus",
            "claim" => "non-.cure file under cure/"
          }
          | claims
        ]
      end)
    end)

    assert_raise ArgumentError, ~r/proof evidence must be a compiled Cure source/, fn ->
      Elzoo.Registry.load!(root2)
    end

    root3 = fixture()
    fake_test = Path.join(root3, "pieces/runtime/unit/examples/unexecuted_test.exs")
    File.mkdir_p!(Path.dirname(fake_test))
    File.write!(fake_test, "raise \"never runs\"\n")

    change_json(root3, "pieces/runtime/unit/piece.json", fn piece ->
      piece
      |> Map.update!("files", &Enum.sort(["examples/unexecuted_test.exs" | &1]))
      |> Map.update!("grounding", fn claims ->
        [
          %{
            "kind" => "test",
            "file" => "examples/unexecuted_test.exs",
            "claim" => "unexecuted test outside test/"
          }
          | claims
        ]
      end)
    end)

    assert_raise ArgumentError, ~r/test evidence must be executable/, fn ->
      Elzoo.Registry.load!(root3)
    end
  end

  test "cycles, provider drift and traversal are rejected" do
    root = fixture()
    manifest = "pieces/core/operator/piece.json"
    change_json(root, manifest, &Map.put(&1, "dependencies", ["delivery/idempotency"]))
    assert_raise ArgumentError, ~r/dependency cycle/, fn -> Elzoo.Registry.load!(root) end
    change_json(root, manifest, &Map.put(&1, "dependencies", []))

    change_json(
      root,
      "registry/providers.json",
      &put_in(&1, ["providers", "jason", "version"], "0.0.0")
    )

    assert_raise ArgumentError, ~r/provider lock mismatch/, fn -> Elzoo.Registry.load!(root) end

    File.cp!(
      Path.join(@root, "registry/providers.json"),
      Path.join(root, "registry/providers.json")
    )

    change_json(root, manifest, &Map.put(&1, "files", ["../escape.ex"]))
    assert_raise ArgumentError, ~r/unsafe relative path/, fn -> Elzoo.Registry.load!(root) end
  end

  test "OTP application instructions require literal application names" do
    root = fixture()

    change_json(
      root,
      "pieces/runtime/unit/piece.json",
      &Map.put(&1, "applications", ["crypto, injected() "])
    )

    assert_raise ArgumentError, ~r/invalid OTP application/, fn -> Elzoo.Registry.load!(root) end
  end

  test "source symlinks cannot escape a bundle" do
    root = fixture()
    file = Path.join(root, "pieces/core/operator/cure/elzoo/composition.cure")
    File.rm!(file)
    File.ln_s!(Path.join(@root, "pieces/core/operator/cure/elzoo/composition.cure"), file)
    assert_raise ArgumentError, ~r/symlink source/, fn -> Elzoo.Registry.load!(root) end
  end

  test "generated ledger records planned gaps and has no drift" do
    registry = Elzoo.Registry.load!(@root)
    ledger = Elzoo.Registry.ledger(registry)
    assert ledger == File.read!(Path.join(@root, "LEDGER.md"))
    assert ledger =~ "state/event-log"
    assert ledger =~ "none claimed"
    assert ledger =~ "ready (subset)"
    assert ledger =~ "Operational applicability"
  end

  test "operational omissions and invalid inheritance cannot masquerade as declared contracts" do
    root = fixture()
    file = "pieces/runtime/unit/piece.json"
    original = File.read!(Path.join(root, file))

    for {change, expected} <- [
          {&update_in(&1, ["operations", "config"], fn entry -> Map.delete(entry, "evidence") end),
           ~r/missing config test evidence/},
          {&put_in(&1, ["operations", "config", "evidence"], []), ~r/missing config test evidence/},
          {&put_in(&1, ["operations", "config", "evidence"], ["README.md"]),
           ~r/invalid config test evidence/},
          {&put_in(&1, ["operations", "config", "evidence"], ["test/missing_test.exs"]),
           ~r/invalid config test evidence/},
          {&Map.delete(&1, "operations"), ~r/declare telemetry\/config\/control/},
          {&put_in(&1, ["operations", "config", "status"], "automatic"), ~r/invalid config/},
          {&put_in(&1, ["operations", "control", "contract"], ""), ~r/control contract/},
          {&put_in(&1, ["operations", "control"], %{
             "status" => "inherited",
             "contract" => "external lifecycle",
             "from" => "unknown"
           }), ~r/undeclared control inheritance/}
        ] do
      File.write!(Path.join(root, file), original)
      change_json(root, file, change)
      assert_raise ArgumentError, expected, fn -> Elzoo.Registry.load!(root) end
    end

    # Inheriting an operational face from a dependency that declares that face as planned is rejected.
    File.write!(Path.join(root, file), original)

    change_json(root, "pieces/assembly/request-route-retry/piece.json", fn piece ->
      put_in(piece, ["operations", "control"], %{
        "status" => "inherited",
        "from" => "delivery/retry-timeout",
        "contract" => "OTP start/stop only, no business drain; stop leaves open operations unknown."
      })
    end)

    assert_raise ArgumentError,
                 ~r/unsupplied control inheritance from delivery\/retry-timeout/,
                 fn ->
                   Elzoo.Registry.load!(root)
                 end
  end

  # Pins come from the real registry, so these tests keep working after a provider bump.
  @providers @root
             |> Path.join("registry/providers.json")
             |> File.read!()
             |> Jason.decode!()
             |> Map.fetch!("providers")
  @lua_revision @providers["lua_source"]["revision"]
  @cure_prefix String.slice(@providers["cure"]["revision"], 0, 8)
  @lock_checksum ~r/"([0-9a-f]{64})"/
                 |> Regex.run(File.read!(Path.join(@root, "mix.lock")), capture: :all_but_first)
                 |> hd()

  describe "version-free grounding" do
    setup do
      %{guard: Elzoo.Registry.version_guard(@root, @providers)}
    end

    defp version_piece(changes \\ []) do
      Enum.reduce(
        changes,
        %{
          "id" => "core/sample",
          "contract" => "One bounded call through the pinned Req provider.",
          "limits" => ["No retry."],
          "grounding" => [
            %{"kind" => "test", "file" => "test/sample_test.exs", "claim" => "Listed scenarios."},
            %{
              "kind" => "upstream",
              "provider" => "req",
              "page" => "Req.html",
              "claim" => "Req request steps."
            },
            %{"kind" => "type", "file" => "lib/sample.ex", "claim" => "Checked boundary types."},
            %{"kind" => "assumption", "claim" => "External caller supplies a valid URL."}
          ],
          "operations" =>
            Map.new(
              ~w(telemetry config control),
              &{&1, %{"status" => "planned", "contract" => "None."}}
            )
        },
        fn {path, value}, piece -> put_in(piece, path, value) end
      )
    end

    defp version_places do
      [
        {"piece.json grounding[0].claim", ["grounding", Access.at(0), "claim"]},
        {"piece.json grounding[1].claim", ["grounding", Access.at(1), "claim"]},
        {"piece.json grounding[2].claim", ["grounding", Access.at(2), "claim"]},
        {"piece.json grounding[3].claim", ["grounding", Access.at(3), "claim"]},
        {"piece.json contract", ["contract"]},
        {"piece.json limits[0]", ["limits", Access.at(0)]},
        {"piece.json operations.control.contract", ["operations", "control", "contract"]},
        {"README.md line 3", :readme}
      ]
    end

    # Each planted value is caught by its rule across every checked field and README prose.
    @planted [
      {"provider documentation URL", "see https://hexdocs.pm/req/Req.html here", "hexdocs.pm/"},
      {"provider documentation URL", "see https://hexdocs.pm/logger/1.20.4/Logger.html here",
       "hexdocs.pm/"},
      {"provider documentation URL", "see https://hex.pm/packages/ranch/2.5.0 here", "hex.pm/"},
      {"provider documentation URL", "see https://www.erlang.org/doc/apps/erts/ here",
       "www.erlang.org/doc/"},
      {"provider documentation URL", "see https://www.erlang.org/docs/29/apps/erts/ here",
       "www.erlang.org/docs/"},
      {"provider documentation URL",
       "see https://www.postgresql.org/docs/current/explicit-locking.html",
       "www.postgresql.org/docs/"},
      {"provider documentation URL", "see https://www.postgresql.org/docs/16/explicit-locking.html",
       "www.postgresql.org/docs/"},
      {"provider documentation URL", "see https://github.com/cure-lang/cure-lang here",
       "github.com/cure-lang/cure-lang"},
      {"provider documentation URL", "see https://github.com/balungpisah/yamerl here",
       "github.com/balungpisah/yamerl"},
      {"provider documentation URL", "see https://github.com/lua/lua here", "github.com/lua/lua"},
      {"provider version", "reached through Postgrex 0.22.4 only", "Postgrex 0.22.4"},
      {"provider version", "the `ecto_sql` 3.14.0 Repo", "`ecto_sql` 3.14.0"},
      {"provider version", "Ecto SQL 3.15.0 transactions", "Ecto SQL 3.15.0"},
      {"provider version", "pinned req@0.7.5 steps", "req@0.7.5"},
      {"provider version", "against req_llm: 1.32.0 snapshot", "req_llm: 1.32.0"},
      {"provider version", "uses **Postgrex** 0.23.0 here", "**Postgrex** 0.23.0"},
      {"provider version", "fixture req-llm-1.30.0-bodies.json", "req-llm-1.30.0"},
      {"provider version", "the added Need is the telemetry library (1.4.3)",
       "telemetry library (1.4.3"},
      {"provider version", "reached through Postgrex (0.23.0) only", "Postgrex (0.23.0"},
      {"provider version", "on Elixir v1.20 only", "Elixir v1.20"},
      {"provider version", "PUC Lua 5.5.1 process", "Lua 5.5.1"},
      {"provider version", "pinned OTP29.1.2 semantics", "OTP29.1.2"},
      {"provider version", "Pgvector0.4.2 float32 encoding", "Pgvector0.4.2"},
      {"provider version", "the ecto_sql3.15.0 transactions", "ecto_sql3.15.0"},
      {"provider version", "uses Postgrex `0.23.0` here", "Postgrex `0.23.0"},
      {"provider version", "with Oban 2.24.2 workers", "Oban 2.24.2"},
      {"provider version", "pinned req_llm 1.32.0 snapshot", "req_llm 1.32.0"},
      {"provider version", "Pinned Cure 0.40.0 checks", "Cure 0.40.0"},
      {"PostgreSQL version", "on PostgreSQL 19 tables", "PostgreSQL 19"},
      {"PostgreSQL version", "on PostgreSQL 16 or later", "PostgreSQL 16"},
      {"PostgreSQL version", "using **PostgreSQL**: 17 rows", "**PostgreSQL**: 17"},
      {"PostgreSQL version", "Finite PostgreSQL19/vector scenarios", "PostgreSQL19"},
      {"PostgreSQL version", "tested on Postgres 19 nodes", "Postgres 19"},
      {"PostgreSQL version", "with PG 19 indexes", "PG 19"},
      {"PostgreSQL version", "image pg19 container", "pg19"},
      {"provider revision", "compiled by Cure commit 20824806 here", "Cure commit 20824806"},
      {"provider revision", "built by `cure` `208248063d64e621782cd26dd30698ee42850a89`",
       "`cure` `208248063d64e621782cd26dd30698ee42850a89`"},
      {"provider revision", "pinned to revision `#{@lua_revision}`", @lua_revision},
      {"provider revision", "native == at #{@cure_prefix} stays neutral", @cure_prefix},
      {"provider revision", "built at Cure fork commit 20824806", "Cure fork commit 20824806"},
      {"provider revision", "pinned as Cure@20824806", "Cure@20824806"},
      {"provider revision", "built from lua-source 20824806", "lua-source 20824806"},
      {"provider revision", "Pinned Cure (`20824806…`, a fork) compilation", "Cure (`20824806"},
      {"provider revision", "built from Lua [7a1b2c3d] sources", "Lua [7a1b2c3d"},
      {"pinned dependency tuple", ~s(add {:req_llm, "== 1.32.0"} to deps), ~s({:req_llm, "== 1.32)},
      {"pinned dependency tuple", ~s(add {:finch, "== 0.25.0"} to deps), ~s({:finch, "== 0.25)},
      {"pinned dependency tuple", ~s(add {:jason, "~> 1.4"} to deps), ~s({:jason, "~> 1.4)},
      {"locked package checksum", "Hex checksum `#{@lock_checksum}`", @lock_checksum}
    ]

    test "every rule rejects a planted version or doc URL in every checked place", %{guard: guard} do
      for {rule, text, match} <- @planted, {place, path} <- version_places() do
        {piece, readme} =
          if path == :readme,
            do: {version_piece(), "# core/sample\n\n#{text}\n\n## Changes\n\n- none\n"},
            else: {version_piece([{path, text}]), "# core/sample\n"}

        error =
          assert_raise ArgumentError, fn ->
            Elzoo.Registry.validate_version_free!(piece, readme, guard)
          end

        assert error.message =~ "#{rule} in core/sample #{place}: #{inspect(match)}",
               "#{rule} at #{place} for #{inspect(text)}: #{error.message}"
      end
    end

    test "standards, SQLSTATE codes, transitive names, non-provider URLs and Changes pass",
         %{guard: guard} do
      allowed = [
        "RFC 9110, HTTP/1.1, TLS 1.3, OAuth 2.0, JSON-RPC 2.0, MCP 2025-11-25 and OpenSSL 3.5",
        "PostgreSQL (25001) and SQLSTATE 42501 are five-digit codes, not versions",
        "MIME 1.0 and TOML 1.0 are standards, not declared providers in providers.json",
        "the pgvector PostgreSQL extension (0.8.x or later)",
        "OTP29 and jose1 are labels, not versions; the Cure (fork) compilation",
        "openai/openai-openapi commit 59f5565459caae84f43c49a738248cf2b268a70f",
        "copied from repository baseline `2b3c3fc763eb8eef0d4d4cfbe694098ea83de217`",
        "https://github.com/balungpisah/elzoo/issues/165 and https://json-schema.org/draft/2020-12/schema",
        "https://cloud.google.com/storage/docs/interoperability and https://platform.claude.com/docs/en/api/overview",
        "library: \"floki <pinned version>\"; the pinned cure, elixir, otp and postgresql providers",
        "policy version 4, schema version 1.2 and a 1,048,576-byte bound",
        "Cure effaced the tag; zz#{@cure_prefix}zz and #{@cure_prefix}ab are other tokens",
        "{:req_llm, \"== <pinned version>\"} and the pinned `ex_mcp`"
      ]

      for text <- allowed, path <- Enum.map(version_places(), &elem(&1, 1)) -- [:readme] do
        assert :ok ==
                 Elzoo.Registry.validate_version_free!(version_piece([{path, text}]), "", guard)
      end

      readme = """
      # core/sample

      #{Enum.join(allowed, "\n")}

      ## Changes

      - Moved from PUC Lua 5.4.9 (revision `312b9efaa1061c2c4cad08554dbc1351c3270eef`) to
        Lua 5.5.1, Postgrex 0.23.0, PostgreSQL 19 and https://hexdocs.pm/jason/1.4.5/Jason.html.

      ### Older

      - Cure commit 20824806, OTP29.1.2.
      """

      assert :ok == Elzoo.Registry.validate_version_free!(version_piece(), readme, guard)

      error =
        assert_raise ArgumentError, fn ->
          Elzoo.Registry.validate_version_free!(
            version_piece(),
            readme <> "\n## Usage\n\nCall it on Oban 2.24.2.\n",
            guard
          )
        end

      assert error.message =~
               ~r/provider version in core\/sample README\.md line \d+: "Oban 2\.24\.2"/
    end

    test "the registry loader applies the guard to manifests, all grounding kinds and READMEs" do
      root = fixture()
      manifest = "pieces/integration/json/piece.json"
      readme = Path.join(root, "pieces/integration/json/README.md")
      original = File.read!(Path.join(root, manifest))

      change_json(root, manifest, fn piece ->
        Map.update!(piece, "grounding", fn claims ->
          Enum.map(claims, fn claim ->
            if claim["kind"] == "test",
              do: Map.put(claim, "claim", "Tested against req_llm 1.32.0 and Oban 2.24.2."),
              else: claim
          end)
        end)
      end)

      assert_raise ArgumentError,
                   ~r/provider version in integration\/json piece\.json grounding\[\d+\]\.claim/,
                   fn -> Elzoo.Registry.load!(root) end

      File.write!(Path.join(root, manifest), original)
      File.write!(readme, File.read!(readme) <> "\nEncoded by Jason 1.4.5.\n")

      assert_raise ArgumentError,
                   ~r/provider version in integration\/json README\.md line \d+: "Jason 1\.4\.5"/,
                   fn -> Elzoo.Registry.load!(root) end

      File.write!(
        readme,
        File.read!(Path.join(@root, "pieces/integration/json/README.md")) <>
          "\nSee https://hexdocs.pm/jason/Jason.html.\n"
      )

      assert_raise ArgumentError,
                   ~r/provider documentation URL in integration\/json README\.md line \d+/,
                   fn -> Elzoo.Registry.load!(root) end
    end
  end

  test "a registry without git providers keeps a working guard" do
    providers = Map.reject(@providers, fn {_, provider} -> provider["source"] == "git" end)
    guard = Elzoo.Registry.version_guard(@root, providers)
    refute Enum.any?(guard, fn {_, pattern} -> Regex.source(pattern) == "" end)

    piece = %{
      "id" => "core/sample",
      "contract" => "One call through the pinned Req provider.",
      "limits" => ["No retry."],
      "grounding" => []
    }

    assert :ok == Elzoo.Registry.validate_version_free!(piece, "# core/sample\n", guard)

    assert_raise ArgumentError, ~r/provider version in core\/sample piece.json contract/, fn ->
      Elzoo.Registry.validate_version_free!(%{piece | "contract" => "Postgrex 0.22.4"}, "", guard)
    end
  end

  test "provider docs roots and upstream URLs are derived from providers.json" do
    registry = Elzoo.Registry.load!(@root)

    for {id, provider} <- registry.providers do
      refute Map.has_key?(provider, "reference"), "#{id} must not store a literal reference"
    end

    assert Elzoo.Registry.docs_root(registry.providers["jason"]) ==
             "https://hexdocs.pm/jason/#{@providers["jason"]["version"]}/"

    assert Elzoo.Registry.docs_root(registry.providers["ranch"]) ==
             "https://hex.pm/packages/ranch/#{@providers["ranch"]["version"]}"

    assert Elzoo.Registry.docs_root(registry.providers["fuse"]) ==
             "https://hex.pm/packages/fuse/#{@providers["fuse"]["version"]}"

    assert Elzoo.Registry.docs_root(registry.providers["cure"]) ==
             "https://github.com/cure-lang/cure-lang/tree/#{@providers["cure"]["revision"]}"

    assert Elzoo.Registry.docs_root(registry.providers["elixir"]) ==
             "https://hexdocs.pm/elixir/#{@providers["elixir"]["version"]}/"

    otp_major = @providers["otp"]["version"] |> String.split(".", parts: 2) |> hd()

    assert Elzoo.Registry.docs_root(registry.providers["otp"]) ==
             "https://www.erlang.org/docs/#{otp_major}/"

    assert Elzoo.Registry.docs_root(registry.providers["postgresql"]) ==
             "https://www.postgresql.org/docs/#{@providers["postgresql"]["version"]}/"

    assert Elzoo.Registry.upstream_url(registry, %{
             "provider" => "jason",
             "page" => "Jason.html#decode/2"
           }) ==
             "https://hexdocs.pm/jason/#{@providers["jason"]["version"]}/Jason.html#decode/2"

    assert Elzoo.Registry.upstream_url(registry, %{"provider" => "cure"}) ==
             "https://github.com/cure-lang/cure-lang/tree/#{@providers["cure"]["revision"]}"

    assert Elzoo.Registry.upstream_url(registry, %{
             "provider" => "cure",
             "page" => "lib/cure.ex#L10"
           }) ==
             "https://github.com/cure-lang/cure-lang/blob/#{@providers["cure"]["revision"]}/lib/cure.ex#L10"

    assert Elzoo.Registry.upstream_url(registry, %{
             "provider" => "postgresql",
             "page" => "explicit-locking.html#LOCKING-ROWS"
           }) ==
             "https://www.postgresql.org/docs/#{@providers["postgresql"]["version"]}/explicit-locking.html#LOCKING-ROWS"

    assert_raise ArgumentError, ~r/no HexDocs pages/, fn ->
      Elzoo.Registry.upstream_url(registry, %{"provider" => "fuse", "page" => "fuse.html"})
    end
  end

  test "providers.json refuses literal reference, validates hexdocs flag and pins postgresql to CI images" do
    root = fixture()
    file = "registry/providers.json"
    original = File.read!(Path.join(root, file))

    change_json(
      root,
      file,
      &put_in(&1, ["providers", "jason", "reference"], "https://hexdocs.pm/jason/")
    )

    assert_raise ArgumentError, ~r/provider reference must be derived, not declared: jason/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, file), original)
    change_json(root, file, &put_in(&1, ["providers", "ranch", "hexdocs"], "no"))

    assert_raise ArgumentError, ~r/provider hexdocs: ranch/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, file), original)
    change_json(root, file, &put_in(&1, ["providers", "cure", "hexdocs"], false))

    assert_raise ArgumentError, ~r/provider hexdocs only applies to hex providers: cure/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, file), original)
    change_json(root, file, &put_in(&1, ["providers", "postgresql", "version"], "18"))

    assert_raise ArgumentError,
                 ~r/postgresql pin mismatch with \.github\/workflows\/symbolic-check\.yml: postgresql/,
                 fn ->
                   Elzoo.Registry.load!(root)
                 end

    File.write!(Path.join(root, file), original)
    workflow = Path.join(root, ".github/workflows/symbolic-check.yml")
    original_workflow = File.read!(workflow)

    # Registry-qualified pgvector images with the pinned major pass; drifted ones fail closed.
    qualified_ok =
      Regex.replace(
        ~r/^(\s*image:\s*)(pgvector\/pgvector:[^\s#'"\n]+)/m,
        original_workflow,
        "\\1docker.io/\\2",
        global: false
      )

    refute qualified_ok == original_workflow
    File.write!(workflow, qualified_ok)
    assert Elzoo.Registry.load!(root).providers["postgresql"]["version"] == "19"

    # Drift in even one of the 7 service images fails closed, including quoted and qualified YAML values.
    for {prefix, quote} <- [{"", ""}, {"", "\""}, {"", "'"}, {"docker.io/", ""}] do
      drifted =
        Regex.replace(
          ~r/^(\s*image:\s*)([^\s#'"\n]+-pg)19(-[^\s#'"\n]+)/m,
          original_workflow,
          "\\1#{quote}#{prefix}\\218\\3#{quote}",
          global: false
        )

      refute drifted == original_workflow
      File.write!(workflow, drifted)

      assert_raise ArgumentError,
                   ~r/postgresql pin mismatch with \.github\/workflows\/symbolic-check\.yml: postgresql/,
                   fn ->
                     Elzoo.Registry.load!(root)
                   end
    end

    # Removing all service images fails closed too.
    File.write!(workflow, "name: empty\n")

    assert_raise ArgumentError, ~r/no PostgreSQL service images/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "upstream grounding enforces closed keys and validates relative page paths" do
    root = fixture()
    manifest = "pieces/integration/json/piece.json"
    original = File.read!(Path.join(root, manifest))

    # Refuses legacy "reference" key or unknown keys such as "app".
    for extra <- [%{"reference" => "https://hexdocs.pm/jason/Jason.html"}, %{"app" => "logger"}] do
      File.write!(Path.join(root, manifest), original)

      change_json(root, manifest, fn piece ->
        Map.update!(piece, "grounding", fn claims ->
          Enum.map(claims, fn claim ->
            if claim["kind"] == "upstream", do: Map.merge(claim, extra), else: claim
          end)
        end)
      end)

      assert_raise ArgumentError, ~r/unsupported keys/, fn -> Elzoo.Registry.load!(root) end
    end

    # Valid anchor with '?' in Elixir predicate name passes.
    File.write!(Path.join(root, manifest), original)

    change_json(root, manifest, fn piece ->
      Map.update!(piece, "grounding", fn claims ->
        Enum.map(claims, fn claim ->
          if claim["kind"] == "upstream",
            do: Map.put(claim, "page", "Jason.html#valid?/2"),
            else: claim
        end)
      end)
    end)

    assert Elzoo.Registry.load!(root).entries["integration/json"]["status"] == "ready"

    # Malformed or prefixed page values are refused.
    for bad_page <- [
          "",
          "https://hexdocs.pm/jason/Jason.html",
          "//hexdocs.pm/jason/Jason.html",
          "/Jason.html",
          "../other/Other.html",
          "%2e%2e/1.0.0/Jason.html",
          "./Jason.html",
          "Jason.html?v=1",
          "Jason.html?v=1#decode/2",
          "#decode/2",
          "Jason.html#",
          "Jason.html#a#b",
          "Jason.html with space",
          "1.4.5/Jason.html",
          "19/explicit-locking.html",
          "current/explicit-locking.html",
          "doc/apps/erts/erlang.html",
          "docs/29/apps/erts/erlang.html",
          "tree/abc1234/lib/cure.ex",
          "blob/abc1234/lib/cure.ex",
          "23592b0e6c6b00f60e219424c80b72b70d4cb5e5/lib/cure.ex",
          "hexdocs.pm/jason/Jason.html"
        ] do
      File.write!(Path.join(root, manifest), original)

      change_json(root, manifest, fn piece ->
        Map.update!(piece, "grounding", fn claims ->
          Enum.map(claims, fn claim ->
            if claim["kind"] == "upstream", do: Map.put(claim, "page", bad_page), else: claim
          end)
        end)
      end)

      assert_raise ArgumentError, fn -> Elzoo.Registry.load!(root) end
    end

    # Page is refused on a hexdocs: false provider (fuse).
    cb_manifest = "pieces/delivery/circuit-breaker/piece.json"

    change_json(root, cb_manifest, fn piece ->
      Map.update!(piece, "grounding", fn claims ->
        Enum.map(claims, fn claim ->
          if claim["kind"] == "upstream" and claim["provider"] == "fuse",
            do: Map.put(claim, "page", "fuse.html"),
            else: claim
        end)
      end)
    end)

    File.write!(Path.join(root, manifest), original)

    assert_raise ArgumentError, ~r/upstream page not allowed for provider without HexDocs/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "malformed operations fail with operations error before version-free checks run" do
    root = fixture()
    manifest = "pieces/integration/json/piece.json"
    change_json(root, manifest, &Map.put(&1, "operations", "invalid"))

    assert_raise ArgumentError, ~r/declare telemetry\/config\/control applicability/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "piece, provider, operations, and grounding schemas reject unknown keys" do
    root = fixture()
    manifest = "pieces/integration/json/piece.json"
    original_piece = File.read!(Path.join(root, manifest))
    providers_file = "registry/providers.json"
    original_providers = File.read!(Path.join(root, providers_file))
    catalogue_file = "registry/catalogue.json"
    original_catalogue = File.read!(Path.join(root, catalogue_file))

    # Top-level unknown keys in catalogue.json and providers.json
    change_json(root, catalogue_file, &Map.put(&1, "extra_top", true))

    assert_raise ArgumentError, ~r/catalogue file has unsupported keys: extra_top/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, catalogue_file), original_catalogue)
    change_json(root, providers_file, &Map.put(&1, "extra_top", true))

    assert_raise ArgumentError, ~r/providers file has unsupported keys: extra_top/, fn ->
      Elzoo.Registry.load!(root)
    end

    # Piece manifest typos like "install_config" are refused.
    File.write!(Path.join(root, providers_file), original_providers)
    change_json(root, manifest, &Map.put(&1, "install_config", []))

    assert_raise ArgumentError,
                 ~r/piece manifest integration\/json has unsupported keys: install_config/,
                 fn ->
                   Elzoo.Registry.load!(root)
                 end

    # Provider typos and cross-source keys are refused.
    File.write!(Path.join(root, manifest), original_piece)

    for {provider_id, key, val} <- [
          {"jason", "runtimes", false},
          {"jason", "url", "https://example.invalid"},
          {"cure", "runtimes", false},
          {"cure", "tool", "cure"},
          {"elixir", "runtime", false},
          {"elixir", "package", "elixir"}
        ] do
      File.write!(Path.join(root, providers_file), original_providers)
      change_json(root, providers_file, &put_in(&1, ["providers", provider_id, key], val))

      assert_raise ArgumentError, ~r/provider #{provider_id} has unsupported keys: #{key}/, fn ->
        Elzoo.Registry.load!(root)
      end
    end

    File.write!(Path.join(root, providers_file), original_providers)

    # Operations entries enforce closed key sets per status.
    unit_manifest = "pieces/runtime/unit/piece.json"
    original_unit = File.read!(Path.join(root, unit_manifest))

    for {face, mutation, key} <- [
          {"config", &put_in(&1, ["operations", "config", "note"], "extra"), "note"},
          {"telemetry", &put_in(&1, ["operations", "telemetry", "evidence"], []), "evidence"}
        ] do
      File.write!(Path.join(root, unit_manifest), original_unit)
      change_json(root, unit_manifest, mutation)

      assert_raise ArgumentError,
                   ~r/operations\.#{face} in runtime\/unit has unsupported keys: #{key}/,
                   fn ->
                     Elzoo.Registry.load!(root)
                   end
    end

    File.write!(Path.join(root, unit_manifest), original_unit)

    inherited_manifest = "pieces/assembly/ingest-dedup-accumulate/piece.json"
    original_inherited = File.read!(Path.join(root, inherited_manifest))
    change_json(root, inherited_manifest, &put_in(&1, ["operations", "control", "extra"], "x"))

    assert_raise ArgumentError,
                 ~r/operations\.control in assembly\/ingest-dedup-accumulate has unsupported keys: extra/,
                 fn ->
                   Elzoo.Registry.load!(root)
                 end

    File.write!(Path.join(root, inherited_manifest), original_inherited)

    # Non-upstream grounding entries enforce closed key sets (proof, type, test, monitor, assumption).
    op_manifest = "pieces/core/operator/piece.json"
    original_op = File.read!(Path.join(root, op_manifest))
    job_manifest = "pieces/assembly/durable-job/piece.json"
    original_job = File.read!(Path.join(root, job_manifest))

    for {target_manifest, original_src, kind, extra_key, extra_val} <- [
          {op_manifest, original_op, "proof", "extra", "x"},
          {op_manifest, original_op, "type", "extra", "x"},
          {manifest, original_piece, "test", "extra", "x"},
          {job_manifest, original_job, "monitor", "extra", "x"},
          {job_manifest, original_job, "assumption", "file", "test/elzoo/durable_job_test.exs"}
        ] do
      File.write!(Path.join(root, target_manifest), original_src)

      change_json(root, target_manifest, fn piece ->
        assert Enum.any?(piece["grounding"], &(&1["kind"] == kind))

        Map.update!(piece, "grounding", fn claims ->
          Enum.map(claims, fn claim ->
            if claim["kind"] == kind, do: Map.put(claim, extra_key, extra_val), else: claim
          end)
        end)
      end)

      assert_raise ArgumentError,
                   ~r/#{kind} grounding in .* has unsupported keys: #{extra_key}/,
                   fn ->
                     Elzoo.Registry.load!(root)
                   end

      File.write!(Path.join(root, target_manifest), original_src)
    end

    # Empty symbol on a type grounding claim is refused.
    change_json(root, op_manifest, fn piece ->
      Map.update!(piece, "grounding", fn claims ->
        Enum.map(claims, fn claim ->
          if claim["kind"] == "type", do: Map.put(claim, "symbol", " "), else: claim
        end)
      end)
    end)

    assert_raise ArgumentError, ~r/missing type symbol: core\/operator/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "duplicate dependencies, providers, applications, and operation evidence are rejected" do
    root = fixture()
    manifest = "pieces/assembly/ingest-dedup-accumulate/piece.json"
    original = File.read!(Path.join(root, manifest))

    change_json(root, manifest, fn piece ->
      Map.update!(piece, "dependencies", fn [first | _] = deps -> [first | deps] end)
    end)

    assert_raise ArgumentError, ~r/duplicate dependencies: assembly\/ingest-dedup-accumulate/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, manifest), original)

    change_json(root, manifest, fn piece ->
      Map.update!(piece, "providers", fn [first | _] = provs -> [first | provs] end)
    end)

    assert_raise ArgumentError, ~r/duplicate providers: assembly\/ingest-dedup-accumulate/, fn ->
      Elzoo.Registry.load!(root)
    end

    File.write!(Path.join(root, manifest), original)

    change_json(root, manifest, &Map.put(&1, "applications", ["crypto", "crypto"]))

    assert_raise ArgumentError,
                 ~r/duplicate OTP applications: assembly\/ingest-dedup-accumulate/,
                 fn ->
                   Elzoo.Registry.load!(root)
                 end

    File.write!(Path.join(root, manifest), original)

    unit_manifest = "pieces/runtime/unit/piece.json"

    change_json(root, unit_manifest, fn piece ->
      update_in(piece, ["operations", "config", "evidence"], fn [first | _] = ev -> [first | ev] end)
    end)

    assert_raise ArgumentError, ~r/duplicate config test evidence: runtime\/unit/, fn ->
      Elzoo.Registry.load!(root)
    end
  end

  test "catalogue disposition is allowlisted and ledger escapes disposition cells" do
    root = fixture()
    catalogue = "registry/catalogue.json"
    original = File.read!(Path.join(root, catalogue))

    planned_id =
      original
      |> Jason.decode!()
      |> Map.fetch!("entries")
      |> Enum.find(&(&1["status"] == "planned"))
      |> Map.fetch!("id")

    for bad <- ["own | injected", "invented", ""] do
      File.write!(Path.join(root, catalogue), original)

      change_json(root, catalogue, fn index ->
        Map.update!(index, "entries", fn entries ->
          Enum.map(entries, fn entry ->
            if entry["id"] == planned_id, do: Map.put(entry, "disposition", bad), else: entry
          end)
        end)
      end)

      assert_raise ArgumentError, ~r/invalid catalogue disposition: #{planned_id}/, fn ->
        Elzoo.Registry.load!(root)
      end
    end

    # Even if ledger/1 is invoked directly with an unvalidated map, disposition passes through cell/1.
    synthetic = %{
      entries: %{
        "core/planned-cell" => %{
          "id" => "core/planned-cell",
          "status" => "planned",
          "disposition" => "own | split\nline",
          "reason" => "Pending | work\r\nnext"
        }
      },
      providers: %{}
    }

    rendered = Elzoo.Registry.ledger(synthetic)

    assert rendered =~
             "| `core/planned-cell` | planned | own \\| split line (planned) | — | none claimed | unassessed | Pending \\| work  next |"
  end
end
