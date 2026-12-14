# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.SqlSearchPathGuard do
  @moduledoc """
  Static guard for CVE-2018-1058 (`search_path = pg_catalog, <untrusted>`) SQL function and
  operator qualification across all Piece library files (`pieces/*/*/lib/`).

  PostgreSQL resolves an exact argument-type match in a later `search_path` schema ahead of
  an implicit-cast or polymorphic candidate in `pg_catalog`. This guard parses every Piece
  Elixir file via `Code.string_to_quoted!/2`, extracts SQL string literals and locally bound
  string fragments inside SQL-emitting functions (excluding docs), and flags:

  - unqualified single-argument `unnest(...)` (multi-arg `UNNEST(a, b, ...)` SQL grammar is allowed),
  - unqualified calls to listed polymorphic/implicit-cast functions,
  - bare `<=>` extension operators outside `OPERATOR(... <=>)`, and
  - bare `EXTRACT(EPOCH FROM ...) * <int>` expressions.

  Limits: this is a static AST check over the listed function names and operator patterns; it
  does not perform SQL type inference (for example, arbitrary runtime `numeric <op> integer`
  comparisons are not statically typed here).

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

  @hijackable_functions MapSet.new(~w(
    convert_from
    cardinality
    lower
    upper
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

  @doc "Returns a list of violations across all `pieces/*/*/lib/**/*.ex` files under `root`."
  @spec scan_root(String.t()) :: [violation()]
  def scan_root(root \\ File.cwd!()) do
    Path.wildcard(Path.join(root, "pieces/*/*/lib/**/*.ex"))
    |> Enum.sort()
    |> Enum.flat_map(fn abs_path ->
      rel = Path.relative_to(abs_path, root)
      source = File.read!(abs_path)

      cond do
        MapSet.member?(@ddl_pinned_files, rel) ->
          []

        Map.has_key?(@runtime_pinned_functions, rel) ->
          pin_violations =
            if String.contains?(source, "SET LOCAL search_path = pg_catalog, pg_temp") do
              []
            else
              [
                %{
                  file: rel,
                  line: 1,
                  rule: :missing_search_path_pin,
                  detail:
                    "declared runtime-pinned file no longer pins SET LOCAL search_path = pg_catalog, pg_temp"
                }
              ]
            end

          exempt_funs = Map.fetch!(@runtime_pinned_functions, rel)
          pin_violations ++ scan_source(source, rel, exempt_functions: exempt_funs)

        true ->
          scan_source(source, rel)
      end
    end)
  end

  @doc "Scans Elixir source text and returns any CVE-2018-1058 SQL qualification violations."
  @spec scan_source(String.t(), String.t(), keyword()) :: [violation()]
  def scan_source(source, label \\ "<source>", opts \\ []) when is_binary(source) do
    exempt_funs = Keyword.get(opts, :exempt_functions, MapSet.new())
    ast = Code.string_to_quoted!(source, file: label, columns: true)

    ast
    |> extract_sql_literals(exempt_funs)
    |> Enum.flat_map(fn {line, sql} -> check_sql(label, line, sql) end)
  end

  # Walk the Elixir AST, skipping @doc / @moduledoc / @typedoc attributes and declared
  # runtime-pinned helper functions. Inside any def/defp that contains at least one SQL
  # statement literal, collect ALL non-doc string literals (including locally bound SQL
  # expression fragments interpolated into a statement, such as `select_expr` in
  # `SearchData.insert_batch!/4`). Outside def/defp (e.g. module attributes), collect
  # strings matching @sql_statement_re.
  defp extract_sql_literals(ast, exempt_funs) do
    ast
    |> walk_top(1, exempt_funs, [])
    |> Enum.reverse()
  end

  defp walk_top({:@, _meta, [{attr, _, _}]}, _line, _exempt, acc)
       when attr in [:doc, :moduledoc, :typedoc],
       do: acc

  defp walk_top({def_kind, meta, [head, body]}, line, exempt, acc)
       when def_kind in [:def, :defp] do
    here = Keyword.get(meta, :line, line)
    fun_id = def_head_id(head)

    if MapSet.member?(exempt, fun_id) do
      acc
    else
      all_strings = [head, body] |> collect_strings(here, []) |> Enum.reverse()

      if Enum.any?(all_strings, fn {_l, s} -> sql_literal?(s) end) do
        Enum.reduce(all_strings, acc, fn item, inner -> [item | inner] end)
      else
        acc
      end
    end
  end

  defp walk_top({def_kind, meta, [head]}, line, exempt, acc)
       when def_kind in [:def, :defp] do
    here = Keyword.get(meta, :line, line)
    fun_id = def_head_id(head)

    if MapSet.member?(exempt, fun_id) do
      acc
    else
      all_strings = head |> collect_strings(here, []) |> Enum.reverse()

      if Enum.any?(all_strings, fn {_l, s} -> sql_literal?(s) end) do
        Enum.reduce(all_strings, acc, fn item, inner -> [item | inner] end)
      else
        acc
      end
    end
  end

  defp walk_top({:<>, meta, [left, right]} = node, line, exempt, acc) do
    here = Keyword.get(meta, :line, line)
    flat = flatten_concat(node)

    if sql_literal?(flat) do
      collect_concat_exprs(node, here, [{here, flat} | acc])
    else
      acc = walk_top(left, here, exempt, acc)
      walk_top(right, here, exempt, acc)
    end
  end

  defp walk_top({:<<>>, meta, parts}, line, exempt, acc) when is_list(parts) do
    here = Keyword.get(meta, :line, line)

    case flatten_interpolated(parts) do
      {:ok, text} ->
        if sql_literal?(text) do
          Enum.reduce(parts, [{here, text} | acc], fn
            s, inner when is_binary(s) -> inner
            part, inner -> collect_strings(part, here, inner)
          end)
        else
          Enum.reduce(parts, acc, fn
            s, inner when is_binary(s) -> inner
            part, inner -> walk_top(part, here, exempt, inner)
          end)
        end

      :skip ->
        Enum.reduce(parts, acc, fn part, inner -> walk_top(part, here, exempt, inner) end)
    end
  end

  defp walk_top(str, line, _exempt, acc) when is_binary(str) do
    if sql_literal?(str), do: [{line, str} | acc], else: acc
  end

  defp walk_top({form, meta, args}, line, exempt, acc) when is_list(meta) do
    here = Keyword.get(meta, :line, line)
    acc = walk_top(form, here, exempt, acc)
    walk_top(args, here, exempt, acc)
  end

  defp walk_top({left, right}, line, exempt, acc) do
    acc = walk_top(left, line, exempt, acc)
    walk_top(right, line, exempt, acc)
  end

  defp walk_top(list, line, exempt, acc) when is_list(list) do
    Enum.reduce(list, acc, fn item, inner -> walk_top(item, line, exempt, inner) end)
  end

  defp walk_top(_other, _line, _exempt, acc), do: acc

  defp def_head_id({:when, _, [inner | _]}), do: def_head_id(inner)
  defp def_head_id({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp def_head_id({name, _, nil}) when is_atom(name), do: {name, 0}
  defp def_head_id(_), do: nil

  defp collect_strings({:@, _meta, [{attr, _, _}]}, _line, acc)
       when attr in [:doc, :moduledoc, :typedoc],
       do: acc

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

    extract_violations =
      if bare_extract_multiply?(sql) do
        [
          %{
            file: file,
            line: line,
            rule: :unqualified_extract_multiply,
            detail:
              "bare `EXTRACT(EPOCH FROM ...) * <int>` — use OPERATOR(pg_catalog.*) with ::pg_catalog.numeric"
          }
        ]
      else
        []
      end

    func_violations ++ op_violations ++ extract_violations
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

  # Linear-time balanced-paren scan for `EXTRACT(EPOCH FROM ...) * <int>` (no regex backtracking).
  defp bare_extract_multiply?(sql) do
    Regex.scan(@extract_start_re, sql, return: :index)
    |> Enum.any?(fn [{start, len}] ->
      tail = binary_part(sql, start + len, byte_size(sql) - start - len)

      case after_closing_paren(tail, 0) do
        {:ok, rest} -> Regex.match?(~r/\A\s*\*\s*\d+/, rest)
        :error -> false
      end
    end)
  end

  defp after_closing_paren(<<?), rest::binary>>, 0), do: {:ok, rest}
  defp after_closing_paren(<<?(, rest::binary>>, depth), do: after_closing_paren(rest, depth + 1)

  defp after_closing_paren(<<?), rest::binary>>, depth) when depth > 0,
    do: after_closing_paren(rest, depth - 1)

  defp after_closing_paren(<<_, rest::binary>>, depth), do: after_closing_paren(rest, depth)
  defp after_closing_paren(<<>>, _depth), do: :error
end
