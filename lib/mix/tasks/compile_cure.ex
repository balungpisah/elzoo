# SPDX-License-Identifier: Apache-2.0
defmodule Mix.Tasks.Compile.Cure do
  @moduledoc """
  Compile application Cure sources into the current Mix application ebin.

  This compiler is part of the normal Mix compilation pipeline. It writes
  verified Cure BEAMs to `Mix.Project.compile_path/0`, so `mix test`, releases,
  and a production build load the same compiled bytes instead of JIT-loading
  source from a test harness.

  ELZ-046: the manifest carries a sha256 fingerprint of named inputs: every
  source path and content, the nearest `Cure.toml` of each source, the sorted
  source roots, the project `mix.lock`, every file in the loaded Cure `ebin`,
  this module's BEAM md5, the Elixir, OTP and ERTS versions, and whether Cure
  warnings are fatal (ELZ-463, below). The compile is
  skipped only when the fingerprint matches, every listed BEAM exists with no
  orphaned `Cure.*.beam` files in `output_dir`, and `--force` was not given. A
  mismatch on any named input recompiles. The fingerprint covers these inputs
  only; it is not a proof that no other input exists.

  ELZ-463: Cure warnings are fatal when `--warnings-as-errors` is given or the
  project sets `elixirc_options: [warnings_as_errors: true]`. The compiler then
  compiles every source of the run, prints each warning with its source file and
  fails; a failed run copies no BEAM and writes no manifest, so the next run
  compiles again. Without either setting the warnings are printed and the
  compile succeeds.

  A source that the Cure dependency scan cannot order (a read error, a lex or
  parse error that leaves no module, or a blank file) fails the run with its
  path before any compile; the previous BEAMs and manifest stay as they were.
  """

  use Mix.Task.Compiler

  @manifest "elzoo.cure.manifest"
  @manifest_version "elzoo-cure-manifest 2"
  @module_line ~r/^Cure\.[A-Za-z0-9_.]+$/

  @impl Mix.Task.Compiler
  def manifests do
    [manifest_path(Mix.Project.compile_path())]
  end

  @impl Mix.Task.Compiler
  def clean do
    output_dir = Mix.Project.compile_path()
    previous = read_manifest(output_dir)
    remove_stale!(output_dir, previous.modules, [])
    remove_stage_dirs!(output_dir)
    Enum.each(manifests(), &File.rm/1)
    :ok
  end

  @impl Mix.Task.Compiler
  def run(args) do
    force? = "--force" in args
    fatal? = warnings_as_errors?(args)

    source_roots =
      Mix.Project.config()
      |> Keyword.get(:cure_paths, ["cure"])
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()

    sources =
      source_roots
      |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.cure")))
      |> Enum.uniq()
      |> Enum.sort()

    output_dir = Mix.Project.compile_path()
    File.mkdir_p!(output_dir)
    remove_stage_dirs!(output_dir)
    previous = read_manifest(output_dir)

    if sources == [] do
      remove_stale!(output_dir, previous.modules, [])
      write_manifest!(output_dir, nil, [])
      {:ok, []}
    else
      ensure_cure_started!()
      fingerprint = fingerprint(sources, source_roots, fatal?)

      if not force? and skip?(previous, fingerprint, output_dir) do
        Mix.shell().info(
          "Cure sources unchanged (fingerprint #{String.slice(fingerprint, 0, 12)}); " <>
            "skipping #{length(previous.modules)} modules"
        )

        add_code_path!(output_dir)
        {:ok, []}
      else
        compile!(sources, source_roots, output_dir, previous.modules, fingerprint, fatal?)
      end
    end
  end

  defp warnings_as_errors?(args) do
    options = Mix.Project.config() |> Keyword.get(:elixirc_options, [])
    "--warnings-as-errors" in args or Keyword.get(options, :warnings_as_errors, false) == true
  end

  defp compile!(sources, source_roots, output_dir, previous_modules, fingerprint, fatal?) do
    sources = dependency_order(sources)

    # compile_file/2 is the stable standalone source-to-BEAM API for this
    # small application. Cure's canonical artifact sweep currently rejects
    # this generic higher-order example, while compile_file/2 is the same
    # dependent kernel/codegen path used by the pinned release. Source roots
    # let imported siblings resolve independently of filename ordering.
    stage = Path.join(output_dir, ".elzoo_cure_stage_#{System.unique_integer([:positive])}")
    File.mkdir_p!(stage)

    try do
      warned =
        Enum.flat_map(sources, fn source ->
          case Cure.Compiler.compile_file(source,
                 output_dir: stage,
                 source_roots: source_roots,
                 emit_events: false
               ) do
            {:ok, module, warnings} ->
              Enum.each(warnings, &Mix.shell().info("Cure warning #{source}: #{inspect(&1)}"))
              Mix.shell().info("Compiled #{source} -> #{module}")
              Enum.map(warnings, &{source, &1})

            {:error, reason} ->
              Mix.raise("Failed to compile #{source}: #{inspect(reason)}")
          end
        end)

      if fatal? and warned != [] do
        Mix.raise(
          "Cure compilation failed due to warnings while warnings are errors:\n" <>
            Enum.map_join(warned, "\n", fn {source, w} -> "  #{source}: #{inspect(w)}" end)
        )
      end

      beams = Path.wildcard(Path.join(stage, "Cure.*.beam"))
      modules = Enum.map(beams, &(&1 |> Path.basename(".beam") |> String.to_atom()))
      remove_stale!(output_dir, previous_modules, modules)

      Enum.each(beams, fn beam ->
        target = Path.join(output_dir, Path.basename(beam))
        module = beam |> Path.basename(".beam") |> String.to_atom()
        File.cp!(beam, target)
        :code.purge(module)
        :code.delete(module)
      end)

      write_manifest!(output_dir, fingerprint, modules)
      add_code_path!(output_dir)
      {:ok, []}
    after
      File.rm_rf(stage)
    end
  end

  # Skip only when the recorded fingerprint equals the current one, every
  # recorded BEAM is present, and no orphaned `Cure.*.beam` files sit in
  # `output_dir`. A missing fingerprint (old manifest format, unreadable or
  # malformed file) never skips.
  defp skip?(%{fingerprint: recorded, modules: modules}, current, output_dir) do
    if is_binary(recorded) and recorded == current and modules != [] do
      expected = MapSet.new(modules, &Atom.to_string/1)
      on_disk = on_disk_cure_beams(output_dir)

      Enum.all?(on_disk, &File.regular?/1) and
        MapSet.equal?(MapSet.new(on_disk, &Path.basename(&1, ".beam")), expected)
    else
      false
    end
  end

  @doc false
  def fingerprint(sources, source_roots, fatal?) do
    lines =
      [
        @manifest_version,
        "warnings_as_errors=#{fatal?}",
        "elixir=" <> System.version(),
        "otp=" <> List.to_string(:erlang.system_info(:otp_release)),
        "erts=" <> List.to_string(:erlang.system_info(:version)),
        "compiler_md5=" <> hex(__MODULE__.module_info(:md5)),
        "lockfile=" <> lockfile_digest(),
        "cure_ebin=" <> cure_ebin_digest(),
        "roots=" <> Enum.join(Enum.sort(source_roots), "\n"),
        "cure_toml=" <> cure_toml_digest(sources)
      ] ++
        Enum.map(sources, fn source -> "source=" <> source <> "\n" <> file_digest(source) end)

    hex(:crypto.hash(:sha256, Enum.join(lines, "\n\n")))
  end

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  defp file_digest(path) do
    case File.read(path) do
      {:ok, contents} -> hex(:crypto.hash(:sha256, contents))
      {:error, _} -> doubt()
    end
  end

  # Doubt never skips: an unreadable input yields a fresh random digest.
  defp doubt, do: "unreadable-" <> hex(:crypto.strong_rand_bytes(8))

  # The whole lock file, so a bump of Cure or any of its dependencies changes
  # the fingerprint. A project without a lock file (a copied consumer before
  # its first deps.get) records a constant; its Cure ebin is hashed below.
  defp lockfile_digest do
    lockfile = Mix.Project.config() |> Keyword.get(:lockfile, "mix.lock")

    case File.read(lockfile) do
      {:ok, contents} -> hex(:crypto.hash(:sha256, contents))
      {:error, :enoent} -> "nolock"
      {:error, _} -> doubt()
    end
  end

  # Every file in the loaded Cure ebin: the compiler modules that produce the
  # BEAMs. This catches a pin bump and a different Cure build on the same
  # version. Cure's stdlib under priv/ is not hashed; on CI the lock file
  # covers it.
  defp cure_ebin_digest do
    with dir when is_list(dir) <- :code.lib_dir(:cure),
         ebin = Path.join(List.to_string(dir), "ebin"),
         files = Enum.sort(Path.wildcard(Path.join(ebin, "*"))),
         true <- files != [] do
      files
      |> Enum.map(&(Path.basename(&1) <> "=" <> file_digest(&1)))
      |> Enum.join("\n")
      |> then(&hex(:crypto.hash(:sha256, &1)))
    else
      _ -> doubt()
    end
  rescue
    _ -> doubt()
  end

  # Cure binds each source to the nearest ancestor Cure.toml, stopping at the
  # repository root (a `.git` entry) or the filesystem root. Mirror that walk
  # and hash each manifest found, so an edition change recompiles.
  defp cure_toml_digest(sources) do
    sources
    |> Enum.map(&nearest_cure_toml(Path.dirname(Path.expand(&1))))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&(&1 <> "=" <> file_digest(&1)))
    |> Enum.join("\n")
    |> case do
      "" -> "none"
      listing -> hex(:crypto.hash(:sha256, listing))
    end
  end

  defp nearest_cure_toml(dir) do
    manifest = Path.join(dir, "Cure.toml")
    parent = Path.dirname(dir)

    cond do
      File.regular?(manifest) -> manifest
      File.exists?(Path.join(dir, ".git")) -> nil
      parent == dir -> nil
      true -> nearest_cure_toml(parent)
    end
  end

  defp add_code_path!(output_dir) do
    unless String.to_charlist(output_dir) in :code.get_path() do
      :code.add_patha(String.to_charlist(output_dir))
    end
  end

  defp manifest_path(output_dir), do: Path.join(output_dir, @manifest)

  # Fail closed: every source must come out of the scan in the compile order.
  # The scan keeps a file it cannot read, a file whose lexing or parsing yields
  # no module, and a blank file out of its module map, so the order would drop
  # them in silence and the run would then remove their old BEAMs as stale. A
  # blank file is refused too: every Cure source of a Piece declares a module,
  # and Cure disagrees with itself on a blank file (the scan sees no module,
  # compile_file/2 emits an implicit Cure.Main). The raise comes before any
  # compile, stale removal or manifest write.
  defp dependency_order(sources) do
    case Cure.Compiler.DepGraph.scan(sources) do
      {:ok, graph} ->
        dep_map = Cure.Compiler.DepGraph.order_deps_map(graph)

        ordered =
          dep_map
          |> Cure.Compiler.DepGraph.toposort(Map.keys(dep_map))
          |> resolve_order!(graph.modules)

        unordered!(sources, graph, ordered)
        ordered

      {:error, reason} ->
        Mix.raise("Could not order Cure sources: #{inspect(reason)}")
    end
  end

  @doc false
  def resolve_order!(order, modules) when is_list(order) do
    order
    |> Enum.map(&Map.fetch!(modules, &1))
    |> Enum.uniq()
  end

  def resolve_order!({:error, reason}, _modules) do
    Mix.raise("Could not order Cure sources: #{inspect(reason)}")
  end

  def resolve_order!(other, _modules) do
    Mix.raise("Could not order Cure sources: unexpected toposort result #{inspect(other)}")
  end

  defp unordered!(sources, graph, ordered) do
    ordered = MapSet.new(ordered)

    refused =
      for source <- sources,
          path = Path.expand(source),
          not MapSet.member?(ordered, path),
          do: "  #{source}: #{unordered_reason(Map.get(graph.nodes, path))}"

    if refused != [] do
      Mix.raise(
        "Cure sources were not compiled; each source must declare a module:\n" <>
          Enum.join(refused, "\n")
      )
    end
  end

  defp unordered_reason(%{parse_error: {:file_error, posix}}),
    do: "cannot be read (#{:file.format_error(posix)})"

  defp unordered_reason(%{blank?: true}), do: "is blank"
  defp unordered_reason(%{parse_error: nil}), do: "declares no module that Cure can order"
  defp unordered_reason(%{parse_error: reason}), do: "does not parse: #{inspect(reason)}"
  defp unordered_reason(nil), do: "is missing from the dependency scan"

  # Manifest format (version 2):
  #
  #     elzoo-cure-manifest 2
  #     fingerprint <sha256 hex>
  #     module Cure.Elzoo.Core
  #     ...
  #
  # Module lines must match `Cure.<name>`; anything else makes the manifest
  # invalid, which keeps its well-formed module list for stale removal but
  # drops the fingerprint. A version 1 manifest held one module name per line
  # and has no fingerprint. Neither case skips.
  defp read_manifest(output_dir) do
    case File.read(manifest_path(output_dir)) do
      {:ok, contents} -> parse_manifest(String.split(contents, "\n", trim: true))
      {:error, _reason} -> %{fingerprint: nil, modules: []}
    end
  end

  defp parse_manifest([@manifest_version | rest]) do
    {fingerprint, modules, valid?} =
      Enum.reduce(rest, {nil, [], true}, fn
        "fingerprint " <> hex, {nil, modules, valid?} when byte_size(hex) == 64 ->
          {hex, modules, valid? and String.match?(hex, ~r/^[0-9a-f]{64}$/)}

        "module " <> name, {fingerprint, modules, valid?} ->
          if String.match?(name, @module_line),
            do: {fingerprint, [String.to_atom(name) | modules], valid?},
            else: {fingerprint, modules, false}

        _other, {fingerprint, modules, _valid?} ->
          {fingerprint, modules, false}
      end)

    %{fingerprint: if(valid?, do: fingerprint), modules: modules}
  end

  defp parse_manifest(lines) do
    modules = for line <- lines, String.match?(line, @module_line), do: String.to_atom(line)
    %{fingerprint: nil, modules: modules}
  end

  defp write_manifest!(output_dir, fingerprint, modules) do
    header = [@manifest_version | if(fingerprint, do: ["fingerprint " <> fingerprint], else: [])]
    body = modules |> Enum.map(&("module " <> Atom.to_string(&1))) |> Enum.sort()
    File.write!(manifest_path(output_dir), Enum.join(header ++ body, "\n") <> "\n")
  end

  defp remove_stale!(output_dir, previous_modules, current_modules) do
    current = MapSet.new(current_modules)
    current_names = MapSet.new(current_modules, &Atom.to_string/1)

    Enum.each(previous_modules, fn module ->
      if not MapSet.member?(current, module) do
        :code.purge(module)
        :code.delete(module)
        File.rm(Path.join(output_dir, "#{module}.beam"))
      end
    end)

    output_dir
    |> on_disk_cure_beams()
    |> Enum.each(fn path ->
      name = Path.basename(path, ".beam")

      if not MapSet.member?(current_names, name) do
        purge_if_existing(name)
        File.rm(path)
      end
    end)
  end

  defp remove_stage_dirs!(output_dir) do
    case File.ls(output_dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.starts_with?(&1, ".elzoo_cure_stage_"))
        |> Enum.each(&File.rm_rf!(Path.join(output_dir, &1)))

      {:error, _reason} ->
        :ok
    end
  end

  defp on_disk_cure_beams(output_dir) do
    case File.ls(output_dir) do
      {:ok, entries} ->
        for entry <- entries, cure_beam_entry?(entry), do: Path.join(output_dir, entry)

      {:error, _reason} ->
        []
    end
  end

  defp cure_beam_entry?("Cure." <> rest) do
    String.ends_with?(rest, ".beam") and byte_size(rest) > 5
  end

  defp cure_beam_entry?(_entry), do: false

  defp purge_if_existing(name) do
    module = String.to_existing_atom(name)
    :code.purge(module)
    :code.delete(module)
  rescue
    ArgumentError -> :ok
  end

  defp ensure_cure_started! do
    case Application.ensure_all_started(:cure) do
      {:ok, _started} -> :ok
      {:error, reason} -> Mix.raise("Could not start Cure compiler: #{inspect(reason)}")
    end
  end
end
