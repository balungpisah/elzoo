# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.Postgres.LookupMigration do
  @moduledoc """
  DDL for record lookup keys, invoked from a consumer-owned Ecto migration that
  runs after the one invoking `Elzoo.DurableLog.Postgres.Migration`.

  Adds the nullable column `lookup_key` to `elzoo_log_records` (1..512 octets)
  and a unique index on `(stream, lookup_key)` for the rows that have a key.
  Existing rows keep `NULL`: a record digest does not cover its key, so a
  consumer may set keys of existing rows afterwards.
  """
  use Ecto.Migration

  def up do
    alter table(:elzoo_log_records) do
      add(:lookup_key, :text)
    end

    create(
      constraint(:elzoo_log_records, :elzoo_record_lookup_key_bounds,
        check: "lookup_key IS NULL OR octet_length(lookup_key) BETWEEN 1 AND 512"
      )
    )

    create(
      unique_index(:elzoo_log_records, [:stream, :lookup_key],
        name: :elzoo_log_records_lookup_key,
        where: "lookup_key IS NOT NULL"
      )
    )
  end

  def down do
    drop(index(:elzoo_log_records, [:stream, :lookup_key], name: :elzoo_log_records_lookup_key))
    drop(constraint(:elzoo_log_records, :elzoo_record_lookup_key_bounds))

    alter table(:elzoo_log_records) do
      remove(:lookup_key)
    end
  end
end
