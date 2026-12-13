# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AuditLog.Definitions do
  @moduledoc false
  # ELZ-550: the five functions on the write path of the audit log, as this version installs them, and their
  # bodies as PostgreSQL stores them (`pg_proc.prosrc`), which `Elzoo.AuditLog.verify/4` compares byte for byte.
  #
  # Two are the Piece's own: `elzoo_attribute()` (the attribution trigger) and `elzoo_capture_on()` (the one
  # bit of Carbonite's configuration that the verifying role may read). Three are Carbonite's, copied verbatim
  # from Carbonite 0.17.0 (Apache-2.0, the version pinned in mix.lock): `capture_changes()` (migration V12),
  # `jsonb_redact_keys(jsonb, character varying[])` (V8) and `set_transaction_id()` (V9). Carbonite runs each
  # statement through `squish/1` (every run of whitespace to one space, trimmed), so its stored bodies are one
  # line that begins with a space; `squish/1` below is the same function. A change of the Carbonite pin fails
  # the template test of the Piece until these texts change with it.

  @definer "SECURITY DEFINER SET search_path = pg_catalog, pg_temp"
  @setting "elzoo_audit.attribution"

  @doc "Every function: {name, argument types as `pg_proc.proargtypes` lists them by name}."
  def functions,
    do: [
      {"elzoo_attribute", []},
      {"capture_changes", []},
      {"jsonb_redact_keys", ["jsonb", "_varchar"]},
      {"set_transaction_id", []},
      {"elzoo_capture_on", ["text"]}
    ]

  @doc "The definer functions."
  def definers, do: ["elzoo_attribute", "capture_changes", "elzoo_capture_on"]

  @doc """
  Expected catalog metadata for each of the five functions:
  `{name, [{arg_ns, arg_type}], definer?, lang, {ret_ns, ret_type}}`.
  """
  def function_specs do
    [
      {"elzoo_attribute", [], true, "plpgsql", {"pg_catalog", "trigger"}},
      {"capture_changes", [], true, "plpgsql", {"pg_catalog", "trigger"}},
      {"jsonb_redact_keys", [{"pg_catalog", "jsonb"}, {"pg_catalog", "_varchar"}], false, "plpgsql",
       {"pg_catalog", "jsonb"}},
      {"set_transaction_id", [], false, "plpgsql", {"pg_catalog", "trigger"}},
      {"elzoo_capture_on", [{"pg_catalog", "text"}], true, "sql", {"pg_catalog", "bool"}}
    ]
  end

  @doc "The statement that (re)creates `name` in the audit schema `prefix`; `create` is `CREATE` or `CREATE OR REPLACE`."
  def ddl(name, prefix, create \\ "CREATE OR REPLACE")

  def ddl("elzoo_attribute", prefix, create),
    do: String.replace_prefix(attribution(prefix), "CREATE FUNCTION", create <> " FUNCTION")

  def ddl("elzoo_capture_on", prefix, create),
    do: String.replace_prefix(capture_on(prefix), "CREATE FUNCTION", create <> " FUNCTION")

  def ddl("capture_changes", prefix, _create), do: squish(capture_changes(prefix))
  def ddl("jsonb_redact_keys", prefix, _create), do: squish(jsonb_redact_keys(prefix))
  def ddl("set_transaction_id", prefix, _create), do: squish(set_transaction_id(prefix))

  @doc "The body of `name` as PostgreSQL stores it in `prosrc`: the text between the dollar-quote tags."
  def body(name, prefix) do
    statement = ddl(name, prefix)
    [_, rest] = String.split(statement, ~r/\$(body)?\$/, parts: 2)
    [body, _] = String.split(rest, ~r/\$(body)?\$/, parts: 2)
    body
  end

  @doc "Carbonite's `squish/1` (Carbonite.Migrations.Helper)."
  def squish(statement), do: statement |> String.replace(~r/[[:space:]]+/, " ") |> String.trim()

  # The transaction-local setting covers one operation on one stream: an append's exact record
  # digests or a retention's `through`. Records are insert-only, so UPDATE is refused.
  defp attribution(carbonite) do
    """
    CREATE FUNCTION #{carbonite}.elzoo_attribute() RETURNS TRIGGER #{@definer} AS $$
    DECLARE a jsonb;
    BEGIN
      IF NULLIF(current_setting('#{carbonite}.override_mode', TRUE), '') IS NOT NULL THEN
        RAISE 'elzoo audit: override_mode refused' USING ERRCODE = 'insufficient_privilege';
      END IF;
      a := NULLIF(current_setting('#{@setting}', TRUE), '')::jsonb;
      IF a IS NULL THEN
        RAISE 'elzoo audit: attribution missing' USING ERRCODE = 'insufficient_privilege';
      END IF;
      IF TG_OP = 'INSERT' THEN
        IF a->>'op' IS DISTINCT FROM 'append' OR a->>'stream' IS DISTINCT FROM NEW.stream
           OR jsonb_typeof(a->'digests') IS DISTINCT FROM 'array'
           OR NOT (a->'digests') ? encode(NEW.digest, 'hex') THEN
          RAISE 'elzoo audit: attribution does not cover this record' USING ERRCODE = 'insufficient_privilege';
        END IF;
      ELSIF TG_OP = 'DELETE' THEN
        IF a->>'op' IS DISTINCT FROM 'retain' OR a->>'stream' IS DISTINCT FROM OLD.stream
           OR jsonb_typeof(a->'through') IS DISTINCT FROM 'number'
           OR OLD.sequence > (a->>'through')::numeric THEN
          RAISE 'elzoo audit: attribution does not cover this deletion' USING ERRCODE = 'insufficient_privilege';
        END IF;
      ELSE
        RAISE 'elzoo audit: % refused on an audited table', TG_OP USING ERRCODE = 'insufficient_privilege';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM #{carbonite}.transactions WHERE xact_id = pg_current_xact_id()) THEN
        INSERT INTO #{carbonite}.transactions (meta, inserted_at)
        VALUES (jsonb_build_object('actor', a->'actor', 'action', a->'action', 'reason', a->'reason'),
                now() AT TIME ZONE 'UTC');
      END IF;
      RETURN COALESCE(NEW, OLD);
    END $$ LANGUAGE plpgsql
    """
  end

  # True only when Carbonite holds exactly one configuration row, the Piece's own for
  # `expected_prefix`, in capture mode, keyed on the record, with nothing filtered and nothing
  # excluded beyond the five columns the consumer may exclude.
  defp capture_on(carbonite) do
    """
    CREATE FUNCTION #{carbonite}.elzoo_capture_on(expected_prefix text) RETURNS boolean
    LANGUAGE sql STABLE #{@definer} AS $$
    SELECT count(*) = 1 AND coalesce(bool_and(
             t.table_prefix = expected_prefix
             AND t.table_name = 'elzoo_log_records' AND t.mode = 'capture'
             AND t.primary_key_columns = ARRAY['sequence','stream']::varchar[]
             AND t.filtered_columns = '{}'::varchar[]
             AND t.excluded_columns <@ ARRAY['kind','schema_version','payload','nonce','digest']::varchar[]), false)
    FROM #{carbonite}.triggers t
    $$
    """
  end

  # Hardened capture_changes() based on Carbonite 0.17.0 V12: unconditionally ignores
  # `override_mode` and fails closed with insufficient_privilege whenever the trigger row is not
  # in 'capture' mode.
  defp capture_changes(prefix) do
    """
    CREATE OR REPLACE FUNCTION #{prefix}.capture_changes() RETURNS TRIGGER AS
    $body$
    DECLARE
      trigger_row RECORD;
      change_row #{prefix}.changes;

      pk_source RECORD;
      pk_col VARCHAR;
      pk_col_val VARCHAR;
    BEGIN
      /* load trigger config */
      SELECT
        primary_key_columns,
        excluded_columns,
        filtered_columns,
        mode::text AS mode,
        store_changed_from
      INTO trigger_row
      FROM #{prefix}.triggers
      WHERE table_prefix = TG_TABLE_SCHEMA AND table_name = TG_TABLE_NAME;

      IF (trigger_row IS NULL) THEN
        RAISE '(carbonite) % on table %.% but no trigger record in #{prefix}.triggers',
          TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'no_data_found';
      END IF;

      /* fail closed if capture mode is disabled */
      IF (trigger_row.mode IS DISTINCT FROM 'capture') THEN
        RAISE 'elzoo audit: capture mode refused' USING ERRCODE = 'insufficient_privilege';
      END IF;

      /* instantiate change row */
      change_row := ROW(
        NEXTVAL('#{prefix}.changes_id_seq'),
        pg_current_xact_id(),
        LOWER(TG_OP::TEXT),
        TG_TABLE_SCHEMA::TEXT,
        TG_TABLE_NAME::TEXT,
        NULL,
        NULL,
        '{}',
        NULL,
        NULL
      );

      /* collect table pk */
      IF trigger_row.primary_key_columns != '{}' THEN
        IF (TG_OP IN ('INSERT', 'UPDATE')) THEN
          pk_source := NEW;
        ELSIF (TG_OP = 'DELETE') THEN
          pk_source := OLD;
        END IF;

        change_row.table_pk = '{}';
        FOREACH pk_col IN ARRAY trigger_row.primary_key_columns LOOP
          EXECUTE 'SELECT $1.' || quote_ident(pk_col) || '::TEXT' USING pk_source INTO pk_col_val;
          change_row.table_pk := change_row.table_pk || pk_col_val;
        END LOOP;
      END IF;

      /* collect version data */
      IF (TG_OP IN ('INSERT', 'UPDATE')) THEN
        SELECT to_jsonb(NEW.*) - trigger_row.excluded_columns
        INTO change_row.data;
      ELSIF (TG_OP = 'DELETE') THEN
        SELECT to_jsonb(OLD.*) - trigger_row.excluded_columns
        INTO change_row.data;
      END IF;

      /* change tracking for UPDATEs */
      IF (TG_OP = 'UPDATE') THEN
        change_row.changed_from = '{}'::JSONB;

        SELECT jsonb_object_agg(before.key, before.value)
        FROM jsonb_each(to_jsonb(OLD.*) - trigger_row.excluded_columns) AS before
        WHERE (change_row.data->before.key)::JSONB != before.value
        INTO change_row.changed_from;

        SELECT ARRAY(SELECT jsonb_object_keys(change_row.changed_from))
        INTO change_row.changed;

        /* skip persisting this update if nothing has changed */
        IF change_row.changed = '{}' THEN
          RETURN NULL;
        END IF;

        /* persisting the old data is opt-in, discard if not configured. */
        IF trigger_row.store_changed_from IS FALSE THEN
          change_row.changed_from := NULL;
        END IF;
      END IF;

      /* filtered columns */
      SELECT #{prefix}.jsonb_redact_keys(change_row.data, trigger_row.filtered_columns)
      INTO change_row.data;

      IF change_row.changed_from IS NOT NULL THEN
        SELECT #{prefix}.jsonb_redact_keys(change_row.changed_from, trigger_row.filtered_columns)
        INTO change_row.changed_from;
      END IF;

      /* insert, fail gracefully unless transaction record present or NEXTVAL has never been called */
      BEGIN
        change_row.transaction_id = CURRVAL('#{prefix}.transactions_id_seq');

        /* verify that xact_id matches */
        IF NOT
          EXISTS(
            SELECT 1 FROM #{prefix}.transactions
            WHERE id = change_row.transaction_id AND xact_id = change_row.transaction_xact_id
          )
        THEN
          RAISE USING ERRCODE = 'foreign_key_violation';
        END IF;

        INSERT INTO #{prefix}.changes VALUES (change_row.*);
      EXCEPTION WHEN foreign_key_violation OR object_not_in_prerequisite_state THEN
          RAISE '(carbonite) % on table %.% without prior INSERT into #{prefix}.transactions',
            TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME USING ERRCODE = 'foreign_key_violation';
      END;

      RETURN NULL;
    END;
    $body$
    LANGUAGE plpgsql;
    """
  end

  # Carbonite 0.17.0, Carbonite.Migrations.V8 (verbatim).
  defp jsonb_redact_keys(prefix) do
    """
    CREATE OR REPLACE FUNCTION #{prefix}.jsonb_redact_keys(source JSONB, keys VARCHAR[]) RETURNS JSONB AS
    $body$
    DECLARE
      keys_intersect VARCHAR[];
      key VARCHAR;
    BEGIN
      SELECT ARRAY(
        SELECT UNNEST(ARRAY(SELECT jsonb_object_keys(source)))
        INTERSECT
        SELECT UNNEST(keys)
      ) INTO keys_intersect;

      FOREACH key IN ARRAY keys_intersect LOOP
        source := jsonb_set(source, ('{' || key || '}')::TEXT[], jsonb('"[FILTERED]"'));
      END LOOP;

      RETURN source;
    END;
    $body$
    LANGUAGE plpgsql;
    """
  end

  # Carbonite 0.17.0, Carbonite.Migrations.V9 (verbatim).
  defp set_transaction_id(prefix) do
    """
    CREATE OR REPLACE FUNCTION #{prefix}.set_transaction_id() RETURNS TRIGGER AS
    $body$
    BEGIN
      BEGIN
        /* verify that no previous INSERT within current transaction (with same id) */
        IF
          EXISTS(
            WITH constants AS (
              SELECT
                COALESCE(NEW.id, CURRVAL('#{prefix}.transactions_id_seq')) AS id,
                COALESCE(NEW.xact_id, pg_current_xact_id()) AS xact_id
            )
            SELECT 1 FROM #{prefix}.transactions
            JOIN constants
            ON constants.id = transactions.id
            AND constants.xact_id = transactions.xact_id
          )
        THEN
          NEW.id = COALESCE(NEW.id, CURRVAL('#{prefix}.transactions_id_seq'));
        END IF;
      EXCEPTION WHEN object_not_in_prerequisite_state THEN
        /* when NEXTVAL has never been called within session, we're good */
      END;

      NEW.id = COALESCE(NEW.id, NEXTVAL('#{prefix}.transactions_id_seq'));
      NEW.xact_id = COALESCE(NEW.xact_id, pg_current_xact_id());

      RETURN NEW;
    END
    $body$
    LANGUAGE plpgsql;
    """
  end
end
