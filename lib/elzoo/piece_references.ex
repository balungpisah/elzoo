# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.PieceReferences do
  @moduledoc "Checks compiled Piece code against its declared copy closure."

  alias Elzoo.Registry

  @baseline ~w(erts kernel stdlib compiler elixir logger)a

  def check!(registry, compile_path) do
    {sources, cure_modules} = ownership_index(registry)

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

    violations =
      for {module, {beam, owners}} <- beams,
          id <- owners,
          violation <-
            ownership_violations(id, module, owners) ++
              references(beam, id, module, beams, closures[id], applications, platform),
          do: violation

    case Enum.sort(Enum.uniq(violations)) do
      [] ->
        :ok

      violations ->
        raise ArgumentError, "Piece reference violations:\n" <> Enum.join(violations, "\n")
    end
  end

  defp ownership_index(registry) do
    Enum.reduce(registry.entries, {%{}, %{}}, fn {id, piece}, index ->
      Enum.reduce(Map.get(piece, "files", []), index, fn file, {sources, cure_modules} ->
        path = Path.expand(Path.join(piece["directory"], file), registry.root)

        case Path.split(file) do
          ["lib" | _] ->
            {Map.update(sources, path, [id], &[id | &1]), cure_modules}

          ["cure" | _] ->
            if Path.extname(file) == ".cure" do
              [_, name] = Regex.run(~r/^\s*mod[ \t]+([\w.]+)/m, File.read!(path))
              {sources, Map.update(cure_modules, "Cure." <> name, [id], &[id | &1])}
            else
              {sources, cure_modules}
            end

          _ ->
            {sources, cure_modules}
        end
      end)
    end)
  end

  defp ownership_violations(id, module, owners) do
    for other <- owners, other != id, do: message(id, module, other, "duplicate ownership")
  end

  defp closure(registry, id, app_dependencies) do
    pieces = Registry.select!(registry, [id])
    ids = MapSet.new(pieces, & &1["id"])

    otp = pieces |> Enum.flat_map(&Map.get(&1, "applications", [])) |> MapSet.new()

    packages =
      for piece <- pieces,
          provider <- piece["providers"],
          package = registry.providers[provider]["package"],
          do: String.to_atom(package)

    {ids, otp, app_closure(packages, app_dependencies, MapSet.new())}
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

  defp module_kind(owners, ids) do
    if Enum.any?(owners, &MapSet.member?(ids, &1)), do: nil, else: "outside Piece closure"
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
