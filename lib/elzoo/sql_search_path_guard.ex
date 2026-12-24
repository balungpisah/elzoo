# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.SqlSearchPathGuard do
  @moduledoc """
  Static guard for CVE-2018-1058 (`search_path = pg_catalog, <untrusted>`) SQL function and
  operator qualification across all Piece library files (`pieces/*/*/lib/`).

  PostgreSQL resolves an exact argument-type match in a later `search_path` schema ahead of
  an implicit-cast or polymorphic candidate in `pg_catalog`. This guard parses every Piece
  Elixir file via `Code.string_to_quoted!/2`, builds a module-aware call and module-attribute
  graph (resolving `alias` directives, default-argument arity ranges, local helper calls,
  module attribute references, cross-module helpers called in string-building/SQL contexts,
  and caller-supplied SQL fragment arguments/options/functions passed into SQL-building
  parameters), propagates reachability from every SQL-emitting function or attribute (excluding
  docs and declared runtime-pinned helpers), and flags:

  - unqualified single-argument `unnest(...)` (including `unnest(ARRAY[...])`; multi-arg
    `UNNEST(a, b, ...)` SQL grammar is allowed),
  - unqualified calls to listed polymorphic/implicit-cast functions (including `length`, `strpos`,
    and `starts_with`),
  - bare `<=>` and unqualified `OPERATOR(<=>)` extension operators outside `OPERATOR(<schema>.<=>)`,
  - bare `EXTRACT(... FROM ...) <op> <int>`, explicit `::numeric`/`::decimal`/`::dec` or typed
    literal `NUMERIC '...'` `<op> <int>` comparisons or arithmetic (including `%` and `^`) without
    schema-qualified `OPERATOR(<schema>.<op>)` and numeric operands, and
  - bare explicit `::varchar`/`::character varying`/`::char varying` or typed `VARCHAR '...'`
    operators against string/text/character operands, and bare `::bpchar`/`::character`/`::char`
    operators that lack an exact `pg_catalog` match (such as `bpchar = text`, `bpchar || ...`, or
    `bpchar ~ bpchar`, while allowing PG19 exact `pg_catalog` built-ins such as `bpchar = bpchar`,
    `bpchar = 'a'`, and `bpchar ~ text`).

  Inspects both dollar-quoted and single-quoted executable routine / `DO` bodies, `Ecto.Query`
  `fragment/1+` templates, `Ecto.Migration.execute/1,2` (both up and down statements),
  `Ecto.Adapters.SQL.stream/4`, and `Postgrex.query/stream/prepare/prepare_execute`.

  Limits: this static AST pass cannot infer PostgreSQL column types for untyped column
  expressions (for example, `WHERE minor_units <> 0` where `minor_units` is a `numeric`
  column in the database schema), and its caller-to-builder parameter flow does not trace
  fragments routed through higher-order calls (such as function captures or anonymous functions
  passed to `Enum` or other higher-order helpers). Installed DDL objects and representative
  runtime SQL statements across the PostgreSQL-backed Pieces are exercised by finite scenarios
  in the companion live PostgreSQL 19 shadow-schema test harness
  (`test/sql_search_path_completeness_test.exs`); those tests cover only the installed catalog
  objects and exercised statements against the harness's shadow families and are not an
  exhaustive proof of every runtime branch.

  Further limits of this pass. A string is taken for SQL only when it holds one of the listed
  statement forms or is the statement argument of a recognized query runner; other statement
  forms (`CALL`, `MERGE`, `VALUES`, `UPDATE ONLY`, temporary tables, constraint triggers), other
  runner functions and the string expressions of Ecto index or constraint definitions are not
  roots. The function list is a list of names to refuse, not a list of names to allow, and a
  quoted function name (`"lower"(x)`) is not matched. A helper reached through `import` is
  followed, but a fragment passed to it as an argument is not traced into it. The pin check
  below requires the complete pin statement as one string in executable code of the declared
  file; it does not
  establish that a declared function runs after it. That is reviewed by hand when the
  declaration changes.

  Only the specific functions that execute strictly inside an enforced
  `SET LOCAL search_path = pg_catalog, pg_temp` boundary (`audit_log.ex`: `catalog/3`,
  `trigger_sql/1`, `probe/3`; `tenant_isolation.ex`: `reader_facts/2`, `tree_facts/4`) and
  the specific DDL routine-definition functions in `audit_log/definitions.ex` (`attribution/1`,
  `capture_on/1`, `capture_changes/1`, `jsonb_redact_keys/1`, `set_transaction_id/1`, whose
  installed function bodies are pinned in `pg_proc.proconfig` by `AuditLog.Migration.secure/1`)
  are exempted; unpinned functions in those same files (such as `AuditLog.read/3`, `read_sql/2`,
  `read_transaction/4`, `TenantIsolation.transact/3`, and any other function in
  `audit_log/definitions.ex`) remain checked.
  """

  # The pin is the complete statement: one string that holds nothing else but surrounding
  # whitespace and an optional final semicolon. Text after `pg_temp` (another schema, a longer
  # name, a comment) is not the pin.
  @search_path_pin_re ~r/\A\s*SET LOCAL search_path = pg_catalog, pg_temp\s*;?\s*\z/

  # Function-level (not whole-file) exemptions for catalog-inspection helpers that execute
  # strictly after `SET LOCAL search_path = pg_catalog, pg_temp`.
  @runtime_pinned_functions %{
    "pieces/state/audit-log/lib/elzoo/audit_log.ex" =>
      MapSet.new([{:catalog, 3}, {:trigger_sql, 1}, {:probe, 3}]),
    "pieces/state/tenant-isolation/lib/elzoo/tenant_isolation.ex" =>
      MapSet.new([{:reader_facts, 2}, {:tree_facts, 4}])
  }

  # Function-level (not whole-file) exemptions for installed DDL routine definitions whose
  # functions are pinned in `pg_proc.proconfig` by `AuditLog.Migration.secure/1`.
  @ddl_pinned_functions %{
    "pieces/state/audit-log/lib/elzoo/audit_log/definitions.ex" =>
      MapSet.new([
        {:attribution, 1},
        {:capture_on, 1},
        {:capture_changes, 1},
        {:jsonb_redact_keys, 1},
        {:set_transaction_id, 1}
      ])
  }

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
    length
    strpos
    starts_with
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

  @sql_statement_re ~r/\b(?:SELECT\b|INSERT\s+INTO\b|UPDATE\s+\S+(?:\s+(?:AS\s+)?[a-z_][a-z0-9_]*)?\s+SET\b|DELETE\s+FROM\b|CREATE\s+(?:OR\s+REPLACE\s+)?(?:TABLE|UNIQUE\s+INDEX|INDEX|FUNCTION|PROCEDURE|POLICY|TRIGGER)\b|ALTER\s+(?:TABLE|FUNCTION|PROCEDURE)\b|DO\s+(?:LANGUAGE\s+(?:'[^']*'|"[^"]*"|[a-z_][a-z0-9_]*)\s+)?(?:\$(?:\$|[a-z_\x{0080}-\x{10FFFF}][a-z0-9_\x{0080}-\x{10FFFF}]*\$)|(?:E)?')|CHECK\s*\(|USING\s*\(|WITH\s+CHECK\s*\()/iu

  @func_call_re ~r/(?<![.\w])([a-z_][a-z0-9_]*)\s*\(/i
  @bare_vector_op_re ~r/<=>/

  @numeric_binary_ops MapSet.new(~w(<> != >= <= = > < * + - / % ^))
  @char_binary_ops MapSet.new(~w(<> != >= <= = > < || !~* !~ ~* ~))
  @bpchar_cmp_ops MapSet.new(~w(<> != >= <= = > <))
  @bpchar_regex_ops MapSet.new(~w(!~* !~ ~* ~))
  @max_pg_bigint 9_223_372_036_854_775_807
  @sql_clause_keywords MapSet.new(
                         ~w(select where and or not in values set then else when case return from using check distinct on having limit offset by as is between like ilike exists any all some array row filter over into join left right inner outer full cross union intersect except order group)
                       )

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

  @doc "Per-file function-level exemptions for installed DDL routine definitions pinned in `pg_proc.proconfig`."
  def ddl_pinned_functions, do: @ddl_pinned_functions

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

  Builds one repo-wide module call graph across all Piece library files (exempting only the
  declared runtime-pinned and DDL-pinned functions) so cross-function and cross-module SQL
  fragment helpers are checked transitively from every SQL-emitting function or module attribute.
  """
  @spec scan_root(String.t()) :: [violation()]
  def scan_root(root \\ File.cwd!()) do
    {pin_violations, parsed_units} =
      piece_lib_files(root)
      |> Enum.reduce({[], []}, fn abs_path, {pins_acc, units_acc} ->
        rel = Path.relative_to(abs_path, root)
        source = File.read!(abs_path)
        ast = Code.string_to_quoted!(source, file: rel, columns: true)

        new_pins =
          if Map.has_key?(@runtime_pinned_functions, rel) and
               not has_executable_search_path_pin?(ast) do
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
          else
            pins_acc
          end

        exempt_funs =
          MapSet.union(
            Map.get(@runtime_pinned_functions, rel, MapSet.new()),
            Map.get(@ddl_pinned_functions, rel, MapSet.new())
          )

        units = extract_units(ast, rel, exempt_funs)
        {new_pins, Enum.reverse(units, units_acc)}
      end)

    Enum.reverse(pin_violations) ++ scan_units(Enum.reverse(parsed_units))
  end

  defp has_executable_search_path_pin?(ast) do
    {_, found?} =
      Macro.prewalk(ast, false, fn
        _node, true ->
          {nil, true}

        {:@, _, [{attr, _, _}]} = node, false ->
          if MapSet.member?(@non_code_attrs, attr), do: {nil, false}, else: {node, false}

        {:<>, _, _} = node, false ->
          # A built string is judged as a whole; its parts are not looked at one by one.
          {nil, flatten_concat(node) =~ @search_path_pin_re}

        {:<<>>, _, parts}, false when is_list(parts) ->
          found =
            case flatten_interpolated(parts) do
              {:ok, text} -> text =~ @search_path_pin_re
              :skip -> false
            end

          {nil, found}

        str, false when is_binary(str) ->
          {str, str =~ @search_path_pin_re}

        node, false ->
          {node, false}
      end)

    found?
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
    {units, top_nodes} = collect_modules(ast, [], file, exempt_funs, [], [], %{})

    case top_nodes do
      [] ->
        Enum.reverse(units)

      items ->
        top_mod = {:__top__, file}
        unit = build_unit(top_mod, file, %{}, items, exempt_funs)
        Enum.reverse([unit | units])
    end
  end

  defp collect_modules({:__block__, _meta, exprs}, prefix, file, exempt, units, top_acc, outer)
       when is_list(exprs) do
    Enum.reduce(exprs, {units, top_acc}, fn expr, {u, t} ->
      collect_modules(expr, prefix, file, exempt, u, t, outer)
    end)
  end

  defp collect_modules(
         {:defmodule, _meta, [mod_ast, [do: body]]},
         prefix,
         file,
         exempt,
         units,
         top_acc,
         outer
       ) do
    mod_parts = alias_parts(mod_ast)
    full_mod = prefix ++ mod_parts
    body_exprs = block_exprs(body)
    own_body = Enum.reject(body_exprs, &match?({:defmodule, _, _}, &1))

    # An alias of the enclosing module is visible here. An alias written inside a function
    # body belongs to that function only (`build_unit/5`).
    aliases = Map.merge(outer, collect_aliases(body_exprs, %{}, full_mod))

    {nested_units, own_exprs, nested_aliases} =
      Enum.reduce(body_exprs, {[], [], %{}}, fn expr, {nu, oe, na} ->
        case expr do
          {:defmodule, _, [sub_mod_ast, _]} ->
            sub_parts = alias_parts(sub_mod_ast)

            na2 =
              if sub_parts == [], do: na, else: Map.put(na, hd(sub_parts), full_mod ++ sub_parts)

            # A declared exemption names functions of the file's outer module, not a function
            # of the same name and arity in a module nested in it.
            {u2, _} = collect_modules(expr, full_mod, file, MapSet.new(), nu, [], aliases)
            {u2, oe, na2}

          other ->
            {nu, [other | oe], na}
        end
      end)

    merged_aliases = Map.merge(nested_aliases, aliases)

    unit =
      full_mod
      |> build_unit(file, merged_aliases, Enum.reverse(own_exprs), exempt)
      |> Map.put(:imports, collect_imports(own_body, full_mod, Map.merge(nested_aliases, outer)))

    {nested_units ++ [unit | units], top_acc}
  end

  defp collect_modules(other, _prefix, _file, _exempt, units, top_acc, _outer) do
    {units, [other | top_acc]}
  end

  defp nested_alias_nodes(exprs) do
    {_, found} =
      Macro.prewalk(exprs, [], fn
        {:alias, _, args} = node, acc when is_list(args) -> {node, [node | acc]}
        other, acc -> {other, acc}
      end)

    Enum.reverse(found)
  end

  # Keep the conservative module-wide set of imports, resolving each target with
  # the aliases visible at that point. A nested block inherits aliases but cannot
  # change how a later import in the enclosing block resolves.
  defp collect_imports(exprs, mod, aliases) do
    {_, {_, found}} =
      Macro.traverse(
        exprs,
        {[aliases], []},
        fn
          {kind, _, _} = node, {[current | _] = stack, acc}
          when kind not in [:alias, :import] ->
            {node, {[current | stack], acc}}

          {:alias, _, _} = node, {[current | rest], acc} ->
            {node, {[collect_aliases([node], current, mod) | rest], acc}}

          {:import, _, [target | _]} = node, {[current | _] = stack, acc} ->
            case resolve_target_mod(target, mod, current) do
              parts when is_list(parts) -> {node, {stack, [parts | acc]}}
              _ -> {node, {stack, acc}}
            end

          other, state ->
            {other, state}
        end,
        fn
          {kind, _, _} = node, {[_ | rest], acc} when kind not in [:alias, :import] ->
            {node, {rest, acc}}

          other, state ->
            {other, state}
        end
      )

    Enum.uniq(found)
  end

  defp block_exprs({:__block__, _meta, exprs}) when is_list(exprs), do: exprs
  defp block_exprs(expr), do: [expr]

  defp alias_parts({:__aliases__, _meta, parts}) when is_list(parts), do: parts
  defp alias_parts(atom) when is_atom(atom), do: [atom]
  defp alias_parts(_), do: []

  # `alias __MODULE__.Child` names a module below the one being defined.
  defp own_module_parts([{:__MODULE__, _, ctx} | rest], mod) when is_atom(ctx) and is_list(mod),
    do: mod ++ rest

  defp own_module_parts(parts, _mod), do: parts

  defp collect_aliases(exprs, acc, mod) do
    exprs
    |> Enum.map(fn
      {:alias, meta, [{:__aliases__, ameta, parts} | rest]} ->
        {:alias, meta, [{:__aliases__, ameta, own_module_parts(parts, mod)} | rest]}

      {:alias, meta, [{{:., dmeta, [{:__aliases__, ameta, base}, :{}]}, cmeta, subs}]} ->
        {:alias, meta,
         [{{:., dmeta, [{:__aliases__, ameta, own_module_parts(base, mod)}, :{}]}, cmeta, subs}]}

      other ->
        other
    end)
    |> Enum.filter(fn
      {:alias, _, [{:__aliases__, _, parts} | _]} -> Enum.all?(parts, &is_atom/1)
      _ -> true
    end)
    |> collect_plain_aliases(acc)
  end

  defp collect_plain_aliases(exprs, acc) do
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
            {param_specs, default_indices} = def_head_param_specs(head)
            # An alias written in this function body holds in this function, not in the others.
            aliases = Map.merge(aliases, collect_aliases(nested_alias_nodes(body), %{}, mod))

            {add_fun_clause(
               nodes_acc,
               name,
               min_arity,
               max_arity,
               [head, body],
               here,
               mod,
               aliases,
               exempt_funs,
               param_specs,
               default_indices
             ), top_idx}

          {def_kind, meta, [head]} when def_kind in [:def, :defp, :defmacro, :defmacrop] ->
            here = Keyword.get(meta, :line, 1)
            {name, min_arity, max_arity} = def_head_arities(head)
            {param_specs, default_indices} = def_head_param_specs(head)

            {add_fun_clause(
               nodes_acc,
               name,
               min_arity,
               max_arity,
               [head],
               here,
               mod,
               aliases,
               exempt_funs,
               param_specs,
               default_indices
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

  defp add_fun_clause(
         nodes_acc,
         nil,
         _min_a,
         _max_a,
         _ast,
         _line,
         _mod,
         _aliases,
         _exempt,
         _ps,
         _di
       ),
       do: nodes_acc

  defp add_fun_clause(
         nodes_acc,
         name,
         min_a,
         max_a,
         ast,
         line,
         mod,
         aliases,
         exempt_funs,
         param_specs,
         default_indices
       ) do
    arities =
      Enum.reject(min_a..max_a, fn a -> MapSet.member?(exempt_funs, {name, a}) end)

    if arities == [] do
      nodes_acc
    else
      info = analyze_expr(ast, line, mod, aliases, param_specs)

      Enum.reduce(arities, nodes_acc, fn arity, acc ->
        arity_info =
          if arity == max_a do
            info
          else
            idx_map = arity_index_map(max_a, arity, default_indices)
            remap_info_indices(info, idx_map)
          end

        merge_node(acc, {:fun, name, arity}, arity_info)
      end)
    end
  end

  # Elixir omits the rightmost `max_a - arity` defaulted arguments when generating shorter
  # default-argument wrappers, keeping all remaining arguments in their original relative order.
  defp arity_index_map(max_a, arity, default_indices) do
    omitted =
      default_indices
      |> Enum.reverse()
      |> Enum.take(max_a - arity)
      |> MapSet.new()

    0..(max_a - 1)
    |> Enum.reject(&MapSet.member?(omitted, &1))
    |> Enum.with_index()
    |> Map.new()
  end

  defp remap_info_indices(info, idx_map) do
    %{
      info
      | sql_param_specs: remap_spec_set(info.sql_param_specs, idx_map),
        call_sites: Enum.map(info.call_sites, &remap_call_site(&1, idx_map))
    }
  end

  defp remap_call_site(site, idx_map) do
    %{
      site
      | whole: remap_sub_arg(site.whole, idx_map),
        by_key:
          if(site.by_key,
            do: Map.new(site.by_key, fn {k, v} -> {k, remap_sub_arg(v, idx_map)} end)
          ),
        by_kw_pos:
          if(site.by_kw_pos,
            do: Map.new(site.by_kw_pos, fn {i, v} -> {i, remap_sub_arg(v, idx_map)} end)
          ),
        by_tuple:
          if(site.by_tuple,
            do: Map.new(site.by_tuple, fn {i, v} -> {i, remap_sub_arg(v, idx_map)} end)
          )
    }
  end

  defp remap_sub_arg(sub, idx_map) do
    %{sub | param_specs: remap_spec_set(sub.param_specs, idx_map)}
  end

  defp remap_spec_set(specs, idx_map) do
    Enum.reduce(specs, MapSet.new(), fn {full_idx, sel}, acc ->
      case Map.fetch(idx_map, full_idx) do
        {:ok, new_idx} -> MapSet.put(acc, {new_idx, sel})
        :error -> acc
      end
    end)
  end

  defp merge_node(nodes_acc, key, info) do
    Map.update(nodes_acc, key, info, fn prev ->
      %{
        strings: prev.strings ++ info.strings,
        local_calls: MapSet.union(prev.local_calls, info.local_calls),
        attr_refs: MapSet.union(prev.attr_refs, info.attr_refs),
        string_remote_calls: MapSet.union(prev.string_remote_calls, info.string_remote_calls),
        sql_param_specs: MapSet.union(prev.sql_param_specs, info.sql_param_specs),
        has_query_runner_sql: prev.has_query_runner_sql or info.has_query_runner_sql,
        call_sites: prev.call_sites ++ info.call_sites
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

  defp def_head_param_specs({:when, _, [inner | _]}), do: def_head_param_specs(inner)

  defp def_head_param_specs({_name, _, args}) when is_list(args) do
    {var_to_specs, default_indices} =
      args
      |> Enum.with_index()
      |> Enum.reduce({%{}, []}, fn {arg_ast, idx}, {spec_acc, def_acc} ->
        {pattern_ast, def_acc2} =
          case arg_ast do
            {:\\, _, [pat, _default]} -> {pat, [idx | def_acc]}
            pat -> {pat, def_acc}
          end

        bindings = extract_pattern_bindings(pattern_ast)

        spec_acc2 =
          Enum.reduce(bindings, spec_acc, fn {var, sel}, inner ->
            Map.update(inner, var, MapSet.new([{idx, sel}]), &MapSet.put(&1, {idx, sel}))
          end)

        {spec_acc2, def_acc2}
      end)

    {var_to_specs, Enum.reverse(default_indices)}
  end

  defp def_head_param_specs(_), do: {%{}, []}

  # Extract `{var_name, selector}` bindings from a pattern, preserving top-level tuple positions
  # and keyword/map keys so destructured non-SQL fields are not conflated with SQL fragments.
  defp extract_pattern_bindings({:=, _, [left, right]}) do
    extract_pattern_bindings(left) ++ extract_pattern_bindings(right)
  end

  defp extract_pattern_bindings({var, _, ctx})
       when is_atom(var) and is_atom(ctx) and var != :_ do
    [{var, :all}]
  end

  defp extract_pattern_bindings({a, b}) do
    extract_tuple_pattern_bindings([a, b])
  end

  defp extract_pattern_bindings({:{}, _, elems}) when is_list(elems) do
    extract_tuple_pattern_bindings(elems)
  end

  defp extract_pattern_bindings({:%{}, _, pairs}) when is_list(pairs) do
    Enum.flat_map(pairs, fn
      {k, pat} when is_atom(k) ->
        Enum.map(extract_pattern_vars(pat), fn v -> {v, {:key, k}} end)

      {_k, pat} ->
        Enum.map(extract_pattern_vars(pat), fn v -> {v, :all} end)

      other ->
        Enum.map(extract_pattern_vars(other), fn v -> {v, :all} end)
    end)
  end

  defp extract_pattern_bindings(list) when is_list(list) do
    if Keyword.keyword?(list) do
      list
      |> Enum.with_index()
      |> Enum.flat_map(fn {{k, pat}, pos} ->
        Enum.map(extract_pattern_vars(pat), fn v -> {v, {:kw_pos, pos, k}} end)
      end)
    else
      Enum.map(extract_pattern_vars(list), fn v -> {v, :all} end)
    end
  end

  defp extract_pattern_bindings(other) do
    Enum.map(extract_pattern_vars(other), fn v -> {v, :all} end)
  end

  defp extract_tuple_pattern_bindings(elems) do
    elems
    |> Enum.with_index()
    |> Enum.flat_map(fn {pat, pos} ->
      Enum.map(extract_pattern_vars(pat), fn v -> {v, {:tuple, pos}} end)
    end)
  end

  defp extract_pattern_vars(ast) do
    {_, vars} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:^, _, _}, acc ->
          {nil, acc}

        {var, _, ctx} = node, acc when is_atom(var) and is_atom(ctx) and var != :_ ->
          {node, MapSet.put(acc, var)}

        other, acc ->
          {other, acc}
      end)

    vars
  end

  # Normalize pipe expressions `lhs |> call(args)` into `call(lhs, args)` once before AST passes
  # so call-site and query-runner passes never double-visit the bare RHS with shifted arguments.
  defp normalize_pipes(ast) do
    Macro.postwalk(ast, fn
      {:|>, _meta, [lhs, {{:., cmeta, [target, fun]}, call_meta, args}]}
      when is_atom(fun) and is_list(args) ->
        {{:., cmeta, [target, fun]}, call_meta, [lhs | args]}

      {:|>, _meta, [lhs, {fun, call_meta, args}]}
      when is_atom(fun) and is_list(args) ->
        {fun, call_meta, [lhs | args]}

      {:|>, _meta, [lhs, {fun, call_meta, nil}]} when is_atom(fun) ->
        {fun, call_meta, [lhs]}

      other ->
        other
    end)
  end

  # --- Expression analysis: strings, local calls, @attr refs, string-context calls & param flow ---

  defp analyze_expr(raw_ast, line, mod, aliases, param_specs \\ %{}) do
    ast = normalize_pipes(raw_ast)
    strings = ast |> collect_strings(line, mod, aliases, []) |> Enum.reverse()
    {local_calls, attr_refs} = collect_local_edges(ast, mod, aliases)

    {var_sources, var_deps, var_proj_deps, var_strings, var_locals, var_attrs} =
      collect_var_flow(ast, line, mod, aliases)

    {direct_calls, used_vars} = collect_string_context_refs(ast, mod, aliases)
    all_vars = expand_var_deps(MapSet.to_list(used_vars), var_deps, used_vars)

    indirect_calls =
      Enum.reduce(all_vars, MapSet.new(), fn var, acc ->
        case Map.get(var_sources, var) do
          nil -> acc
          calls -> MapSet.union(acc, calls)
        end
      end)

    string_remote_calls = MapSet.union(direct_calls, indirect_calls)

    # Identify function parameter specs `{idx, selector}` whose bound variables flow into SQL
    # construction (`<<...>>`, `<>`, `Enum.join`/`Enum.map_join`/`IO.iodata_to_binary`, or the
    # SQL statement argument of a query runner) so caller-supplied fragments are checked without
    # conflating neighboring bind values or unrelated options.
    {sql_ctx_vars, has_query_runner_sql} = collect_sql_fragment_vars(ast, mod, aliases)
    sql_param_specs = resolve_vars_to_param_specs(sql_ctx_vars, var_proj_deps, param_specs)

    call_sites =
      collect_call_sites(
        ast,
        line,
        mod,
        aliases,
        param_specs,
        var_deps,
        var_proj_deps,
        var_strings,
        var_locals,
        var_attrs,
        var_sources
      )

    %{
      strings: strings,
      local_calls: local_calls,
      attr_refs: attr_refs,
      string_remote_calls: string_remote_calls,
      sql_param_specs: sql_param_specs,
      has_query_runner_sql: has_query_runner_sql,
      call_sites: call_sites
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

  defp collect_var_flow(ast, line, mod, aliases) do
    {_, acc} =
      Macro.prewalk(ast, {%{}, %{}, %{}, %{}, %{}, %{}}, fn
        {op, meta, [lhs, rhs]} = node, {sources, deps, proj_deps, strs, locs, attrs}
        when op in [:=, :<-] ->
          lhs_bindings = extract_pattern_bindings(lhs)

          if lhs_bindings == [] do
            {node, {sources, deps, proj_deps, strs, locs, attrs}}
          else
            here = Keyword.get(meta, :line, line)
            {calls, rhs_vars} = extract_calls_and_vars(rhs, mod, aliases)
            rhs_strings = rhs |> collect_strings(here, mod, aliases, []) |> Enum.reverse()
            {rhs_locals, rhs_attrs} = collect_local_edges(rhs, mod, aliases)
            rhs_proj = extract_rhs_projection(rhs, mod, aliases)

            {sources2, deps2, proj2, strs2, locs2, attrs2} =
              Enum.reduce(
                lhs_bindings,
                {sources, deps, proj_deps, strs, locs, attrs},
                fn {var, lhs_sel}, {so, dp, pr, st, lo, at} ->
                  so2 =
                    if MapSet.size(calls) > 0,
                      do: Map.update(so, var, calls, &MapSet.union(&1, calls)),
                      else: so

                  dp2 =
                    if MapSet.size(rhs_vars) > 0,
                      do: Map.update(dp, var, rhs_vars, &MapSet.union(&1, rhs_vars)),
                      else: dp

                  var_pr_edges =
                    case {lhs_sel, rhs_proj} do
                      {:all, {:ok, src_var, rhs_sel, extra_vars}} ->
                        MapSet.new([{src_var, rhs_sel} | Enum.map(extra_vars, &{&1, :all})])

                      {sel, _} when sel != :all ->
                        case rhs do
                          {src_var, _, ctx} when is_atom(src_var) and is_atom(ctx) ->
                            MapSet.new([{src_var, sel}])

                          _ ->
                            MapSet.new(Enum.map(rhs_vars, &{&1, :all}))
                        end

                      {:all, :none} ->
                        MapSet.new(Enum.map(rhs_vars, &{&1, :all}))
                    end

                  pr2 =
                    if MapSet.size(var_pr_edges) > 0,
                      do: Map.update(pr, var, var_pr_edges, &MapSet.union(&1, var_pr_edges)),
                      else: pr

                  st2 =
                    if lhs_sel == :all and rhs_strings != [],
                      do: Map.update(st, var, rhs_strings, &(&1 ++ rhs_strings)),
                      else: st

                  lo2 =
                    if MapSet.size(rhs_locals) > 0,
                      do: Map.update(lo, var, rhs_locals, &MapSet.union(&1, rhs_locals)),
                      else: lo

                  at2 =
                    if MapSet.size(rhs_attrs) > 0,
                      do: Map.update(at, var, rhs_attrs, &MapSet.union(&1, rhs_attrs)),
                      else: at

                  {so2, dp2, pr2, st2, lo2, at2}
                end
              )

            {node, {sources2, deps2, proj2, strs2, locs2, attrs2}}
          end

        other, acc ->
          {other, acc}
      end)

    acc
  end

  # Recognize literal key or tuple-element projections on a variable:
  # `Keyword.get(v, :k, default)`, `Keyword.fetch!(v, :k)`, `Map.get(v, :k, default)`,
  # `Map.fetch!(v, :k)`, `Access.get(v, :k, default)`, `v[:k]`, `v.k`, `elem(v, 0)`.
  defp extract_rhs_projection(
         {{:., _, [target, fun]}, _, [{var, _, ctx}, key | rest_args]},
         mod,
         aliases
       )
       when is_atom(var) and is_atom(ctx) and is_atom(key) and
              fun in [:get, :fetch!, :get_lazy] do
    case resolve_target_mod(target, mod, aliases) do
      resolved when resolved in [[:Keyword], [:Map], [:Access]] ->
        {_c, default_vars} = extract_calls_and_vars(rest_args, mod, aliases)
        {:ok, var, {:key, key}, MapSet.to_list(default_vars)}

      _ ->
        :none
    end
  end

  defp extract_rhs_projection({{:., _, [{var, _, ctx}, key]}, _, []}, _mod, _aliases)
       when is_atom(var) and is_atom(ctx) and is_atom(key) do
    {:ok, var, {:key, key}, []}
  end

  defp extract_rhs_projection({:elem, _, [{var, _, ctx}, pos]}, _mod, _aliases)
       when is_atom(var) and is_atom(ctx) and is_integer(pos) and pos >= 0 do
    {:ok, var, {:tuple, pos}, []}
  end

  defp extract_rhs_projection(_, _mod, _aliases), do: :none

  defp resolve_vars_to_param_specs(seed_vars, var_proj_deps, param_specs) do
    seed_items = Enum.map(seed_vars, &{&1, :all})
    resolve_seeded_param_specs(seed_items, var_proj_deps, param_specs)
  end

  defp resolve_seeded_param_specs(seed_items, var_proj_deps, param_specs) do
    visited = expand_proj_deps(seed_items, var_proj_deps, MapSet.new(seed_items))

    Enum.reduce(visited, MapSet.new(), fn {var, outer_sel}, acc ->
      case Map.get(param_specs, var) do
        nil ->
          acc

        pspecs ->
          Enum.reduce(pspecs, acc, fn {idx, param_sel}, inner ->
            combined = combine_selector(param_sel, outer_sel)
            MapSet.put(inner, {idx, combined})
          end)
      end
    end)
  end

  defp expand_proj_deps([], _proj_deps, visited), do: visited

  defp expand_proj_deps([{var, cur_sel} | rest], proj_deps, visited) do
    edges = Map.get(proj_deps, var, MapSet.new())

    {next_q, next_vis} =
      Enum.reduce(edges, {rest, visited}, fn {src_var, edge_sel}, {q_acc, vis_acc} ->
        next_sel = combine_selector(edge_sel, cur_sel)
        item = {src_var, next_sel}

        if MapSet.member?(vis_acc, item),
          do: {q_acc, vis_acc},
          else: {[item | q_acc], MapSet.put(vis_acc, item)}
      end)

    expand_proj_deps(next_q, proj_deps, next_vis)
  end

  defp combine_selector(:all, outer), do: outer
  defp combine_selector(inner, :all), do: inner
  defp combine_selector(inner, _outer), do: inner

  # Collect variables directly used in SQL/string construction (excluding query bind parameter
  # lists like `[val]` so ordinary bound values are not misclassified as SQL fragments).
  # Pipes have already been normalized by `normalize_pipes/1`.
  defp collect_sql_fragment_vars(ast, mod, aliases) do
    {_, result} =
      Macro.prewalk(ast, {MapSet.new(), false}, fn node, {acc, has_runner} ->
        case node do
          {:@, _, [{attr, _, _}]} when attr in [:doc, :moduledoc, :typedoc] ->
            {nil, {acc, has_runner}}

          {:<>, _, [left, right]} ->
            {_c, v} = extract_calls_and_vars([left, right], mod, aliases)
            {node, {MapSet.union(acc, v), has_runner}}

          {:<<>>, _, parts} when is_list(parts) ->
            non_lit = Enum.reject(parts, &is_binary/1)
            {_c, v} = extract_calls_and_vars(non_lit, mod, aliases)
            {node, {MapSet.union(acc, v), has_runner}}

          {{:., _, [target, fun]}, _, args} when is_atom(fun) and is_list(args) ->
            resolved = resolve_target_mod(target, mod, aliases)
            target_kind = call_target_kind(target, resolved)

            if MapSet.member?(@string_join_calls, {resolved, fun}) do
              {_c, v} = extract_calls_and_vars(args, mod, aliases)
              {node, {MapSet.union(acc, v), has_runner}}
            else
              case query_runner_sql_args(target_kind, fun, args) do
                [] ->
                  {node, {acc, has_runner}}

                sql_args ->
                  {_c, v} = extract_calls_and_vars(sql_args, mod, aliases)
                  {node, {MapSet.union(acc, v), true}}
              end
            end

          {fun, _, args} when is_atom(fun) and is_list(args) ->
            case query_runner_sql_args(:local, fun, args) do
              [] ->
                {node, {acc, has_runner}}

              sql_args ->
                {_c, v} = extract_calls_and_vars(sql_args, mod, aliases)
                {node, {MapSet.union(acc, v), true}}
            end

          _ ->
            {node, {acc, has_runner}}
        end
      end)

    result
  end

  defp call_target_kind(target, nil), do: if(is_atom(target), do: :erlang_mod, else: :dynamic)
  defp call_target_kind(_target, resolved), do: {:remote, resolved}

  # Returns the list of SQL statement / fragment argument ASTs for a recognized query runner call,
  # or `[]` when the call is not a SQL query runner.
  defp query_runner_sql_args(target_kind, :fragment, [sql | _])
       when target_kind in [:local, {:remote, [:Ecto, :Query, :API]}] do
    [sql]
  end

  defp query_runner_sql_args(target_kind, :execute, [sql])
       when target_kind in [:local, {:remote, [:Ecto, :Migration]}] do
    [sql]
  end

  defp query_runner_sql_args(target_kind, :execute, [up_sql, down_sql])
       when target_kind in [:local, {:remote, [:Ecto, :Migration]}] do
    [up_sql, down_sql]
  end

  defp query_runner_sql_args({:remote, resolved}, fun, [_conn, sql | _])
       when resolved in [[:Ecto, :Adapters, :SQL], [:Postgrex]] and
              fun in [:query, :query!, :stream] do
    [sql]
  end

  defp query_runner_sql_args({:remote, [:Oban, :Repo]}, fun, [_conf, sql | _])
       when fun in [:query, :query!] do
    [sql]
  end

  defp query_runner_sql_args({:remote, [:Postgrex]}, fun, [_conn, _name, sql | _])
       when fun in [:prepare, :prepare!, :prepare_execute, :prepare_execute!] do
    [sql]
  end

  # Local `query` / `query!` helpers:
  # - `query(sql)` -> arg 0 is SQL
  # - `query(sql, [params], ...)` or `query("..." / <> / <<>>, binds, ...)` -> arg 0 is SQL
  # - `query(repo, sql, ...)` -> arg 1 is SQL (the standard repo-first helper convention)
  defp query_runner_sql_args(:local, fun, [sql]) when fun in [:query, :query!], do: [sql]

  defp query_runner_sql_args(:local, fun, [sql, params | _])
       when fun in [:query, :query!] do
    if is_list(params) or sql_string_ast?(sql), do: [sql], else: [params]
  end

  # Repo method calls: `repo.query(sql, ...)`, `repo().query!(sql, ...)`, `MyApp.Repo.query!(sql, ...)`.
  defp query_runner_sql_args(target_kind, fun, [sql | _])
       when target_kind not in [:local, :erlang_mod] and fun in [:query, :query!] do
    [sql]
  end

  # Piece-local SQL runner helpers (`sql!`, `q!`, `q`, `scoped_q!`, `marks!`).
  defp query_runner_sql_args(target_kind, fun, [_repo, sql | _])
       when target_kind != :erlang_mod and fun in [:sql!, :q!, :q, :scoped_q!, :marks!] do
    [sql]
  end

  defp query_runner_sql_args(_target_kind, _fun, _args), do: []

  defp sql_string_ast?(s) when is_binary(s), do: true
  defp sql_string_ast?({:<>, _, _}), do: true
  defp sql_string_ast?({:<<>>, _, parts}) when is_list(parts), do: Enum.any?(parts, &is_binary/1)
  defp sql_string_ast?(_), do: false

  defp collect_call_sites(
         ast,
         line,
         mod,
         aliases,
         param_specs,
         var_deps,
         var_proj_deps,
         var_strings,
         var_locals,
         var_attrs,
         var_sources
       ) do
    {_, sites} =
      Macro.prewalk(ast, [], fn node, acc ->
        case node do
          {:@, _, [{attr, _, _}]} when attr in [:doc, :moduledoc, :typedoc] ->
            {nil, acc}

          {{:., meta, [target, fun]}, _, args} when is_atom(fun) and is_list(args) ->
            here = Keyword.get(meta, :line, line)

            case resolve_target_mod(target, mod, aliases) do
              nil ->
                {node, acc}

              tmod ->
                callee = {tmod, {:fun, fun, length(args)}}

                new_sites =
                  build_arg_sites(
                    callee,
                    args,
                    here,
                    mod,
                    aliases,
                    param_specs,
                    var_deps,
                    var_proj_deps,
                    var_strings,
                    var_locals,
                    var_attrs,
                    var_sources
                  )

                {node, new_sites ++ acc}
            end

          {fun, meta, args} when is_atom(fun) and is_list(args) ->
            if special_or_kernel_form?(fun) do
              {node, acc}
            else
              here = Keyword.get(meta, :line, line)
              callee = {mod, {:fun, fun, length(args)}}

              new_sites =
                build_arg_sites(
                  callee,
                  args,
                  here,
                  mod,
                  aliases,
                  param_specs,
                  var_deps,
                  var_proj_deps,
                  var_strings,
                  var_locals,
                  var_attrs,
                  var_sources
                )

              {node, new_sites ++ acc}
            end

          _ ->
            {node, acc}
        end
      end)

    sites
  end

  defp build_arg_sites(
         callee,
         args,
         line,
         mod,
         aliases,
         param_specs,
         var_deps,
         var_proj_deps,
         var_strings,
         var_locals,
         var_attrs,
         var_sources
       ) do
    ctx = %{
      line: line,
      mod: mod,
      aliases: aliases,
      param_specs: param_specs,
      var_deps: var_deps,
      var_proj_deps: var_proj_deps,
      var_strings: var_strings,
      var_locals: var_locals,
      var_attrs: var_attrs,
      var_sources: var_sources
    }

    args
    |> Enum.with_index()
    |> Enum.flat_map(fn {arg_ast, idx} ->
      whole = extract_sub_arg(arg_ast, ctx)
      by_key = extract_keyed_sub_args(arg_ast, ctx)
      by_kw_pos = extract_kw_pos_sub_args(arg_ast, ctx)
      by_tuple = extract_tuple_sub_args(arg_ast, ctx)

      if empty_sub_arg?(whole) and by_key == nil and by_kw_pos == nil and by_tuple == nil do
        []
      else
        [
          %{
            callee: callee,
            arg_idx: idx,
            whole: whole,
            by_key: by_key,
            by_kw_pos: by_kw_pos,
            by_tuple: by_tuple
          }
        ]
      end
    end)
  end

  defp extract_sub_arg(arg_ast, ctx) do
    direct_strings =
      arg_ast |> collect_strings(ctx.line, ctx.mod, ctx.aliases, []) |> Enum.reverse()

    {direct_locals, direct_attrs} = collect_local_edges(arg_ast, ctx.mod, ctx.aliases)
    {direct_remotes, direct_vars} = extract_calls_and_vars(arg_ast, ctx.mod, ctx.aliases)
    all_arg_vars = expand_var_deps(MapSet.to_list(direct_vars), ctx.var_deps, direct_vars)

    var_arg_strings = Enum.flat_map(all_arg_vars, &Map.get(ctx.var_strings, &1, []))

    var_arg_locals =
      Enum.reduce(all_arg_vars, direct_locals, fn v, acc ->
        MapSet.union(acc, Map.get(ctx.var_locals, v, MapSet.new()))
      end)

    var_arg_attrs =
      Enum.reduce(all_arg_vars, direct_attrs, fn v, acc ->
        MapSet.union(acc, Map.get(ctx.var_attrs, v, MapSet.new()))
      end)

    var_arg_remotes =
      Enum.reduce(all_arg_vars, direct_remotes, fn v, acc ->
        MapSet.union(acc, Map.get(ctx.var_sources, v, MapSet.new()))
      end)

    pspecs =
      case extract_rhs_projection(arg_ast, ctx.mod, ctx.aliases) do
        {:ok, src_var, proj_sel, extra_vars} ->
          seed_items = [{src_var, proj_sel} | Enum.map(extra_vars, &{&1, :all})]
          resolve_seeded_param_specs(seed_items, ctx.var_proj_deps, ctx.param_specs)

        :none ->
          resolve_vars_to_param_specs(direct_vars, ctx.var_proj_deps, ctx.param_specs)
      end

    %{
      strings: direct_strings ++ var_arg_strings,
      local_calls: var_arg_locals,
      attr_refs: var_arg_attrs,
      remote_calls: var_arg_remotes,
      param_specs: pspecs
    }
  end

  defp extract_keyed_sub_args(list, ctx) when is_list(list) do
    if list != [] and Keyword.keyword?(list) do
      list
      |> Enum.reverse()
      |> Map.new(fn {k, v_ast} -> {k, extract_sub_arg(v_ast, ctx)} end)
    else
      nil
    end
  end

  defp extract_keyed_sub_args({:%{}, _, pairs}, ctx) when is_list(pairs) do
    if Enum.all?(pairs, fn
         {k, _} -> is_atom(k)
         _ -> false
       end) do
      Map.new(pairs, fn {k, v_ast} -> {k, extract_sub_arg(v_ast, ctx)} end)
    else
      nil
    end
  end

  defp extract_keyed_sub_args(_, _ctx), do: nil

  defp extract_kw_pos_sub_args(list, ctx) when is_list(list) do
    if list != [] and Keyword.keyword?(list) do
      list
      |> Enum.with_index()
      |> Map.new(fn {{k, v_ast}, pos} -> {{pos, k}, extract_sub_arg(v_ast, ctx)} end)
    else
      nil
    end
  end

  defp extract_kw_pos_sub_args(_, _ctx), do: nil

  defp extract_tuple_sub_args({a, b}, ctx) do
    %{0 => extract_sub_arg(a, ctx), 1 => extract_sub_arg(b, ctx)}
  end

  defp extract_tuple_sub_args({:{}, _, elems}, ctx) when is_list(elems) do
    elems
    |> Enum.with_index()
    |> Map.new(fn {e_ast, pos} -> {pos, extract_sub_arg(e_ast, ctx)} end)
  end

  defp extract_tuple_sub_args(_, _ctx), do: nil

  defp empty_sub_arg?(sub) do
    sub.strings == [] and MapSet.size(sub.local_calls) == 0 and
      MapSet.size(sub.attr_refs) == 0 and MapSet.size(sub.remote_calls) == 0 and
      MapSet.size(sub.param_specs) == 0
  end

  # Pipes have already been normalized by `normalize_pipes/1`.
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

          {{:., _, [target, fun]}, _, args} when is_atom(fun) and is_list(args) ->
            resolved = resolve_target_mod(target, mod, aliases)
            target_kind = call_target_kind(target, resolved)

            if MapSet.member?(@string_join_calls, {resolved, fun}) do
              {c, v} = extract_calls_and_vars(args, mod, aliases)
              {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
            else
              case query_runner_sql_args(target_kind, fun, args) do
                [] ->
                  {node, {calls, vars}}

                sql_args ->
                  {c, v} = extract_calls_and_vars(sql_args, mod, aliases)
                  {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
              end
            end

          {fun, _, args} when is_atom(fun) and is_list(args) ->
            case query_runner_sql_args(:local, fun, args) do
              [] ->
                {node, {calls, vars}}

              sql_args ->
                {c, v} = extract_calls_and_vars(sql_args, mod, aliases)
                {node, {MapSet.union(calls, c), MapSet.union(vars, v)}}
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

  defp resolve_target_mod({:__aliases__, _, [{:__MODULE__, _, ctx} | rest]}, mod, _aliases)
       when is_atom(ctx) and is_list(mod),
       do: mod ++ rest

  defp resolve_target_mod({:__aliases__, _, [first | _]}, _mod, _aliases) when not is_atom(first),
    do: nil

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
              string_remote_calls:
                MapSet.union(prev.string_remote_calls, entry.string_remote_calls),
              sql_param_specs: MapSet.union(prev.sql_param_specs, entry.sql_param_specs),
              has_query_runner_sql: prev.has_query_runner_sql or entry.has_query_runner_sql,
              call_sites: prev.call_sites ++ entry.call_sites
            }
          end)
        end)
      end)

    node_index = add_import_edges(node_index, units)

    literal_roots =
      for {full_key, entry} <- node_index,
          Enum.any?(entry.strings, fn {_line, str} -> sql_literal?(str) end),
          into: MapSet.new() do
        full_key
      end

    # Also treat functions that read a SQL-literal module attribute or invoke a query runner's
    # SQL statement argument directly (e.g., `repo.query(@prefix <> expr)`) as SQL-emitting roots.
    runner_and_attr_roots =
      for {{mod, _} = full_key, entry} <- node_index,
          entry.has_query_runner_sql or
            Enum.any?(entry.attr_refs, fn attr ->
              MapSet.member?(literal_roots, {mod, {:attr, attr}})
            end),
          into: MapSet.new() do
        full_key
      end

    root_set = MapSet.union(literal_roots, runner_and_attr_roots)
    reachable = bfs_reachable(MapSet.to_list(root_set), node_index, root_set)

    # Propagate caller-supplied SQL fragment arguments into reachable SQL-builder parameters
    # (fixed point over multi-hop forwarding wrappers and helper calls passed as arguments).
    initial_sql_params =
      for {full_key, entry} <- node_index,
          MapSet.member?(reachable, full_key),
          MapSet.size(entry.sql_param_specs) > 0,
          into: %{} do
        {full_key, entry.sql_param_specs}
      end

    {reachable, caller_arg_strings} =
      propagate_caller_fragments(node_index, reachable, initial_sql_params, MapSet.new())

    node_violations =
      Enum.flat_map(reachable, fn full_key ->
        entry = Map.fetch!(node_index, full_key)

        Enum.flat_map(entry.strings, fn {line, sql} ->
          check_sql(entry.file, line, sql)
        end)
      end)

    caller_violations =
      Enum.flat_map(caller_arg_strings, fn {file, line, sql} ->
        check_sql(file, line, sql)
      end)

    # Preserve deterministic order by file and line number.
    (node_violations ++ caller_violations)
    |> Enum.uniq()
    |> Enum.sort_by(fn v -> {v.file, v.line, v.rule, v.detail} end)
  end

  # A call without a module that the module does not define itself is a call of an imported
  # function when an imported module defines that name and arity.
  defp add_import_edges(node_index, units) do
    imports =
      Enum.reduce(units, %{}, fn unit, acc ->
        case Map.get(unit, :imports, []) do
          [] -> acc
          mods -> Map.update(acc, unit.module, mods, &Enum.uniq(&1 ++ mods))
        end
      end)

    if imports == %{} do
      node_index
    else
      Map.new(node_index, fn {{mod, _key} = full_key, entry} ->
        edges =
          for imported <- Map.get(imports, mod, []),
              {name, arity} <- entry.local_calls,
              not Map.has_key?(node_index, {mod, {:fun, name, arity}}),
              Map.has_key?(node_index, {imported, {:fun, name, arity}}),
              into: MapSet.new(),
              do: {imported, name, arity}

        {full_key, %{entry | string_remote_calls: MapSet.union(entry.string_remote_calls, edges)}}
      end)
    end
  end

  defp propagate_caller_fragments(node_index, reachable, sql_params, arg_strings) do
    {next_sql_params, next_arg_strings, new_seeds, changed?} =
      Enum.reduce(node_index, {sql_params, arg_strings, [], false}, fn
        {caller_key, caller_entry}, {sp_acc, as_acc, seeds_acc, ch} ->
          {caller_mod, _} = caller_key

          Enum.reduce(caller_entry.call_sites, {sp_acc, as_acc, seeds_acc, ch}, fn site,
                                                                                   {sp, as_set,
                                                                                    seeds, c} ->
            callee_specs = Map.get(sp, site.callee)

            matching_sels =
              if callee_specs != nil do
                for {idx, sel} <- callee_specs, idx == site.arg_idx, do: sel
              else
                []
              end

            Enum.reduce(matching_sels, {sp, as_set, seeds, c}, fn sel, {sp_i, as_i, sd_i, c_i} ->
              case select_site_sub_arg(site, sel) do
                {nil, _consumed?} ->
                  {sp_i, as_i, sd_i, c_i}

                {sub, consumed?} ->
                  {as_i2, c_i2} =
                    Enum.reduce(sub.strings, {as_i, c_i}, fn {line, sql}, {s_acc, ch_acc} ->
                      item = {caller_entry.file, line, sql}

                      if MapSet.member?(s_acc, item),
                        do: {s_acc, ch_acc},
                        else: {MapSet.put(s_acc, item), true}
                    end)

                  arg_targets =
                    Enum.map(sub.local_calls, fn {name, arity} ->
                      {caller_mod, {:fun, name, arity}}
                    end) ++
                      Enum.map(sub.attr_refs, fn attr -> {caller_mod, {:attr, attr}} end) ++
                      Enum.map(sub.remote_calls, fn {tmod, name, arity} ->
                        {tmod, {:fun, name, arity}}
                      end)

                  {sd_i2, c_i3} =
                    Enum.reduce(arg_targets, {sd_i, c_i2}, fn nb, {sd_acc, ch_acc} ->
                      if Map.has_key?(node_index, nb) and not MapSet.member?(reachable, nb),
                        do: {[nb | sd_acc], true},
                        else: {sd_acc, ch_acc}
                    end)

                  {sp_i2, c_i4} =
                    if MapSet.size(sub.param_specs) > 0 do
                      prev = Map.get(sp_i, caller_key, MapSet.new())

                      forwarded =
                        Enum.reduce(sub.param_specs, prev, fn {pidx, psel}, acc_p ->
                          next_sel = if consumed?, do: psel, else: combine_selector(psel, sel)
                          MapSet.put(acc_p, {pidx, next_sel})
                        end)

                      if MapSet.equal?(prev, forwarded),
                        do: {sp_i, c_i3},
                        else: {Map.put(sp_i, caller_key, forwarded), true}
                    else
                      {sp_i, c_i3}
                    end

                  {sp_i2, as_i2, sd_i2, c_i4}
              end
            end)
          end)
      end)

    if changed? do
      unique_seeds = Enum.uniq(new_seeds)

      next_reachable =
        bfs_reachable(unique_seeds, node_index, MapSet.union(reachable, MapSet.new(unique_seeds)))

      next_sql_params2 =
        Enum.reduce(next_reachable, next_sql_params, fn key, acc ->
          entry = Map.fetch!(node_index, key)

          if MapSet.size(entry.sql_param_specs) > 0 do
            Map.update(
              acc,
              key,
              entry.sql_param_specs,
              &MapSet.union(&1, entry.sql_param_specs)
            )
          else
            acc
          end
        end)

      propagate_caller_fragments(node_index, next_reachable, next_sql_params2, next_arg_strings)
    else
      {reachable, next_arg_strings}
    end
  end

  defp select_site_sub_arg(site, :all), do: {site.whole, false}

  defp select_site_sub_arg(site, {:key, k}) do
    if site.by_key != nil, do: {Map.get(site.by_key, k), true}, else: {site.whole, false}
  end

  defp select_site_sub_arg(site, {:kw_pos, pos, k}) do
    if site.by_kw_pos != nil,
      do: {Map.get(site.by_kw_pos, {pos, k}), true},
      else: {site.whole, false}
  end

  defp select_site_sub_arg(site, {:tuple, pos}) do
    if site.by_tuple != nil, do: {Map.get(site.by_tuple, pos), true}, else: {site.whole, false}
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

  defp collect_strings({:@, _meta, [{_attr, _, _}]}, _line, _mod, _aliases, acc), do: acc

  defp collect_strings({:<>, meta, [_left, _right]} = node, line, mod, aliases, acc) do
    here = Keyword.get(meta, :line, line)
    acc = [{here, flatten_concat(node)} | acc]
    collect_concat_exprs(node, here, mod, aliases, acc)
  end

  defp collect_strings({:<<>>, meta, parts}, line, mod, aliases, acc) when is_list(parts) do
    here = Keyword.get(meta, :line, line)

    acc =
      case flatten_interpolated(parts) do
        {:ok, text} -> [{here, text} | acc]
        :skip -> acc
      end

    Enum.reduce(parts, acc, fn
      s, inner when is_binary(s) -> inner
      part, inner -> collect_strings(part, here, mod, aliases, inner)
    end)
  end

  defp collect_strings(str, line, _mod, _aliases, acc) when is_binary(str), do: [{line, str} | acc]

  defp collect_strings({form, meta, args} = node, line, mod, aliases, acc) when is_list(meta) do
    here = Keyword.get(meta, :line, line)

    case fragment_call?(node, mod, aliases) do
      {:ok, template, bind_args} ->
        acc = collect_strings(template, here, mod, aliases, acc)
        collect_nested_fragment_strings(bind_args, here, mod, aliases, acc)

      :error ->
        acc = collect_strings(form, here, mod, aliases, acc)
        collect_strings(args, here, mod, aliases, acc)
    end
  end

  defp collect_strings({left, right}, line, mod, aliases, acc) do
    acc = collect_strings(left, line, mod, aliases, acc)
    collect_strings(right, line, mod, aliases, acc)
  end

  defp collect_strings(list, line, mod, aliases, acc) when is_list(list) do
    Enum.reduce(list, acc, fn item, inner -> collect_strings(item, line, mod, aliases, inner) end)
  end

  defp collect_strings(_other, _line, _mod, _aliases, acc), do: acc

  defp fragment_call?({:fragment, _meta, [template | bind_args]}, _mod, _aliases),
    do: {:ok, template, bind_args}

  defp fragment_call?({{:., _, [target, :fragment]}, _meta, [template | bind_args]}, mod, aliases) do
    if resolve_target_mod(target, mod, aliases) == [:Ecto, :Query, :API] do
      {:ok, template, bind_args}
    else
      :error
    end
  end

  defp fragment_call?(_node, _mod, _aliases), do: :error

  defp collect_nested_fragment_strings({:@, _meta, [{_attr, _, _}]}, _line, _mod, _aliases, acc),
    do: acc

  defp collect_nested_fragment_strings({form, meta, args} = node, line, mod, aliases, acc)
       when is_list(meta) do
    here = Keyword.get(meta, :line, line)

    case fragment_call?(node, mod, aliases) do
      {:ok, template, bind_args} ->
        acc = collect_strings(template, here, mod, aliases, acc)
        collect_nested_fragment_strings(bind_args, here, mod, aliases, acc)

      :error ->
        acc = collect_nested_fragment_strings(form, here, mod, aliases, acc)
        collect_nested_fragment_strings(args, here, mod, aliases, acc)
    end
  end

  defp collect_nested_fragment_strings({left, right}, line, mod, aliases, acc) do
    acc = collect_nested_fragment_strings(left, line, mod, aliases, acc)
    collect_nested_fragment_strings(right, line, mod, aliases, acc)
  end

  defp collect_nested_fragment_strings(list, line, mod, aliases, acc) when is_list(list) do
    Enum.reduce(list, acc, fn item, inner ->
      collect_nested_fragment_strings(item, line, mod, aliases, inner)
    end)
  end

  defp collect_nested_fragment_strings(_other, _line, _mod, _aliases, acc), do: acc

  defp collect_concat_exprs({:<>, _meta, [left, right]}, line, mod, aliases, acc),
    do:
      collect_concat_exprs(
        right,
        line,
        mod,
        aliases,
        collect_concat_exprs(left, line, mod, aliases, acc)
      )

  defp collect_concat_exprs(s, _line, _mod, _aliases, acc) when is_binary(s), do: acc

  defp collect_concat_exprs({:<<>>, _meta, parts}, line, mod, aliases, acc) when is_list(parts) do
    Enum.reduce(parts, acc, fn
      s, inner when is_binary(s) -> inner
      part, inner -> collect_strings(part, line, mod, aliases, inner)
    end)
  end

  defp collect_concat_exprs(expr, line, mod, aliases, acc),
    do: collect_strings(expr, line, mod, aliases, acc)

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
    regex_sql = mask_double_quoted_idents(sql)

    func_violations =
      Regex.scan(@func_call_re, regex_sql, return: :index)
      |> Enum.flat_map(fn [{full_start, full_len}, {name_start, name_len}] ->
        name = binary_part(regex_sql, name_start, name_len) |> String.downcase()

        prefix =
          binary_part(regex_sql, max(0, name_start - 25), name_start - max(0, name_start - 25))

        qualified? =
          Regex.match?(~r/(?:pg_catalog|__ELIXIR_INTERP__|[a-z_][a-z0-9_"]*)\.\s*$/i, prefix)

        operator_syntax? = Regex.match?(~r/\bOPERATOR\s*\($/i, prefix)

        cond do
          qualified? or operator_syntax? ->
            []

          name == "unnest" ->
            open_paren_idx = full_start + full_len - 1

            case count_call_args(regex_sql, open_paren_idx) do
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

    # Only strip schema-qualified OPERATOR(<schema>.<=>); unqualified OPERATOR(<=>) resolves via search_path.
    stripped_vector_ops =
      Regex.replace(
        ~r/\bOPERATOR\s*\(\s*(?:"[^"]+"|[a-z_\x{0080}-\x{10FFFF}][a-z0-9_$\x{0080}-\x{10FFFF}]*)\s*\.\s*<=>\s*\)/iu,
        regex_sql,
        " "
      )

    op_violations =
      if Regex.match?(@bare_vector_op_re, stripped_vector_ops) do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_extension_operator,
            detail: "bare or unqualified `<=>` operator — qualify as OPERATOR(<schema>.<=>)"
          }
        ]
      else
        []
      end

    {has_numeric_int_op, has_varchar_text_op} = scan_sql_operators(sql)

    numeric_int_violations =
      if has_numeric_int_op do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_numeric_int_op,
            detail:
              "bare `numeric <op> integer` / `EXTRACT(... FROM ...) <op> <int>` — use OPERATOR(pg_catalog.<op>) with ::pg_catalog.numeric"
          }
        ]
      else
        []
      end

    varchar_text_violations =
      if has_varchar_text_op do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_varchar_text_op,
            detail:
              "bare `varchar`/`bpchar` operator against incompatible string/text operand — cast to ::pg_catalog.text and use OPERATOR(pg_catalog.<op>)"
          }
        ]
      else
        []
      end

    func_violations ++ op_violations ++ numeric_int_violations ++ varchar_text_violations
  end

  # Mask double-quoted identifier contents with same-byte-length `_` padding for regex-based
  # function and operator checks so quoted aliases like `"$$lower(x)$$"` or `"a$$<=>$$"` are
  # never misread as executable SQL while keeping quoted schema prefixes like `"pg_catalog".fn()`
  # recognizable. `scan_sql_operators/1` still receives the unmasked `sql`.
  defp mask_double_quoted_idents(sql) do
    Regex.replace(~r/"(?:""|[^"])*"/, sql, fn m ->
      "\"" <> String.duplicate("_", max(0, byte_size(m) - 2)) <> "\""
    end)
  end

  # Single-pass PostgreSQL lexical stripper: replaces SQL comments (`-- ...`, nested `/* ... */`)
  # with spaces and replaces ordinary single-quoted (`'...'`, `E'...'`) and dollar-quoted
  # (`$$...$$`, `$tag$...$tag$` including UTF-8/non-ASCII identifier bytes per PostgreSQL lexical
  # rules) string literals with same-byte-length `'   '` placeholders so identifiers, functions, or
  # operators inside comments or string values never cause false positives while preserving
  # string length, character offsets, and untyped string-literal tokens.
  #
  # Dollar-quoted and single-quoted executable routine / anonymous block bodies
  # (`CREATE FUNCTION/PROCEDURE ... AS $$...$$`, `AS '...'`, `AS E'...'`,
  # `DO [LANGUAGE ...] $$...$$`, `DO [LANGUAGE ...] '...'`, `DO [LANGUAGE ...] E'...'`) have
  # their delimiters spaced out and their unescaped interior recursively stripped so SQL/PLpgSQL
  # inside routine bodies remains checked.
  defp strip_sql_comments_and_quotes(sql) do
    strip_sql_lex(sql, [], nil, nil)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp strip_sql_lex(<<>>, acc, _prev1, _prev2), do: acc

  defp strip_sql_lex(<<"--", rest::binary>>, acc, prev1, prev2) do
    {len, after_comment} = skip_line_comment(rest, 2)
    strip_sql_lex(after_comment, [String.duplicate(" ", len) | acc], prev1, prev2)
  end

  defp strip_sql_lex(<<"/*", rest::binary>>, acc, prev1, prev2) do
    {len, after_comment} = skip_block_comment(rest, 1, 2)
    strip_sql_lex(after_comment, [String.duplicate(" ", len) | acc], prev1, prev2)
  end

  defp strip_sql_lex(<<e, ?', rest::binary>>, acc, prev1, prev2) when e in [?e, ?E] do
    if routine_body_context?(prev1, prev2) do
      case read_escape_single_quoted_body(rest, []) do
        {:ok, body, after_str} ->
          stripped_body = strip_sql_lex(body, [], nil, nil) |> Enum.reverse()
          strip_sql_lex(after_str, [" ", stripped_body, "  " | acc], :body, prev1)

        :unterminated ->
          {len, after_str} = skip_escape_single_quoted(rest, 2)
          strip_sql_lex(after_str, [" " <> blank_quoted(len - 1) | acc], :lit, prev1)
      end
    else
      {len, after_str} = skip_escape_single_quoted(rest, 2)
      strip_sql_lex(after_str, [" " <> blank_quoted(len - 1) | acc], :lit, prev1)
    end
  end

  defp strip_sql_lex(<<?', rest::binary>>, acc, prev1, prev2) do
    if routine_body_context?(prev1, prev2) do
      case read_single_quoted_body(rest, []) do
        {:ok, body, after_str} ->
          stripped_body = strip_sql_lex(body, [], nil, nil) |> Enum.reverse()
          strip_sql_lex(after_str, [" ", stripped_body, " " | acc], :body, prev1)

        :unterminated ->
          {len, after_str} = skip_single_quoted(rest, 1)
          strip_sql_lex(after_str, [blank_quoted(len) | acc], :lit, prev1)
      end
    else
      {len, after_str} = skip_single_quoted(rest, 1)
      strip_sql_lex(after_str, [blank_quoted(len) | acc], :lit, prev1)
    end
  end

  defp strip_sql_lex(<<?", rest::binary>>, acc, prev1, _prev2) do
    {ident, after_ident} = read_double_quoted_raw(rest, [?"])
    strip_sql_lex(after_ident, [ident | acc], :ident, prev1)
  end

  defp strip_sql_lex(<<?$, rest::binary>>, acc, prev1, prev2) do
    case parse_dollar_delim(rest) do
      {:ok, delim, after_open} ->
        case :binary.match(after_open, delim) do
          {pos, dlen} ->
            body = binary_part(after_open, 0, pos)
            start = pos + dlen
            after_close = binary_part(after_open, start, byte_size(after_open) - start)

            if routine_body_context?(prev1, prev2) do
              pad = String.duplicate(" ", dlen)
              stripped_body = strip_sql_lex(body, [], nil, nil) |> Enum.reverse()
              strip_sql_lex(after_close, [pad, stripped_body, pad | acc], :body, prev1)
            else
              total_len = dlen + pos + dlen
              strip_sql_lex(after_close, [blank_quoted(total_len) | acc], :lit, prev1)
            end

          :nomatch ->
            strip_sql_lex(rest, ["$" | acc], :other, prev1)
        end

      :error ->
        strip_sql_lex(rest, ["$" | acc], :other, prev1)
    end
  end

  defp strip_sql_lex(<<c, rest::binary>>, acc, prev1, prev2)
       when c in [?\s, ?\t, ?\n, ?\r] do
    strip_sql_lex(rest, [<<c>> | acc], prev1, prev2)
  end

  defp strip_sql_lex(<<c, rest::binary>>, acc, prev1, _prev2)
       when c in ?a..?z or c in ?A..?Z or c == ?_ or c >= 0x80 do
    {word, after_word} = consume_ident(rest, [c])
    strip_sql_lex(after_word, [word | acc], String.downcase(word), prev1)
  end

  defp strip_sql_lex(<<c, rest::binary>>, acc, prev1, _prev2),
    do: strip_sql_lex(rest, [<<c>> | acc], :other, prev1)

  defp routine_body_context?("as", _prev2), do: true
  defp routine_body_context?("do", _prev2), do: true
  defp routine_body_context?(prev1, "language") when prev1 not in [nil, :other], do: true
  defp routine_body_context?(_prev1, _prev2), do: false

  defp blank_quoted(len) when len >= 2, do: "'" <> String.duplicate(" ", len - 2) <> "'"
  defp blank_quoted(len), do: String.duplicate(" ", max(0, len))

  defp skip_line_comment(<<?\n, _::binary>> = rest, len), do: {len, rest}
  defp skip_line_comment(<<>>, len), do: {len, <<>>}
  defp skip_line_comment(<<_, rest::binary>>, len), do: skip_line_comment(rest, len + 1)

  defp skip_block_comment(rest, 0, len), do: {len, rest}
  defp skip_block_comment(<<>>, _depth, len), do: {len, <<>>}

  defp skip_block_comment(<<"/*", rest::binary>>, depth, len),
    do: skip_block_comment(rest, depth + 1, len + 2)

  defp skip_block_comment(<<"*/", rest::binary>>, depth, len),
    do: skip_block_comment(rest, depth - 1, len + 2)

  defp skip_block_comment(<<_, rest::binary>>, depth, len),
    do: skip_block_comment(rest, depth, len + 1)

  defp skip_single_quoted(<<?', ?', rest::binary>>, len),
    do: skip_single_quoted(rest, len + 2)

  defp skip_single_quoted(<<?', rest::binary>>, len), do: {len + 1, rest}
  defp skip_single_quoted(<<>>, len), do: {len, <<>>}
  defp skip_single_quoted(<<_, rest::binary>>, len), do: skip_single_quoted(rest, len + 1)

  defp read_single_quoted_body(<<?', ?', rest::binary>>, acc),
    do: read_single_quoted_body(rest, [?' | acc])

  defp read_single_quoted_body(<<?', rest::binary>>, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp read_single_quoted_body(<<c, rest::binary>>, acc),
    do: read_single_quoted_body(rest, [c | acc])

  defp read_single_quoted_body(<<>>, _acc), do: :unterminated

  defp read_double_quoted_raw(<<?", ?", rest::binary>>, acc),
    do: read_double_quoted_raw(rest, [?", ?" | acc])

  defp read_double_quoted_raw(<<?", rest::binary>>, acc),
    do: {Enum.reverse([?" | acc]) |> IO.iodata_to_binary(), rest}

  defp read_double_quoted_raw(<<c, rest::binary>>, acc),
    do: read_double_quoted_raw(rest, [c | acc])

  defp read_double_quoted_raw(<<>>, acc),
    do: {Enum.reverse(acc) |> IO.iodata_to_binary(), <<>>}

  defp skip_escape_single_quoted(<<?\\, _, rest::binary>>, len),
    do: skip_escape_single_quoted(rest, len + 2)

  defp skip_escape_single_quoted(<<?', ?', rest::binary>>, len),
    do: skip_escape_single_quoted(rest, len + 2)

  defp skip_escape_single_quoted(<<?', rest::binary>>, len), do: {len + 1, rest}
  defp skip_escape_single_quoted(<<>>, len), do: {len, <<>>}

  defp skip_escape_single_quoted(<<_, rest::binary>>, len),
    do: skip_escape_single_quoted(rest, len + 1)

  defp read_escape_single_quoted_body(<<?\\, ?', rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [?' | acc])

  defp read_escape_single_quoted_body(<<?\\, ?\\, rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [?\\ | acc])

  defp read_escape_single_quoted_body(<<?\\, ?n, rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [?\n | acc])

  defp read_escape_single_quoted_body(<<?\\, ?r, rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [?\r | acc])

  defp read_escape_single_quoted_body(<<?\\, ?t, rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [?\t | acc])

  defp read_escape_single_quoted_body(<<?\\, c, rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [c | acc])

  defp read_escape_single_quoted_body(<<?', ?', rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [?' | acc])

  defp read_escape_single_quoted_body(<<?', rest::binary>>, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp read_escape_single_quoted_body(<<c, rest::binary>>, acc),
    do: read_escape_single_quoted_body(rest, [c | acc])

  defp read_escape_single_quoted_body(<<>>, _acc), do: :unterminated

  # PostgreSQL dollar-quote tags: empty (`$$`) or ident_start followed by ident_cont*,
  # where ident_start is `[A-Za-z_]` or any UTF-8 non-ASCII byte (>= 0x80) and ident_cont
  # additionally allows `[0-9]`.
  defp parse_dollar_delim(<<?$, rest::binary>>), do: {:ok, "$$", rest}

  defp parse_dollar_delim(<<c, rest::binary>>)
       when c in ?a..?z or c in ?A..?Z or c == ?_ or c >= 0x80 do
    read_dollar_tag_bytes(rest, [c])
  end

  defp parse_dollar_delim(_), do: :error

  defp read_dollar_tag_bytes(<<?$, rest::binary>>, acc) do
    tag = acc |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, "$" <> tag <> "$", rest}
  end

  defp read_dollar_tag_bytes(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ or c >= 0x80 do
    read_dollar_tag_bytes(rest, [c | acc])
  end

  defp read_dollar_tag_bytes(_, _acc), do: :error

  # Count top-level comma-separated arguments starting at the `(` index, tracking both
  # `(` / `)` and `[` / `]` nesting depth so `unnest(ARRAY[a, b])` counts as 1 argument.
  defp count_call_args(sql, open_idx) do
    rest = binary_part(sql, open_idx + 1, byte_size(sql) - open_idx - 1)
    do_count_args(rest, 0, 0, 1, false)
  end

  defp do_count_args(<<>>, _pdepth, _bdepth, count, true), do: count
  defp do_count_args(<<>>, _pdepth, _bdepth, _count, false), do: 0
  defp do_count_args(<<?), _::binary>>, 0, 0, count, true), do: count
  defp do_count_args(<<?), _::binary>>, 0, 0, _count, false), do: 0

  defp do_count_args(<<?(, rest::binary>>, pdepth, bdepth, count, _seen),
    do: do_count_args(rest, pdepth + 1, bdepth, count, true)

  defp do_count_args(<<?), rest::binary>>, pdepth, bdepth, count, seen) when pdepth > 0,
    do: do_count_args(rest, pdepth - 1, bdepth, count, seen)

  defp do_count_args(<<?[, rest::binary>>, pdepth, bdepth, count, _seen),
    do: do_count_args(rest, pdepth, bdepth + 1, count, true)

  defp do_count_args(<<?], rest::binary>>, pdepth, bdepth, count, seen) when bdepth > 0,
    do: do_count_args(rest, pdepth, bdepth - 1, count, seen)

  defp do_count_args(<<?,, rest::binary>>, 0, 0, count, _seen),
    do: do_count_args(rest, 0, 0, count + 1, true)

  defp do_count_args(<<c, rest::binary>>, pdepth, bdepth, count, seen)
       when c in [?\s, ?\t, ?\n, ?\r],
       do: do_count_args(rest, pdepth, bdepth, count, seen)

  defp do_count_args(<<_, rest::binary>>, pdepth, bdepth, count, _seen),
    do: do_count_args(rest, pdepth, bdepth, count, true)

  # Linear-time SQL tokenizer and typed-operand binary-operator scanner.
  # Classifies complete PostgreSQL numeric tokens (integers vs decimals/exponents),
  # explicit ::type / CAST(... AS type) casts, typed literals (`NUMERIC '1'`, `VARCHAR 'a'`),
  # general `EXTRACT(... FROM ...)`, and parenthesized operands without regex backtracking or
  # cross-token lookbehind ambiguity.
  defp scan_sql_operators(sql) do
    sql
    |> tokenize_sql([])
    |> group_tokens([], nil)
    |> elem(0)
    |> check_grouped_stream({false, false})
  end

  defp tokenize_sql(<<>>, acc), do: Enum.reverse(acc)

  defp tokenize_sql(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\n, ?\r],
    do: tokenize_sql(rest, acc)

  defp tokenize_sql(<<"::", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:cast, "::"} | acc])

  defp tokenize_sql(<<"!~*", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:op, "!~*"} | acc])

  defp tokenize_sql(<<"<=>", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "<=>"} | acc])

  defp tokenize_sql(<<"->>", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "->>"} | acc])

  defp tokenize_sql(<<"#>>", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "#>>"} | acc])

  defp tokenize_sql(<<"->", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "->"} | acc])

  defp tokenize_sql(<<"#>", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "#>"} | acc])

  defp tokenize_sql(<<"@>", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "@>"} | acc])

  defp tokenize_sql(<<"<@", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "<@"} | acc])

  defp tokenize_sql(<<"?&", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "?&"} | acc])

  defp tokenize_sql(<<"?|", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "?|"} | acc])

  defp tokenize_sql(<<"&&", rest::binary>>, acc),
    do: tokenize_sql(rest, [{:other_op, "&&"} | acc])

  defp tokenize_sql(<<a, b, rest::binary>>, acc)
       when <<a, b>> in ["<>", "!=", ">=", "<=", "||", "!~", "~*"],
       do: tokenize_sql(rest, [{:op, <<a, b>>} | acc])

  defp tokenize_sql(<<c, rest::binary>>, acc)
       when c in [?=, ?>, ?<, ?+, ?-, ?*, ?/, ?%, ?^, ?~],
       do: tokenize_sql(rest, [{:op, <<c>>} | acc])

  defp tokenize_sql(<<??, rest::binary>>, acc), do: tokenize_sql(rest, [:qmark | acc])
  defp tokenize_sql(<<?(, rest::binary>>, acc), do: tokenize_sql(rest, [:lparen | acc])
  defp tokenize_sql(<<?), rest::binary>>, acc), do: tokenize_sql(rest, [:rparen | acc])
  defp tokenize_sql(<<?[, rest::binary>>, acc), do: tokenize_sql(rest, [:lbracket | acc])
  defp tokenize_sql(<<?], rest::binary>>, acc), do: tokenize_sql(rest, [:rbracket | acc])
  defp tokenize_sql(<<?,, rest::binary>>, acc), do: tokenize_sql(rest, [:comma | acc])

  defp tokenize_sql(<<?', rest::binary>>, acc) do
    rest = consume_single_quoted(rest)
    tokenize_sql(rest, [{:expr, :unknown_str} | acc])
  end

  defp tokenize_sql(<<?", rest::binary>>, acc) do
    {ident, rest} = consume_double_quoted(rest, [])
    tokenize_sql(rest, [{:ident, String.downcase(ident)} | acc])
  end

  defp tokenize_sql(<<?$, d, rest::binary>>, acc) when d in ?0..?9 do
    rest = consume_digits(rest)
    tokenize_sql(rest, [{:expr, :unknown} | acc])
  end

  defp tokenize_sql(<<?., d, rest::binary>>, acc) when d in ?0..?9 do
    rest = consume_digits(rest)
    {_exp?, rest} = consume_exponent(rest)
    tokenize_sql(rest, [{:expr, :numeric} | acc])
  end

  defp tokenize_sql(<<?., rest::binary>>, acc), do: tokenize_sql(rest, [:dot | acc])

  defp tokenize_sql(<<d, rest::binary>>, acc) when d in ?0..?9 do
    {int_digits, rest} = collect_digits(rest, [d])

    {has_dot, rest} =
      case rest do
        <<"..", _::binary>> -> {false, rest}
        <<?., after_dot::binary>> -> {true, consume_digits(after_dot)}
        _ -> {false, rest}
      end

    {has_exp, rest} = consume_exponent(rest)
    kind = if has_dot or has_exp or exceeds_bigint?(int_digits), do: :numeric, else: :int
    tokenize_sql(rest, [{:expr, kind} | acc])
  end

  defp tokenize_sql(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c == ?_ or c >= 0x80 do
    {word, rest} = consume_ident(rest, [c])
    tokenize_sql(rest, [{:ident, String.downcase(word)} | acc])
  end

  defp tokenize_sql(<<_, rest::binary>>, acc), do: tokenize_sql(rest, [:other | acc])

  defp consume_single_quoted(<<?', ?', rest::binary>>), do: consume_single_quoted(rest)
  defp consume_single_quoted(<<?', rest::binary>>), do: rest
  defp consume_single_quoted(<<_, rest::binary>>), do: consume_single_quoted(rest)
  defp consume_single_quoted(<<>>), do: <<>>

  defp consume_double_quoted(<<?", ?", rest::binary>>, acc),
    do: consume_double_quoted(rest, [?" | acc])

  defp consume_double_quoted(<<?", rest::binary>>, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp consume_double_quoted(<<c, rest::binary>>, acc),
    do: consume_double_quoted(rest, [c | acc])

  defp consume_double_quoted(<<>>, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp collect_digits(<<d, rest::binary>>, acc) when d in ?0..?9,
    do: collect_digits(rest, [d | acc])

  defp collect_digits(<<?_, d, rest::binary>>, acc) when d in ?0..?9,
    do: collect_digits(rest, [d | acc])

  defp collect_digits(rest, acc), do: {acc, rest}

  defp exceeds_bigint?(rev_digits) do
    rev_digits
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> String.to_integer() > @max_pg_bigint
  end

  defp consume_digits(<<d, rest::binary>>) when d in ?0..?9, do: consume_digits(rest)
  defp consume_digits(<<?_, d, rest::binary>>) when d in ?0..?9, do: consume_digits(rest)
  defp consume_digits(rest), do: rest

  defp consume_exponent(<<e, sign, d, rest::binary>>)
       when e in [?e, ?E] and sign in [?+, ?-] and d in ?0..?9 do
    {true, consume_digits(rest)}
  end

  defp consume_exponent(<<e, d, rest::binary>>) when e in [?e, ?E] and d in ?0..?9 do
    {true, consume_digits(rest)}
  end

  defp consume_exponent(rest), do: {false, rest}

  defp consume_ident(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?$] or c >= 0x80,
       do: consume_ident(rest, [c | acc])

  defp consume_ident(rest, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp group_tokens([], acc, _close), do: {Enum.reverse(acc), []}
  defp group_tokens([close | rest], acc, close) when close != nil, do: {Enum.reverse(acc), rest}

  defp group_tokens([{:ident, "operator"}, :lparen | rest], acc, close) do
    {inner, after_rparen} = group_tokens(rest, [], :rparen)

    next_acc =
      case inner do
        [{:ident, _schema}, :dot | op_tokens] when op_tokens != [] ->
          if Enum.all?(op_tokens, &operator_token?/1) do
            [:qualified_op | acc]
          else
            Enum.reverse(inner, acc)
          end

        [{:op, op}] ->
          [{:unqualified_op, op} | acc]

        [{:other_op, op}] ->
          [{:other_op, op} | acc]

        _ ->
          Enum.reverse(inner, acc)
      end

    group_tokens(after_rparen, next_acc, close)
  end

  defp group_tokens([:lparen | rest], acc, close) do
    {inner, after_rparen} = group_tokens(rest, [], :rparen)
    group_tokens(after_rparen, [{:group, inner} | acc], close)
  end

  defp group_tokens([:lbracket | rest], acc, close) do
    {inner, after_rbracket} = group_tokens(rest, [], :rbracket)
    group_tokens(after_rbracket, [{:brackets, inner} | acc], close)
  end

  defp group_tokens([tok | rest], acc, close), do: group_tokens(rest, [tok | acc], close)

  defp operator_token?({:op, _}), do: true
  defp operator_token?({:other_op, _}), do: true
  defp operator_token?(:qmark), do: true
  defp operator_token?(:other), do: true
  defp operator_token?(_), do: false

  defp check_grouped_stream(tokens, flags) do
    {items, flags} = normalize_stream(tokens, [], flags)

    {_reduced, flags} =
      items
      |> fold_casts([])
      |> fold_unary(nil, [])
      |> reduce_precedence(flags)

    flags
  end

  defp normalize_stream([], acc, flags), do: {Enum.reverse(acc), flags}

  defp normalize_stream(
         [{:ident, "extract"}, {:group, [field_tok, {:ident, "from"} | inner]} | rest],
         acc,
         flags
       )
       when (is_tuple(field_tok) and elem(field_tok, 0) == :ident) or
              field_tok == {:expr, :unknown_str} do
    flags = check_grouped_stream(inner, flags)
    normalize_stream(rest, [{:expr, :numeric} | acc], flags)
  end

  defp normalize_stream([{:ident, "cast"}, {:group, inner} | rest], acc, flags) do
    flags = check_grouped_stream(inner, flags)
    cast_type = extract_cast_as_type(inner)
    normalize_stream(rest, [{:expr, cast_type} | acc], flags)
  end

  defp normalize_stream([{:ident, _} | _] = tokens, acc, flags) do
    case parse_typed_literal(tokens) do
      {:ok, lit_type, remaining} ->
        normalize_stream(remaining, [{:expr, lit_type} | acc], flags)

      :error ->
        normalize_ident_stream(tokens, acc, flags)
    end
  end

  defp normalize_stream([{:group, inner} | rest], acc, flags) do
    {group_type, flags} = eval_group(inner, flags)
    normalize_stream(rest, [{:expr, group_type} | acc], flags)
  end

  defp normalize_stream([{:brackets, inner} | rest], [{:expr, _} | acc], flags) do
    flags = check_grouped_stream(inner, flags)
    normalize_stream(rest, [{:expr, :unknown} | acc], flags)
  end

  defp normalize_stream([{:brackets, inner} | rest], acc, flags) do
    flags = check_grouped_stream(inner, flags)
    normalize_stream(rest, [{:expr, :unknown} | acc], flags)
  end

  defp normalize_stream([{:cast, "::"} | rest], acc, flags) do
    case parse_type_spec(rest) do
      {:ok, cast_type, remaining} ->
        normalize_stream(remaining, [{:cast_type, cast_type} | acc], flags)

      :error ->
        normalize_stream(rest, [:other | acc], flags)
    end
  end

  defp normalize_stream([:qmark | rest], [{kind, _} | _] = acc, flags)
       when kind in [:expr, :cast_type] do
    normalize_stream(rest, [{:other_op, "?"} | acc], flags)
  end

  defp normalize_stream([:qmark | rest], acc, flags) do
    normalize_stream(rest, [{:expr, :unknown} | acc], flags)
  end

  defp normalize_stream([:dot, {:ident, _}, {:group, inner} | rest], [{:expr, _} | acc], flags) do
    flags = check_grouped_stream(inner, flags)
    normalize_stream(rest, [{:expr, :unknown} | acc], flags)
  end

  defp normalize_stream([:dot, {:ident, _} | rest], [{:expr, _} | acc], flags) do
    normalize_stream(rest, [{:expr, :unknown} | acc], flags)
  end

  defp normalize_stream([tok | rest], acc, flags) do
    normalize_stream(rest, [tok | acc], flags)
  end

  defp normalize_ident_stream([{:ident, word}, {:group, inner} | rest], acc, flags) do
    if MapSet.member?(@sql_clause_keywords, word) do
      {group_type, flags} = eval_group(inner, flags)
      normalize_stream(rest, [{:expr, group_type}, {:kw, word} | acc], flags)
    else
      flags = check_grouped_stream(inner, flags)
      normalize_stream(rest, [{:expr, :unknown} | acc], flags)
    end
  end

  defp normalize_ident_stream([{:ident, word} | rest], acc, flags) do
    cond do
      MapSet.member?(@sql_clause_keywords, word) ->
        normalize_stream(rest, [{:kw, word} | acc], flags)

      match?([:dot, {:ident, _} | _], rest) ->
        normalize_stream(rest, [{:expr, :unknown} | acc], flags)

      true ->
        normalize_stream(rest, [{:expr, :unknown} | acc], flags)
    end
  end

  defp parse_typed_literal(tokens) do
    case parse_type_spec(tokens) do
      {:ok, type, [{:expr, :unknown_str} | rest]}
      when type in [:numeric, :int, :varchar, :bpchar, :text] ->
        {:ok, type, rest}

      _ ->
        :error
    end
  end

  defp eval_group(inner, flags) do
    {items, flags} = normalize_stream(inner, [], flags)

    {reduced, flags} =
      items
      |> fold_casts([])
      |> fold_unary(nil, [])
      |> reduce_precedence(flags)

    group_type =
      case reduced do
        [{:expr, t}] -> t
        _ -> :unknown
      end

    {group_type, flags}
  end

  defp extract_cast_as_type(inner) do
    case Enum.split_while(inner, &(&1 != {:ident, "as"})) do
      {_, [{:ident, "as"} | type_tokens]} ->
        case parse_type_spec(type_tokens) do
          {:ok, cast_type, []} -> cast_type
          _ -> :unknown
        end

      _ ->
        :unknown
    end
  end

  defp parse_type_spec([{:ident, "pg_catalog"}, :dot | rest]), do: parse_type_name(rest)

  defp parse_type_spec([{:ident, _schema}, :dot, {:ident, _type} | rest]) do
    rest = skip_type_mod(rest)
    {_arr?, rest} = skip_array_brackets(rest, false)
    {:ok, :other, rest}
  end

  defp parse_type_spec(tokens), do: parse_type_name(tokens)

  defp parse_type_name([{:ident, "character"}, {:ident, "varying"} | rest]) do
    finish_type_spec(:varchar, skip_type_mod(rest))
  end

  defp parse_type_name([{:ident, "char"}, {:ident, "varying"} | rest]) do
    finish_type_spec(:varchar, skip_type_mod(rest))
  end

  defp parse_type_name([{:ident, "double"}, {:ident, "precision"} | rest]) do
    finish_type_spec(:other, rest)
  end

  defp parse_type_name([{:ident, name} | rest]) do
    base =
      cond do
        name in ["numeric", "decimal", "dec"] -> :numeric
        name in ["int2", "int4", "int8", "int", "integer", "smallint", "bigint"] -> :int
        name == "varchar" -> :varchar
        name in ["bpchar", "character", "char"] -> :bpchar
        name == "text" -> :text
        true -> :other
      end

    finish_type_spec(base, skip_type_mod(rest))
  end

  defp parse_type_name(_), do: :error

  defp skip_type_mod([{:group, _} | rest]), do: rest
  defp skip_type_mod(rest), do: rest

  defp skip_array_brackets([{:brackets, _} | rest], _seen),
    do: skip_array_brackets(rest, true)

  defp skip_array_brackets(rest, seen), do: {seen, rest}

  defp finish_type_spec(base, rest) do
    {is_array, rest} = skip_array_brackets(rest, false)
    {:ok, if(is_array, do: :other, else: base), rest}
  end

  defp fold_casts([], acc), do: Enum.reverse(acc)

  defp fold_casts([{:cast_type, cast_type} | rest], [{:expr, _} | acc]) do
    fold_casts(rest, [{:expr, cast_type} | acc])
  end

  defp fold_casts([{:cast_type, _} | rest], acc), do: fold_casts(rest, acc)
  defp fold_casts([tok | rest], acc), do: fold_casts(rest, [tok | acc])

  defp fold_unary([], _prev, acc), do: Enum.reverse(acc)

  defp fold_unary([{:op, op}, {:expr, t} | rest], prev, acc)
       when op in ["+", "-"] and not (is_tuple(prev) and elem(prev, 0) == :expr) do
    fold_unary(rest, {:expr, t}, [{:expr, t} | acc])
  end

  defp fold_unary([tok | rest], _prev, acc), do: fold_unary(rest, tok, [tok | acc])

  # Reduce binary operators in PostgreSQL precedence order (highest to lowest):
  # 1. `^`
  # 2. `*`, `/`, `%`
  # 3. `+`, `-`
  # 4. `||`, `~`, `~*`, `!~`, `!~*`, and other native/extension binary operators
  # 5. `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=`
  defp reduce_precedence(tokens, flags) do
    {tokens, flags} = reduce_level(tokens, &(&1 == {:op, "^"}), flags)

    {tokens, flags} =
      reduce_level(tokens, &match?({:op, op} when op in ["*", "/", "%"], &1), flags)

    {tokens, flags} = reduce_level(tokens, &match?({:op, op} when op in ["+", "-"], &1), flags)

    {tokens, flags} =
      reduce_level(
        tokens,
        fn
          {:op, op} -> op in ["||", "~", "~*", "!~", "!~*"]
          {:unqualified_op, _} -> true
          {:other_op, _} -> true
          _ -> false
        end,
        flags
      )

    reduce_level(
      tokens,
      &match?({:op, op} when op in ["=", "<>", "!=", "<", "<=", ">", ">="], &1),
      flags
    )
  end

  defp reduce_level(tokens, pred, flags), do: do_reduce_level(tokens, pred, [], flags)

  defp do_reduce_level(
         [{:expr, left_t}, op_tok, {:expr, right_t} | rest],
         pred,
         acc,
         {num?, str?}
       ) do
    if pred.(op_tok) do
      {num?, str?, result_t} =
        case op_tok do
          {kind, op} when kind in [:op, :unqualified_op] ->
            {
              num? or hijackable_numeric_op?(left_t, op, right_t),
              str? or hijackable_char_op?(left_t, op, right_t),
              combine_expr_type(left_t, op, right_t)
            }

          {:other_op, op} ->
            {num?, str?, combine_other_op_type(left_t, op, right_t)}
        end

      do_reduce_level([{:expr, result_t} | rest], pred, acc, {num?, str?})
    else
      do_reduce_level(
        [op_tok, {:expr, right_t} | rest],
        pred,
        [{:expr, left_t} | acc],
        {num?, str?}
      )
    end
  end

  defp do_reduce_level([tok | rest], pred, acc, flags),
    do: do_reduce_level(rest, pred, [tok | acc], flags)

  defp do_reduce_level([], _pred, acc, flags),
    do: {Enum.reverse(acc), flags}

  defp combine_expr_type(left_t, op, right_t) when op in ["+", "-", "*", "/", "%"] do
    cond do
      left_t == :other or right_t == :other -> :other
      left_t == :unknown or right_t == :unknown -> :unknown
      left_t == :numeric or right_t == :numeric -> :numeric
      left_t == :int and right_t == :int -> :int
      true -> :other
    end
  end

  defp combine_expr_type(left_t, "^", right_t) do
    cond do
      left_t == :other or right_t == :other -> :other
      left_t == :unknown or right_t == :unknown -> :unknown
      left_t == :numeric or right_t == :numeric -> :numeric
      true -> :other
    end
  end

  defp combine_expr_type(_left_t, "||", _right_t), do: :text
  defp combine_expr_type(_left_t, _cmp_or_regex_op, _right_t), do: :other

  defp combine_other_op_type(_left_t, op, _right_t) when op in ["->>", "#>>"], do: :text
  defp combine_other_op_type(_left_t, _op, _right_t), do: :other

  defp hijackable_numeric_op?(left_t, op, right_t) do
    MapSet.member?(@numeric_binary_ops, op) and
      ((left_t == :numeric and right_t == :int) or (left_t == :int and right_t == :numeric))
  end

  defp hijackable_char_op?(left_t, op, right_t) do
    if MapSet.member?(@char_binary_ops, op) do
      cond do
        left_t == :varchar and right_t in [:varchar, :text, :bpchar, :unknown_str] ->
          true

        right_t == :varchar and left_t in [:varchar, :text, :bpchar, :unknown_str] ->
          true

        left_t == :bpchar or right_t == :bpchar ->
          hijackable_bpchar_op?(left_t, op, right_t)

        true ->
          false
      end
    else
      false
    end
  end

  # In PostgreSQL pg_catalog, `bpchar` has exact built-in operators for:
  # - `<, <=, =, <>, >, >=` with `(bpchar, bpchar)` (and `unknown` literals resolve to `bpchar`)
  # - `~, ~*, !~, !~*` with `(bpchar, text)` ONLY when the right operand is explicitly `text`
  #   (an untyped `'...'` right operand lets PostgreSQL try same-type `(bpchar, bpchar)` first,
  #   so a shadow `~(bpchar, bpchar)` hijacks `c::bpchar ~ 'a'`).
  # Every other bpchar/text/bpchar combination (including `||`, `bpchar = text`, `bpchar ~ bpchar`,
  # and `bpchar ~ 'a'`) has no exact built-in match and is hijackable under CVE-2018-1058.
  defp hijackable_bpchar_op?(left_t, op, right_t) do
    cond do
      MapSet.member?(@bpchar_cmp_ops, op) ->
        (left_t == :bpchar and right_t == :text) or (left_t == :text and right_t == :bpchar)

      MapSet.member?(@bpchar_regex_ops, op) ->
        (left_t == :bpchar and right_t in [:bpchar, :unknown_str]) or
          (left_t in [:text, :unknown_str] and right_t == :bpchar)

      op == "||" ->
        (left_t == :bpchar and right_t in [:bpchar, :text, :unknown_str]) or
          (right_t == :bpchar and left_t in [:bpchar, :text, :unknown_str])

      true ->
        false
    end
  end
end
