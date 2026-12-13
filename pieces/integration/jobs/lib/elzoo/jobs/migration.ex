# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Jobs.Migration do
  @moduledoc """
  PostgreSQL migration for `integration/jobs`: runs `Oban.Migration` and installs
  the durable `elzoo_job_completions` ledger plus an atomic trigger on `oban_jobs`
  that records terminal states (`completed`, `discarded`, `cancelled`) for
  `Elzoo.Jobs.Worker` rows in the same transaction as the state transition.

  Recording terminal states durably decouples settlement queries (`state_by_id/2`,
  `state/3`, `states/3`) from `Oban.Plugins.Pruner`'s short retention window while
  leaving non-terminal rows deleted without completion as `:absent` (fail closed).
  """
  use Ecto.Migration

  # Derived like Elzoo.Jobs' query worker, so a consumer namespace rename of the
  # worker module renames the name the trigger and backfill match; quoted for SQL.
  @worker Elzoo.Jobs.Worker |> Oban.Worker.to_string() |> String.replace("'", "''")
  @prefix_pattern ~r/\A[a-z_][a-z0-9_]{0,62}\z/

  def up(opts \\ []) do
    pref = resolve_prefix(opts)
    Oban.Migration.up(Keyword.put(opts, :prefix, pref))
    install_completions(pref)
  end

  def down(opts \\ []) do
    pref = resolve_prefix(opts)
    uninstall_completions(pref)
    Oban.Migration.down(Keyword.put(opts, :prefix, pref))
  end

  @doc "Install only the durable completions table, indexes, trigger, and terminal backfill onto an existing Oban schema."
  def install_completions(pref \\ nil) do
    pref = pref || prefix() || "public"
    validate_prefix!(pref)
    q = quote_ident(pref)

    execute("""
    CREATE TABLE IF NOT EXISTS #{q}."elzoo_job_completions" (
      job_id bigint PRIMARY KEY,
      queue text NOT NULL,
      job_key text NOT NULL,
      state text NOT NULL CHECK (state IN ('completed', 'discarded', 'cancelled')),
      recorded_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS elzoo_job_completions_queue_key_idx
    ON #{q}."elzoo_job_completions" (queue, job_key, job_id)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS elzoo_job_completions_recorded_at_idx
    ON #{q}."elzoo_job_completions" (recorded_at)
    """)

    execute("""
    CREATE OR REPLACE FUNCTION #{q}.elzoo_record_job_completion()
    RETURNS pg_catalog.trigger
    LANGUAGE plpgsql
    SECURITY INVOKER
    SET search_path = pg_catalog, pg_temp
    AS $$
    BEGIN
      IF NEW.worker = '#{@worker}'
         AND pg_catalog.jsonb_typeof(NEW.args->'job_key') = 'string'
         AND NEW.args->>'queue' = NEW.queue THEN
        IF NEW.state::pg_catalog.text IN ('completed', 'discarded', 'cancelled') THEN
          INSERT INTO #{q}."elzoo_job_completions" (job_id, queue, job_key, state, recorded_at)
          VALUES (NEW.id, NEW.queue, NEW.args->>'job_key', NEW.state::pg_catalog.text, pg_catalog.now())
          ON CONFLICT (job_id) DO UPDATE
          SET state = EXCLUDED.state,
              recorded_at = EXCLUDED.recorded_at;
        ELSE
          DELETE FROM #{q}."elzoo_job_completions"
          WHERE job_id = NEW.id;
        END IF;
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    execute("DROP TRIGGER IF EXISTS elzoo_record_job_completion_trg ON #{q}.\"oban_jobs\"")

    execute("""
    CREATE TRIGGER elzoo_record_job_completion_trg
    AFTER INSERT OR UPDATE OF state ON #{q}."oban_jobs"
    FOR EACH ROW
    EXECUTE FUNCTION #{q}.elzoo_record_job_completion()
    """)

    # Backfill existing terminal rows in the same DDL transaction while CREATE TRIGGER
    # holds SHARE ROW EXCLUSIVE on oban_jobs, so no transition can slip between backfill
    # and trigger activation.
    execute("""
    INSERT INTO #{q}."elzoo_job_completions" (job_id, queue, job_key, state, recorded_at)
    SELECT id, queue, args->>'job_key', state::text, COALESCE(COALESCE(completed_at, discarded_at, cancelled_at) AT TIME ZONE 'UTC', now())
    FROM #{q}."oban_jobs"
    WHERE worker = '#{@worker}'
      AND pg_catalog.jsonb_typeof(args->'job_key') = 'string'
      AND args->>'queue' = queue
      AND state::text IN ('completed', 'discarded', 'cancelled')
    ON CONFLICT (job_id) DO NOTHING
    """)
  end

  @doc "Remove the durable completions trigger and table."
  def uninstall_completions(pref \\ nil) do
    pref = pref || prefix() || "public"
    validate_prefix!(pref)
    q = quote_ident(pref)

    execute("DROP TRIGGER IF EXISTS elzoo_record_job_completion_trg ON #{q}.\"oban_jobs\"")
    execute("DROP FUNCTION IF EXISTS #{q}.elzoo_record_job_completion()")
    execute("DROP TABLE IF EXISTS #{q}.\"elzoo_job_completions\"")
  end

  defp resolve_prefix(opts) do
    pref = Keyword.get(opts, :prefix) || prefix() || "public"
    validate_prefix!(pref)
    pref
  end

  defp validate_prefix!(pref) when is_binary(pref) do
    unless Regex.match?(@prefix_pattern, pref) do
      raise ArgumentError, "invalid PostgreSQL prefix"
    end
  end

  defp validate_prefix!(_), do: raise(ArgumentError, "invalid PostgreSQL prefix")

  defp quote_ident(ident), do: ~s("#{ident}")
end
