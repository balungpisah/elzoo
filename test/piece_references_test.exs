defmodule Elzoo.PieceReferencesTest do
  use ExUnit.Case, async: true

  alias Elzoo.PieceReferences

  setup do
    root = Path.join(System.tmp_dir!(), "elzoo-references-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    compile(root, "y/lib/y.ex", """
    defmodule ReferenceFixture.Y do
      @callback f() :: term()
      def f, do: :ok
    end
    """)

    compile(root, "root.ex", """
    defmodule ReferenceFixture.Root do
      @type t :: term()
      def f, do: :ok
    end
    """)

    entries = %{
      "x" => piece("x", ["lib/x.ex"]),
      "y" => piece("y", ["lib/y.ex"]) |> Map.put("applications", ["crypto"]),
      "z" => piece("z", ["lib/z.ex"], ["y"]) |> Map.put("providers", ["http"])
    }

    registry = %{root: root, entries: entries, providers: %{"http" => %{"package" => "req"}}}
    %{root: root, registry: registry}
  end

  test "checks calls, captures, apply targets, compound literals and attributes", ctx do
    for body <- [
          "def f, do: ReferenceFixture.Y.f()",
          "def f, do: &ReferenceFixture.Y.f/0",
          ~S|def f, do: apply(:"Elixir.ReferenceFixture.Y", :f, [])|,
          "def f, do: [%{module: ReferenceFixture.Y}]",
          "@behaviour ReferenceFixture.Y\ndef f, do: :ok"
        ] do
      source = "defmodule ReferenceFixture.X do\n#{body}\nend"
      compile(ctx.root, "x/lib/x.ex", source)

      assert_raise ArgumentError,
                   ~r/x: ReferenceFixture.X references ReferenceFixture.Y \(outside Piece closure\)/,
                   fn -> PieceReferences.check!(ctx.registry, ctx.root) end

      discard(ctx.root, ReferenceFixture.X)

      compile(
        ctx.root,
        "z/lib/z.ex",
        String.replace(source, "ReferenceFixture.X", "ReferenceFixture.Z")
      )

      assert :ok = PieceReferences.check!(ctx.registry, ctx.root)
      discard(ctx.root, ReferenceFixture.Z)
    end
  end

  test "reports root and application violations together", ctx do
    compile(ctx.root, "x/lib/x.ex", """
    defmodule ReferenceFixture.X do
      def root, do: ReferenceFixture.Root.f()
      def crypto, do: :crypto.hash(:sha256, "")
      def provider, do: Jason.encode!(:ok)
    end
    """)

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(ctx.registry, ctx.root) end
    assert error.message =~ "x: ReferenceFixture.X references ReferenceFixture.Root (root module)"
    assert error.message =~ "x: ReferenceFixture.X references :crypto (undeclared application)"
    assert error.message =~ "x: ReferenceFixture.X references :jason (undeclared application)"
  end

  test "catches undeclared applications via external captures and dynamic apply", ctx do
    for {body, expected} <- [
          {"def f, do: &:crypto.hash/2", ":crypto (undeclared application)"},
          {"def f, do: &Jason.encode!/1", ":jason (undeclared application)"},
          {"def f, do: apply(Jason, :encode!, [:ok])", ":jason (undeclared application)"}
        ] do
      compile(ctx.root, "x/lib/x.ex", "defmodule ReferenceFixture.X do\n#{body}\nend")

      error = assert_raise ArgumentError, fn -> PieceReferences.check!(ctx.registry, ctx.root) end
      assert error.message =~ expected
      discard(ctx.root, ReferenceFixture.X)
    end
  end

  test "allows inherited OTP apps, the baseline and a provider's transitive dependency", ctx do
    compile(ctx.root, "z/lib/z.ex", """
    defmodule ReferenceFixture.Z do
      require Logger
      @moduledoc "ReferenceFixture.Root"
      @spec describe(ReferenceFixture.Root.t()) :: term()
      def describe(value), do: :erlang.term_to_binary(value)
      def crypto, do: :crypto.hash(:sha256, "")
      def log, do: Logger.info("fixture")
      def provider, do: NimbleOptions.validate([], [])
    end
    """)

    assert :ok = PieceReferences.check!(ctx.registry, ctx.root)
  end

  test "refuses a module with two owners", ctx do
    File.mkdir_p!(Path.join(ctx.root, "x/cure"))
    File.write!(Path.join(ctx.root, "x/cure/shared.cure"), "mod ReferenceFixture.Shared\n")
    compile(ctx.root, "y/lib/y.ex", ~s(defmodule :"Cure.ReferenceFixture.Shared" do\nend))
    registry = update_in(ctx.registry, [:entries, "x", "files"], &["cure/shared.cure" | &1])

    assert_raise ArgumentError,
                 ~r/x: :"Cure.ReferenceFixture.Shared" references "y" \(duplicate ownership\)/,
                 fn -> PieceReferences.check!(registry, ctx.root) end
  end

  test "rejects a Piece module reached only through another dependency", ctx do
    registry = put_in(ctx.registry, [:entries, "w"], piece("w", ["lib/w.ex"], ["z"]))

    compile(ctx.root, "w/lib/w.ex", """
    defmodule ReferenceFixture.W do
      def f, do: ReferenceFixture.Y.f()
    end
    """)

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

    assert error.message =~
             "w: ReferenceFixture.W references ReferenceFixture.Y " <>
               "(transitive-only Piece dependency; declare y in dependencies)"

    refute error.message =~ "outside Piece closure"

    direct = put_in(registry, [:entries, "w", "dependencies"], ["z", "y"])
    assert :ok = PieceReferences.check!(direct, ctx.root)
  end

  test "counts a Cure use line as a reference although the BEAM drops it", ctx do
    registry =
      cure_fixture(ctx, """
      mod ReferenceFixture.WCure
        use Std.Option
        use ReferenceFixture.YCure

        fn one() -> Int = 1
      """)

    {:ok, {_, [atoms: atoms]}} =
      :beam_lib.chunks(String.to_charlist(beam_path(ctx.root, "WCure")), [:atoms])

    refute Enum.any?(atoms, &match?({_, :"Cure.ReferenceFixture.YCure"}, &1))

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

    assert error.message =~
             ~s(w: :"Cure.ReferenceFixture.WCure" references :"Cure.ReferenceFixture.YCure" ) <>
               "(transitive-only Piece dependency; declare y in dependencies)"

    outside = put_in(registry, [:entries, "w", "dependencies"], [])
    error = assert_raise ArgumentError, fn -> PieceReferences.check!(outside, ctx.root) end

    assert error.message =~
             ~s(w: :"Cure.ReferenceFixture.WCure" references :"Cure.ReferenceFixture.YCure" ) <>
               "(outside Piece closure)"

    direct = put_in(registry, [:entries, "w", "dependencies"], ["z", "y"])
    assert :ok = PieceReferences.check!(direct, ctx.root)
  end

  test "checks the use imports of a later module that has no BEAM of its own", ctx do
    registry =
      cure_fixture(ctx, """
      mod ReferenceFixture.WFirst
        fn one() -> Int = 1

      mod ReferenceFixture.WSecond
        use ReferenceFixture.YCure

        fn two() -> Int = 2
      """)

    # The Cure build writes one BEAM per file, named after its first module.
    assert File.regular?(beam_path(ctx.root, "WFirst"))
    refute File.exists?(beam_path(ctx.root, "WSecond"))

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

    assert error.message =~
             ~s(w: :"Cure.ReferenceFixture.WSecond" references :"Cure.ReferenceFixture.YCure" ) <>
               "(transitive-only Piece dependency; declare y in dependencies)"

    direct = put_in(registry, [:entries, "w", "dependencies"], ["z", "y"])
    assert :ok = PieceReferences.check!(direct, ctx.root)
  end

  for {form, source, compile?} <- [
        {"public use", "mod ReferenceFixture.WCure\n  public use ReferenceFixture.YCure\n", true},
        {"aliased use", "mod ReferenceFixture.WCure\n  use ReferenceFixture.YCure as Y\n", true},
        # The pinned compiler refuses this sample; the parser reads the form.
        {"selective use", "mod ReferenceFixture.WCure\n  use ReferenceFixture.YCure.{f, g}\n",
         false}
      ] do
    test "counts a Cure #{form} as a reference", ctx do
      source = unquote(source) <> "\n  fn one() -> Int = 1\n"
      registry = cure_fixture(ctx, source, unquote(compile?))
      error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

      assert error.message =~
               ~s(w: :"Cure.ReferenceFixture.WCure" references :"Cure.ReferenceFixture.YCure" ) <>
                 "(transitive-only Piece dependency; declare y in dependencies)"
    end
  end

  test "ignores use text in Cure comments and string literals", ctx do
    registry =
      cure_fixture(ctx, """
      mod ReferenceFixture.WCure
        # use ReferenceFixture.YCure
        fn s() -> String = "
        use ReferenceFixture.YCure
        "
      """)

    assert :ok = PieceReferences.check!(registry, ctx.root)
  end

  test "refuses a Cure source that declares no parsable module", ctx do
    write(ctx.root, "w/cure/w.cure", "mod ReferenceFixture.WCure\n  fn f( = 1\n")
    registry = put_in(ctx.registry, [:entries, "w"], piece("w", ["cure/w.cure"]))

    assert_raise ArgumentError, ~r/Cure source declares no parsable module: .*w\.cure/, fn ->
      PieceReferences.check!(registry, ctx.root)
    end
  end

  # Piece y owns a Cure module and Piece w (dependencies: z, which depends on y)
  # owns the given source. Both compile with the real Cure build unless
  # compile? is false; then only y has a BEAM.
  defp cure_fixture(ctx, w_source, compile? \\ true) do
    write(ctx.root, "y/cure/y.cure", "mod ReferenceFixture.YCure\n  fn f() -> Int = 1\n")
    write(ctx.root, "w/cure/w.cure", w_source)
    compile_cure(ctx.root, ["y/cure/y.cure"] ++ if(compile?, do: ["w/cure/w.cure"], else: []))

    ctx.registry
    |> update_in([:entries, "y", "files"], &["cure/y.cure" | &1])
    |> put_in([:entries, "w"], piece("w", ["cure/w.cure"], ["z"]))
  end

  # As Mix.Tasks.Compile.Cure does: one Cure.Compiler.compile_file/2 call per
  # source file, with every Cure directory as a source root.
  defp compile_cure(root, files) do
    roots = files |> Enum.map(&Path.join(root, Path.dirname(&1))) |> Enum.uniq()

    for file <- files do
      assert {:ok, module, _} =
               Cure.Compiler.compile_file(Path.join(root, file),
                 output_dir: root,
                 source_roots: roots,
                 emit_events: false
               )

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
      end)
    end
  end

  defp beam_path(root, name), do: Path.join(root, "Cure.ReferenceFixture.#{name}.beam")

  defp discard(root, module) do
    File.rm!(Path.join(root, Atom.to_string(module) <> ".beam"))
    :code.purge(module)
    :code.delete(module)
  end

  defp write(root, file, content) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp piece(id, files, dependencies \\ []) do
    %{
      "id" => id,
      "status" => "ready",
      "directory" => id,
      "files" => files,
      "dependencies" => dependencies,
      "providers" => []
    }
  end

  defp compile(root, file, source) do
    for {module, beam} <- Code.compile_string(source, Path.join(root, file)) do
      File.write!(Path.join(root, Atom.to_string(module) <> ".beam"), beam)

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
      end)
    end
  end
end
