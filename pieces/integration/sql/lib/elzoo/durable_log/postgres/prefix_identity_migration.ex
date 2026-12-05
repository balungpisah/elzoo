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
    {schema, records, marker, bump} = objects()
    role = Postgres.identifier(runtime_role)
    installation = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

    execute(&require_transaction!/0)
    execute("LOCK TABLE #{records} IN ACCESS EXCLUSIVE MODE")

    execute("""
    CREATE TABLE #{marker} (
      singleton boolean PRIMARY KEY CHECK (singleton),
      installation bytea NOT NULL CHECK (
        octet_length(installation) = 16 AND installation <> decode(repeat('00', 16), 'hex')
      ),
      generation bigint NOT NULL CHECK (generation >= 0)
    )
    """)

    execute("INSERT INTO #{marker} VALUES (true, decode('#{installation}', 'hex'), 0)")

    body = """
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

    # Consumer identifiers can contain dollar quotes. Pick a delimiter absent
    # from the fully qualified function body.
    tag =
      Stream.iterate("elzoo", &(&1 <> "_"))
      |> Stream.map(&"$#{&1}$")
      |> Enum.find(&(not String.contains?(body, &1)))

    execute("""
    CREATE FUNCTION #{bump}() RETURNS trigger LANGUAGE plpgsql
    SECURITY DEFINER SET search_path = pg_catalog, pg_temp
    AS #{tag}#{body}#{tag}
    """)

    execute("REVOKE ALL ON FUNCTION #{bump}() FROM PUBLIC")
    execute("REVOKE ALL ON TABLE #{marker} FROM PUBLIC")
    execute("GRANT SELECT ON TABLE #{marker} TO #{role}")

    execute("""
    CREATE TRIGGER elzoo_log_prefix_identity_bump
    AFTER UPDATE OR DELETE OR TRUNCATE ON #{records}
    FOR EACH STATEMENT EXECUTE FUNCTION #{bump}()
    """)

    execute(fn -> check_role!(role, schema, records, marker, bump) end)
  end

  def down do
    {_schema, records, marker, bump} = objects()
    execute(&require_transaction!/0)
    execute("LOCK TABLE #{records} IN ACCESS EXCLUSIVE MODE")
    execute("DROP TRIGGER elzoo_log_prefix_identity_bump ON #{records}")
    execute("DROP FUNCTION #{bump}()")
    execute("DROP TABLE #{marker}")
  end

  defp objects do
    schema = Postgres.identifier(prefix() || "public")

    {schema, schema <> ".elzoo_log_records", schema <> ".elzoo_log_prefix_identity",
     schema <> ".elzoo_log_bump_prefix_identity"}
  end

  defp require_transaction! do
    unless repo().in_transaction?(), do: raise("prefix identity requires a DDL transaction")
  end

  defp check_role!(role, schema, records, marker, bump) do
    result =
      SQL.query!(
        repo(),
        """
        WITH runtime AS (SELECT to_regrole($1)::oid AS oid),
             protected_owners AS (
               SELECT nspowner AS oid FROM pg_namespace WHERE oid = to_regnamespace($2)
               UNION SELECT relowner FROM pg_class WHERE oid IN (to_regclass($3), to_regclass($4))
               UNION SELECT proowner FROM pg_proc WHERE oid = to_regprocedure($5)
             )
        SELECT NOT EXISTS (
          SELECT 1 FROM pg_roles r, runtime
          WHERE (r.oid = runtime.oid OR pg_has_role(runtime.oid, r.oid, 'MEMBER'))
            AND (r.rolsuper OR r.rolcreaterole
              OR r.oid IN (SELECT oid FROM protected_owners)
              OR has_schema_privilege(r.oid, to_regnamespace($2), 'CREATE')
              OR has_table_privilege(r.oid, to_regclass($3), 'TRIGGER,TRUNCATE')
              OR has_table_privilege(r.oid, to_regclass($4), 'INSERT,UPDATE,DELETE,TRIGGER,TRUNCATE')
              OR has_any_column_privilege(r.oid, to_regclass($4), 'INSERT,UPDATE')
              OR has_function_privilege(r.oid, to_regprocedure($5), 'EXECUTE')
              OR has_parameter_privilege(r.oid, 'session_replication_role', 'SET'))
        )
        """,
        [role, schema, records, marker, bump <> "()"]
      )

    unless result.rows == [[true]],
      do: raise("runtime role has privileges that can bypass prefix identity")
  end
end
