# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RunHost.LeaseCheck do
  @moduledoc false
  # Shared lease-status evaluation, lease reading correlation, and monotonic
  # ordering marks used by both `Elzoo.RunHost` and `Elzoo.RunHost.Runner`.

  alias Elzoo.Lease

  # The lease of a Run by a reading: `{:lease_lost, info}` (another holder, or no holder, or
  # an ambiguous lease), `:expired` (this owner's lease, but not active, or the lease clock
  # at or past the reading's own `until` or the last confirmed one), `:live` (this owner's
  # active lease before both, in a reading correlated with its lease record) or `:unknown`
  # (no reading, or a live status that could not be correlated with its record: it proves
  # no loss and grants or confirms nothing).
  def lease_state({:ok, %{now: now, status: status} = read}, owner, until) when is_integer(now) do
    holder = read.holder

    cond do
      holder == nil or holder.owner != owner or status == :ambiguous ->
        {:lease_lost, %{reason: status, holder: holder && holder.owner}}

      status != :active or now >= until or now >= holder.until ->
        :expired

      read.record == nil ->
        :unknown

      true ->
        :live
    end
  end

  def lease_state(_, _, _), do: :unknown

  # A reading of the lease, with this node's monotonic time taken right before the status
  # read that gave it (`t0`: the lease clock is sampled after it) and a mark of the node's
  # strict order of events taken at the same point (`mark`: a reading whose mark is after
  # the mark that a renewal job took on the owner's reply sampled the lease clock after that
  # reply). A status that proves a loss by itself (another holder, none, an ambiguous or
  # inactive lease, or a sample at or past its own `until` or the cutoff `until` that the
  # caller gives) is the reading at once, before any record read, so no failing or slow
  # record read can hide it. A status that shows `owner`'s live lease also carries the
  # sequence of its latest lease record (`record`): the identity of that record, which a
  # re-claim replaces with another one and an ordinary write of the Run's stream does not.
  # Lease.status/2 and Lease.retention_bound/2 are taken at one head revision of the stream;
  # while the head moves between them both are read again, each attempt with its own `t0`
  # and mark, at most five times in all. A live status whose record cannot be read, or whose
  # head still moves, is kept with no record (`record: nil`), also when a later status read
  # fails. Each reading also carries the node time right after its status read returned
  # (`sampled_by`): the lease clock was sampled between `t0` and it.
  def lease_reading(lease, key, owner, until \\ nil, tries \\ 5, last \\ nil) do
    t0 = now()
    mark = mark()
    status = Lease.status(lease, key)
    t1 = now()

    case status do
      {:ok, %{now: now, status: :active, holder: %{owner: ^owner, until: own}, as_of: as_of} = read}
      when now < own and (until == nil or now < until) ->
        read = Map.merge(read, %{record: nil, mark: mark, sampled_by: t1})

        case Lease.retention_bound(lease, key) do
          {:ok, %{as_of: ^as_of, through: through}} ->
            {t0, {:ok, %{read | record: through + 1}}}

          {:ok, _} when tries > 1 ->
            lease_reading(lease, key, owner, until, tries - 1, {t0, {:ok, read}})

          _ ->
            {t0, {:ok, read}}
        end

      {:ok, read} ->
        {t0, {:ok, Map.merge(read, %{record: nil, mark: mark, sampled_by: t1})}}

      error ->
        last || {t0, error}
    end
  end

  # A strictly increasing mark of this node's order of events, across processes.
  def mark, do: System.unique_integer([:monotonic])

  defp now, do: System.monotonic_time(:millisecond)
end
