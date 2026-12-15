# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AuditLog.Store do
  @moduledoc """
  Store tuple returned by `Elzoo.AuditLog.bind/2`: the ready `Elzoo.DurableLog.Postgres`
  Store with one transaction-local attribution bound to it.

  Reads, capabilities and writes to unaudited tables (`put_checkpoint`, `ack`, `ack_batch`) delegate
  unchanged. `append` and `retain` attach a transaction-local `before_write` hook on the inner
  `Elzoo.DurableLog.Postgres` Store that sets `elzoo_audit.attribution` via
  `pg_catalog.set_config(..., true)` (`SET LOCAL`) inside the Store's write transaction, covering the exact
  operation (stream and record digests for an append; stream and `through` for a retention).
  PostgreSQL clears the setting automatically on commit or rollback, eliminating session-level
  connection residue and extra checkout round-trips. Inside a caller's open transaction the
  inner Store's caller-transaction refusal applies before any SQL executes.
  """
  @behaviour Elzoo.DurableLog.Store
  alias Ecto.Adapters.SQL

  @setting "elzoo_audit.attribution"
  def setting, do: @setting

  defp inner({__MODULE__, opts}), do: opts.inner

  @impl true
  def capabilities(store), do: delegate(store, :capabilities, [])
  @impl true
  def head(store, stream), do: delegate(store, :head, [stream])
  @impl true
  def read(store, stream, from, limit), do: delegate(store, :read, [stream, from, limit])
  @impl true
  def read_at(store, stream, sequence), do: delegate(store, :read_at, [stream, sequence])
  @impl true
  def put_checkpoint(store, checkpoint), do: delegate(store, :put_checkpoint, [checkpoint])
  @impl true
  def latest_checkpoint(store, stream, version),
    do: delegate(store, :latest_checkpoint, [stream, version])

  @impl true
  def read_checkpoint(store, stream, sequence, version),
    do: delegate(store, :read_checkpoint, [stream, sequence, version])

  @impl true
  def checkpoint_snapshot(store, stream, version),
    do: delegate(store, :checkpoint_snapshot, [stream, version])

  @impl true
  def previous_checkpoint(store, stream, before_sequence, version, min_sequence),
    do: delegate(store, :previous_checkpoint, [stream, before_sequence, version, min_sequence])

  @impl true
  def pending(store, stream, limit), do: delegate(store, :pending, [stream, limit])

  @impl true
  def pending_snapshot(store, stream, limit),
    do: delegate(store, :pending_snapshot, [stream, limit])

  @impl true
  def lookup(store, stream, key), do: delegate(store, :lookup, [stream, key])

  @impl true
  def read_with_prefix_identity(store, stream, from, limit),
    do: delegate(store, :read_with_prefix_identity, [stream, from, limit])

  @impl true
  def read_ack(store, id), do: delegate(store, :read_ack, [id])
  @impl true
  def read_acks(store, ids), do: delegate(store, :read_acks, [ids])
  @impl true
  def ack(store, id, nonce), do: delegate(store, :ack, [id, nonce])
  def ack_batch(store, pairs), do: delegate(store, :ack_batch, [pairs])
  @impl true
  def read_maintenance(store, stream, operation),
    do: delegate(store, :read_maintenance, [stream, operation])

  @impl true
  def repair_torn_tail(store, stream, expected, nonce, digest),
    do: delegate(store, :repair_torn_tail, [stream, expected, nonce, digest])

  @impl true
  def append(store, stream, expected, records, items) do
    covered = %{op: "append", stream: stream, digests: digests(records)}
    bound(store, covered, :append, [stream, expected, records, items])
  end

  @impl true
  def retain(store, stream, expected, through, nonce) do
    covered = %{op: "retain", stream: stream, through: through}
    bound(store, covered, :retain, [stream, expected, through, nonce])
  end

  @doc """
  Set transaction-local attribution inside an existing transaction on the inner Repo
  for an audited append of `records` on `stream` (used by adapters such as `state/lease`
  that compose directly with an audited Store).
  """
  def attribute_append!({__MODULE__, opts}, repo, stream, records) do
    covered = %{op: "append", stream: stream, digests: digests(records)}
    value = encode(Map.merge(opts.attribution, covered))
    SQL.query!(repo, "SELECT pg_catalog.set_config($1, $2, true)", [@setting, value], log: false)
    :ok
  end

  @doc "Return the inner Store wrapped by this audited Store."
  def unwrap({__MODULE__, opts}), do: opts.inner

  defp delegate(store, operation, args) do
    {module, _} = inner = inner(store)
    apply(module, operation, [inner | args])
  end

  defp bound({__MODULE__, opts}, covered, operation, args) do
    value = encode(Map.merge(opts.attribution, covered))
    {module, inner_opts} = opts.inner
    existing = Map.get(inner_opts, :before_write)

    before_write = fn tx_opts, request ->
      if is_function(existing, 2), do: existing.(tx_opts, request)

      SQL.query!(
        tx_opts.repo,
        "SELECT pg_catalog.set_config($1, $2, true)",
        [@setting, value],
        log: false
      )
    end

    wrapped = {module, Map.put(inner_opts, :before_write, before_write)}
    apply(module, operation, [wrapped | args])
  end

  defp digests(records) do
    for %{digest: <<_::256>> = digest} <- records, do: Base.encode16(digest, case: :lower)
  rescue
    _ -> []
  end

  defp encode(value) do
    Jason.encode!(value)
  rescue
    _ -> ""
  end
end
