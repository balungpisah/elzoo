# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.Postgres.PrefixIdentityMigration do
  @moduledoc """
  Optional DDL for prefix-attested Store reads. Invoke `up(runtime_role)`
  and `down/0` from a consumer-owned Ecto migration after the base Store
  migration. Keep DDL transactions enabled and use the Store's prefix.
  """
  use Ecto.Migration
  alias Ecto.Adapters.SQL
  alias Elzoo.DurableLog.Postgres

  def up(runtime_role) do
    {schema, records, marker, stream_marker, bump_truncate, bump_delete, bump_update} = objects()
    role = Postgres.identifier(runtime_role)
    installation = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

    execute(&require_transaction!/0)
    execute("LOCK TABLE #{records} IN ACCESS EXCLUSIVE MODE")

    execute("""
    CREATE TABLE #{marker} (
      singleton pg_catalog.bool PRIMARY KEY CHECK (singleton),
      installation pg_catalog.bytea NOT NULL CHECK (
        pg_catalog.octet_length(installation) OPERATOR(pg_catalog.=) 16
        AND installation OPERATOR(pg_catalog.<>) pg_catalog.decode(pg_catalog.repeat('00', 16), 'hex')
      ),
      generation pg_catalog.int8 NOT NULL CHECK (generation OPERATOR(pg_catalog.>=) 0)
    )
    """)

    execute("""
    CREATE TABLE #{stream_marker} (
      stream pg_catalog.text PRIMARY KEY,
      generation pg_catalog.int8 NOT NULL CHECK (generation OPERATOR(pg_catalog.>=) 0)
    )
    """)

    execute("INSERT INTO #{marker} VALUES (true, pg_catalog.decode('#{installation}', 'hex'), 0)")

    truncate_body = """
    DECLARE
      affected bigint;
    BEGIN
      UPDATE #{marker}
      SET generation = generation + 1
      WHERE singleton AND generation >= 0 AND octet_length(installation) = 16
        AND installation <> decode(repeat('00', 16), 'hex');
      GET DIAGNOSTICS affected = ROW_COUNT;
      IF affected <> 1 THEN
        RAISE EXCEPTION 'event-log prefix identity marker is invalid';
      END IF;
      RETURN NULL;
    END;
    """

    delete_body = """
    DECLARE
      marker_ok boolean;
    BEGIN
      SELECT EXISTS (
        SELECT 1 FROM #{marker}
        WHERE singleton AND generation >= 0 AND octet_length(installation) = 16
          AND installation <> decode(repeat('00', 16), 'hex')
      ) INTO marker_ok;
      IF NOT marker_ok THEN
        RAISE EXCEPTION 'event-log prefix identity marker is invalid';
      END IF;
      INSERT INTO #{stream_marker} (stream, generation)
      SELECT DISTINCT stream, 1 FROM old_rows ORDER BY stream
      ON CONFLICT (stream) DO UPDATE
      SET generation = #{stream_marker}.generation + 1;
      RETURN NULL;
    END;
    """

    update_body = """
    DECLARE
      marker_ok boolean;
    BEGIN
      SELECT EXISTS (
        SELECT 1 FROM #{marker}
        WHERE singleton AND generation >= 0 AND octet_length(installation) = 16
          AND installation <> decode(repeat('00', 16), 'hex')
      ) INTO marker_ok;
      IF NOT marker_ok THEN
        RAISE EXCEPTION 'event-log prefix identity marker is invalid';
      END IF;
      INSERT INTO #{stream_marker} (stream, generation)
      SELECT stream, 1 FROM (
        SELECT stream FROM old_rows
        UNION
        SELECT stream FROM new_rows
      ) affected_streams
      ORDER BY stream
      ON CONFLICT (stream) DO UPDATE
      SET generation = #{stream_marker}.generation + 1;
      RETURN NULL;
    END;
    """

    for {fun, body} <- [
          {bump_truncate, truncate_body},
          {bump_delete, delete_body},
          {bump_update, update_body}
        ] do
      tag = dollar_tag(body)

      execute("""
      CREATE FUNCTION #{fun}() RETURNS pg_catalog.trigger LANGUAGE plpgsql
      SECURITY DEFINER SET search_path = pg_catalog, pg_temp
      AS #{tag}#{body}#{tag}
      """)

      execute("REVOKE ALL ON FUNCTION #{fun}() FROM PUBLIC")
    end

    execute("REVOKE ALL ON TABLE #{marker} FROM PUBLIC")
    execute("REVOKE ALL ON TABLE #{stream_marker} FROM PUBLIC")
    execute("GRANT SELECT ON TABLE #{marker} TO #{role}")
    execute("GRANT SELECT ON TABLE #{stream_marker} TO #{role}")

    execute("""
    CREATE TRIGGER elzoo_log_prefix_identity_truncate
    AFTER TRUNCATE ON #{records}
    FOR EACH STATEMENT EXECUTE FUNCTION #{bump_truncate}()
    """)

    execute("""
    CREATE TRIGGER elzoo_log_prefix_identity_delete
    AFTER DELETE ON #{records}
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION #{bump_delete}()
    """)

    execute("""
    CREATE TRIGGER elzoo_log_prefix_identity_update
    AFTER UPDATE ON #{records}
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION #{bump_update}()
    """)

    execute(fn ->
      check_role!(
        role,
        schema,
        records,
        marker,
        stream_marker,
        bump_truncate,
        bump_delete,
        bump_update
      )
    end)
  end

  def down do
    {_schema, records, marker, stream_marker, bump_truncate, bump_delete, bump_update} =
      objects()

    execute(&require_transaction!/0)
    execute("LOCK TABLE #{records} IN ACCESS EXCLUSIVE MODE")
    execute("DROP TRIGGER IF EXISTS elzoo_log_prefix_identity_truncate ON #{records}")
    execute("DROP TRIGGER IF EXISTS elzoo_log_prefix_identity_delete ON #{records}")
    execute("DROP TRIGGER IF EXISTS elzoo_log_prefix_identity_update ON #{records}")
    execute("DROP TRIGGER IF EXISTS elzoo_log_prefix_identity_bump ON #{records}")
    execute("DROP FUNCTION IF EXISTS #{bump_truncate}()")
    execute("DROP FUNCTION IF EXISTS #{bump_delete}()")
    execute("DROP FUNCTION IF EXISTS #{bump_update}()")
    execute("DROP TABLE IF EXISTS #{stream_marker}")
    execute("DROP TABLE IF EXISTS #{marker}")
  end

  # Consumer identifiers can contain dollar quotes. Pick a delimiter absent
  # from the fully qualified function body.
  defp dollar_tag(body) do
    Stream.iterate("elzoo", &(&1 <> "_"))
    |> Stream.map(&"$#{&1}$")
    |> Enum.find(&(not String.contains?(body, &1)))
  end

  defp objects do
    schema = Postgres.identifier(prefix() || "public")

    {schema, schema <> ".elzoo_log_records", schema <> ".elzoo_log_prefix_identity",
     schema <> ".elzoo_log_stream_prefix_identity", schema <> ".elzoo_log_bump_prefix_identity",
     schema <> ".elzoo_log_bump_stream_prefix_identity_delete",
     schema <> ".elzoo_log_bump_stream_prefix_identity_update"}
  end

  defp require_transaction! do
    unless repo().in_transaction?(), do: raise("prefix identity requires a DDL transaction")
  end

  defp check_role!(
         role,
         schema,
         records,
         marker,
         stream_marker,
         bump_truncate,
         bump_delete,
         bump_update
       ) do
    result =
      SQL.query!(
        repo(),
        """
        WITH runtime AS (SELECT pg_catalog.to_regrole($1)::pg_catalog.oid AS oid),
             protected_owners AS (
               SELECT nspowner AS oid FROM pg_catalog.pg_namespace
               WHERE oid OPERATOR(pg_catalog.=) pg_catalog.to_regnamespace($2)
               UNION
               SELECT relowner FROM pg_catalog.pg_class
               WHERE oid OPERATOR(pg_catalog.=) pg_catalog.to_regclass($3)
                  OR oid OPERATOR(pg_catalog.=) pg_catalog.to_regclass($4)
                  OR oid OPERATOR(pg_catalog.=) pg_catalog.to_regclass($5)
               UNION
               SELECT proowner FROM pg_catalog.pg_proc
               WHERE oid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($6)
                  OR oid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($7)
                  OR oid OPERATOR(pg_catalog.=) pg_catalog.to_regprocedure($8)
             )
        SELECT (SELECT oid IS NOT NULL FROM runtime) AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_roles r, runtime
          WHERE (r.oid OPERATOR(pg_catalog.=) runtime.oid OR pg_catalog.pg_has_role(runtime.oid, r.oid, 'MEMBER'))
            AND (r.rolsuper OR r.rolcreaterole
              OR EXISTS (SELECT 1 FROM protected_owners po WHERE po.oid OPERATOR(pg_catalog.=) r.oid)
              OR pg_catalog.has_schema_privilege(r.oid, pg_catalog.to_regnamespace($2), 'CREATE')
              OR pg_catalog.has_table_privilege(r.oid, pg_catalog.to_regclass($3), 'TRIGGER,TRUNCATE')
              OR pg_catalog.has_table_privilege(r.oid, pg_catalog.to_regclass($4), 'INSERT,UPDATE,DELETE,TRIGGER,TRUNCATE')
              OR pg_catalog.has_any_column_privilege(r.oid, pg_catalog.to_regclass($4), 'INSERT,UPDATE')
              OR pg_catalog.has_table_privilege(r.oid, pg_catalog.to_regclass($5), 'INSERT,UPDATE,DELETE,TRIGGER,TRUNCATE')
              OR pg_catalog.has_any_column_privilege(r.oid, pg_catalog.to_regclass($5), 'INSERT,UPDATE')
              OR pg_catalog.has_function_privilege(r.oid, pg_catalog.to_regprocedure($6), 'EXECUTE')
              OR pg_catalog.has_function_privilege(r.oid, pg_catalog.to_regprocedure($7), 'EXECUTE')
              OR pg_catalog.has_function_privilege(r.oid, pg_catalog.to_regprocedure($8), 'EXECUTE')
              OR pg_catalog.has_parameter_privilege(r.oid, 'session_replication_role', 'SET'))
        )
        """,
        [
          role,
          schema,
          records,
          marker,
          stream_marker,
          bump_truncate <> "()",
          bump_delete <> "()",
          bump_update <> "()"
        ]
      )

    unless result.rows == [[true]],
      do: raise("runtime role has privileges that can bypass prefix identity")
  end
end
