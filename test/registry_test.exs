defmodule Elzoo.RegistryTest do
  use ExUnit.Case, async: true
  @root File.cwd!()

  test "compiled Piece references stay in their declared closure" do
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
end
