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
              "reference" => "https://hexdocs.pm/req/Req.html",
              "claim" => "Req request steps."
            }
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
      upstream = 1

      [
        {"piece.json grounding[1].reference", ["grounding", Access.at(upstream), "reference"]},
        {"piece.json grounding[1].claim", ["grounding", Access.at(upstream), "claim"]},
        {"piece.json contract", ["contract"]},
        {"piece.json limits[0]", ["limits", Access.at(0)]},
        {"piece.json operations.control.contract", ["operations", "control", "contract"]},
        {"README.md line 3", :readme}
      ]
    end

    # Each planted value is caught by exactly one rule, so disabling that rule fails its row.
    @planted [
      {"versioned hexdocs.pm path", "see https://hexdocs.pm/logger/1.20.4/Logger.html here",
       "hexdocs.pm/logger/1.20.4"},
      {"pinned repository ref", "see https://github.com/jlouis/fuse/tree/2.5.0 here",
       "github.com/jlouis/fuse/tree/2.5.0"},
      {"pinned repository ref", "see https://gitlab.com/group/tool/-/blob/abcdef1234567/x.ex",
       "gitlab.com/group/tool/-/blob/abcdef1234567"},
      {"pinned repository ref", "see https://github.com/owner/repo/releases/tag/v1.2.3",
       "github.com/owner/repo/releases/tag/v1.2.3"},
      {"versioned PostgreSQL docs path",
       "see https://www.postgresql.org/docs/16/explicit-locking.html", "postgresql.org/docs/16/"},
      {"provider version", "reached through Postgrex 0.22.4 only", "Postgrex 0.22.4"},
      {"provider version", "the `ecto_sql` 3.14.0 Repo", "`ecto_sql` 3.14.0"},
      {"provider version", "Ecto SQL 3.15.0 transactions", "Ecto SQL 3.15.0"},
      {"provider version", "DBConnection 2.10.2 raises", "DBConnection 2.10.2"},
      {"provider version", "transport is Finch 0.24.0", "Finch 0.24.0"},
      {"provider version", "pinned req@0.7.5 steps", "req@0.7.5"},
      {"provider version", "the added Need is the telemetry library (1.4.3)",
       "telemetry library (1.4.3"},
      {"provider version", "reached through Postgrex (0.23.0) only", "Postgrex (0.23.0"},
      {"provider version", "on Elixir v1.20 only", "Elixir v1.20"},
      {"provider version", "PUC Lua 5.5.1 process", "Lua 5.5.1"},
      {"provider version", "pinned OTP29.1.2 semantics", "OTP29.1.2"},
      {"provider version", "Pgvector0.4.2 float32 encoding", "Pgvector0.4.2"},
      {"provider version", "the ecto_sql3.15.0 transactions", "ecto_sql3.15.0"},
      {"provider revision", "compiled by Cure commit 20824806 here", "Cure commit 20824806"},
      {"provider revision", "built by `cure` `208248063d64e621782cd26dd30698ee42850a89`",
       "`cure` `208248063d64e621782cd26dd30698ee42850a89`"},
      {"provider revision", "pinned to revision `#{@lua_revision}`", @lua_revision},
      {"provider revision", "native == at #{@cure_prefix} stays neutral", @cure_prefix},
      {"provider revision", "built at Cure fork commit 20824806", "Cure fork commit 20824806"},
      {"provider revision", "pinned as Cure@20824806", "Cure@20824806"},
      {"provider revision", "built from lua-source 20824806", "lua-source 20824806"},
      # A revision other than today's pin, in parentheses or brackets after the name.
      {"provider revision", "Pinned Cure (`20824806…`, a fork) compilation", "Cure (`20824806"},
      {"provider revision", "built from Lua [7a1b2c3d] sources", "Lua [7a1b2c3d"},
      {"provider version", "uses Postgrex `0.23.0` here", "Postgrex `0.23.0"},
      {"versioned hex.pm package path", "see https://hex.pm/packages/other/1.2.3",
       "hex.pm/packages/other/1.2.3"},
      {"pinned dependency tuple", ~s(add {:req_llm, "== 1.32.0"} to deps), ~s({:req_llm, "== 1.32)},
      {"pinned dependency tuple", ~s(add {:jason, "~> 1.4"} to deps), ~s({:jason, "~> 1.4)},
      {"locked package checksum", "Hex checksum `#{@lock_checksum}`", @lock_checksum}
    ]

    test "every rule rejects a planted version in every checked place", %{guard: guard} do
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

    test "standards, non-provider products, non-provider SHAs, other kinds and Changes pass",
         %{guard: guard} do
      allowed = [
        "RFC 9110, HTTP/1.1, TLS 1.3, OAuth 2.0, JSON-RPC 2.0, MCP 2025-11-25 and OpenSSL 3.5",
        "PostgreSQL 16 or later; measured on PostgreSQL 19.0",
        "the pgvector PostgreSQL extension (0.8.x or later)",
        "OTP29 and jose1 are labels, not versions; the Cure (fork) compilation",
        "openai/openai-openapi commit 59f5565459caae84f43c49a738248cf2b268a70f",
        "copied from repository baseline `2b3c3fc763eb8eef0d4d4cfbe694098ea83de217`",
        "https://hexdocs.pm/elixir/GenServer.html and https://github.com/cure-lang/cure-lang",
        "https://www.postgresql.org/docs/current/explicit-locking.html",
        "https://github.com/cure-lang/cure-lang/blob/HEAD/lib/cure.ex",
        "library: \"floki <pinned version>\"; the pinned cure, elixir and otp providers",
        "policy version 4, schema version 1.2 and a 1,048,576-byte bound",
        "Cure effaced the tag; zz#{@cure_prefix}zz and #{@cure_prefix}ab are other tokens",
        "{:req_llm, \"== <pinned version>\"} and the pinned `ex_mcp`"
      ]

      for text <- allowed, path <- Enum.map(version_places(), &elem(&1, 1)) -- [:readme] do
        assert :ok ==
                 Elzoo.Registry.validate_version_free!(version_piece([{path, text}]), "", guard)
      end

      other_kinds =
        version_piece([
          {["grounding"],
           [
             %{"kind" => "type", "file" => "a.ex", "claim" => "Cure 0.40.0 type-checks it"},
             %{"kind" => "test", "file" => "a_test.exs", "claim" => "at 20824806 Postgrex 0.22.4"},
             %{"kind" => "assumption", "claim" => "https://hexdocs.pm/jason/1.4.5/Jason.html"}
           ]}
        ])

      readme = """
      # core/sample

      #{Enum.join(allowed, "\n")}

      ## Changes

      - Moved from PUC Lua 5.4.9 (revision `312b9efaa1061c2c4cad08554dbc1351c3270eef`) to
        Lua 5.5.1, Postgrex 0.23.0 and https://hexdocs.pm/jason/1.4.5/Jason.html.

      ### Older

      - Cure commit 20824806, OTP29.1.2.
      """

      assert :ok == Elzoo.Registry.validate_version_free!(other_kinds, readme, guard)

      error =
        assert_raise ArgumentError, fn ->
          Elzoo.Registry.validate_version_free!(
            other_kinds,
            readme <> "\n## Usage\n\nCall it on Oban 2.24.2.\n",
            guard
          )
        end

      assert error.message =~ ~s(provider version in core/sample README.md line 28: "Oban 2.24.2")
    end

    test "the registry loader applies the guard to manifests and READMEs" do
      root = fixture()
      manifest = "pieces/integration/json/piece.json"
      readme = Path.join(root, "pieces/integration/json/README.md")
      original = File.read!(Path.join(root, manifest))

      change_json(root, manifest, fn piece ->
        Map.update!(piece, "grounding", fn claims ->
          Enum.map(claims, fn claim ->
            if claim["kind"] == "upstream",
              do: Map.put(claim, "reference", "https://hexdocs.pm/jason/1.4.5/Jason.html"),
              else: claim
          end)
        end)
      end)

      assert_raise ArgumentError,
                   ~r/versioned hexdocs.pm path in integration\/json piece.json grounding\[\d+\].reference/,
                   fn -> Elzoo.Registry.load!(root) end

      File.write!(Path.join(root, manifest), original)
      File.write!(readme, File.read!(readme) <> "\nEncoded by Jason 1.4.5.\n")

      assert_raise ArgumentError,
                   ~r/provider version in integration\/json README.md line \d+: "Jason 1.4.5"/,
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

  test "a provider reference names its own package and pinned version or revision" do
    check = fn id, reference ->
      Elzoo.Registry.validate_provider!(
        @root,
        {id, Map.put(@providers[id], "reference", reference)}
      )
    end

    version = &@providers[&1]["version"]
    revision = &@providers[&1]["revision"]
    repository = &String.replace_suffix(@providers[&1]["url"], ".git", "")
    zeros = String.duplicate("0", 40)
    # 0.0.0 and an all-zero revision can never be a real pin.
    for {id, reference, expected} <- [
          {"jason", "https://hexdocs.pm/jason/0.0.0/Jason.html", ~r/pinned version: jason/},
          {"jason", "https://hexdocs.pm/jason/Jason.html", ~r/pinned version: jason/},
          {"jason", "https://hexdocs.pm/jason/#{version.("jason")}.1/", ~r/pinned version: jason/},
          {"jason", "https://hexdocs.pm/jason/#{version.("jason")}/Jason.html?v=1",
           ~r/pinned version: jason/},
          # The pin must be in the path: a fragment is not read, a query is refused.
          {"jason", "https://hexdocs.pm/jason/Jason.html##{version.("jason")}",
           ~r/pinned version: jason/},
          {"jason", "https://hexdocs.pm/jason/#{version.("jason")}/Jason.html?v=1#decode/2",
           ~r/pinned version: jason/},
          {"jason", "https://github.com/michalmuskala/jason", ~r/pinned version: jason/},
          # A repository tag does not tie the version to the package: any repository can carry it.
          {"jason", "https://github.com/michalmuskala/jason/tree/v#{version.("jason")}",
           ~r/pinned version: jason/},
          {"fuse", "https://github.com/jlouis/fuse/tree/#{version.("fuse")}",
           ~r/pinned version: fuse/},
          {"fuse", "https://github.com/someone/other/tree/#{version.("fuse")}",
           ~r/pinned version: fuse/},
          {"jason", "https://hexdocs.pm/other/#{version.("jason")}/Other.html",
           ~r/names another package: jason/},
          {"jason", "https://hexdocs.pm/jasonx/#{version.("jason")}/",
           ~r/names another package: jason/},
          {"ranch", "https://hex.pm/packages/ranch/0.0.0", ~r/pinned version: ranch/},
          {"ranch", "https://hex.pm/packages/ranch/#{version.("ranch")}/extra",
           ~r/pinned version: ranch/},
          {"ranch", "https://hex.pm/packages/other/#{version.("ranch")}",
           ~r/names another package: ranch/},
          {"elixir", "https://hexdocs.pm/elixir/0.0.0/", ~r/pinned version: elixir/},
          {"elixir", "https://hexdocs.pm/elixir/", ~r/pinned version: elixir/},
          {"otp", "https://github.com/erlang/otp", ~r/pinned version: otp/},
          {"otp", "https://hexdocs.pm/stdlib/", ~r/names another package: otp/},
          {"cure", "#{repository.("cure")}/tree/#{zeros}", ~r/pinned revision: cure/},
          # The revision anywhere but as the ref of the locked repository does not pin it.
          {"cure", "#{repository.("cure")}##{revision.("cure")}", ~r/pinned revision: cure/},
          {"cure", "#{repository.("cure")}?ref=#{revision.("cure")}", ~r/pinned revision: cure/},
          {"cure", "#{repository.("cure")}/blob/main/lib/cure.ex##{revision.("cure")}",
           ~r/pinned revision: cure/},
          {"cure", "#{repository.("cure")}/blob/#{revision.("cure")}/lib/cure.ex?plain=1#L10",
           ~r/pinned revision: cure/},
          {"cure", "#{repository.("cure")}/tree/main/#{revision.("cure")}",
           ~r/pinned revision: cure/},
          {"cure", "#{repository.("cure")}/tree/#{revision.("cure")}0", ~r/pinned revision: cure/},
          {"cure", "https://github.com/someone/cure-lang/tree/#{revision.("cure")}",
           ~r/pinned revision: cure/},
          {"yamerl", "https://github.com/yakaz/yamerl/tree/#{revision.("yamerl")}",
           ~r/pinned revision: yamerl/},
          {"lua_source", repository.("lua_source"), ~r/pinned revision: lua_source/}
        ] do
      assert_raise ArgumentError, expected, fn -> check.(id, reference) end
    end

    for {id, reference} <- [
          {"fuse", "https://hex.pm/packages/fuse/#{version.("fuse")}"},
          {"ranch", "https://hex.pm/packages/ranch/#{version.("ranch")}/"},
          {"jason", "https://hexdocs.pm/jason/#{version.("jason")}/Jason.html"},
          {"elixir", "https://hexdocs.pm/elixir/#{version.("elixir")}/GenServer.html"},
          {"otp", "https://www.erlang.org/doc/apps/erts/"},
          {"cure", "#{repository.("cure")}/commit/#{revision.("cure")}"},
          {"cure", "#{repository.("cure")}/blob/#{revision.("cure")}/lib/cure.ex"},
          # A fragment after a checked path is an anchor in the pinned page or file.
          {"jason", "https://hexdocs.pm/jason/#{version.("jason")}/Jason.html#decode/2"},
          {"cure", "#{repository.("cure")}/blob/#{revision.("cure")}/lib/cure.ex#L10"},
          {"ranch", "https://hex.pm/packages/ranch/#{version.("ranch")}#versions"},
          {"lua_source", "#{repository.("lua_source")}/tree/#{revision.("lua_source")}"}
        ] do
      check.(id, reference)
    end

    root = fixture()

    change_json(
      root,
      "registry/providers.json",
      &put_in(&1, ["providers", "jason", "reference"], "https://hexdocs.pm/jason/0.0.0/")
    )

    assert_raise ArgumentError, ~r/pinned version: jason/, fn -> Elzoo.Registry.load!(root) end
  end
end
