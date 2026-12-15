# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.PieceReferences do
  @moduledoc "Checks compiled Piece code against its declared dependencies and copy closure."

  alias Cure.Compiler.{Lexer, Parser}
  alias Cure.Compiler.Parser.FixityScan
  alias Elzoo.Registry

  @baseline ~w(erts kernel stdlib compiler elixir logger)a
  @compile_baseline [:mix | @baseline]
  @ignored_attributes ~w(doc moduledoc typedoc spec type typep opaque callback macrocallback)a
  @callback_attributes ~w(behaviour before_compile after_compile on_definition)a
  @def_forms ~w(def defp defmacro defmacrop defguard defguardp)a
  @builtin_protocol_targets [Any, BitString, PID, Reference]

  def check!(registry, compile_path) do
    {sources, cure_modules, cure_uses, elixir_refs} = ownership_index(registry)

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

    # Elixir macro expansions (`use`, `import`, `require`) and compile-time
    # module-body evaluations (`@attr Other.compute()`) can erase every trace
    # of the target module from the emitted BEAM, so source AST compile-time
    # references count for the Piece that owns the `.ex` file.
    elixir_violations =
      for {id, refs} <- elixir_refs,
          piece_closure <- List.wrap(closures[id]),
          {importer, target, explicit?} <- refs,
          violation <-
            elixir_reference_violations(
              id,
              importer,
              target,
              explicit?,
              beams,
              cure_modules,
              piece_closure,
              applications,
              platform
            ),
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

    violations = beam_violations ++ elixir_violations ++ use_violations ++ cure_duplicates

    case Enum.sort(Enum.uniq(violations)) do
      [] ->
        :ok

      violations ->
        raise ArgumentError, "Piece reference violations:\n" <> Enum.join(violations, "\n")
    end
  end

  defp ownership_index(registry) do
    Enum.reduce(registry.entries, {%{}, %{}, %{}, %{}}, fn {id, piece}, index ->
      Enum.reduce(
        Map.get(piece, "files", []),
        index,
        fn file, {sources, cure_modules, uses, elixir_refs} ->
          path = Path.expand(Path.join(piece["directory"], file), registry.root)

          case Path.split(file) do
            ["lib" | _] ->
              sources = Map.update(sources, path, [id], &[id | &1])

              elixir_refs =
                if Path.extname(file) == ".ex" and File.regular?(path) do
                  refs = elixir_source!(path)
                  Map.update(elixir_refs, id, refs, &(&1 ++ refs))
                else
                  elixir_refs
                end

              {sources, cure_modules, uses, elixir_refs}

            ["cure" | _] ->
              if Path.extname(file) == ".cure",
                do: index_cure(path, id, {sources, cure_modules, uses, elixir_refs}),
                else: {sources, cure_modules, uses, elixir_refs}

            _ ->
              {sources, cure_modules, uses, elixir_refs}
          end
        end
      )
    end)
  end

  defp index_cure(path, id, {sources, cure_modules, uses, elixir_refs}) do
    {modules, references} = cure_source!(path)

    cure_modules =
      Enum.reduce(
        modules,
        cure_modules,
        &Map.update(&2, "Cure." <> &1, [id], fn ids -> [id | ids] end)
      )

    {sources, cure_modules, Map.update(uses, id, references, &(&1 ++ references)), elixir_refs}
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

  # Parse a Piece's Elixir source to find compile-time references that macro
  # expansion or module-body evaluation can erase from the emitted BEAM:
  # `use`, `import`, `require` (anywhere in the file, including inside `def`
  # and `quote` blocks), `defimpl` protocols/targets, compile-time module
  # attributes (`@behaviour`, `@before_compile`, `@after_compile`,
  # `@on_definition`, `@derive`, `@impl Mod`), and module-body calls, structs,
  # captures, `apply/3`, and module aliases outside doc/typespec attributes.
  defp elixir_source!(path) do
    case Code.string_to_quoted(File.read!(path), file: path) do
      {:ok, ast} ->
        state = %{
          module: nil,
          first_module: nil,
          aliases: %{},
          in_def?: false,
          in_quote?: false,
          unquote_stack: [],
          refs: []
        }

        state = walk_elixir(ast, state)
        fallback = state.first_module || Path.basename(path)

        state.refs
        |> Enum.map(fn {importer, target, explicit?} ->
          {importer || fallback, target, explicit?}
        end)
        |> Enum.uniq()

      {:error, _reason} ->
        raise ArgumentError, "Elixir source is not parsable: #{path}"
    end
  end

  defp walk_elixir({:__block__, _, stmts}, state) when is_list(stmts) do
    Enum.reduce(stmts, state, &walk_elixir/2)
  end

  defp walk_elixir({form, _, [name_ast, opts]}, state)
       when form in [:defmodule, :defprotocol] do
    resolved = resolve_defmodule_name(name_ast, state)
    first_module = state.first_module || resolved

    inner_state = %{
      state
      | module: resolved || state.module,
        first_module: first_module,
        in_def?: false
    }

    after_inner = walk_elixir(opts, inner_state)
    outer_aliases = maybe_alias_nested_module(state.aliases, state.module, name_ast, resolved)

    %{
      state
      | first_module: after_inner.first_module,
        aliases: outer_aliases,
        refs: after_inner.refs
    }
  end

  defp walk_elixir({:defimpl, _, [proto_ast | rest]}, state) do
    state = record_module_ast(proto_ast, state, true)
    proto = resolve_module(proto_ast, state)
    {for_asts, body_asts} = split_defimpl_args(rest)

    state =
      Enum.reduce(for_asts, state, fn target_ast, acc ->
        case resolve_module(target_ast, acc) do
          mod when mod in @builtin_protocol_targets -> acc
          _ -> record_module_ast(target_ast, acc, true)
        end
      end)

    impl_module =
      case {proto, for_asts} do
        {p, [single]} when is_atom(p) and not is_nil(p) ->
          case resolve_module(single, state) do
            t when is_atom(t) and not is_nil(t) -> Module.concat(p, t)
            _ -> state.module
          end

        {p, []} when is_atom(p) and not is_nil(p) and not is_nil(state.module) ->
          Module.concat(p, state.module)

        _ ->
          state.module
      end

    inner_state = %{
      state
      | module: impl_module || state.module,
        first_module: state.first_module || impl_module,
        in_def?: false
    }

    after_inner = Enum.reduce(body_asts, inner_state, &walk_elixir/2)
    %{state | first_module: after_inner.first_module, refs: after_inner.refs}
  end

  defp walk_elixir({:alias, _, [target_ast]}, state) do
    %{state | aliases: apply_alias(target_ast, [], state)}
  end

  defp walk_elixir({:alias, _, [target_ast, opts]}, state) when is_list(opts) do
    %{state | aliases: apply_alias(target_ast, opts, state)}
  end

  defp walk_elixir({:require, _, [target_ast]}, state) do
    record_directive_targets(target_ast, state)
  end

  defp walk_elixir({:require, _, [target_ast, opts]}, state) when is_list(opts) do
    state = record_directive_targets(target_ast, state)
    state = %{state | aliases: apply_require_as(target_ast, opts, state)}
    if state.in_def?, do: state, else: walk_elixir(Keyword.delete(opts, :as), state)
  end

  defp walk_elixir({:import, _, [target_ast]}, state) do
    record_directive_targets(target_ast, state)
  end

  defp walk_elixir({:import, _, [target_ast, opts]}, state) do
    state = record_directive_targets(target_ast, state)
    if state.in_def?, do: state, else: walk_elixir(opts, state)
  end

  defp walk_elixir({:use, _, [target_ast]}, state) do
    record_directive_targets(target_ast, state)
  end

  defp walk_elixir({:use, _, [target_ast, opts]}, state) do
    state = record_directive_targets(target_ast, state)
    if state.in_def?, do: state, else: walk_elixir(opts, state)
  end

  defp walk_elixir({:quote, _, args}, state) when is_list(args) do
    {opts_before_do, do_blocks} = split_quote_args(args)
    state = Enum.reduce(opts_before_do, state, &walk_elixir/2)

    quote_state = %{
      state
      | in_quote?: true,
        in_def?: false,
        unquote_stack: [{state.in_quote?, state.in_def?} | state.unquote_stack]
    }

    after_quote = Enum.reduce(do_blocks, quote_state, &walk_elixir/2)
    %{state | first_module: after_quote.first_module, refs: after_quote.refs}
  end

  defp walk_elixir({unq, _, [expr]}, %{in_quote?: true, unquote_stack: [{pq, pd} | rest]} = state)
       when unq in [:unquote, :unquote_splicing] do
    unq_state = %{state | in_quote?: pq, in_def?: pd, unquote_stack: rest}
    after_unq = walk_elixir(expr, unq_state)
    %{state | first_module: after_unq.first_module, refs: after_unq.refs}
  end

  defp walk_elixir({unq, _, [expr]}, %{in_quote?: false, in_def?: true} = state)
       when unq in [:unquote, :unquote_splicing] do
    unq_state = %{state | in_def?: false}
    after_unq = walk_elixir(expr, unq_state)
    %{state | first_module: after_unq.first_module, refs: after_unq.refs}
  end

  defp walk_elixir({:@, _, [{attr, _, args}]}, %{in_def?: false} = state)
       when is_atom(attr) and is_list(args) and args != [] do
    cond do
      attr in @ignored_attributes ->
        state

      attr in @callback_attributes ->
        Enum.reduce(args, state, &walk_callback_attribute_arg/2)

      attr == :impl ->
        case args do
          [val] when val in [true, false] -> state
          [val] -> record_module_ast(val, state, true)
          _ -> state
        end

      attr == :derive ->
        Enum.reduce(args, state, &walk_derive_arg/2)

      true ->
        Enum.reduce(args, state, &walk_elixir/2)
    end
  end

  defp walk_elixir({form, _, [head | rest]}, state) when form in @def_forms do
    state = if state.in_def?, do: state, else: walk_head_unquotes(head, state)
    body_state = %{state | in_def?: true}
    after_body = Enum.reduce(rest, body_state, &walk_elixir/2)
    %{state | first_module: after_body.first_module, refs: after_body.refs}
  end

  defp walk_elixir({:->, _, [lhs, rhs]}, state) do
    inner = walk_elixir(lhs, state)
    after_rhs = walk_elixir(rhs, inner)
    %{state | first_module: after_rhs.first_module, refs: after_rhs.refs}
  end

  defp walk_elixir({:defdelegate, _, [_head, opts]}, %{in_def?: false} = state)
       when is_list(opts) do
    state =
      case Keyword.fetch(opts, :to) do
        {:ok, target_ast} -> record_module_ast(target_ast, state, true)
        :error -> state
      end

    walk_elixir(opts, state)
  end

  defp walk_elixir({:defoverridable, _, [target_ast]}, %{in_def?: false} = state) do
    state = record_module_ast(target_ast, state, true)
    walk_elixir(target_ast, state)
  end

  defp walk_elixir({{:., _, [receiver, fun]}, _, args}, %{in_def?: false} = state)
       when is_atom(fun) and is_list(args) do
    state =
      case resolve_module(receiver, state) do
        mod when is_atom(mod) and not is_nil(mod) ->
          state = add_ref(state, mod, true)

          if fun == :apply and length(args) == 3 and mod in [Kernel, :erlang] do
            record_module_ast(hd(args), state, true)
          else
            state
          end

        nil ->
          walk_elixir(receiver, state)
      end

    Enum.reduce(args, state, &walk_elixir/2)
  end

  defp walk_elixir({:apply, _, [mod_ast, _fun_ast, _args_ast] = args}, %{in_def?: false} = state) do
    state = record_module_ast(mod_ast, state, true)
    Enum.reduce(args, state, &walk_elixir/2)
  end

  defp walk_elixir({:|>, _, [lhs, rhs]}, %{in_def?: false} = state) do
    state =
      if piped_apply?(rhs, state),
        do: record_module_ast(lhs, state, true),
        else: state

    state = walk_elixir(lhs, state)
    walk_elixir(rhs, state)
  end

  defp walk_elixir({:%, _, [struct_ast, map_ast]}, %{in_def?: false} = state) do
    state = record_module_ast(struct_ast, state, true)
    walk_elixir(map_ast, state)
  end

  defp walk_elixir({:__aliases__, _, segments} = alias_ast, %{in_def?: false} = state)
       when is_list(segments) do
    state = record_module_ast(alias_ast, state, false)

    Enum.reduce(segments, state, fn
      seg, acc when is_atom(seg) -> acc
      seg, acc -> walk_elixir(seg, acc)
    end)
  end

  defp walk_elixir({form, _, args}, state) when is_list(args) do
    state = if is_tuple(form) or is_list(form), do: walk_elixir(form, state), else: state
    Enum.reduce(args, state, &walk_elixir/2)
  end

  defp walk_elixir({key, value}, state) when key in [:do, :else, :rescue, :catch, :after] do
    after_branch = walk_elixir(value, state)
    %{state | first_module: after_branch.first_module, refs: after_branch.refs}
  end

  defp walk_elixir({left, right}, state) do
    state = walk_elixir(left, state)
    walk_elixir(right, state)
  end

  defp walk_elixir(list, state) when is_list(list) do
    Enum.reduce(list, state, &walk_elixir/2)
  end

  defp walk_elixir(atom, %{in_def?: false} = state) when is_atom(atom) do
    if prefixed_module?(atom), do: add_ref(state, atom, false), else: state
  end

  defp walk_elixir(_other, state), do: state

  defp walk_head_unquotes({unq, _, [expr]}, state) when unq in [:unquote, :unquote_splicing] do
    walk_elixir(expr, state)
  end

  defp walk_head_unquotes({form, _, args}, state) when is_list(args) do
    state = if is_tuple(form) or is_list(form), do: walk_head_unquotes(form, state), else: state
    Enum.reduce(args, state, &walk_head_unquotes/2)
  end

  defp walk_head_unquotes({left, right}, state) do
    state = walk_head_unquotes(left, state)
    walk_head_unquotes(right, state)
  end

  defp walk_head_unquotes(list, state) when is_list(list) do
    Enum.reduce(list, state, &walk_head_unquotes/2)
  end

  defp walk_head_unquotes(_other, state), do: state

  defp walk_callback_attribute_arg({mod_ast, fun}, state) when is_atom(fun) do
    record_module_ast(mod_ast, state, true)
  end

  defp walk_callback_attribute_arg(arg, state) do
    state = record_module_ast(arg, state, true)
    walk_elixir(arg, state)
  end

  defp walk_derive_arg(list, state) when is_list(list) do
    Enum.reduce(list, state, &walk_derive_arg/2)
  end

  defp walk_derive_arg({mod_ast, opts}, state) do
    state = record_module_ast(mod_ast, state, true)
    walk_elixir(opts, state)
  end

  defp walk_derive_arg(mod_ast, state) do
    state = record_module_ast(mod_ast, state, true)
    walk_elixir(mod_ast, state)
  end

  defp split_defimpl_args(args) do
    Enum.reduce(args, {[], []}, fn
      kw, {fors, bodies} when is_list(kw) ->
        if Keyword.keyword?(kw) do
          new_fors =
            case Keyword.fetch(kw, :for) do
              {:ok, targets} -> List.wrap(targets)
              :error -> []
            end

          rest_kw = Keyword.delete(kw, :for)
          {fors ++ new_fors, bodies ++ if(rest_kw == [], do: [], else: [rest_kw])}
        else
          {fors, bodies ++ [kw]}
        end

      other, {fors, bodies} ->
        {fors, bodies ++ [other]}
    end)
  end

  defp split_quote_args(args) do
    Enum.reduce(args, {[], []}, fn
      kw, {opts, dos} when is_list(kw) ->
        if Keyword.keyword?(kw) do
          {do_part, rest_kw} = Keyword.split(kw, [:do])
          {opts ++ if(rest_kw == [], do: [], else: [rest_kw]), dos ++ Keyword.values(do_part)}
        else
          {opts ++ [kw], dos}
        end

      other, {opts, dos} ->
        {opts ++ [other], dos}
    end)
  end

  defp record_directive_targets({{:., _, [prefix_ast, :{}]}, _, items}, state)
       when is_list(items) do
    case resolve_module(prefix_ast, state) do
      prefix when is_atom(prefix) and not is_nil(prefix) ->
        Enum.reduce(items, state, fn
          {:__aliases__, _, segs}, acc when is_list(segs) and segs != [] ->
            if Enum.all?(segs, &is_atom/1),
              do: add_ref(acc, Module.concat([prefix | segs]), true),
              else: acc

          _other, acc ->
            acc
        end)

      _ ->
        state
    end
  end

  defp record_directive_targets(target_ast, state) do
    record_module_ast(target_ast, state, true)
  end

  defp apply_alias({{:., _, [prefix_ast, :{}]}, _, items}, _opts, state) when is_list(items) do
    case resolve_module(prefix_ast, state) do
      prefix when is_atom(prefix) and not is_nil(prefix) ->
        Enum.reduce(items, state.aliases, fn
          {:__aliases__, _, segs}, acc when is_list(segs) and segs != [] ->
            if Enum.all?(segs, &is_atom/1),
              do: Map.put(acc, List.last(segs), Module.concat([prefix | segs])),
              else: acc

          _other, acc ->
            acc
        end)

      _ ->
        state.aliases
    end
  end

  defp apply_alias(target_ast, opts, state) do
    case resolve_module(target_ast, state) do
      full when is_atom(full) and not is_nil(full) ->
        short =
          case Keyword.get(opts, :as) do
            {:__aliases__, _, [as_atom]} when is_atom(as_atom) ->
              as_atom

            nil ->
              default_alias_name(target_ast, full)

            _ ->
              nil
          end

        if short, do: Map.put(state.aliases, short, full), else: state.aliases

      _ ->
        state.aliases
    end
  end

  defp apply_require_as(target_ast, opts, state) do
    case Keyword.fetch(opts, :as) do
      {:ok, {:__aliases__, _, [as_atom]}} when is_atom(as_atom) ->
        case resolve_module(target_ast, state) do
          full when is_atom(full) and not is_nil(full) -> Map.put(state.aliases, as_atom, full)
          _ -> state.aliases
        end

      _ ->
        state.aliases
    end
  end

  defp default_alias_name({:__aliases__, _, segs}, _full) when is_list(segs) and segs != [] do
    case List.last(segs) do
      atom when is_atom(atom) -> atom
      _ -> nil
    end
  end

  defp default_alias_name({:__MODULE__, _, nil}, full) do
    case Module.split(full) do
      [] -> nil
      parts -> parts |> List.last() |> String.to_atom()
    end
  end

  defp default_alias_name(_ast, _full), do: nil

  defp resolve_defmodule_name({:__aliases__, _, [:"Elixir" | rest]}, _state) do
    if rest != [] and Enum.all?(rest, &is_atom/1), do: Module.concat(rest)
  end

  defp resolve_defmodule_name({:__aliases__, _, [{:__MODULE__, _, nil} | rest]}, state) do
    if not state.in_quote? and is_atom(state.module) and not is_nil(state.module) and
         Enum.all?(rest, &is_atom/1) do
      Module.concat([state.module | rest])
    end
  end

  defp resolve_defmodule_name({:__aliases__, _, [first | _] = segments}, state)
       when is_atom(first) do
    if Enum.all?(segments, &is_atom/1) do
      cond do
        state.in_quote? ->
          Module.concat(segments)

        is_atom(state.module) and not is_nil(state.module) ->
          Module.concat([state.module | segments])

        true ->
          expand_alias_segments(segments, state.aliases)
      end
    end
  end

  defp resolve_defmodule_name(mod, _state) when is_atom(mod) and mod not in [nil, true, false],
    do: mod

  defp resolve_defmodule_name(_other, _state), do: nil

  defp maybe_alias_nested_module(aliases, outer_module, {:__aliases__, _, [first | _]}, resolved)
       when is_atom(outer_module) and not is_nil(outer_module) and is_atom(first) and
              first != :"Elixir" and is_atom(resolved) and not is_nil(resolved) do
    Map.put(aliases, first, Module.concat([outer_module, first]))
  end

  defp maybe_alias_nested_module(aliases, _outer_module, _name_ast, _resolved), do: aliases

  defp resolve_module({:__MODULE__, _, nil}, %{in_quote?: false, module: mod})
       when is_atom(mod) and not is_nil(mod),
       do: mod

  defp resolve_module({:__aliases__, _, [:"Elixir" | rest]}, _state) do
    if rest != [] and Enum.all?(rest, &is_atom/1), do: Module.concat(rest)
  end

  defp resolve_module({:__aliases__, _, [{:__MODULE__, _, nil} | rest]}, state) do
    if not state.in_quote? and is_atom(state.module) and not is_nil(state.module) and
         Enum.all?(rest, &is_atom/1) do
      Module.concat([state.module | rest])
    end
  end

  defp resolve_module({:__aliases__, _, segments}, state)
       when is_list(segments) and segments != [] do
    if Enum.all?(segments, &is_atom/1), do: expand_alias_segments(segments, state.aliases)
  end

  defp resolve_module(mod, _state) when is_atom(mod) and mod not in [nil, true, false], do: mod
  defp resolve_module(_other, _state), do: nil

  defp piped_apply?({:apply, _, [_fun_ast, _args_ast]}, _state), do: true

  defp piped_apply?({{:., _, [receiver, :apply]}, _, [_fun_ast, _args_ast]}, state) do
    resolve_module(receiver, state) in [Kernel, :erlang]
  end

  defp piped_apply?(_rhs, _state), do: false

  defp expand_alias_segments([first | rest], aliases) do
    case Map.fetch(aliases, first) do
      {:ok, expanded} when rest == [] -> expanded
      {:ok, expanded} -> Module.concat([expanded | rest])
      :error -> Module.concat([first | rest])
    end
  end

  defp record_module_ast(ast, state, explicit?) do
    case resolve_module(ast, state) do
      mod when is_atom(mod) and not is_nil(mod) -> add_ref(state, mod, explicit?)
      _ -> state
    end
  end

  defp add_ref(state, target, explicit?) do
    %{state | refs: [{state.module, target, explicit?} | state.refs]}
  end

  defp elixir_reference_violations(
         id,
         importer,
         target,
         explicit?,
         beams,
         cure_modules,
         {kinds, otp, packages},
         applications,
         platform
       ) do
    cond do
      target == importer ->
        []

      Map.has_key?(beams, target) ->
        {_, owners} = Map.fetch!(beams, target)

        case module_kind(owners, kinds) do
          nil -> []
          kind -> [message(id, importer, target, kind)]
        end

      Map.has_key?(cure_modules, Atom.to_string(target)) ->
        owners = Map.fetch!(cure_modules, Atom.to_string(target))

        case module_kind(owners, kinds) do
          nil -> []
          kind -> [message(id, importer, target, kind)]
        end

      explicit? or :code.which(target) != :non_existing or
          String.starts_with?(Atom.to_string(target), "Cure.Std.") ->
        case application_access(target, otp, packages, applications, platform, @compile_baseline) do
          {_app, true} -> []
          {app, false} -> [message(id, importer, app, "undeclared application")]
        end

      true ->
        []
    end
  end

  defp application_access(module, otp, packages, applications, platform, baseline \\ @baseline) do
    case :code.which(module) do
      :preloaded ->
        {:erts, true}

      path when is_list(path) ->
        directory = path |> to_string() |> Path.expand() |> Path.dirname()

        case application_at(module, directory, applications) do
          {app_directory, {app, _}} ->
            allowed? =
              app in baseline or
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
