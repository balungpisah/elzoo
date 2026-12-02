# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableJob.LookupBackfill do
  @moduledoc """
  Migration step of ELZ-455 for PostgreSQL, invoked from a consumer-owned Ecto
  migration that runs after the one calling
  `Elzoo.DurableLog.Postgres.LookupMigration.up/0`, with the same prefix.

  Sets the lookup key of every `requested` record of every submission stream
  (`jobs/<queue>`) that has none to the `job_key` of its payload, in one
  statement. Record digests do not cover the key, so they stay valid. If two
  records of one stream hold the same job key, the unique key index refuses
  the statement and the migration fails with nothing changed. `down/0` changes
  nothing: the keys are dropped with the column by `LookupMigration.down/0`.
  """
  use Ecto.Migration

  def up do
    records = Elzoo.DurableLog.Postgres.identifier(prefix() || "public") <> ".elzoo_log_records"

    execute("""
    UPDATE #{records}
    SET lookup_key = convert_from(payload, 'UTF8')::jsonb ->> 'job_key'
    WHERE lookup_key IS NULL
      AND kind = 'requested'
      AND starts_with(stream, 'jobs/')
    """)
  end

  def down, do: :ok
end
