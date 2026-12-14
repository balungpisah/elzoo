# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.TenantIsolation do
  @moduledoc """
  A database-enforced tenant floor over a consumer-owned Ecto Repo (PostgreSQL 19).

  `transact/3` runs a function in a transaction whose two transaction-local settings,
  `elzoo.tenant_id` and `elzoo.space_ids`, carry the caller's tenant and exact space list; the
  restrictive `elzoo_tenant_floor` policy that `Elzoo.TenantIsolation.Migration.protect/2`
  creates reads them. `verify/3` is the startup check: it reads the catalog facts of one
  protected table and `decide/1` turns them into `:ok` or one reason.

  Errors are fixed values and never echo a tenant or space ID. The Piece emits no telemetry and
  no log; its own queries run with `log: false` (the Repo's query telemetry still receives
  them, see the README).
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.TenantIsolation.Migration

  @max_spaces 1024
  @set "SELECT pg_catalog.set_config('elzoo.tenant_id', $1::pg_catalog.text, true), pg_catalog.set_config('elzoo.space_ids', $2::pg_catalog.text[]::pg_catalog.text, true)"
  @clear "SELECT pg_catalog.set_config('elzoo.tenant_id', '', true), pg_catalog.set_config('elzoo.space_ids', '', true)"

  @doc """
  Run `fun` (arity 0) in `repo.transact/2` under `scope`, `%{tenant: t}` or
  `%{tenant: t, spaces: list}`. Returns `{:error, {:tenant_isolation, :scope}}` for a bad scope
  or function. With `[]` (the default), use the Repo's transaction timeout. Otherwise pass
  exactly `[timeout: ms]`, with `ms` in 1..600_000, or get `{:error, {:tenant_isolation, :timeout}}`.
  Refuses an open transaction (`:in_transaction`), then an existing checkout (`:in_checkout`,
  explicit timeout only), both tagged `:tenant_isolation`. A deadline failure during begin,
  scope setup or clearing, or commit returns `{:error, :unavailable}` without attesting whether
  a commit happened. Callback errors, exceptions and explicit rollbacks are not translated.
  """
  def transact(repo, scope, fun, opts \\ []) do
    case scope(scope) do
      {:ok, tenant, spaces} when is_function(fun, 0) ->
        cond do
          opts != [] and not match?([{:timeout, ms}] when ms in 1..600_000, opts) ->
            {:error, {:tenant_isolation, :timeout}}

          repo.in_transaction?() ->
            {:error, {:tenant_isolation, :in_transaction}}

          opts != [] and repo.checked_out?() ->
            {:error, {:tenant_isolation, :in_checkout}}

          true ->
            transaction(repo, opts, fn phase ->
              SQL.query!(repo_target(repo), @set, [tenant, spaces], log: false)
              phase.(:callback)

              case fun.() do
                {:ok, _} = ok ->
                  phase.(:clear)
                  clear!(repo)
                  phase.(:commit)
                  ok

                other ->
                  other
              end
            end)
        end

      _ ->
        {:error, {:tenant_isolation, :scope}}
    end
  end

  defp transaction(repo, [], run), do: repo.transact(fn -> run.(fn _ -> :ok end) end)

  defp transaction(repo, [timeout: ms], run) do
    deadline = System.monotonic_time(:millisecond) + ms
    # Repo.transact unwinds before it reports failure. Remember who was running: the same
    # error (even :rollback) from the callback must pass through untouched.
    ref = make_ref()

    mark_phase = fn phase ->
      Process.put(ref, phase)
      # The holder can still be usable if the pool hasn't processed its deadline message.
      if phase == :commit and System.monotonic_time(:millisecond) >= deadline,
        do: repo.rollback(:unavailable)
    end

    try do
      case repo.transact(fn -> run.(mark_phase) end, timeout: ms, deadline: deadline) do
        {:error, :rollback} = error ->
          if Process.get(ref) == :commit and System.monotonic_time(:millisecond) >= deadline,
            do: {:error, :unavailable},
            else: error

        result ->
          result
      end
    rescue
      e in [DBConnection.ConnectionError, Postgrex.Error] ->
        if Process.get(ref) != :callback and System.monotonic_time(:millisecond) >= deadline and
             deadline_disconnect?(e),
           do: {:error, :unavailable},
           else: reraise(e, __STACKTRACE__)
    after
      Process.delete(ref)
    end
  end

  # Postgrex cancels an active statement before disconnecting. When idle, DBConnection
  # 2.10.2 reports a lost holder, without a distinct timeout reason.
  defp deadline_disconnect?(%Postgrex.Error{postgres: %{code: :query_canceled}}), do: true

  defp deadline_disconnect?(%DBConnection.ConnectionError{message: message})
       when is_binary(message) do
    message in [
      "connection is closed because of an error, disconnect or timeout",
      "connection not available because deadline reached while in queue"
    ] or
      String.ends_with?(
        message,
        "possibly due to a timeout or because the pool has been terminated)"
      )
  end

  defp deadline_disconnect?(_), do: false

  # After a nested repo.transact inside fun failed, DBConnection 2.10.2 has marked the transaction
  # aborted and refuses every statement with this error; transact/2 would return
  # {:error, :rollback} for that transaction, so the call returns the same.
  defp clear!(repo) do
    SQL.query!(repo_target(repo), @clear, [], log: false)
  rescue
    e in DBConnection.ConnectionError ->
      if e.message == "transaction rolling back",
        do: repo.rollback(:rollback),
        else: reraise(e, __STACKTRACE__)
  end

  @doc """
  Check one protected table (and any child partitions or inheriting tables) plus the reader
  functions `prefix.elzoo_tenant_id()` and `prefix.elzoo_space_ids()` in a pure read-only
  catalog inspection (no temporary tables or DDL, safe on read-only standbys and inside
  `SET TRANSACTION READ ONLY`): returns `:ok` or `{:error, reason}`, `reason` in
  `:unavailable`, `:bypass_role`, `:not_enabled`, `:not_forced`, `:floor_missing` or
  `:floor_changed`, in that order. Takes the same table and options as `Migration.protect/2`
  and raises the same `ArgumentError` for a bad identifier.
  """
  def verify(repo, table, opts) do
    policy = Migration.policy!(table, opts)

    case read_facts(repo, policy) do
      {:ok, facts} -> decide(facts)
      :unavailable -> {:error, :unavailable}
    end
  end

  @doc """
  The pure decision of `verify/3` over read facts:

      %{superuser: boolean, bypassrls: boolean,
        table: nil | %{enabled: boolean, forced: boolean},
        floor: nil | %{permissive: boolean, command: String.t(), public: boolean,
                       using: String.t() | nil, check: String.t() | nil},
        expected: nil | %{using: String.t(), check: String.t()},
        readers_ok: boolean (optional, default true),
        partitions: [%{table: ..., floor: ..., expected: ...}] (optional, default [])}

  `table` is `nil` when no such table exists, `floor` when no policy is named
  `elzoo_tenant_floor`, and `expected` when the floor cannot be derived (a protected column or
  the readers' schema is missing). Every child partition or inheriting table must also pass the
  same RLS and floor checks, and both SQL setting readers must match the installed definitions.
  """
  def decide(%{superuser: s, bypassrls: b}) when s or b, do: {:error, :bypass_role}

  def decide(facts) do
    with :ok <- relation_decision(facts),
         :ok <- partitions_decision(Map.get(facts, :partitions, [])),
         true <- Map.get(facts, :readers_ok, true) || {:error, :floor_changed} do
      :ok
    end
  end

  defp relation_decision(%{table: %{enabled: true, forced: true}} = facts),
    do: floor_decision(facts)

  defp relation_decision(%{table: %{enabled: true}}), do: {:error, :not_forced}
  defp relation_decision(%{table: _}), do: {:error, :not_enabled}

  defp partitions_decision([]), do: :ok

  defp partitions_decision([child | rest]) do
    with :ok <- relation_decision(child), do: partitions_decision(rest)
  end

  defp floor_decision(%{floor: %{permissive: false, command: "*", public: true} = floor} = facts) do
    if facts.expected == %{using: floor.using, check: floor.check},
      do: :ok,
      else: {:error, :floor_changed}
  end

  defp floor_decision(_), do: {:error, :floor_missing}

  # Read-only catalog verification inside a rolled-back transaction (or savepoint when already in
  # a caller's transaction). Resolves only `pg_catalog.to_regclass($1)::pg_catalog.oid` under the
  # caller's search_path (no operators or unqualified types) so unqualified table names work, then
  # immediately pins `SET LOCAL search_path = pg_catalog, pg_temp` and
  # `SET LOCAL quote_all_identifiers = 'off'` so `pg_catalog` stays ahead of both user schemas and
  # any pre-existing `pg_temp` schema and `pg_get_expr` deparses deterministically without creating
  # any temporary table (safe on read-only standbys and `SET TRANSACTION READ ONLY`).
  defp read_facts(repo, policy) do
    run = fn ->
      with {:ok, %{rows: [[table_oid]]}} <-
             query(
               repo,
               "SELECT pg_catalog.to_regclass($1)::pg_catalog.oid",
               [policy.table]
             ),
           {:ok, _} <- query(repo, "SET LOCAL search_path = pg_catalog, pg_temp"),
           {:ok, _} <- query(repo, "SET LOCAL quote_all_identifiers = 'off'"),
           {:ok, %{rows: [[superuser, bypassrls]]}} <-
             query(
               repo,
               "SELECT rolsuper, rolbypassrls FROM pg_catalog.pg_roles WHERE rolname OPERATOR(pg_catalog.=) current_user"
             ),
           {:ok, %{rows: table_rows}} <-
             (if is_nil(table_oid) do
                {:ok, %{rows: []}}
              else
                query(
                  repo,
                  "SELECT c.oid, c.relkind::pg_catalog.text FROM pg_catalog.pg_class c WHERE c.oid OPERATOR(pg_catalog.=) $1",
                  [table_oid]
                )
              end),
           {:ok, readers_ok, prefix_ident} <- reader_facts(repo, policy.prefix),
           {:ok, primary, partitions} <- tree_facts(repo, policy, prefix_ident, table_rows) do
        {:ok,
         %{
           superuser: superuser,
           bypassrls: bypassrls,
           table: primary.table,
           floor: primary.floor,
           expected: primary.expected,
           partitions: partitions,
           readers_ok: readers_ok
         }}
      end
    end

    case run_read_only(repo, run) do
      {:ok, facts} -> {:ok, facts}
      :unavailable -> :unavailable
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      :unavailable

    e in [RuntimeError, ArgumentError] ->
      if repo_unavailable_error?(e, __STACKTRACE__),
        do: :unavailable,
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> :unavailable
  end

  defp repo_unavailable_error?(
         %RuntimeError{message: "could not lookup Ecto repo " <> _},
         [{Ecto.Repo.Registry, :lookup, 1, _} | _]
       ),
       do: true

  defp repo_unavailable_error?(%ArgumentError{}, [{Ecto.Repo.Registry, :lookup, _, _} | _]),
    do: true

  defp repo_unavailable_error?(
         %ArgumentError{},
         [{:ets, :lookup_element, [Ecto.Repo.Registry | _], _} | _]
       ),
       do: true

  defp repo_unavailable_error?(_, _), do: false

  defp run_read_only(repo, fun) do
    if repo.in_transaction?() do
      with {:ok, _} <- query(repo, "SAVEPOINT elzoo_tenant_verify") do
        result =
          try do
            fun.()
          rescue
            _ -> :unavailable
          catch
            _, _ -> :unavailable
          end

        case query(repo, "ROLLBACK TO SAVEPOINT elzoo_tenant_verify") do
          {:ok, _} ->
            _ = query(repo, "RELEASE SAVEPOINT elzoo_tenant_verify")

            case result do
              {:ok, facts} -> {:ok, facts}
              _ -> :unavailable
            end

          _ ->
            :unavailable
        end
      else
        _ -> :unavailable
      end
    else
      case repo.transaction(fn ->
             case fun.() do
               {:ok, facts} -> repo.rollback({__MODULE__, {:ok, facts}})
               _ -> repo.rollback({__MODULE__, :unavailable})
             end
           end) do
        {:error, {__MODULE__, {:ok, facts}}} -> {:ok, facts}
        _ -> :unavailable
      end
    end
  end

  # Verify both SQL setting readers (`elzoo_tenant_id()` and `elzoo_space_ids()`) in `prefix`:
  # language, function kind (`'f'`, non-set-returning), return type, STABLE volatility,
  # SECURITY INVOKER, exact body, empty proconfig, shared owner, schema USAGE, and function
  # EXECUTE privilege. Missing schema USAGE reports `:unavailable` (matching the README).
  defp reader_facts(repo, prefix) do
    with {:ok, %{rows: ns_rows}} <-
           query(
             repo,
             """
             SELECT has_schema_privilege(current_user, n.oid, 'USAGE'),
                    pg_catalog.quote_ident(n.nspname)
             FROM pg_catalog.pg_namespace n
             WHERE n.nspname = $1
             """,
             [prefix]
           ) do
      case ns_rows do
        [[false, _]] ->
          :unavailable

        [[true, prefix_ident]] ->
          with {:ok, %{rows: rows}} <-
                 query(
                   repo,
                   """
                   SELECT p.proname,
                          l.lanname::text,
                          p.prokind::text,
                          p.proretset,
                          p.prorettype::regtype::text,
                          p.provolatile::text,
                          p.prosecdef,
                          p.prosrc,
                          coalesce(p.proconfig, '{}'),
                          p.proowner,
                          has_function_privilege(current_user, p.oid, 'EXECUTE')
                   FROM pg_catalog.pg_proc p
                   JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                   JOIN pg_catalog.pg_language l ON l.oid = p.prolang
                   WHERE n.nspname = $1
                     AND p.proname IN ('elzoo_tenant_id', 'elzoo_space_ids')
                     AND cardinality(p.proargtypes::oid[]) = 0
                   """,
                   [prefix]
                 ) do
            by_name = Map.new(rows, fn [name | rest] -> {name, rest} end)
            tid_body = Migration.tenant_id_body()
            sid_body = Migration.space_ids_body()

            case {by_name["elzoo_tenant_id"], by_name["elzoo_space_ids"]} do
              {["sql", "f", false, "text", "s", false, ^tid_body, [], owner, true],
               ["sql", "f", false, "text[]", "s", false, ^sid_body, [], owner, true]} ->
                {:ok, true, prefix_ident}

              _ ->
                {:ok, false, nil}
            end
          end

        _ ->
          {:ok, false, nil}
      end
    end
  end

  defp tree_facts(_repo, _policy, _prefix_ident, []),
    do: {:ok, %{table: nil, floor: nil, expected: nil}, []}

  defp tree_facts(repo, policy, prefix_ident, [[root_oid, root_kind]])
       when root_kind in ["r", "p"] do
    with {:ok, %{rows: tree_rows}} <-
           query(
             repo,
             """
             WITH RECURSIVE tree AS (
               SELECT c.oid, c.relkind::text AS relkind, c.relrowsecurity, c.relforcerowsecurity, 0 AS depth
               FROM pg_catalog.pg_class c
               WHERE c.oid = $1
               UNION
               SELECT child.oid, child.relkind::text AS relkind, child.relrowsecurity, child.relforcerowsecurity, t.depth + 1
               FROM tree t
               JOIN pg_catalog.pg_inherits i ON i.inhparent = t.oid
               JOIN pg_catalog.pg_class child ON child.oid = i.inhrelid
             ),
             dedup AS (
               SELECT oid, relkind, relrowsecurity, relforcerowsecurity, min(depth) AS depth
               FROM tree
               GROUP BY oid, relkind, relrowsecurity, relforcerowsecurity
             )
             SELECT t.oid, t.relkind, t.relrowsecurity, t.relforcerowsecurity, t.depth,
                    p.polpermissive, p.polcmd::text, p.polroles = '{0}'::oid[],
                    pg_catalog.pg_get_expr(p.polqual, p.polrelid),
                    pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid)
             FROM dedup t
             LEFT JOIN pg_catalog.pg_policy p ON p.polrelid = t.oid AND p.polname = 'elzoo_tenant_floor'
             ORDER BY t.depth, t.oid
             """,
             [root_oid]
           ) do
      case tree_rows do
        [] ->
          {:ok, %{table: nil, floor: nil, expected: nil}, []}

        _ ->
          oids = Enum.map(tree_rows, &hd/1)

          with {:ok, %{rows: col_rows}} <-
                 query(
                   repo,
                   """
                   WITH RECURSIVE base_types AS (
                     SELECT t.oid AS orig_oid, t.oid AS cur_oid, t.typtype, t.typbasetype
                     FROM pg_catalog.pg_type t
                     WHERE t.oid IN (
                       SELECT a.atttypid
                       FROM pg_catalog.pg_attribute a
                       WHERE a.attrelid = ANY($1::oid[]) AND a.attname = ANY($2::text[])
                         AND a.attnum > 0 AND NOT a.attisdropped
                     )
                     UNION ALL
                     SELECT bt.orig_oid, t.oid, t.typtype, t.typbasetype
                     FROM base_types bt
                     JOIN pg_catalog.pg_type t ON t.oid = bt.typbasetype
                     WHERE bt.typtype = 'd' AND bt.typbasetype <> 0
                   )
                   SELECT a.attrelid, a.attname, pg_catalog.quote_ident(a.attname),
                          bt.cur_oid::regtype::text,
                          (a.atttypid <> bt.cur_oid) AS is_domain
                   FROM pg_catalog.pg_attribute a
                   JOIN base_types bt ON bt.orig_oid = a.atttypid AND bt.typtype <> 'd'
                   WHERE a.attrelid = ANY($1::oid[]) AND a.attname = ANY($2::text[])
                     AND a.attnum > 0 AND NOT a.attisdropped
                   """,
                   [oids, policy.columns]
                 ) do
            cols_by_oid =
              Enum.reduce(col_rows, %{}, fn [oid, attname, quoted, base_typ, is_domain], acc ->
                info = {quoted, base_typ, is_domain}
                Map.update(acc, oid, %{attname => info}, &Map.put(&1, attname, info))
              end)

            [primary | partitions] =
              Enum.map(tree_rows, fn [
                                       oid,
                                       kind,
                                       enabled,
                                       forced,
                                       _depth,
                                       perm,
                                       cmd,
                                       pub,
                                       using,
                                       check
                                     ] ->
                table =
                  if kind in ["r", "p"],
                    do: %{enabled: enabled, forced: forced},
                    else: nil

                floor =
                  if is_nil(perm) do
                    nil
                  else
                    %{permissive: perm, command: cmd, public: pub, using: using, check: check}
                  end

                expected =
                  expected_floor(prefix_ident, policy, Map.get(cols_by_oid, oid, %{}))

                %{table: table, floor: floor, expected: expected}
              end)

            {:ok, primary, partitions}
          end
      end
    end
  end

  defp tree_facts(_repo, _policy, _prefix_ident, _other),
    do: {:ok, %{table: nil, floor: nil, expected: nil}, []}

  # Canonical PostgreSQL 19 `pg_get_expr` representation under `search_path = pg_catalog, pg_temp`
  # and `quote_all_identifiers = 'off'`, eliminating `CREATE TEMPORARY TABLE` so verification runs on
  # read-only standbys. Supports `text`, `character varying`, `character` (`bpchar`), and
  # arbitrary-depth domains over those base types.
  defp expected_floor(nil, _policy, _cols), do: nil

  defp expected_floor(prefix_ident, policy, cols) do
    with {:ok, tenant_expr} <- column_expr(Map.get(cols, policy.tenant_column)) do
      t_clause = "(#{tenant_expr} = ( SELECT #{prefix_ident}.elzoo_tenant_id() AS elzoo_tenant_id))"

      expr =
        case policy.space_column do
          nil ->
            t_clause

          space_col ->
            case column_expr(Map.get(cols, space_col)) do
              {:ok, space_expr} ->
                "(#{t_clause} AND (#{space_expr} = ANY (( SELECT #{prefix_ident}.elzoo_space_ids() AS elzoo_space_ids)::text[])))"

              :error ->
                nil
            end
        end

      if expr, do: %{using: expr, check: expr}, else: nil
    else
      :error -> nil
    end
  end

  defp column_expr({quoted, "text", false}), do: {:ok, quoted}

  defp column_expr({quoted, base, _}) when base in ["text", "character varying", "character"],
    do: {:ok, "(#{quoted})::text"}

  defp column_expr(_), do: :error

  defp query(repo, sql, params \\ []), do: SQL.query(repo_target(repo), sql, params, log: false)

  defp repo_target(repo) do
    if is_atom(repo) and Code.ensure_loaded?(repo) and
         function_exported?(repo, :get_dynamic_repo, 0),
       do: repo.get_dynamic_repo(),
       else: repo
  end

  defp scope(%{tenant: tenant} = scope) when map_size(scope) == 1,
    do: if(text?(tenant), do: {:ok, tenant, []}, else: :error)

  defp scope(%{tenant: tenant, spaces: spaces} = scope) when map_size(scope) == 2 do
    if text?(tenant) and within?(spaces, @max_spaces) and Enum.all?(spaces, &text?/1),
      do: {:ok, tenant, spaces},
      else: :error
  end

  defp scope(_), do: :error

  # A proper list of at most n elements, without walking past n.
  defp within?([], _), do: true
  defp within?([_ | rest], n) when n > 0, do: within?(rest, n - 1)
  defp within?(_, _), do: false

  defp text?(t),
    do: is_binary(t) and byte_size(t) in 1..128 and String.valid?(t) and printable?(t)

  # No C0 or C1 control character (U+0000-U+001F, U+007F-U+009F).
  defp printable?(<<>>), do: true

  defp printable?(<<c::utf8, rest::binary>>) when c > 0x1F and (c < 0x7F or c > 0x9F),
    do: printable?(rest)

  defp printable?(_), do: false
end
