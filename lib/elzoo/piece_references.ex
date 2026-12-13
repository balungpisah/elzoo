# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.PieceReferences do
  @moduledoc "Checks compiled Piece code against its declared dependencies and copy closure."

  alias Cure.Compiler.{Lexer, Parser}
  alias Cure.Compiler.Parser.FixityScan
  alias Elzoo.Registry

  @baseline ~w(erts kernel stdlib compiler elixir logger)a

  def check!(registry, compile_path) do
    {sources, cure_modules, cure_uses} = ownership_index(registry)

    beams =
      for path <- Path.wildcard(Path.join(compile_path, "*.beam")), into: %{} do
        {:ok, {module, [compile_info: info]}} =
          :beam_lib.chunks(String.to_charlist(path), [:compile_info], [:allow_missing_chunks])

        source =
          with info when is_list(info) <- info,
               source when not is_nil(source) <- info[:source],
               do: Path.expand(to_string(source), registry.root)

        owners =
          Enum.uniq(
            Map.get(sources, source, []) ++ Map.get(cure_modules, Atom.to_string(module), [])
          )

        {module, {String.to_charlist(path), owners}}
      end

    applications = applications_by_path()
    app_dependencies = Map.new(applications, fn {_path, {app, deps}} -> {app, deps} end)
    platform = [to_string(:code.root_dir()), Path.dirname(to_string(:code.lib_dir(:elixir)))]

    closures =
      for {id, %{"status" => "ready"}} <- registry.entries,
          into: %{},
          do: {id, closure(registry, id, app_dependencies)}

    beam_violations =
      for {module, {beam, owners}} <- beams,
          id <- owners,
          violation <-
            ownership_violations(id, module, owners) ++
              references(beam, id, module, beams, closures[id], applications, platform),
          do: violation

    # Cure writes one BEAM per source file, named after its first module, and
    # erases type-only imports. So the `use` imports of the source count for
    # the Piece that owns the file, whatever BEAMs exist.
    use_violations =
      for {id, imports} <- cure_uses,
          {kinds, _otp, _packages} <- List.wrap(closures[id]),
          {importer, source} <- imports,
          target = String.to_atom("Cure." <> source),
          owners = cure_owners(target, beams, cure_modules),
          kind = module_kind(owners, kinds),
          do: message(id, String.to_atom("Cure." <> importer), target, kind)

    # Two Pieces may declare the same Cure module, also one without a BEAM.
    cure_duplicates =
      for {module, owners} <- cure_modules,
          owners = Enum.uniq(owners),
          id <- owners,
          violation <- ownership_violations(id, String.to_atom(module), owners),
          do: violation

    violations = beam_violations ++ use_violations ++ cure_duplicates

    case Enum.sort(Enum.uniq(violations)) do
      [] ->
        :ok

      violations ->
        raise ArgumentError, "Piece reference violations:\n" <> Enum.join(violations, "\n")
    end
  end

  defp ownership_index(registry) do
    Enum.reduce(registry.entries, {%{}, %{}, %{}}, fn {id, piece}, index ->
      Enum.reduce(Map.get(piece, "files", []), index, fn file, {sources, cure_modules, uses} ->
        path = Path.expand(Path.join(piece["directory"], file), registry.root)

        case Path.split(file) do
          ["lib" | _] ->
            {Map.update(sources, path, [id], &[id | &1]), cure_modules, uses}

          ["cure" | _] ->
            if Path.extname(file) == ".cure",
              do: index_cure(path, id, {sources, cure_modules, uses}),
              else: {sources, cure_modules, uses}

          _ ->
            {sources, cure_modules, uses}
        end
      end)
    end)
  end

  defp index_cure(path, id, {sources, cure_modules, uses}) do
    {modules, references} = cure_source!(path)

    cure_modules =
      Enum.reduce(
        modules,
        cure_modules,
        &Map.update(&2, "Cure." <> &1, [id], fn ids -> [id | ids] end)
      )

    {sources, cure_modules, Map.update(uses, id, references, &(&1 ++ references))}
  end

  # A Cure module may have no BEAM of its own (a later module of a file), so
  # its owners come from the source index; other targets from their BEAM.
  defp cure_owners(target, beams, cure_modules) do
    case beams[target] do
      {_, owners} -> owners
      nil -> cure_modules[Atom.to_string(target)]
    end
  end

  # The references are those of Cure's own dependency discovery, the
  # functions that Cure.Compiler.DepGraph applies to a parsed file:
  # FixityScan.collect_uses/1 (every `use` in the file, also outside a
  # module, with grouped imports expanded) and
  # FixityScan.collect_qualified_targets/2 (modules named by qualified calls
  # and types). DepGraph.scan/2 is not usable here: it resolves imports as it
  # parses, and for an import outside the scanned files it falls back to a
  # harvest that drops every module after the first. The declared modules
  # mirror DepGraph's private collect_declared_modules/1. The parser skips
  # comments and string literals.
  defp cure_source!(path) do
    with {:ok, tokens} <- Lexer.tokenize(File.read!(path), emit_events: false),
         {:ok, ast} <- Parser.parse(tokens, emit_events: false),
         [first | _] = modules <- declared_modules(ast) do
      uses = FixityScan.collect_uses(ast)

      references =
        for {importer, node} <- top_level(ast, first),
            reference <-
              FixityScan.collect_uses(node) ++ FixityScan.collect_qualified_targets(node, uses),
            uniq: true,
            do: {importer, reference.target}

      {modules, references}
    else
      _ -> raise ArgumentError, "Cure source declares no parsable module: #{path}"
    end
  end

  @module_containers [:module, :proof]

  defp declared_modules(ast) do
    ast
    |> walk([], fn
      {:container, meta, _}, acc when is_list(meta) ->
        if meta[:container_type] in @module_containers, do: [meta[:name] | acc], else: acc

      {:lift_module, meta, _}, acc when is_list(meta) ->
        [meta[:module] | acc]

      _, acc ->
        acc
    end)
    |> Enum.reverse()
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp walk({_tag, _meta, children} = node, acc, fun), do: walk(children, fun.(node, acc), fun)
  defp walk(list, acc, fun) when is_list(list), do: Enum.reduce(list, acc, &walk(&1, &2, fun))
  defp walk(_other, acc, _fun), do: acc

  # Each top-level module reports its own references; a reference outside any
  # module (a file-level `use`) reports under the first module of the file.
  defp top_level(ast, first) do
    items = with {:block, _, items} when is_list(items) <- ast, do: items
    for item <- List.wrap(items), do: {module_name(item) || first, item}
  end

  defp module_name({:container, meta, _}) when is_list(meta),
    do: if(meta[:container_type] in @module_containers, do: binary(meta[:name]))

  defp module_name({:lift_module, meta, _}) when is_list(meta), do: binary(meta[:module])
  defp module_name(_item), do: nil

  defp binary(name) when is_binary(name), do: name
  defp binary(_name), do: nil

  defp ownership_violations(id, module, owners) do
    for other <- owners, other != id, do: message(id, module, other, "duplicate ownership")
  end

  defp closure(registry, id, app_dependencies) do
    pieces = Registry.select!(registry, [id])
    ids = MapSet.new(pieces, & &1["id"])
    direct = MapSet.new([id | registry.entries[id]["dependencies"]])

    otp = pieces |> Enum.flat_map(&Map.get(&1, "applications", [])) |> MapSet.new()

    packages =
      for piece <- pieces,
          provider <- piece["providers"],
          package = registry.providers[provider]["package"],
          do: String.to_atom(package)

    {{ids, direct}, otp, app_closure(packages, app_dependencies, MapSet.new())}
  end

  defp app_closure([], _dependencies, seen), do: seen

  defp app_closure([app | rest], dependencies, seen) do
    if MapSet.member?(seen, app) do
      app_closure(rest, dependencies, seen)
    else
      app_closure(Map.get(dependencies, app, []) ++ rest, dependencies, MapSet.put(seen, app))
    end
  end

  defp applications_by_path do
    for directory <- :code.get_path(),
        directory = Path.expand(to_string(directory)),
        file <- Path.wildcard(Path.join(directory, "*.app")),
        {:ok, [{:application, app, spec}]} <- [:file.consult(String.to_charlist(file))],
        into: %{} do
      {directory,
       {app, Keyword.get(spec, :applications, []) ++ Keyword.get(spec, :included_applications, [])}}
    end
  end

  defp references(beam, id, module, beams, {ids, otp, packages}, applications, platform) do
    {:ok, {^module, chunks}} =
      :beam_lib.chunks(beam, [:atoms, :literals, :attributes, :imports], [:allow_missing_chunks])

    referenced_atoms =
      term_atoms([chunks[:atoms], chunks[:literals], chunks[:attributes]], MapSet.new())

    module_violations =
      for target <- referenced_atoms,
          {_, owners} <- List.wrap(beams[target]),
          kind = module_kind(owners, ids),
          do: message(id, module, target, kind)

    imported_modules = for {target, _, _} <- chunks[:imports], into: MapSet.new(), do: target
    external_funs = external_fun_modules(chunks[:literals], MapSet.new())

    prefixed_modules =
      for target <- referenced_atoms,
          prefixed_module?(target),
          :code.which(target) != :non_existing or
            String.starts_with?(Atom.to_string(target), "Cure.Std."),
          into: MapSet.new(),
          do: target

    application_targets =
      imported_modules
      |> MapSet.union(external_funs)
      |> MapSet.union(prefixed_modules)

    application_violations =
      for target <- application_targets,
          not Map.has_key?(beams, target),
          {app, allowed?} = application_access(target, otp, packages, applications, platform),
          not allowed?,
          do: message(id, module, app, "undeclared application")

    module_violations ++ application_violations
  end

  defp module_kind([], _ids), do: "root module"

  defp module_kind(owners, {closure, direct}) do
    cond do
      Enum.any?(owners, &MapSet.member?(direct, &1)) ->
        nil

      owner = Enum.find(owners, &MapSet.member?(closure, &1)) ->
        "transitive-only Piece dependency; declare #{owner} in dependencies"

      true ->
        "outside Piece closure"
    end
  end

  defp prefixed_module?(atom) when is_atom(atom) do
    name = Atom.to_string(atom)
    String.starts_with?(name, "Elixir.") or String.starts_with?(name, "Cure.")
  end

  defp external_fun_modules(term, acc) when is_function(term) do
    case {Function.info(term, :type), Function.info(term, :module)} do
      {{:type, :external}, {:module, mod}} -> MapSet.put(acc, mod)
      _ -> acc
    end
  end

  defp external_fun_modules([head | tail], acc),
    do: external_fun_modules(tail, external_fun_modules(head, acc))

  defp external_fun_modules(term, acc) when is_tuple(term),
    do: external_fun_modules(Tuple.to_list(term), acc)

  defp external_fun_modules(term, acc) when is_map(term),
    do: external_fun_modules(Map.to_list(term), acc)

  defp external_fun_modules(_, acc), do: acc

  # The atom table carries instruction operands and imports. External captures
  # can also be stored as literal function terms in the literal table.
  defp term_atoms(term, acc) when is_atom(term), do: MapSet.put(acc, term)
  defp term_atoms([head | tail], acc), do: term_atoms(tail, term_atoms(head, acc))
  defp term_atoms(term, acc) when is_tuple(term), do: term_atoms(Tuple.to_list(term), acc)
  defp term_atoms(term, acc) when is_map(term), do: term_atoms(Map.to_list(term), acc)

  defp term_atoms(term, acc) when is_function(term),
    do: term_atoms(Function.info(term, :module), acc)

  defp term_atoms(_, acc), do: acc

  defp application_access(module, otp, packages, applications, platform) do
    case :code.which(module) do
      :preloaded ->
        {:erts, true}

      path when is_list(path) ->
        directory = path |> to_string() |> Path.expand() |> Path.dirname()

        case application_at(module, directory, applications) do
          {app_directory, {app, _}} ->
            allowed? =
              app in @baseline or
                if Enum.any?(platform, &(Path.relative_to(app_directory, &1) != app_directory)) do
                  MapSet.member?(otp, Atom.to_string(app))
                else
                  MapSet.member?(packages, app)
                end

            {app, allowed?}

          nil ->
            fallback_application(module, packages)
        end

      _ ->
        fallback_application(module, packages)
    end
  end

  defp application_at(module, directory, applications) do
    if Path.basename(directory) == "consolidated" do
      # Mix generates consolidated protocol BEAMs outside the owning app's
      # ebin. The original is still on the code path.
      beam = Atom.to_string(module) <> ".beam"

      Enum.find_value(:code.get_path(), fn path ->
        path = Path.expand(to_string(path))

        if applications[path] && File.regular?(Path.join(path, beam)),
          do: {path, applications[path]}
      end)
    else
      if application = applications[directory], do: {directory, application}
    end
  end

  defp fallback_application(module, packages) do
    if String.starts_with?(Atom.to_string(module), "Cure.Std.") do
      {:cure, MapSet.member?(packages, :cure)}
    else
      {module, false}
    end
  end

  defp message(id, module, target, kind),
    do: "#{id}: #{inspect(module)} references #{inspect(target)} (#{kind})"
end
