# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CompileCureFingerprintTest do
  @moduledoc """
  ELZ-046 negative controls for `Mix.Tasks.Compile.Cure`.

  Each scenario runs the real compiler inside a throwaway Mix project with one
  Cure source. The project carries a unique module name so nothing collides
  with the root application's BEAMs. These are tests over the listed scenarios,
  not a proof that every possible input is fingerprinted.
  """

  use ExUnit.Case, async: false

  @moduletag timeout: 120_000

  setup do
    tag = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "elzoo-cure-fingerprint-#{System.pid()}-#{tag}")
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "cure"))
    # `in_project` changes into the directory; macOS resolves /var to /private/var.
    dir = File.cd!(dir, fn -> File.cwd!() end)
    File.write!(Path.join(dir, ".git"), "gitdir: fixture\n")

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule ElzooCureFingerprintFixture#{tag}.MixProject do
      use Mix.Project

      def project do
        [app: :cure_fingerprint_fixture, version: "0.1.0", compilers: [:cure],
         cure_paths: ["cure"], deps: []]
      end
    end
    """)

    source = Path.join(dir, "cure/fixture.cure")

    File.write!(source, """
    mod Elzoo.FingerprintFixture#{tag}
      fn answer() -> Int = 42
    end
    """)

    module = :"Cure.Elzoo.FingerprintFixture#{tag}"
    ebin = Path.join(dir, "_build/#{Mix.env()}/lib/cure_fingerprint_fixture/ebin")
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(previous_shell)
      :code.purge(module)
      :code.delete(module)
      :code.del_path(String.to_charlist(ebin))
      File.rm_rf!(dir)
    end)

    %{
      dir: dir,
      source: source,
      module: module,
      ebin: ebin,
      manifest: Path.join(ebin, "elzoo.cure.manifest")
    }
  end

  test "a second run with unchanged inputs skips; changed inputs recompile", ctx do
    assert compile(ctx) == :compiled
    assert File.regular?(Path.join(ctx.ebin, "#{ctx.module}.beam"))
    manifest = File.read!(ctx.manifest)
    assert manifest =~ ~r/^elzoo-cure-manifest 2\nfingerprint [0-9a-f]{64}\nmodule Cure\.Elzoo\./

    # Control: nothing changed, so the compiler must skip.
    assert compile(ctx) == :skipped
    assert File.read!(ctx.manifest) == manifest

    # Negative control 1: one edited source recompiles.
    File.write!(ctx.source, File.read!(ctx.source) <> "# touched\n")
    assert compile(ctx) == :compiled
    refute File.read!(ctx.manifest) == manifest
    assert compile(ctx) == :skipped

    # Negative control 2: a corrupted manifest recompiles.
    File.write!(ctx.manifest, "elzoo-cure-manifest 2\nfingerprint not-a-digest\n")
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    # Negative control 3: a version-1 manifest (module names only) recompiles.
    File.write!(ctx.manifest, "#{ctx.module}\n")
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    # Negative control 4: a missing BEAM recompiles even with a matching fingerprint.
    File.rm!(Path.join(ctx.ebin, "#{ctx.module}.beam"))
    assert compile(ctx) == :compiled
    assert File.regular?(Path.join(ctx.ebin, "#{ctx.module}.beam"))
    assert compile(ctx) == :skipped

    # Negative control 5: a well-formed but wrong fingerprint recompiles.
    wrong =
      Regex.replace(
        ~r/^fingerprint [0-9a-f]{64}$/m,
        File.read!(ctx.manifest),
        "fingerprint " <> String.duplicate("0", 64)
      )

    File.write!(ctx.manifest, wrong)
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    # Negative control 6: a manifest module line that is not `Cure.<name>` is
    # rejected, so the fingerprint is dropped and the named path is not removed.
    # Four `..` steps from ebin resolve to `_build/victim.beam`.
    victim = Path.join([ctx.dir, "_build", "victim.beam"])
    File.write!(victim, "keep")
    File.write!(ctx.manifest, File.read!(ctx.manifest) <> "module ../../../../victim\n")
    assert Path.expand("../../../../victim.beam", ctx.ebin) == victim
    assert compile(ctx) == :compiled
    assert File.read!(victim) == "keep"
    assert compile(ctx) == :skipped

    # Negative control 7: --force recompiles with a matching fingerprint.
    assert compile(ctx, [], ["--force"]) == :compiled
    assert compile(ctx) == :skipped

    # Negative control 8: a new or edited Cure.toml above the source recompiles.
    File.write!(Path.join(ctx.dir, "Cure.toml"), "[project]\nname = \"fixture\"\n")
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped
    File.write!(Path.join(ctx.dir, "Cure.toml"), "[project]\nname = \"fixture2\"\n")
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    # Negative control 9: a new or edited mix.lock recompiles.
    File.write!(Path.join(ctx.dir, "mix.lock"), "%{}\n")
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped
    File.write!(Path.join(ctx.dir, "mix.lock"), "%{\"x\" => 1}\n")
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    # The skip path keeps the ebin on the code path.
    assert String.to_charlist(ctx.ebin) in :code.get_path()
  end

  # ELZ-463: whether Cure warnings are fatal is an input of the fingerprint, so a run without the setting
  # cannot make a later run with it look up to date (and the other way round).
  test "a changed warnings_as_errors setting recompiles", ctx do
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped
    assert compile(ctx, [], ["--warnings-as-errors"]) == :compiled
    assert compile(ctx, [], ["--warnings-as-errors"]) == :skipped
    assert compile(ctx, elixirc_options: [warnings_as_errors: true]) == :skipped
    assert compile(ctx) == :compiled
    assert compile(ctx, elixirc_options: [warnings_as_errors: true]) == :compiled
  end

  test "a changed source-root list recompiles", ctx do
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    File.mkdir_p!(Path.join(ctx.dir, "cure2"))
    assert compile(ctx, cure_paths: ["cure", "cure2"]) == :compiled
    assert compile(ctx, cure_paths: ["cure", "cure2"]) == :skipped
    assert compile(ctx) == :compiled
  end

  test "overlapping cure_paths deduplicate sources and recompilation reloads loaded modules",
       ctx do
    assert compile(ctx, cure_paths: ["cure", "./cure"]) == :compiled
    assert compile(ctx, cure_paths: ["cure", "./cure"]) == :skipped
    assert ctx.module.answer() == 42

    File.write!(ctx.source, String.replace(File.read!(ctx.source), "= 42", "= 99"))
    assert compile(ctx, cure_paths: ["cure", "./cure"]) == :compiled
    assert ctx.module.answer() == 99
  end

  # A source that the dependency scan cannot order must fail the run with its path. Before
  # the fail-closed check the scan dropped it in silence: the run compiled nothing, removed
  # the previous BEAM as stale, wrote a new manifest and succeeded.
  for {label, break} <- [
        {"a lex-broken", :lex_error},
        {"an unreadable", :unreadable},
        {"a blank", :blank}
      ] do
    @tag break: break
    test "#{label} source fails the run and keeps the previous BEAM and manifest", ctx do
      assert compile(ctx) == :compiled
      beam = Path.join(ctx.ebin, "#{ctx.module}.beam")
      manifest = File.read!(ctx.manifest)
      other = Path.join(ctx.dir, "cure/other.cure")
      File.write!(other, "mod Elzoo.FingerprintOther\n  fn other() -> Int = 7\nend\n")
      on_exit(fn -> purge(:"Cure.Elzoo.FingerprintOther") end)
      apply(__MODULE__, ctx.break, [ctx.source])

      error = assert_raise Mix.Error, fn -> compile_raw(ctx) end
      assert error.message =~ "Cure sources were not compiled"
      assert error.message =~ ctx.source
      refute error.message =~ other
      assert File.regular?(beam)
      assert File.read!(ctx.manifest) == manifest
      refute File.exists?(Path.join(ctx.ebin, "Cure.Elzoo.FingerprintOther.beam"))

      # A second run still fails: a failed run records no fingerprint to skip on.
      assert_raise Mix.Error, ~r/Cure sources were not compiled/, fn -> compile_raw(ctx) end
    end
  end

  # A comment-only source is not dropped: Cure's scan and compile_file/2 agree that it is the
  # implicit module Main, so it is compiled as Cure defines it.
  test "a comment-only source compiles as Cure's implicit Main module", ctx do
    on_exit(fn -> purge(:"Cure.Main") end)
    File.write!(Path.join(ctx.dir, "cure/comment.cure"), "# only a comment\n")
    assert compile(ctx) == :compiled
    assert File.read!(ctx.manifest) =~ "module Cure.Main\n"
  end

  test "manifests/0 and clean/0 purge and delete Cure BEAMs and manifest without touching Elixir BEAMs",
       ctx do
    assert compile(ctx) == :compiled
    assert ctx.module.answer() == 42
    assert :code.is_loaded(ctx.module) != false

    beam = Path.join(ctx.ebin, "#{ctx.module}.beam")
    orphan = Path.join(ctx.ebin, "Cure.Elzoo.OrphanClean.beam")
    keep = Path.join(ctx.ebin, "Elixir.KeepMe.beam")
    cure_root = Path.join(ctx.ebin, "Cure.beam")
    stage = Path.join(ctx.ebin, ".elzoo_cure_stage_999")

    File.write!(orphan, "orphan")
    File.write!(keep, "keep")
    File.write!(cure_root, "keep")
    File.mkdir_p!(stage)
    File.write!(Path.join(stage, "Cure.Staged.beam"), "staged")

    Mix.Project.in_project(:cure_fingerprint_fixture, ctx.dir, [], fn _module ->
      assert Mix.Tasks.Compile.Cure.manifests() == [ctx.manifest]
      assert :ok == Mix.Tasks.Compile.Cure.clean()
    end)

    refute File.exists?(beam)
    refute File.exists?(orphan)
    refute File.exists?(ctx.manifest)
    refute File.exists?(stage)
    assert :code.is_loaded(ctx.module) == false
    assert File.read!(keep) == "keep"
    assert File.read!(cure_root) == "keep"

    assert compile(ctx) == :compiled
    assert File.regular?(beam)
    assert ctx.module.answer() == 42
  end

  test "clean/0 and orphan sweep on a bracketed build_path do not touch sibling build artifacts",
       ctx do
    bracket_ebin =
      Path.join(ctx.dir, "build[1]/#{Mix.env()}/lib/cure_fingerprint_fixture/ebin")

    sibling_ebin =
      Path.join(ctx.dir, "build1/#{Mix.env()}/lib/cure_fingerprint_fixture/ebin")

    File.mkdir_p!(sibling_ebin)
    sibling_beam = Path.join(sibling_ebin, "Cure.Elzoo.SiblingKeep.beam")
    sibling_stage = Path.join(sibling_ebin, ".elzoo_cure_stage_111")
    File.write!(sibling_beam, "sibling")
    File.mkdir_p!(sibling_stage)
    File.write!(Path.join(sibling_stage, "Cure.Staged.beam"), "staged")

    on_exit(fn -> :code.del_path(String.to_charlist(bracket_ebin)) end)

    assert compile(ctx, build_path: "build[1]") == :compiled
    assert compile(ctx, build_path: "build[1]") == :skipped

    bracket_beam = Path.join(bracket_ebin, "#{ctx.module}.beam")
    bracket_orphan = Path.join(bracket_ebin, "Cure.Elzoo.BracketOrphan.beam")
    bracket_stage = Path.join(bracket_ebin, ".elzoo_cure_stage_222")
    File.write!(bracket_orphan, "orphan")
    File.mkdir_p!(bracket_stage)
    File.write!(Path.join(bracket_stage, "Cure.Staged.beam"), "staged")

    # Orphan inside build[1] prevents skip and is swept without touching build1.
    assert compile(ctx, build_path: "build[1]") == :compiled
    refute File.exists?(bracket_orphan)
    refute File.exists?(bracket_stage)
    assert File.regular?(bracket_beam)
    assert File.read!(sibling_beam) == "sibling"
    assert File.dir?(sibling_stage)

    # clean/0 removes build[1] Cure artifacts and staging dirs without touching build1.
    File.write!(bracket_orphan, "orphan")
    File.mkdir_p!(bracket_stage)

    Mix.Project.in_project(:cure_fingerprint_fixture, ctx.dir, [build_path: "build[1]"], fn _mod ->
      assert :ok == Mix.Tasks.Compile.Cure.clean()
    end)

    refute File.exists?(bracket_beam)
    refute File.exists?(bracket_orphan)
    refute File.exists?(bracket_stage)
    assert File.read!(sibling_beam) == "sibling"
    assert File.dir?(sibling_stage)
  end

  test "mix clean clears Cure BEAMs and manifest so the next compile does not skip", ctx do
    assert compile(ctx) == :compiled
    assert ctx.module.answer() == 42
    assert :code.is_loaded(ctx.module) != false
    assert compile(ctx) == :skipped

    Mix.Project.in_project(:cure_fingerprint_fixture, ctx.dir, [], fn _module ->
      Mix.Task.rerun("clean", [])
    end)

    refute File.exists?(Path.join(ctx.ebin, "#{ctx.module}.beam"))
    refute File.exists?(ctx.manifest)
    assert :code.is_loaded(ctx.module) == false

    assert compile(ctx) == :compiled
    assert File.regular?(Path.join(ctx.ebin, "#{ctx.module}.beam"))
    assert ctx.module.answer() == 42
  end

  test "orphaned Cure.*.beam files are swept when manifest is missing, matching, or sources are empty",
       ctx do
    assert compile(ctx) == :compiled
    assert compile(ctx) == :skipped

    beam = Path.join(ctx.ebin, "#{ctx.module}.beam")
    keep = Path.join(ctx.ebin, "Elixir.KeepMe.beam")
    File.write!(keep, "keep")

    # Missing manifest with an orphaned Cure BEAM on disk.
    orphan1 = Path.join(ctx.ebin, "Cure.Elzoo.OrphanMissingManifest.beam")
    File.write!(orphan1, "orphan")
    File.rm!(ctx.manifest)
    assert compile(ctx) == :compiled
    refute File.exists?(orphan1)
    assert File.regular?(beam)
    assert File.read!(keep) == "keep"
    assert compile(ctx) == :skipped

    # Matching manifest with an orphaned Cure BEAM on disk (e.g. failure before manifest write).
    orphan2 = Path.join(ctx.ebin, "Cure.Elzoo.OrphanMatchingManifest.beam")
    File.write!(orphan2, "orphan")
    assert compile(ctx) == :compiled
    refute File.exists?(orphan2)
    assert File.regular?(beam)
    assert compile(ctx) == :skipped

    # Empty source set with missing manifest and an orphaned Cure BEAM on disk.
    orphan3 = Path.join(ctx.ebin, "Cure.Elzoo.OrphanEmptySources.beam")
    File.write!(orphan3, "orphan")
    File.rm!(ctx.source)
    File.rm!(ctx.manifest)
    compile_raw(ctx)
    refute File.exists?(orphan3)
    refute File.exists?(beam)
    assert File.read!(keep) == "keep"
  end

  test "multi-module Cure files compile once and resolve_order!/2 deduplicates and raises Mix.Error on error",
       ctx do
    tag = System.unique_integer([:positive])
    first_mod = :"Cure.Elzoo.MultiFirst#{tag}"
    second_mod = :"Cure.Elzoo.MultiSecond#{tag}"
    on_exit(fn -> Enum.each([first_mod, second_mod], &purge/1) end)

    multi = Path.join(ctx.dir, "cure/multi.cure")

    File.write!(multi, """
    mod Elzoo.MultiFirst#{tag}
      fn first() -> Int = 1

    mod Elzoo.MultiSecond#{tag}
      fn second() -> Int = 2
    """)

    flush_shell()

    Mix.Project.in_project(:cure_fingerprint_fixture, ctx.dir, [], fn _module ->
      Mix.Task.rerun("compile.cure", [])
    end)

    messages = drain_shell([])
    multi_compiled = Enum.filter(messages, &String.starts_with?(&1, "Compiled #{multi} -> "))
    assert length(multi_compiled) == 1
    assert compile(ctx) == :skipped

    # Direct negative controls on resolve_order!/2 for multi-module mappings and cyclic/error tuples.
    modules = %{
      "A.One" => "/virtual/multi.cure",
      "A.Two" => "/virtual/multi.cure",
      "B.Dep" => "/virtual/dep.cure"
    }

    assert Mix.Tasks.Compile.Cure.resolve_order!(["B.Dep", "A.One", "A.Two"], modules) ==
             ["/virtual/dep.cure", "/virtual/multi.cure"]

    assert_raise Mix.Error, ~r/Could not order Cure sources: \{:cycle, \["A", "B"\]\}/, fn ->
      Mix.Tasks.Compile.Cure.resolve_order!({:error, {:cycle, ["A", "B"]}}, %{})
    end

    assert_raise Mix.Error, ~r/Could not order Cure sources: unexpected toposort result/, fn ->
      Mix.Tasks.Compile.Cure.resolve_order!(:unexpected, %{})
    end
  end

  def lex_error(path),
    do: File.write!(path, "mod Elzoo.Broken\n  fn s() -> String = \"unterminated\nend\n")

  def unreadable(path) do
    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o644) end)
    assert {:error, :eacces} = File.read(path), "the test needs a user that file modes restrict"
  end

  def blank(path), do: File.write!(path, " \n\n")

  defp purge(module) do
    :code.purge(module)
    :code.delete(module)
  end

  defp compile_raw(ctx) do
    flush_shell()

    Mix.Project.in_project(:cure_fingerprint_fixture, ctx.dir, [], fn _module ->
      Mix.Task.rerun("compile.cure", [])
    end)
  end

  defp compile(ctx, post_config \\ [], args \\ []) do
    flush_shell()

    Mix.Project.in_project(:cure_fingerprint_fixture, ctx.dir, post_config, fn _module ->
      Mix.Task.rerun("compile.cure", args)
    end)

    messages = drain_shell([])
    compiled? = Enum.any?(messages, &String.starts_with?(&1, "Compiled "))
    skipped? = Enum.any?(messages, &String.starts_with?(&1, "Cure sources unchanged"))

    case {compiled?, skipped?} do
      {true, false} -> :compiled
      {false, true} -> :skipped
      other -> flunk("ambiguous compiler output #{inspect(other)}: #{inspect(messages)}")
    end
  end

  defp flush_shell, do: drain_shell([])

  defp drain_shell(acc) do
    receive do
      {:mix_shell, :info, [msg]} -> drain_shell([msg | acc])
      {:mix_shell, _, _} -> drain_shell(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end
end
