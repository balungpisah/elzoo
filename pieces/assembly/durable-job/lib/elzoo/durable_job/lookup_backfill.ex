# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableJob.LookupBackfill do
  @moduledoc """
  Migration step of ELZ-455 for PostgreSQL, invoked from a consumer-owned Ecto
  migration that runs after the one calling
  `Elzoo.DurableLog.Postgres.LookupMigration.up/0`, with the same prefix.

  Sets the lookup key of every `requested` record of every submission stream
  (`jobs/<queue>`) that has none to the `job_key` of its payload, in one
  statement. Record digests do not cover the key, so they stay valid. The
  statement fails, and the migration changes nothing, when two records of one
  stream hold the same job key (the unique key index refuses), when a
  targeted payload is not valid UTF-8 JSON (the conversion itself fails, also
  for a JSON string with an escaped NUL), or when it has no valid job key
  (missing, not a string, empty, over 160 bytes or holding `/`): such a record
  gets the empty key, which the lookup key CHECK refuses. A second run finds
  no record without a key and changes nothing. Only `requested` records and
  their job keys are checked: records of other kinds under `jobs/`, digests
  and schema versions are not. `down/0` changes nothing: the keys are
  dropped with the column by `LookupMigration.down/0`.
  """
  use Ecto.Migration

  def up, do: execute(statement(prefix() || "public"))

  @doc "The backfill statement for the Store tables in `prefix`."
  def statement(prefix) do
    records = Elzoo.DurableLog.Postgres.identifier(prefix) <> ".elzoo_log_records"

    """
    UPDATE #{records} r
    SET lookup_key = COALESCE(k.key, '')
    FROM (
      SELECT stream, sequence,
             CASE WHEN jsonb_typeof(j -> 'job_key') = 'string'
                   AND octet_length(j ->> 'job_key') BETWEEN 1 AND 160
                   AND pg_catalog.strpos(j ->> 'job_key', '/') = 0
                  THEN j ->> 'job_key' END AS key
      FROM (
        SELECT stream, sequence, pg_catalog.convert_from(payload, 'UTF8'::pg_catalog.name)::pg_catalog.jsonb AS j
        FROM #{records}
        WHERE lookup_key IS NULL AND kind = 'requested' AND pg_catalog.starts_with(stream, 'jobs/')
      ) p
    ) k
    WHERE r.stream = k.stream AND r.sequence = k.sequence
    """
  end

  def down, do: :ok
end
