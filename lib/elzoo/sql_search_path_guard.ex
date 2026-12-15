# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.SqlSearchPathGuard do
  @moduledoc """
  Static guard for CVE-2018-1058 (`search_path = pg_catalog, <untrusted>`) SQL function and
  operator qualification across all Piece library files (`pieces/*/*/lib/`).

  PostgreSQL resolves an exact argument-type match in a later `search_path` schema ahead of
  an implicit-cast or polymorphic candidate in `pg_catalog`. This guard parses every Piece
  Elixir file via `Code.string_to_quoted!/2`, builds a module-aware call and module-attribute
  graph (resolving `alias` directives, default-argument arity ranges, local helper calls,
  module attribute references, and cross-module helpers called in string-building/SQL
  contexts), propagates reachability from every SQL-emitting function or attribute (excluding
  docs and declared runtime-pinned helpers), and flags:

  - unqualified single-argument `unnest(...)` (multi-arg `UNNEST(a, b, ...)` SQL grammar is allowed),
  - unqualified calls to listed polymorphic/implicit-cast functions,
  - bare `<=>` extension operators outside `OPERATOR(... <=>)`,
  - bare `EXTRACT(EPOCH FROM ...) <op> <int>` and explicit `::numeric`/`::decimal` `<op> <int>`
    comparisons or arithmetic without `OPERATOR(pg_catalog.<op>)` and numeric operands, and
  - bare explicit `::varchar`/`::bpchar`/`::character [varying]` comparisons or concatenation
    against string literals or `::text` without `OPERATOR(pg_catalog.<op>)` and `::pg_catalog.text`.

  Limits: this static AST pass cannot infer PostgreSQL column types for untyped column
  expressions (for example, `WHERE minor_units <> 0` where `minor_units` is a `numeric`
  column in the database schema). Untyped column expressions in DDL and runtime SQL are
  verified by the companion live PostgreSQL 19 shadow-schema harness in
  `test/sql_search_path_completeness_test.exs`.

  Only the specific functions that execute strictly inside an enforced
  `SET LOCAL search_path = pg_catalog, pg_temp` boundary (`audit_log.ex`: `catalog/3`,
  `trigger_sql/1`, `probe/3`; `tenant_isolation.ex`: `reader_facts/2`, `tree_facts/4`) and
  `audit_log/definitions.ex` (whose installed function bodies are pinned in `pg_proc.proconfig`
  by `AuditLog.Migration.secure/1`) are exempted; unpinned functions in those same files
  (such as `AuditLog.read/3`, `read_sql/2`, `read_transaction/4`, and `TenantIsolation.transact/3`)
  remain checked.
  """

  # Function-level (not whole-file) exemptions for catalog-inspection helpers that execute
  # strictly after `SET LOCAL search_path = pg_catalog, pg_temp`.
  @runtime_pinned_functions %{
    "pieces/state/audit-log/lib/elzoo/audit_log.ex" =>
      MapSet.new([{:catalog, 3}, {:trigger_sql, 1}, {:probe, 3}]),
    "pieces/state/tenant-isolation/lib/elzoo/tenant_isolation.ex" =>
      MapSet.new([{:reader_facts, 2}, {:tree_facts, 4}])
  }

  @ddl_pinned_files MapSet.new([
                      "pieces/state/audit-log/lib/elzoo/audit_log/definitions.ex"
                    ])

  @non_code_attrs MapSet.new([
                    :doc,
                    :moduledoc,
                    :typedoc,
                    :spec,
                    :type,
                    :typep,
                    :opaque,
                    :callback,
                    :macrocallback,
                    :impl,
                    :behaviour,
                    :enforce_keys,
                    :derive
                  ])

  @hijackable_functions MapSet.new(~w(
    convert_from
    convert_to
    cardinality
    array_length
    array_position
    array_append
    array_cat
    lower
    upper
    btrim
    ltrim
    rtrim
    regexp_replace
    to_tsvector
    websearch_to_tsquery
    plainto_tsquery
    phraseto_tsquery
    ts_rank_cd
    ts_rank
    to_regclass
    to_regtype
    to_jsonb
    jsonb_build_object
    array_agg
    string_agg
    current_setting
    set_config
    pg_advisory_xact_lock
    pg_try_advisory_xact_lock
    pg_advisory_lock
    pg_try_advisory_lock
    has_function_privilege
    has_table_privilege
    has_schema_privilege
    pg_has_role
    pg_get_expr
    pg_get_constraintdef
    pg_get_indexdef
    pg_get_functiondef
    pg_get_triggerdef
    pg_operator_is_visible
  ))

  @sql_statement_re ~r/\b(?:SELECT\b|INSERT\s+INTO\b|UPDATE\s+\S+(?:\s+(?:AS\s+)?[a-z_][a-z0-9_]*)?\s+SET\b|DELETE\s+FROM\b|CREATE\s+(?:OR\s+REPLACE\s+)?(?:TABLE|UNIQUE\s+INDEX|INDEX|FUNCTION|POLICY|TRIGGER)\b|ALTER\s+(?:TABLE|FUNCTION)\b|CHECK\s*\(|USING\s*\(|WITH\s+CHECK\s*\()/i

  @func_call_re ~r/(?<![.\w])([a-z_][a-z0-9_]*)\s*\(/i
  @bare_vector_op_re ~r/(?<!\.)<=>/
  @extract_start_re ~r/\bEXTRACT\s*\(\s*EPOCH\s+FROM\b/i

  @int_cast_fragment ~S"(?:\$\d+|\b[a-z_][a-z0-9_.]*\b)\s*::\s*(?:pg_catalog\.)?(?:int2|int4|int8|int|integer|smallint|bigint)\b"
  @int_literal_fragment ~S"(?<![.$\w])\d+\b(?!\s*(?:\.\d|::\s*(?:pg_catalog\.)?(?:numeric|decimal)\b))"
  @int_operand_fragment "(?:#{@int_cast_fragment}|-?#{@int_literal_fragment})"
  @num_cast_fragment ~S"::\s*(?:pg_catalog\.)?(?:numeric|decimal)\b(?:\s*\(\s*\d+(?:\s*,\s*\d+)?\s*\))?"
  @bare_num_op_fragment ~S"(?:<>|!=|>=|<=|=|>|<|\*|\+|-|\/)"

  @extract_tail_num_op_re ~r/\A[\s)]*#{@bare_num_op_fragment}\s*#{@int_operand_fragment}/i
  @numeric_cast_right_int_re ~r/#{@num_cast_fragment}[\s)]*#{@bare_num_op_fragment}\s*#{@int_operand_fragment}/i
  @int_left_numeric_cast_re ~r/#{@int_operand_fragment}\s*#{@bare_num_op_fragment}\s*[\s(]*(?:\$\d+|\b[a-z_][a-z0-9_.]*\b|\([^)]*\))\s*#{@num_cast_fragment}/i

  @varchar_cast_fragment ~S"::\s*(?:pg_catalog\.)?(?:varchar|bpchar|character\s+varying|character)\b(?:\s*\(\s*\d+\s*\))?"
  @varchar_expr_fragment "[\\s(]*(?:\\$\\d+|\\b[a-z_][a-z0-9_.]*\\b|\\([^)]*\\))\\s*#{@varchar_cast_fragment}"
  @text_or_str_fragment ~S"(?:'[^']*'(?:\s*::\s*(?:pg_catalog\.)?text\b)?|(?:\$\d+|\b[a-z_][a-z0-9_.]*\b)\s*::\s*(?:pg_catalog\.)?text\b)"
  @bare_str_op_fragment ~S"(?:<>|!=|>=|<=|=|>|<|\|\||!~\*|!~|~\*|~)"

  @varchar_right_text_re ~r/#{@varchar_cast_fragment}[\s)]*#{@bare_str_op_fragment}\s*(?:#{@text_or_str_fragment}|#{@varchar_expr_fragment})/i
  @text_left_varchar_re ~r/#{@text_or_str_fragment}\s*#{@bare_str_op_fragment}\s*#{@varchar_expr_fragment}/i

  @query_runner_names MapSet.new([:execute, :query, :query!, :sql!, :q!, :q, :scoped_q!, :marks!])
  @string_join_calls MapSet.new([
                       {[:Enum], :join},
                       {[:Enum], :map_join},
                       {[:IO], :iodata_to_binary},
                       {[:Kernel], :<>}
                     ])

  @type violation :: %{
          file: String.t(),
          line: pos_integer(),
          rule: atom(),
          detail: String.t()
        }

  @doc "Per-file function-level exemptions for helpers running inside `SET LOCAL search_path = pg_catalog, pg_temp`."
  def runtime_pinned_functions, do: @runtime_pinned_functions

  @doc "Functions checked for explicit `pg_catalog.` qualification."
  def hijackable_functions, do: @hijackable_functions

  @doc """
  Checks all `pieces/*/*/lib/**/*.ex` under `root` and raises `ArgumentError` on any violation.
  """
  def check!(root \\ File.cwd!()) do
    case scan_root(root) do
      [] ->
        :ok

      violations ->
        formatted =
          Enum.map_join(violations, "\n", fn v ->
            "  #{v.file}:#{v.line} [#{v.rule}] #{v.detail}"
          end)

        raise ArgumentError, "SQL search_path qualification violations found:\n#{formatted}"
    end
  end

  @doc "Sorted list of all Piece library `.ex` file paths under `root`."
  @spec piece_lib_files(String.t()) :: [String.t()]
  def piece_lib_files(root \\ File.cwd!()) do
    Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*.ex"))
    |> Enum.sort()
  end

  @doc """
  Returns a list of violations across all `pieces/*/*/lib/**/*.ex` files under `root`.

  Builds one repo-wide module call graph across all non-DDL-pinned Piece library files so
  cross-function and cross-module SQL fragment helpers are checked transitively from every
  SQL-emitting function or module attribute.
  """
  @spec scan_root(String.t()) :: [violation()]
  def scan_root(root \\ File.cwd!()) do
    {pin_violations, parsed_units} =
      piece_lib_files(root)
      |> Enum.reduce({[], []}, fn abs_path, {pins_acc, units_acc} ->
        rel = Path.relative_to(abs_path, root)
        source = File.read!(abs_path)

        cond do
          MapSet.member?(@ddl_pinned_files, rel) ->
            {pins_acc, units_acc}

          Map.has_key?(@runtime_pinned_functions, rel) ->
            new_pins =
              if String.contains?(source, "SET LOCAL search_path = pg_catalog, pg_temp") do
                pins_acc
              else
                [
                  %{
                    file: rel,
                    line: 1,
                    rule: :missing_search_path_pin,
                    detail:
                      "declared runtime-pinned file no longer pins SET LOCAL search_path = pg_catalog, pg_temp"
                  }
                  | pins_acc
                ]
              end

            exempt_funs = Map.fetch!(@runtime_pinned_functions, rel)
            ast = Code.string_to_quoted!(source, file: rel, columns: true)
            units = extract_units(ast, rel, exempt_funs)
            {new_pins, Enum.reverse(units, units_acc)}

          true ->
            ast = Code.string_to_quoted!(source, file: rel, columns: true)
            units = extract_units(ast, rel, MapSet.new())
            {pins_acc, Enum.reverse(units, units_acc)}
        end
      end)

    Enum.reverse(pin_violations) ++ scan_units(Enum.reverse(parsed_units))
  end

  @doc "Scans Elixir source text and returns any CVE-2018-1058 SQL qualification violations."
  @spec scan_source(String.t(), String.t(), keyword()) :: [violation()]
  def scan_source(source, label \\ "<source>", opts \\ []) when is_binary(source) do
    exempt_funs = Keyword.get(opts, :exempt_functions, MapSet.new())
    ast = Code.string_to_quoted!(source, file: label, columns: true)

    ast
    |> extract_units(label, exempt_funs)
    |> scan_units()
  end

  # --- Module / function / attribute graph extraction ---

  defp extract_units(ast, file, exempt_funs) do
    {units, top_nodes} = collect_modules(ast, [], file, exempt_funs, [], [])

    case top_nodes do
      [] ->
        Enum.reverse(units)

      items ->
        top_mod = {:__top__, file}
        unit = build_unit(top_mod, file, %{}, items, exempt_funs)
        Enum.reverse([unit | units])
    end
  end

  defp collect_modules({:__block__, _meta, exprs}, prefix, file, exempt, units, top_acc)
       when is_list(exprs) do
    Enum.reduce(exprs, {units, top_acc}, fn expr, {u, t} ->
      collect_modules(expr, prefix, file, exempt, u, t)
    end)
  end

  defp collect_modules(
         {:defmodule, _meta, [mod_ast, [do: body]]},
         prefix,
         file,
         exempt,
         units,
         top_acc
       ) do
    mod_parts = alias_parts(mod_ast)
    full_mod = prefix ++ mod_parts
    body_exprs = block_exprs(body)
    aliases = collect_aliases(body_exprs, %{})

    {nested_units, own_exprs, nested_aliases} =
      Enum.reduce(body_exprs, {[], [], %{}}, fn expr, {nu, oe, na} ->
        case expr do
          {:defmodule, _, [sub_mod_ast, _]} ->
            sub_parts = alias_parts(sub_mod_ast)

            na2 =
              if sub_parts == [], do: na, else: Map.put(na, hd(sub_parts), full_mod ++ sub_parts)

            {u2, _} = collect_modules(expr, full_mod, file, exempt, nu, [])
            {u2, oe, na2}

          other ->
            {nu, [other | oe], na}
        end
      end)

    merged_aliases = Map.merge(nested_aliases, aliases)
    unit = build_unit(full_mod, file, merged_aliases, Enum.reverse(own_exprs), exempt)
    {nested_units ++ [unit | units], top_acc}
  end

  defp collect_modules(other, _prefix, _file, _exempt, units, top_acc) do
    {units, [other | top_acc]}
  end

  defp block_exprs({:__block__, _meta, exprs}) when is_list(exprs), do: exprs
  defp block_exprs(expr), do: [expr]

  defp alias_parts({:__aliases__, _meta, parts}) when is_list(parts), do: parts
  defp alias_parts(atom) when is_atom(atom), do: [atom]
  defp alias_parts(_), do: []

  defp collect_aliases(exprs, acc) do
    Enum.reduce(exprs, acc, fn
      {:alias, _meta, [{:__aliases__, _, parts}]}, map ->
        Map.put(map, List.last(parts), parts)

      {:alias, _meta, [{:__aliases__, _, parts}, opts]}, map when is_list(opts) ->
        short =
          case Keyword.get(opts, :as) do
            {:__aliases__, _, [as_atom]} -> as_atom
            as_atom when is_atom(as_atom) and not is_nil(as_atom) -> as_atom
            _ -> List.last(parts)
          end

        Map.put(map, short, parts)

      {:alias, _meta, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, subs}]}, map
      when is_list(subs) ->
        Enum.reduce(subs, map, fn
          {:__aliases__, _, sub_parts}, inner ->
            full = base ++ sub_parts
            Map.put(inner, List.last(sub_parts), full)

          _, inner ->
            inner
        end)

      _, map ->
        map
    end)
  end

  defp build_unit(mod, file, aliases, exprs, exempt_funs) do
    {nodes, _idx} =
      Enum.reduce(exprs, {%{}, 0}, fn expr, {nodes_acc, top_idx} ->
        case expr do
          {:@, _meta, [{attr, _, _}]} ->
            if MapSet.member?(@non_code_attrs, attr) do
              {nodes_acc, top_idx}
            else
              add_attr_node(nodes_acc, expr, mod, aliases, top_idx)
            end

          {def_kind, meta, [head, body]} when def_kind in [:def, :defp, :defmacro, :defmacrop] ->
            here = Keyword.get(meta, :line, 1)
            {name, min_arity, max_arity} = def_head_arities(head)

            {add_fun_clause(
               nodes_acc,
               name,
               min_arity,
               max_arity,
               [head, body],
               here,
               mod,
               aliases,
               exempt_funs
             ), top_idx}

          {def_kind, meta, [head]} when def_kind in [:def, :defp, :defmacro, :defmacrop] ->
            here = Keyword.get(meta, :line, 1)
            {name, min_arity, max_arity} = def_head_arities(head)

            {add_fun_clause(
               nodes_acc,
               name,
               min_arity,
               max_arity,
               [head],
               here,
               mod,
               aliases,
               exempt_funs
             ), top_idx}

          other ->
            line = node_line(other, 1)
            info = analyze_expr(other, line, mod, aliases)

            if info.strings == [] do
              {nodes_acc, top_idx}
            else
              {Map.put(nodes_acc, {:top, top_idx}, info), top_idx + 1}
            end
        end
      end)

    %{module: mod, file: file, aliases: aliases, nodes: nodes, exempt_funs: exempt_funs}
  end

  defp add_attr_node(nodes_acc, {:@, meta, [{attr, _, [val]}]}, mod, aliases, top_idx) do
    here = Keyword.get(meta, :line, 1)
    info = analyze_expr(val, here, mod, aliases)
    {merge_node(nodes_acc, {:attr, attr}, info), top_idx}
  end

  defp add_attr_node(nodes_acc, _other, _mod, _aliases, top_idx), do: {nodes_acc, top_idx}

  defp add_fun_clause(nodes_acc, nil, _min_a, _max_a, _ast, _line, _mod, _aliases, _exempt),
    do: nodes_acc

  defp add_fun_clause(nodes_acc, name, min_a, max_a, ast, line, mod, aliases, exempt_funs) do
    arities =
      Enum.reject(min_a..max_a, fn a -> MapSet.member?(exempt_funs, {name, a}) end)

    if arities == [] do
      nodes_acc
    else
      info = analyze_expr(ast, line, mod, aliases)

      Enum.reduce(arities, nodes_acc, fn arity, acc ->
        merge_node(acc, {:fun, name, arity}, info)
      end)
    end
  end

  defp merge_node(nodes_acc, key, info) do
    Map.update(nodes_acc, key, info, fn prev ->
      %{
        strings: prev.strings ++ info.strings,
        local_calls: MapSet.union(prev.local_calls, info.local_calls),
        attr_refs: MapSet.union(prev.attr_refs, info.attr_refs),
        string_remote_calls: MapSet.union(prev.string_remote_calls, info.string_remote_calls)
      }
    end)
  end

  defp def_head_arities({:when, _, [inner | _]}), do: def_head_arities(inner)

  defp def_head_arities({name, _, args}) when is_atom(name) and is_list(args) do
    max_a = length(args)

    defaults =
      Enum.count(args, fn
        {:\\, _, _} -> true
        _ -> false
      end)

    {name, max_a - defaults, max_a}
  end

  defp def_head_arities({name, _, nil}) when is_atom(name), do: {name, 0, 0}
  defp def_head_arities(_), do: {nil, 0, 0}

  # --- Expression analysis: strings, local calls, @attr refs, and string-context remote calls ---

  defp analyze_expr(ast, line, mod, aliases) do
    strings = ast |> collect_strings(line, []) |> Enum.reverse()
    {local_calls, attr_refs} = collect_local_edges(ast, mod, aliases)
    string_remote_calls = collect_string_remote_calls(ast, mod, aliases)

    %{
      strings: strings,
      local_calls: local_calls,
      attr_refs: attr_refs,
      string_remote_calls: string_remote_calls
    }
  end

  defp collect_local_edges(ast, mod, aliases) do
    {_, acc} =
      Macro.prewalk(ast, {MapSet.new(), MapSet.new()}, fn node, {locals, attrs} ->
        case node do
          {:@, _meta, [{attr, _, nil}]} when is_atom(attr) ->
            if MapSet.member?(@non_code_attrs, attr) do
              {nil, {locals, attrs}}
            else
              {node, {locals, MapSet.put(attrs, attr)}}
            end

          {:@, _meta, [{attr, _, _}]} when is_atom(attr) ->
            if MapSet.member?(@non_code_attrs, attr) do
              {nil, {locals, attrs}}
            else
              {node, {locals, attrs}}
            end

          {:&, _meta, [{:/, _, [{name, _, ctx}, arity]}]}
          when is_atom(name) and is_atom(ctx) and is_integer(arity) ->
            {node, {MapSet.put(locals, {name, arity}), attrs}}

          {{:., _, [target, name]}, _, args} when is_atom(name) and is_list(args) ->
            case resolve_target_mod(target, mod, aliases) do
              ^mod -> {node, {MapSet.put(locals, {name, length(args)}), attrs}}
              _ -> {node, {locals, attrs}}
            end

          {:|>, _meta, [_lhs, {name, _, args}]} when is_atom(name) and is_list(args) ->
            {node, {MapSet.put(locals, {name, length(args) + 1}), attrs}}

          {:|>, _meta, [_lhs, {name, _, nil}]} when is_atom(name) ->
            {node, {MapSet.put(locals, {name, 1}), attrs}}

          {name, _meta, args} when is_atom(name) and is_list(args) ->
            if special_or_kernel_form?(name) do
              {node, {locals, attrs}}
            else
              {node, {MapSet.put(locals, {name, length(args)}), attrs}}
            end

          {name, _meta, ctx} when is_atom(name) and is_atom(ctx) and name != :_ ->
            if special_or_kernel_form?(name) do
              {node, {locals, attrs}}
            else
              {node, {MapSet.put(locals, {name, 0}), attrs}}
            end

          _ ->
            {node, {locals, attrs}}
        end
      end)

    acc
  end

  # Collect remote calls `Mod.fun(args)` whose result flows into a string/SQL expression
  # (direct interpolation `#{...}`, `<>`, `Enum.join`/`Enum.map_join`/`IO.iodata_to_binary`,
  # a query runner call, or via local variable bindings `x = Mod.fun(...)` used in those).
  defp collect_string_remote_calls(ast, mod, aliases) do
    {var_sources, var_deps} = collect_var_remote_sources(ast, mod, aliases)
    {direct_calls, used_vars} = collect_string_context_refs(ast, mod, aliases)
    all_vars = expand_var_deps(MapSet.to_list(used_vars), var_deps, used_vars)

    indirect_calls =
      Enum.reduce(all_vars, MapSet.new(), fn var, acc ->
        case Map.get(var_sources, var) do
          nil -> acc
          calls -> MapSet.union(acc, calls)
        end
      end)

    MapSet.union(direct_calls, indirect_calls)
  end

  defp expand_var_deps([], _deps, visited), do: visited

  defp expand_var_deps([var | rest], deps, visited) do
    next = Map.get(deps, var, MapSet.new())

    {q, vis} =
      Enum.reduce(next, {rest, visited}, fn v, {q_acc, vis_acc} ->
        if MapSet.member?(vis_acc, v),
          do: {q_acc, vis_acc},
          else: {[v | q_acc], MapSet.put(vis_acc, v)}
      end)

    expand_var_deps(q, deps, vis)
  end

  defp collect_var_remote_sources(ast, mod, aliases) do
    {_, acc} =
      Macro.prewalk(ast, {%{}, %{}}, fn
        {op, _meta, [{var, _, ctx}, rhs]} = node, {sources, deps}
        when op in [:=, :<-] and is_atom(var) and is_atom(ctx) and var != :_ ->
          {calls, rhs_vars} = extract_calls_and_vars(rhs, mod, aliases)

          sources2 =
            if MapSet.size(calls) > 0,
              do: Map.update(sources, var, calls, &MapSet.union(&1, calls)),
              else: sources

          deps2 =
            if MapSet.size(rhs_vars) > 0,
              do: Map.update(deps, var, rhs_vars, &MapSet.union(&1, rhs_vars)),
              else: deps

          {node, {sources2, deps2}}

        other, acc ->
          {other, acc}
      end)

    acc
  end

  defp collect_string_context_refs(ast, mod, aliases) do
    {_, acc} =
      Macro.prewalk(ast, {MapSet.new(), MapSet.new()}, fn node, {calls, vars} ->
        case node do
          {:@, _, [{attr, _, _}]} when attr in [:doc, :moduledoc, :typedoc] ->
            {nil, {calls, vars}}

          {:<>, _, [left, right]} ->
            {c, v} = extract_calls_and_vars([left, right], mod, aliases)
            {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}

          {:<<>>, _, parts} when is_list(parts) ->
            non_lit = Enum.reject(parts, &is_binary/1)
            {c, v} = extract_calls_and_vars(non_lit, mod, aliases)
            {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}

          {:|>, _, [lhs, {{:., _, [target, fun]}, _, args}]}
          when is_atom(fun) and is_list(args) ->
            resolved = resolve_target_mod(target, mod, aliases)

            if MapSet.member?(@string_join_calls, {resolved, fun}) or
                 MapSet.member?(@query_runner_names, fun) do
              {c, v} = extract_calls_and_vars([lhs | args], mod, aliases)
              {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
            else
              {node, {calls, vars}}
            end

          {:|>, _, [lhs, {fun, _, args}]} when is_atom(fun) and is_list(args) ->
            if MapSet.member?(@query_runner_names, fun) do
              {c, v} = extract_calls_and_vars([lhs | args], mod, aliases)
              {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
            else
              {node, {calls, vars}}
            end

          {{:., _, [target, fun]}, _, args} when is_atom(fun) and is_list(args) ->
            resolved = resolve_target_mod(target, mod, aliases)

            if MapSet.member?(@string_join_calls, {resolved, fun}) or
                 MapSet.member?(@query_runner_names, fun) do
              {c, v} = extract_calls_and_vars(args, mod, aliases)
              {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
            else
              {node, {calls, vars}}
            end

          {fun, _, args} when is_atom(fun) and is_list(args) ->
            if MapSet.member?(@query_runner_names, fun) do
              {c, v} = extract_calls_and_vars(args, mod, aliases)
              {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
            else
              {node, {calls, vars}}
            end

          _ ->
            {node, {calls, vars}}
        end
      end)

    acc
  end

  defp extract_calls_and_vars(ast, mod, aliases) do
    calls = all_remote_calls(ast, mod, aliases)

    {_, vars} =
      Macro.prewalk(ast, MapSet.new(), fn
        {var, _, ctx} = node, acc when is_atom(var) and is_atom(ctx) and var != :_ ->
          {node, MapSet.put(acc, var)}

        other, acc ->
          {other, acc}
      end)

    {calls, vars}
  end

  defp all_remote_calls(ast, mod, aliases) do
    {_, calls} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:&, _, [{:/, _, [{{:., _, [target, fun]}, _, []}, arity]}]} = node, acc
        when is_atom(fun) and is_integer(arity) ->
          case resolve_target_mod(target, mod, aliases) do
            nil -> {node, acc}
            ^mod -> {node, acc}
            target_mod -> {node, MapSet.put(acc, {target_mod, fun, arity})}
          end

        {{:., _, [target, fun]}, _, args} = node, acc when is_atom(fun) and is_list(args) ->
          case resolve_target_mod(target, mod, aliases) do
            nil -> {node, acc}
            ^mod -> {node, acc}
            target_mod -> {node, MapSet.put(acc, {target_mod, fun, length(args)})}
          end

        {:|>, _, [_lhs, {{:., _, [target, fun]}, _, args}]} = node, acc
        when is_atom(fun) and is_list(args) ->
          case resolve_target_mod(target, mod, aliases) do
            nil -> {node, acc}
            ^mod -> {node, acc}
            target_mod -> {node, MapSet.put(acc, {target_mod, fun, length(args) + 1})}
          end

        other, acc ->
          {other, acc}
      end)

    calls
  end

  defp resolve_target_mod({:__MODULE__, _, _}, mod, _aliases), do: mod

  defp resolve_target_mod({:__aliases__, _, [first | rest]}, _mod, aliases) do
    case Map.get(aliases, first) do
      nil -> [first | rest]
      expanded -> expanded ++ rest
    end
  end

  defp resolve_target_mod(_, _mod, _aliases), do: nil

  defp special_or_kernel_form?(name) do
    name in [
      :__block__,
      :__aliases__,
      :<<>>,
      :{},
      :%{},
      :%,
      :=,
      :==,
      :!=,
      :===,
      :!==,
      :<,
      :>,
      :<=,
      :>=,
      :+,
      :-,
      :*,
      :/,
      :<>,
      :++,
      :--,
      :|>,
      :.,
      :"::",
      :|,
      :&,
      :<-,
      :\\,
      :->,
      :fn,
      :if,
      :unless,
      :case,
      :cond,
      :with,
      :for,
      :try,
      :receive,
      :raise,
      :reraise,
      :throw,
      :and,
      :or,
      :not,
      :in,
      :when,
      :alias,
      :import,
      :require,
      :use,
      :def,
      :defp,
      :defmacro,
      :defmacrop,
      :defmodule,
      :defstruct,
      :defexception,
      :defimpl,
      :defprotocol,
      :defdelegate,
      :defguard,
      :defguardp,
      :quote,
      :unquote,
      :unquote_splicing,
      :super,
      :@
    ]
  end

  # --- Graph reachability & SQL checking ---

  defp scan_units(units) do
    # Index all nodes by {mod, node_key} -> %{file, strings, local_calls, attr_refs, string_remote_calls}
    # A module could theoretically be split across files or defined once; merge cleanly.
    node_index =
      Enum.reduce(units, %{}, fn unit, acc ->
        Enum.reduce(unit.nodes, acc, fn {node_key, info}, inner ->
          full_key = {unit.module, node_key}

          entry =
            info
            |> Map.put(:file, unit.file)
            |> Map.put(:exempt_funs, unit.exempt_funs)

          Map.update(inner, full_key, entry, fn prev ->
            %{
              file: prev.file,
              exempt_funs: MapSet.union(prev.exempt_funs, entry.exempt_funs),
              strings: prev.strings ++ entry.strings,
              local_calls: MapSet.union(prev.local_calls, entry.local_calls),
              attr_refs: MapSet.union(prev.attr_refs, entry.attr_refs),
              string_remote_calls: MapSet.union(prev.string_remote_calls, entry.string_remote_calls)
            }
          end)
        end)
      end)

    roots =
      for {full_key, entry} <- node_index,
          Enum.any?(entry.strings, fn {_line, str} -> sql_literal?(str) end) do
        full_key
      end

    reachable = bfs_reachable(roots, node_index, MapSet.new(roots))

    # Preserve deterministic order by file and line number.
    reachable
    |> Enum.flat_map(fn full_key ->
      entry = Map.fetch!(node_index, full_key)

      Enum.flat_map(entry.strings, fn {line, sql} ->
        check_sql(entry.file, line, sql)
      end)
    end)
    |> Enum.uniq()
    |> Enum.sort_by(fn v -> {v.file, v.line, v.rule, v.detail} end)
  end

  defp bfs_reachable([], _index, visited), do: visited

  defp bfs_reachable([full_key | rest], index, visited) do
    {mod, _node_key} = full_key

    case Map.get(index, full_key) do
      nil ->
        bfs_reachable(rest, index, visited)

      entry ->
        neighbors =
          Enum.map(entry.local_calls, fn {name, arity} -> {mod, {:fun, name, arity}} end) ++
            Enum.map(entry.attr_refs, fn attr -> {mod, {:attr, attr}} end) ++
            Enum.map(entry.string_remote_calls, fn {tmod, name, arity} ->
              {tmod, {:fun, name, arity}}
            end)

        {next_queue, next_visited} =
          Enum.reduce(neighbors, {rest, visited}, fn nb, {q, vis} ->
            if Map.has_key?(index, nb) and not MapSet.member?(vis, nb) do
              {[nb | q], MapSet.put(vis, nb)}
            else
              {q, vis}
            end
          end)

        bfs_reachable(next_queue, index, next_visited)
    end
  end

  # --- String extraction ---

  defp node_line({_form, meta, _args}, default) when is_list(meta),
    do: Keyword.get(meta, :line, default)

  defp node_line(_, default), do: default

  defp collect_strings({:@, _meta, [{_attr, _, _}]}, _line, acc), do: acc

  defp collect_strings({:<>, meta, [_left, _right]} = node, line, acc) do
    here = Keyword.get(meta, :line, line)
    acc = [{here, flatten_concat(node)} | acc]
    collect_concat_exprs(node, here, acc)
  end

  defp collect_strings({:<<>>, meta, parts}, line, acc) when is_list(parts) do
    here = Keyword.get(meta, :line, line)

    acc =
      case flatten_interpolated(parts) do
        {:ok, text} -> [{here, text} | acc]
        :skip -> acc
      end

    Enum.reduce(parts, acc, fn
      s, inner when is_binary(s) -> inner
      part, inner -> collect_strings(part, here, inner)
    end)
  end

  defp collect_strings(str, line, acc) when is_binary(str), do: [{line, str} | acc]

  defp collect_strings({form, meta, args}, line, acc) when is_list(meta) do
    here = Keyword.get(meta, :line, line)
    acc = collect_strings(form, here, acc)
    collect_strings(args, here, acc)
  end

  defp collect_strings({left, right}, line, acc) do
    acc = collect_strings(left, line, acc)
    collect_strings(right, line, acc)
  end

  defp collect_strings(list, line, acc) when is_list(list) do
    Enum.reduce(list, acc, fn item, inner -> collect_strings(item, line, inner) end)
  end

  defp collect_strings(_other, _line, acc), do: acc

  defp collect_concat_exprs({:<>, _meta, [left, right]}, line, acc),
    do: collect_concat_exprs(right, line, collect_concat_exprs(left, line, acc))

  defp collect_concat_exprs(s, _line, acc) when is_binary(s), do: acc

  defp collect_concat_exprs({:<<>>, _meta, parts}, line, acc) when is_list(parts) do
    Enum.reduce(parts, acc, fn
      s, inner when is_binary(s) -> inner
      part, inner -> collect_strings(part, line, inner)
    end)
  end

  defp collect_concat_exprs(expr, line, acc), do: collect_strings(expr, line, acc)

  defp flatten_concat({:<>, _meta, [left, right]}),
    do: flatten_concat(left) <> flatten_concat(right)

  defp flatten_concat({:<<>>, _meta, parts}) when is_list(parts) do
    case flatten_interpolated(parts) do
      {:ok, text} -> text
      :skip -> " __ELIXIR_INTERP__ "
    end
  end

  defp flatten_concat(s) when is_binary(s), do: s
  defp flatten_concat(_), do: " __ELIXIR_INTERP__ "

  defp flatten_interpolated(parts) do
    if Enum.any?(parts, &is_binary/1) do
      text =
        Enum.map_join(parts, "", fn
          s when is_binary(s) -> s
          _ -> " __ELIXIR_INTERP__ "
        end)

      {:ok, text}
    else
      :skip
    end
  end

  defp sql_literal?(text) when is_binary(text) do
    Regex.match?(@sql_statement_re, text)
  end

  # --- SQL pattern checks ---

  defp check_sql(file, line, raw_sql) do
    sql = strip_sql_comments_and_quotes(raw_sql)

    func_violations =
      Regex.scan(@func_call_re, sql, return: :index)
      |> Enum.flat_map(fn [{full_start, full_len}, {name_start, name_len}] ->
        name = binary_part(sql, name_start, name_len) |> String.downcase()
        prefix = binary_part(sql, max(0, name_start - 25), name_start - max(0, name_start - 25))

        qualified? =
          Regex.match?(~r/(?:pg_catalog|__ELIXIR_INTERP__|[a-z_][a-z0-9_"]*)\.\s*$/i, prefix)

        operator_syntax? = Regex.match?(~r/\bOPERATOR\s*\($/i, prefix)

        cond do
          qualified? or operator_syntax? ->
            []

          name == "unnest" ->
            open_paren_idx = full_start + full_len - 1

            case count_call_args(sql, open_paren_idx) do
              1 ->
                [
                  %{
                    file: file,
                    line: line,
                    rule: :unqualified_single_arg_unnest,
                    detail:
                      "unqualified single-argument unnest(...) — qualify as pg_catalog.unnest(...)"
                  }
                ]

              _ ->
                []
            end

          MapSet.member?(@hijackable_functions, name) ->
            [
              %{
                file: file,
                line: line,
                rule: :unqualified_hijackable_function,
                detail: "unqualified #{name}(...) — qualify as pg_catalog.#{name}(...)"
              }
            ]

          true ->
            []
        end
      end)

    stripped_vector_ops = Regex.replace(~r/OPERATOR\s*\([^)]*<=>\s*\)/i, sql, " ")

    op_violations =
      if Regex.match?(@bare_vector_op_re, stripped_vector_ops) do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_extension_operator,
            detail: "bare `<=>` operator — qualify as OPERATOR(<schema>.<=>)"
          }
        ]
      else
        []
      end

    numeric_int_violations =
      if bare_extract_numeric_op?(sql) or bare_numeric_int_op?(sql) do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_numeric_int_op,
            detail:
              "bare `numeric <op> integer` / `EXTRACT(EPOCH FROM ...) <op> <int>` — use OPERATOR(pg_catalog.<op>) with ::pg_catalog.numeric"
          }
        ]
      else
        []
      end

    varchar_text_violations =
      if bare_varchar_text_op?(sql) do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_varchar_text_op,
            detail:
              "bare `varchar`/`bpchar` operator against text/literal — cast to ::pg_catalog.text and use OPERATOR(pg_catalog.<op>)"
          }
        ]
      else
        []
      end

    func_violations ++ op_violations ++ numeric_int_violations ++ varchar_text_violations
  end

  # Replace SQL single-quoted string literals and `-- ...` / `/* ... */` comments with spaces
  # so identifiers inside string values or SQL comments never cause false positives, while
  # preserving string length and character positions.
  defp strip_sql_comments_and_quotes(sql) do
    sql
    |> then(&Regex.replace(~r/--[^\n]*/, &1, fn m -> String.duplicate(" ", byte_size(m)) end))
    |> then(&Regex.replace(~r/\/\*.*?\*\//s, &1, fn m -> String.duplicate(" ", byte_size(m)) end))
    |> then(
      &Regex.replace(~r/'(?:''|[^'])*'/, &1, fn m ->
        "'" <> String.duplicate(" ", max(0, byte_size(m) - 2)) <> "'"
      end)
    )
  end

  # Count top-level comma-separated arguments starting at the `(` index.
  defp count_call_args(sql, open_idx) do
    rest = binary_part(sql, open_idx + 1, byte_size(sql) - open_idx - 1)
    do_count_args(rest, 0, 1, false)
  end

  defp do_count_args(<<>>, _depth, count, true), do: count
  defp do_count_args(<<>>, _depth, _count, false), do: 0
  defp do_count_args(<<?), _::binary>>, 0, count, true), do: count
  defp do_count_args(<<?), _::binary>>, 0, _count, false), do: 0

  defp do_count_args(<<?(, rest::binary>>, depth, count, _seen),
    do: do_count_args(rest, depth + 1, count, true)

  defp do_count_args(<<?), rest::binary>>, depth, count, seen) when depth > 0,
    do: do_count_args(rest, depth - 1, count, seen)

  defp do_count_args(<<?,, rest::binary>>, 0, count, _seen),
    do: do_count_args(rest, 0, count + 1, true)

  defp do_count_args(<<c, rest::binary>>, depth, count, seen) when c in [?\s, ?\t, ?\n, ?\r],
    do: do_count_args(rest, depth, count, seen)

  defp do_count_args(<<_, rest::binary>>, depth, count, _seen),
    do: do_count_args(rest, depth, count, true)

  # Linear-time balanced-paren scan for `EXTRACT(EPOCH FROM ...) <op> <int>` (no regex backtracking).
  defp bare_extract_numeric_op?(sql) do
    Regex.scan(@extract_start_re, sql, return: :index)
    |> Enum.any?(fn [{start, len}] ->
      tail = binary_part(sql, start + len, byte_size(sql) - start - len)

      case after_closing_paren(tail, 0) do
        {:ok, rest} -> Regex.match?(@extract_tail_num_op_re, rest)
        :error -> false
      end
    end)
  end

  defp bare_numeric_int_op?(sql) do
    Regex.match?(@numeric_cast_right_int_re, sql) or Regex.match?(@int_left_numeric_cast_re, sql)
  end

  defp bare_varchar_text_op?(sql) do
    Regex.match?(@varchar_right_text_re, sql) or Regex.match?(@text_left_varchar_re, sql)
  end

  defp after_closing_paren(<<?), rest::binary>>, 0), do: {:ok, rest}
  defp after_closing_paren(<<?(, rest::binary>>, depth), do: after_closing_paren(rest, depth + 1)

  defp after_closing_paren(<<?), rest::binary>>, depth) when depth > 0,
    do: after_closing_paren(rest, depth - 1)

  defp after_closing_paren(<<_, rest::binary>>, depth), do: after_closing_paren(rest, depth)
  defp after_closing_paren(<<>>, _depth), do: :error
end
