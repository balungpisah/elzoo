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

  # Each row compiles with the real Cure build and leaves no reference to the
  # imported module in the BEAM.
  for {form, source, targets} <- [
        {"public use", "mod ReferenceFixture.WCure\n  public use ReferenceFixture.YCure\n",
         ["YCure"]},
        {"aliased use", "mod ReferenceFixture.WCure\n  use ReferenceFixture.YCure as Y\n",
         ["YCure"]},
        {"grouped use of one module",
         "mod ReferenceFixture.WCure\n  use ReferenceFixture.{YCure}\n", ["YCure"]},
        {"grouped use of two modules",
         "mod ReferenceFixture.WCure\n  use ReferenceFixture.{YCure, YMore}\n", ["YCure", "YMore"]},
        {"use outside a module",
         "use ReferenceFixture.YCure\nmod ReferenceFixture.WCure\n  fn id(x: T) -> Int = x\n",
         ["YCure"]},
        {"qualified type without use",
         "mod ReferenceFixture.WCure\n  fn id(x: ReferenceFixture.YCure.T) -> Int = x\n", ["YCure"]}
      ] do
    test "counts a Cure #{form} as a reference", ctx do
      registry = cure_fixture(ctx, unquote(source) <> "\n  fn one() -> Int = 1\n")

      {:ok, {_, [atoms: atoms]}} =
        :beam_lib.chunks(String.to_charlist(beam_path(ctx.root, "WCure")), [:atoms])

      error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

      for target <- unquote(targets) do
        module = String.to_atom("Cure.ReferenceFixture.#{target}")
        refute Enum.any?(atoms, &(elem(&1, 1) == module))

        assert error.message =~
                 ~s(w: :"Cure.ReferenceFixture.WCure" references :"Cure.ReferenceFixture.#{target}" ) <>
                   "(transitive-only Piece dependency; declare y in dependencies)"
      end

      direct = put_in(registry, [:entries, "w", "dependencies"], ["z", "y"])
      assert :ok = PieceReferences.check!(direct, ctx.root)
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

  test "refuses a Cure module that two Pieces declare, also without a BEAM", ctx do
    registry =
      cure_fixture(
        ctx,
        "mod ReferenceFixture.WFirst\n  fn one() -> Int = 1\n\nmod ReferenceFixture.Shared\n  fn two() -> Int = 2\n"
      )

    write(
      ctx.root,
      "x/cure/x.cure",
      "mod ReferenceFixture.XFirst\n  fn one() -> Int = 1\n\nmod ReferenceFixture.Shared\n  fn two() -> Int = 2\n"
    )

    compile_cure(ctx.root, ["x/cure/x.cure"])
    registry = update_in(registry, [:entries, "x", "files"], &["cure/x.cure" | &1])
    refute File.exists?(beam_path(ctx.root, "Shared"))

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

    assert error.message =~
             ~s(w: :"Cure.ReferenceFixture.Shared" references "x" \(duplicate ownership\))

    assert error.message =~
             ~s(x: :"Cure.ReferenceFixture.Shared" references "w" \(duplicate ownership\))
  end

  test "refuses a Cure source that declares no parsable module", ctx do
    write(ctx.root, "w/cure/w.cure", "mod ReferenceFixture.WCure\n  fn f( = 1\n")
    registry = put_in(ctx.registry, [:entries, "w"], piece("w", ["cure/w.cure"]))

    assert_raise ArgumentError, ~r/Cure source declares no parsable module: .*w\.cure/, fn ->
      PieceReferences.check!(registry, ctx.root)
    end
  end

  # Each compile-time form leaves no reference to the macro/helper module in the
  # emitted BEAM atom table, so only source compile-time inspection catches it.
  for {label, template} <- [
        {"use", "use Y_MOD"},
        {"aliased use", "alias Y_MOD, as: YM\n  use YM"},
        {"module-level macro import",
         "import Y_MOD, only: [const_answer: 0]\n  def f, do: const_answer()"},
        {"function-scoped macro import",
         "def f do\n    import Y_MOD, only: [const_answer: 0]\n    const_answer()\n  end"},
        {"module-level require", "require Y_MOD\n  def f, do: Y_MOD.const_answer()"},
        {"function-scoped aliased require",
         "def f do\n    require Y_MOD, as: YM\n    YM.const_answer()\n  end"},
        {"module-body attribute call", "@val Y_MOD.compute()\n  def f, do: @val"},
        {"aliased module-body attribute call",
         "alias Y_MOD, as: YM\n  @val YM.compute()\n  def f, do: @val"},
        {"module-body comprehension",
         "for item <- Y_MOD.items() do\n    def item(unquote(item)), do: unquote(item)\n  end"},
        {"def-body unquote", "def answer, do: unquote(Y_MOD.compute())"},
        {"comprehension def-body unquote",
         "for k <- [:a] do\n    def get(unquote(k)), do: unquote(Y_MOD.compute())\n  end"},
        {"before_compile hook", "@before_compile Y_MOD"},
        {"module-body alias held in attribute",
         "@helper Y_MOD\n  @val @helper.compute()\n  def f, do: @val"}
      ] do
    test "catches Elixir compile-time #{label} even when the BEAM drops the target module", ctx do
      tag = System.unique_integer([:positive])
      y_name = "ReferenceFixture.YMacros#{tag}"
      w_name = "ReferenceFixture.WCompile#{tag}"
      y_mod = Module.concat([ReferenceFixture, :"YMacros#{tag}"])
      w_mod = Module.concat([ReferenceFixture, :"WCompile#{tag}"])

      y_source = """
      defmodule #{y_name} do
        defmacro __using__(_opts), do: quote(do: def(used_answer, do: 42))
        defmacro const_answer, do: 42
        defmacro __before_compile__(_env), do: quote(do: def(hook_answer, do: 42))
        def compute, do: 42
        def items, do: [:one, :two]
      end
      """

      write_and_compile(ctx.root, "y/lib/y_macros_#{tag}.ex", y_source)

      w_source = """
      defmodule #{w_name} do
        #{String.replace(unquote(template), "Y_MOD", y_name)}
      end
      """

      write_and_compile(ctx.root, "w/lib/w_compile_#{tag}.ex", w_source)

      {:ok, {_, [atoms: atoms]}} =
        :beam_lib.chunks(
          String.to_charlist(Path.join(ctx.root, Atom.to_string(w_mod) <> ".beam")),
          [:atoms]
        )

      refute Enum.any?(atoms, &(elem(&1, 1) == y_mod))

      registry =
        ctx.registry
        |> update_in([:entries, "y", "files"], &["lib/y_macros_#{tag}.ex" | &1])
        |> put_in([:entries, "w"], piece("w", ["lib/w_compile_#{tag}.ex"], ["z"]))

      error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end

      assert error.message =~
               "w: #{inspect(w_mod)} references #{inspect(y_mod)} " <>
                 "(transitive-only Piece dependency; declare y in dependencies)"

      outside = put_in(registry, [:entries, "w", "dependencies"], [])
      error = assert_raise ArgumentError, fn -> PieceReferences.check!(outside, ctx.root) end

      assert error.message =~
               "w: #{inspect(w_mod)} references #{inspect(y_mod)} (outside Piece closure)"

      direct = put_in(registry, [:entries, "w", "dependencies"], ["z", "y"])
      assert :ok = PieceReferences.check!(direct, ctx.root)
    end
  end

  test "catches undeclared OTP and provider applications evaluated at compile time", ctx do
    tag = System.unique_integer([:positive])
    x_crypto = Module.concat([ReferenceFixture, :"XCryptoCompile#{tag}"])
    x_jason = Module.concat([ReferenceFixture, :"XJasonCompile#{tag}"])
    y_crypto = Module.concat([ReferenceFixture, :"YCryptoCompile#{tag}"])
    z_jason = Module.concat([ReferenceFixture, :"ZJasonCompile#{tag}"])

    crypto_body = """
      @digest :crypto.hash(:sha256, "abc")
      def digest, do: @digest
    """

    write_and_compile(
      ctx.root,
      "x/lib/x_crypto_#{tag}.ex",
      "defmodule #{inspect(x_crypto)} do\n#{crypto_body}\nend\n"
    )

    {:ok, {_, [atoms: crypto_atoms]}} =
      :beam_lib.chunks(
        String.to_charlist(Path.join(ctx.root, Atom.to_string(x_crypto) <> ".beam")),
        [:atoms]
      )

    refute Enum.any?(crypto_atoms, &(elem(&1, 1) == :crypto))

    registry = update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_crypto_#{tag}.ex" | &1])
    error = assert_raise ArgumentError, fn -> PieceReferences.check!(registry, ctx.root) end
    assert error.message =~ "x: #{inspect(x_crypto)} references :crypto (undeclared application)"

    write_and_compile(
      ctx.root,
      "y/lib/y_crypto_#{tag}.ex",
      "defmodule #{inspect(y_crypto)} do\n#{crypto_body}\nend\n"
    )

    y_registry =
      update_in(ctx.registry, [:entries, "y", "files"], &["lib/y_crypto_#{tag}.ex" | &1])

    assert :ok = PieceReferences.check!(y_registry, ctx.root)

    jason_body = """
      @encoded Jason.encode!(%{ok: true})
      def encoded, do: @encoded
    """

    write_and_compile(
      ctx.root,
      "x/lib/x_jason_#{tag}.ex",
      "defmodule #{inspect(x_jason)} do\n#{jason_body}\nend\n"
    )

    {:ok, {_, [atoms: jason_atoms]}} =
      :beam_lib.chunks(
        String.to_charlist(Path.join(ctx.root, Atom.to_string(x_jason) <> ".beam")),
        [:atoms]
      )

    refute Enum.any?(jason_atoms, &(elem(&1, 1) == Jason))

    x_jason_registry =
      update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_jason_#{tag}.ex" | &1])

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(x_jason_registry, ctx.root) end
    assert error.message =~ "x: #{inspect(x_jason)} references :jason (undeclared application)"

    write_and_compile(
      ctx.root,
      "z/lib/z_jason_#{tag}.ex",
      "defmodule #{inspect(z_jason)} do\n#{jason_body}\nend\n"
    )

    z_registry =
      update_in(ctx.registry, [:entries, "z", "files"], &["lib/z_jason_#{tag}.ex" | &1])

    assert :ok = PieceReferences.check!(z_registry, ctx.root)
  end

  for {label, body} <- [
        {"aliased Erlang module",
         "alias :crypto, as: Crypto\n  @digest Crypto.hash(:sha256, \"abc\")\n  def digest, do: @digest"},
        {"unpiped apply/3",
         "@digest apply(:crypto, :hash, [:sha256, \"abc\"])\n  def digest, do: @digest"},
        {"piped apply/3",
         "@digest :crypto |> apply(:hash, [:sha256, \"abc\"])\n  def digest, do: @digest"},
        {"piped Kernel.apply/3",
         "@digest :crypto |> Kernel.apply(:hash, [:sha256, \"abc\"])\n  def digest, do: @digest"},
        {"piped :erlang.apply/3",
         "@digest :crypto |> :erlang.apply(:hash, [:sha256, \"abc\"])\n  def digest, do: @digest"}
      ] do
    test "checks compile-time #{label} against declared OTP applications", ctx do
      tag = System.unique_integer([:positive])
      x_mod = Module.concat([ReferenceFixture, :"XCryptoForm#{tag}"])
      y_mod = Module.concat([ReferenceFixture, :"YCryptoForm#{tag}"])

      write_and_compile(
        ctx.root,
        "x/lib/x_crypto_form_#{tag}.ex",
        "defmodule #{inspect(x_mod)} do\n  #{unquote(body)}\nend\n"
      )

      {:ok, {_, [atoms: atoms]}} =
        :beam_lib.chunks(
          String.to_charlist(Path.join(ctx.root, Atom.to_string(x_mod) <> ".beam")),
          [:atoms]
        )

      refute Enum.any?(atoms, &(elem(&1, 1) == :crypto))

      x_registry =
        update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_crypto_form_#{tag}.ex" | &1])

      error = assert_raise ArgumentError, fn -> PieceReferences.check!(x_registry, ctx.root) end
      assert error.message =~ "x: #{inspect(x_mod)} references :crypto (undeclared application)"

      write_and_compile(
        ctx.root,
        "y/lib/y_crypto_form_#{tag}.ex",
        "defmodule #{inspect(y_mod)} do\n  #{unquote(body)}\nend\n"
      )

      y_registry =
        update_in(ctx.registry, [:entries, "y", "files"], &["lib/y_crypto_form_#{tag}.ex" | &1])

      assert :ok = PieceReferences.check!(y_registry, ctx.root)
    end
  end

  test "ignores doc/typespec references and bare alias while rejecting compile-time root calls",
       ctx do
    tag = System.unique_integer([:positive])
    z_mod = Module.concat([ReferenceFixture, :"ZDocs#{tag}"])
    x_mod = Module.concat([ReferenceFixture, :"XRootCompile#{tag}"])

    write_and_compile(ctx.root, "z/lib/z_docs_#{tag}.ex", """
    defmodule #{inspect(z_mod)} do
      alias ReferenceFixture.Root
      @moduledoc "ReferenceFixture.Root"
      @doc "Documents ReferenceFixture.Root"
      @type wrapped :: Root.t()
      @spec describe(Root.t()) :: term()
      def describe(value), do: :erlang.term_to_binary(value)
    end
    """)

    z_registry = update_in(ctx.registry, [:entries, "z", "files"], &["lib/z_docs_#{tag}.ex" | &1])
    assert :ok = PieceReferences.check!(z_registry, ctx.root)

    write_and_compile(ctx.root, "x/lib/x_root_#{tag}.ex", """
    defmodule #{inspect(x_mod)} do
      @val ReferenceFixture.Root.f()
      def val, do: @val
    end
    """)

    {:ok, {_, [atoms: atoms]}} =
      :beam_lib.chunks(
        String.to_charlist(Path.join(ctx.root, Atom.to_string(x_mod) <> ".beam")),
        [:atoms]
      )

    refute Enum.any?(atoms, &(elem(&1, 1) == ReferenceFixture.Root))

    x_registry = update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_root_#{tag}.ex" | &1])
    error = assert_raise ArgumentError, fn -> PieceReferences.check!(x_registry, ctx.root) end
    assert error.message =~ "x: #{inspect(x_mod)} references ReferenceFixture.Root (root module)"
  end

  test "allows compile-time Mix checks absent from BEAM while still rejecting runtime Mix", ctx do
    tag = System.unique_integer([:positive])
    ok_mod = Module.concat([ReferenceFixture, :"XMixCompile#{tag}"])
    bad_mod = Module.concat([ReferenceFixture, :"XMixRuntime#{tag}"])

    write_and_compile(ctx.root, "x/lib/x_mix_compile_#{tag}.ex", """
    defmodule #{inspect(ok_mod)} do
      @in_test (if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) do
                  Mix.env() == :test
                else
                  false
                end)
      def in_test, do: @in_test
    end
    """)

    ok_registry =
      update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_mix_compile_#{tag}.ex" | &1])

    assert :ok = PieceReferences.check!(ok_registry, ctx.root)

    write_and_compile(ctx.root, "x/lib/x_mix_runtime_#{tag}.ex", """
    defmodule #{inspect(bad_mod)} do
      def runtime_env, do: Mix.env()
    end
    """)

    bad_registry =
      update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_mix_runtime_#{tag}.ex" | &1])

    error = assert_raise ArgumentError, fn -> PieceReferences.check!(bad_registry, ctx.root) end
    assert error.message =~ "x: #{inspect(bad_mod)} references :mix (undeclared application)"
  end

  test "allows defimpl for built-in protocol targets and multi-segment nested defmodule aliases",
       ctx do
    tag = System.unique_integer([:positive])
    proto_mod = Module.concat([ReferenceFixture, :"XProto#{tag}"])
    outer_mod = Module.concat([ReferenceFixture, :"XOuter#{tag}"])

    write_and_compile(ctx.root, "x/lib/x_proto_#{tag}.ex", """
    defprotocol #{inspect(proto_mod)} do
      def describe(value)
    end

    defimpl #{inspect(proto_mod)}, for: Any do
      def describe(_value), do: :any
    end

    defmodule #{inspect(outer_mod)} do
      defmodule Sub.Inner do
        def value, do: :ok
      end

      @nested Sub.Inner.value()
      def nested, do: @nested
    end
    """)

    registry =
      update_in(ctx.registry, [:entries, "x", "files"], &["lib/x_proto_#{tag}.ex" | &1])

    assert :ok = PieceReferences.check!(registry, ctx.root)
  end

  test "refuses an unparsable Elixir source file", ctx do
    write(ctx.root, "w/lib/w.ex", "defmodule ReferenceFixture.Broken do\n  def f(\n")
    registry = put_in(ctx.registry, [:entries, "w"], piece("w", ["lib/w.ex"]))

    assert_raise ArgumentError, ~r/Elixir source is not parsable: .*w\.ex/, fn ->
      PieceReferences.check!(registry, ctx.root)
    end
  end

  # Piece y owns two Cure modules and Piece w (dependencies: z, which depends
  # on y) owns the given source. All compile with the real Cure build.
  defp cure_fixture(ctx, w_source) do
    write(
      ctx.root,
      "y/cure/y.cure",
      "mod ReferenceFixture.YCure\n  type T = Int\n\n  fn f() -> Int = 1\n"
    )

    write(ctx.root, "y/cure/y_more.cure", "mod ReferenceFixture.YMore\n  fn g() -> Int = 2\n")
    write(ctx.root, "w/cure/w.cure", w_source)
    compile_cure(ctx.root, ["y/cure/y.cure", "y/cure/y_more.cure", "w/cure/w.cure"])

    ctx.registry
    |> update_in([:entries, "y", "files"], &["cure/y.cure", "cure/y_more.cure" | &1])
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

  defp write_and_compile(root, file, source) do
    write(root, file, source)
    compile(root, file, source)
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
