# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Export do
  @moduledoc "Plan and copy a selected, dependency-closed set of owned source files."
  alias Elzoo.Registry

  def plan!(registry, ids, destination) do
    destination = validate_destination!(registry.root, destination)
    do_plan!(registry, ids, destination, :live)
  end

  # Internal seam used by test/install_configuration_test.exs to avoid spawning
  # hundreds of identical git status checks when looping Export.plan! over all
  # ready Pieces in a single test.
  @doc false
  def plan!(registry, ids, destination, opts) when is_list(opts) do
    destination = validate_destination!(registry.root, destination)

    prov =
      case Keyword.fetch(opts, :provenance) do
        {:ok, {rev, dirty}} when (is_binary(rev) or is_nil(rev)) and is_boolean(dirty) ->
          {rev, dirty}

        :error ->
          :live

        {:ok, other} ->
          raise ArgumentError, "invalid provenance option: #{inspect(other)}"
      end

    do_plan!(registry, ids, destination, prov)
  end

  defp validate_destination!(root, destination) do
    destination = Path.expand(destination)

    if inside?(destination, root),
      do: raise(ArgumentError, "destination must be outside the Elzoo checkout: #{destination}")

    case File.lstat(destination) do
      {:ok, %{type: :directory}} -> :ok
      _ -> raise ArgumentError, "destination must be an existing directory created with mix new"
    end

    unless File.regular?(Path.join(destination, "mix.exs")),
      do: raise(ArgumentError, "destination must contain mix.exs; it is never edited automatically")

    destination
  end

  defp do_plan!(registry, ids, destination, prov) do
    pieces = Registry.select!(registry, ids)
    provider_ids = pieces |> Enum.flat_map(& &1["providers"]) |> Enum.uniq() |> Enum.sort()
    providers = Map.take(registry.providers, provider_ids)

    has_cure =
      Enum.any?(pieces, fn piece -> Enum.any?(piece["files"], &String.ends_with?(&1, ".cure")) end)

    if has_cure and not Map.has_key?(providers, "cure"),
      do: raise(ArgumentError, "Cure sources require a declared cure provider")

    configuration = configuration!(pieces)

    source_files =
      Enum.flat_map(pieces, fn piece ->
        Enum.map(piece["files"], &{&1, "#{piece["directory"]}/#{&1}"}) ++
          [
            {".elzoo/#{piece["directory"]}/README.md", "#{piece["directory"]}/README.md"},
            {".elzoo/#{piece["directory"]}/piece.json", "#{piece["directory"]}/piece.json"}
          ]
      end) ++
        [
          {"licenses/elzoo/LICENSE", "LICENSE"},
          {"licenses/elzoo/NOTICE", "NOTICE"},
          {".elzoo/docs/consuming.md", "docs/consuming.md"}
        ] ++
        if(has_cure,
          do: [{"lib/mix/tasks/compile_cure.ex", "lib/mix/tasks/compile_cure.ex"}],
          else: []
        )

    files =
      Enum.reduce(source_files, %{}, fn {target, source}, acc ->
        bytes = File.read!(Registry.source!(registry.root, source))
        put_file!(acc, target, bytes)
      end)

    hashes = Map.new(files, fn {path, bytes} -> {path, sha256(bytes)} end)
    {revision, dirty} = if prov == :live, do: provenance(registry.root), else: prov

    receipt_providers =
      Map.new(providers, fn {id, provider} ->
        {id, Map.put(provider, "reference", Registry.docs_root(provider))}
      end)

    receipt_pieces =
      Enum.map(pieces, fn piece ->
        piece
        |> Map.take(
          ~w(id kind contract license dependencies grounding limits install_configuration)
        )
        |> Map.update!("grounding", &resolve_grounding(registry, &1))
      end)

    receipt = %{
      "schema_version" => 1,
      "origin" => "https://github.com/balungpisah/elzoo",
      "revision" => revision,
      "uncommitted_changes" => dirty,
      "requested" => Enum.sort(Enum.uniq(ids)),
      "pieces" => receipt_pieces,
      "providers" => receipt_providers,
      "sha256" => hashes,
      "notice" =>
        "Evidence applies to the recorded original bytes and named scenarios. Customization requires rechecking. No automatic upgrade or proof of the consuming application."
    }

    key = ids |> Enum.sort() |> Enum.uniq() |> Enum.join("+") |> sha256() |> binary_part(0, 16)

    files =
      files
      |> put_file!(".elzoo/receipts/#{key}.json", Jason.encode!(receipt, pretty: true) <> "\n")
      |> put_file!(
        ".elzoo/install/#{key}.md",
        instructions(pieces, providers, registry.providers, has_cure, configuration)
      )

    check_path_prefixes!(files)
    preflight_all!(destination, files)

    %{
      destination: destination,
      files: files,
      pieces: pieces,
      providers: providers,
      configuration: Enum.map(configuration, & &1.line),
      configuration_provenance: configuration,
      instructions: ".elzoo/install/#{key}.md",
      receipt: ".elzoo/receipts/#{key}.json"
    }
  end

  def write!(plan) do
    # Recheck every path before writing any file. This is not a multi-file filesystem
    # transaction: do not run concurrent writers against the destination.
    preflight_all!(plan.destination, plan.files)

    # The install file and then the receipt are written last, and every file appears under
    # its name only complete (`publish!/2`). A receipt that this call creates therefore means
    # that every file it hashes was written (or was already there with the same bytes). A
    # receipt that was there before the call is left as it is.
    last = [plan.instructions, plan.receipt]
    sources = plan.files |> Map.drop(last) |> Enum.sort()
    records = Enum.map(last, &{&1, Map.fetch!(plan.files, &1)})

    Enum.each(sources ++ records, fn {relative, bytes} ->
      path = Path.join(plan.destination, relative)

      if not File.exists?(path) do
        File.mkdir_p!(Path.dirname(path))
        publish!(path, bytes)
      end
    end)

    :ok
  end

  # The bytes go to a temporary name in the same directory and get the final name only when they
  # are complete, so a write that stops part-way leaves no cut-short file under the final name.
  # The final name is given by a hard link, which refuses an existing name: a file created after
  # the preflight is not replaced. Where the file system has no hard links, the temporary file is
  # renamed. Removal of the temporary file is attempted on every path and its result is not
  # checked: a removal that fails, or a killed VM, can leave one behind.
  defp publish!(path, bytes) do
    random = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    temporary = Path.join(Path.dirname(path), ".#{Path.basename(path)}.elzoo-tmp-#{random}")

    try do
      File.write!(temporary, bytes, [:exclusive])

      case File.ln(temporary, path) do
        :ok ->
          :ok

        {:error, :eexist} ->
          raise File.Error, reason: :eexist, action: "write to file", path: path

        {:error, _no_hard_link} ->
          if File.exists?(path),
            do: raise(File.Error, reason: :eexist, action: "write to file", path: path)

          File.rename!(temporary, path)
      end
    after
      File.rm(temporary)
    end
  end

  # Containment is decided by file identity, not by path text. The walk starts at the destination
  # (or its nearest existing parent) and steps through `..`, which the file system resolves after
  # every symlink in the path, so it visits the real ancestors. A symlinked root, a symlink in the
  # destination path, or another spelling on a case-insensitive file system cannot hide a
  # directory inside the checkout.
  defp inside?(destination, root) do
    root = identity!(root)
    destination |> nearest_existing() |> within?(root, nil)
  end

  defp nearest_existing(path) do
    parent = Path.dirname(path)

    # Only a directory starts the walk: `..` of a regular file does not resolve (enotdir), so a
    # file, or a missing path under a file, steps up to its parent directory.
    case File.stat(path) do
      {:ok, %{type: :directory}} -> path
      _ when parent == path -> path
      _ -> nearest_existing(parent)
    end
  end

  defp within?(path, root, previous) do
    id = identity!(path)

    cond do
      id == root -> true
      id == previous -> false
      true -> within?(Path.join(path, ".."), root, id)
    end
  end

  defp identity!(path) do
    case File.stat(path) do
      {:ok, stat} -> directory_identity(stat, path)
      {:error, reason} -> raise ArgumentError, "cannot inspect #{path}: #{reason}"
    end
  end

  # The identity is the device and inode where the file system reports an inode. OTP reports inode
  # 0 on Windows (only the drive number is set), so there the identity is the expanded path text,
  # compared without case. OTP cannot resolve junctions, symlinks or 8.3 short names (ELZOOC~1), so on
  # Windows a destination spelled through one of them is not recognized as inside the checkout. The
  # check guards the operator's own destination argument against a mistake; it is not a security boundary.
  @doc false
  def directory_identity(%File.Stat{inode: inode} = stat, _path)
      when is_integer(inode) and inode > 0,
      do: {stat.major_device, stat.minor_device, inode}

  def directory_identity(_stat, path), do: {:path, path |> Path.expand() |> String.downcase()}

  defp put_file!(files, path, bytes) do
    Registry.relative!(path)

    case Map.fetch(files, path) do
      :error -> Map.put(files, path, bytes)
      {:ok, ^bytes} -> files
      {:ok, _} -> raise ArgumentError, "selected pieces disagree on target #{path}"
    end
  end

  defp check_path_prefixes!(files) do
    directories =
      Enum.reduce(Map.keys(files), MapSet.new(), fn path, acc ->
        path
        |> Path.split()
        |> Enum.drop(-1)
        |> Enum.scan(fn part, parent -> parent <> "/" <> part end)
        |> Enum.reduce(acc, &MapSet.put(&2, &1))
      end)

    case Enum.find(Enum.sort(Map.keys(files)), &MapSet.member?(directories, &1)) do
      nil -> :ok
      path -> raise ArgumentError, "selected pieces collide on file/directory path prefix: #{path}"
    end
  end

  defp preflight_all!(destination, files) do
    case File.lstat(destination) do
      {:ok, %{type: :directory}} -> :ok
      _ -> raise ArgumentError, "destination must remain a real directory: #{destination}"
    end

    Enum.each(files, fn {path, bytes} -> preflight!(destination, path, bytes) end)
  end

  defp preflight!(destination, relative, bytes) do
    Registry.relative!(relative)

    parts = Path.split(relative)
    last_index = length(parts) - 1

    Enum.reduce_while(Enum.with_index(parts), destination, fn {part, index}, base ->
      path = Path.join(base, part)

      case File.lstat(path) do
        {:error, :enoent} ->
          {:halt, :ok}

        {:ok, %{type: :directory}} when index < last_index ->
          {:cont, path}

        {:ok, %{type: :regular}} when index == last_index ->
          unless File.read!(path) == bytes,
            do: raise(ArgumentError, "refusing to overwrite modified/conflicting file: #{path}")

          {:halt, :ok}

        {:ok, %{type: :symlink}} ->
          raise ArgumentError, "refusing destination symlink: #{path}"

        {:ok, _} ->
          raise ArgumentError, "destination path conflict: #{path}"

        {:error, reason} ->
          raise ArgumentError, "cannot inspect #{path}: #{reason}"
      end
    end)
  end

  # ELZ-091: the selection's install configuration, validated once and grouped by exact line in
  # Piece selection order then declaration order. Each unique line retains every declaring Piece
  # and its reason while appearing once in the rendered Configuration block. The lines are data:
  # the Registry validated that each parses to one literal-only config call, and nothing here
  # evaluates them. A differing value for the same {app, key} is refused before any preflight or
  # write.
  defp configuration!(pieces) do
    declared =
      for piece <- pieces,
          %{"line" => line, "reason" => reason} <- Map.get(piece, "install_configuration", []) do
        {:ok, {app, settings}} = Registry.configuration_settings(line)

        %{
          piece_id: piece["id"],
          line: line,
          reason: reason,
          settings: Enum.map(settings, fn {key, value} -> {app, key, value} end)
        }
      end

    Enum.reduce(declared, %{}, fn entry, seen ->
      Enum.reduce(entry.settings, seen, fn {app, key, value}, seen ->
        case Map.fetch(seen, {app, key}) do
          :error ->
            Map.put(seen, {app, key}, {entry.piece_id, value})

          {:ok, {_, ^value}} ->
            seen

          {:ok, {first, other}} ->
            raise ArgumentError,
                  "selected pieces disagree on configuration #{inspect(app)} #{inspect(key)}: " <>
                    "#{first} sets #{inspect(other)}, #{entry.piece_id} sets #{inspect(value)}"
        end
      end)
    end)

    {order, grouped} =
      Enum.reduce(declared, {[], %{}}, fn entry, {order, grouped} ->
        declaration = %{piece_id: entry.piece_id, reason: entry.reason}

        case Map.fetch(grouped, entry.line) do
          :error ->
            {[entry.line | order],
             Map.put(grouped, entry.line, %{
               line: entry.line,
               settings: entry.settings,
               declarations: [declaration]
             })}

          {:ok, existing} ->
            {order,
             Map.put(grouped, entry.line, %{
               existing
               | declarations: existing.declarations ++ [declaration]
             })}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(grouped, &1))
  end

  defp configuration_section([]), do: ""

  defp configuration_section(configuration) do
    body =
      Enum.map_join(configuration, "\n", fn entry ->
        comments =
          Enum.map_join(entry.declarations, "\n", fn %{piece_id: piece_id, reason: reason} ->
            "# #{piece_id}: #{reason}"
          end)

        "#{comments}\n#{entry.line}"
      end)

    """
    ## Configuration

    Merge these lines into the consuming application's configuration (for
    example config/config.exs, after import Config) before the named
    applications start. They are copied as data from the selected manifests;
    the copier does not edit your configuration:

    ```elixir
    #{body}
    ```

    """
  end

  @doc false
  def consumer_test_helper, do: "ExUnit.start(seed: 0, assert_receive_timeout: 5_000)"

  defp instructions(pieces, providers, all_providers, has_cure, configuration) do
    dependencies =
      providers
      |> Enum.sort()
      |> Enum.flat_map(fn {_id, provider} ->
        runtime = if provider["runtime"] == false, do: ", runtime: false", else: ""

        options =
          Enum.map_join(~w(compile app override), fn option ->
            if Map.has_key?(provider, option), do: ", #{option}: #{provider[option]}", else: ""
          end)

        system_env =
          case provider["system_env"] do
            env when is_map(env) and map_size(env) > 0 ->
              pairs =
                env
                |> Enum.sort()
                |> Enum.map_join(", ", fn {k, v} -> "{#{inspect(k)}, #{inspect(v)}}" end)

              ", system_env: [#{pairs}]"

            _ ->
              ""
          end

        case provider["source"] do
          "hex" ->
            [
              "{:#{provider["package"]}, \"== #{provider["version"]}\"#{runtime}#{options}#{system_env}}"
            ]

          "git" ->
            depth =
              if provider["compile"] == false and provider["app"] == false,
                do: "",
                else: ", depth: 1"

            [
              "{:#{provider["package"]}, git: #{inspect(provider["url"])}, ref: #{inspect(provider["revision"])}#{depth}#{runtime}#{options}#{system_env}}"
            ]

          "platform" ->
            []
        end
      end)

    applications =
      pieces |> Enum.flat_map(&Map.get(&1, "applications", [])) |> Enum.uniq() |> Enum.sort()

    compiler =
      if has_cure do
        elixir = all_providers |> Map.fetch!("elixir") |> Map.fetch!("version")
        otp = all_providers |> Map.fetch!("otp") |> Map.fetch!("version")

        """
        Add this project option in mix.exs (the copied compiler uses cure/ by default):

            compilers: (Mix.compilers() -- [:app]) ++ [:cure, :app]

        Keep the exact Cure SHA above and Elixir #{elixir} / OTP #{otp} for the recorded
        proof results. Cure is an exact-revision build/test dependency; runtime: false
        excludes its automatic startup in the consuming application. The compiler
        task still starts Cure during compilation. No Elzoo runtime is required.
        """
      else
        "These selected pieces need no Cure compiler and no Elzoo runtime application.\n"
      end

    """
    # Install selected source pieces

    Selected dependency closure: #{Enum.map_join(pieces, ", ", & &1["id"])}.

    Files were copied; mix.exs, mix.lock, configuration and test_helper.exs were
    not edited. Review and merge these direct dependencies into deps/0:

    ```elixir
    [#{Enum.join(dependencies, ",\n ")}]
    ```

    The Hex constraints above pin the exact versions exercised in Elzoo and
    recorded in the receipt. If you widen a constraint or existing dependencies
    impose a different version, resolve that deliberately in your own lockfile
    and rerun the copied boundary tests; untested releases are outside the
    recorded evidence.

    Additional OTP applications to include in extra_applications: [#{Enum.map_join(applications, ", ", &(":" <> &1))}].

    #{configuration_section(configuration)}#{compiler}
    In test/test_helper.exs, merge these options into the existing ExUnit.start call:

        #{consumer_test_helper()}

    For PostgreSQL or MinIO tests, set up disposable services as described in
    .elzoo/docs/consuming.md under "Verify and customize". Run mix deps.get and mix test.

    Examples are under examples/. Read the selected contracts in
    .elzoo/pieces/ before weaving these into application behavior. Package/OTP
    implementations remain upstream-owned; copied source is Apache-2.0 (see
    licenses/elzoo/LICENSE and NOTICE). This does not relicense your project.

    Copies belong to your application. The receipt records origins and original
    SHA-256 bytes, not a proof of your customizations. Take an updated selection
    into a separate scratch project and review the diff; never overwrite edits.
    """
  end

  @cleared_git_env [
    {"GIT_DIR", nil},
    {"GIT_WORK_TREE", nil},
    {"GIT_INDEX_FILE", nil},
    {"GIT_COMMON_DIR", nil},
    {"GIT_OBJECT_DIRECTORY", nil},
    {"GIT_ALTERNATE_OBJECT_DIRECTORIES", nil}
  ]

  # A revision is recorded only when the root is itself the top level of a Git work tree. A root
  # without Git, or one placed inside an unrelated repository, records no revision.
  @doc false
  def provenance(root) do
    with {output, 0} <- git(root, ["rev-parse", "--show-toplevel", "HEAD"]),
         {top, sha} <- split_rev_parse(output),
         true <- same_directory?(top, root),
         {status, 0} <-
           git(root, [
             "status",
             "--porcelain",
             "--untracked-files=normal",
             "--ignore-submodules=none"
           ]) do
      {sha, status != ""}
    else
      _ -> {nil, true}
    end
  end

  defp split_rev_parse(output) do
    trimmed = String.trim_trailing(output, "\n")

    case :binary.matches(trimmed, "\n") do
      [] ->
        :error

      matches ->
        {pos, 1} = List.last(matches)
        top = binary_part(trimmed, 0, pos)
        sha = trimmed |> binary_part(pos + 1, byte_size(trimmed) - pos - 1) |> String.trim()

        if top != "" and Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
          do: {top, sha},
          else: :error
    end
  end

  defp git(root, args) do
    # Inherited Git repository-override variables (as in a Git hook) would point -C at another
    # repository or index; stderr stays separate so warnings cannot corrupt stdout.
    System.cmd("git", ["-C", root | args],
      stderr_to_stdout: false,
      env: @cleared_git_env
    )
  rescue
    # System.cmd/3 raises when no git executable is on the PATH.
    ErlangError -> :unavailable
  end

  defp same_directory?(left, right) do
    with {:ok, a} <- File.stat(left), {:ok, b} <- File.stat(right) do
      directory_identity(a, left) == directory_identity(b, right)
    else
      _ -> false
    end
  end

  defp resolve_grounding(registry, grounding) do
    Enum.map(grounding, fn
      %{"kind" => "upstream"} = claim ->
        claim
        |> Map.delete("page")
        |> Map.put("reference", Registry.upstream_url(registry, claim))

      claim ->
        claim
    end)
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
