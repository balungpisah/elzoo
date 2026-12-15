# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Lease.Memory do
  @moduledoc """
  Memory Adapter of `state/lease` over the volatile `Elzoo.DurableLog.Memory`
  double: one **owner** process per Memory Store performs every Store call on
  leased streams as one serialized section (lease steps, confirmation, the
  holder's terminal write, retention through `retain/5`), sampling the manual
  clock inside the section. Atomicity on the double is process serialization,
  the Memory Store's own atomicity model.

  Reviewed boundary: a second owner for the same Memory Store is rejected
  (`{:error, {:invalid, :duplicate_owner}}`, OTP `:global` registration); a
  Store call on a leased stream that bypasses the owner is outside the
  supported Contract (the double is a test instrument). The Memory Store has
  no multi-key transaction: a sweep is one section whose per-key appends
  commit individually, so a later failure cannot roll back earlier claims
  (`{:partial, …}`), a finite approximation of the provider's one-transaction
  law. `retention_observed: true` on a result is after-the-fact detection of
  a `low_water` move across the step, not prevention.
  """
  use GenServer
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Memory, Store}
  alias Elzoo.Lease.{Clock, Record}

  defstruct [:owner, :timeout]

  @page 1_000

  def new({Memory, opts} = store, clock, lease_opts) when is_pid(clock) do
    timeout = Keyword.get(lease_opts, :timeout_ms, 30_000)

    if not (is_integer(timeout) and timeout in 1..2_147_483_647) do
      {:error, {:invalid, :timeout_ms}}
    else
      case Map.fetch(Map.new(opts), :pid) do
        {:ok, memory_pid} when is_pid(memory_pid) or is_atom(memory_pid) ->
          state = %{
            store: store,
            memory: memory_pid,
            clock: clock,
            hook: Keyword.get(lease_opts, :test_hook),
            timeout: timeout
          }

          case GenServer.start_link(__MODULE__, state) do
            {:ok, pid} -> {:ok, %__MODULE__{owner: pid, timeout: timeout}}
            {:error, :duplicate_owner} -> {:error, {:invalid, :duplicate_owner}}
            {:error, reason} -> {:error, {:invalid, {:owner, reason}}}
          end

        _ ->
          {:error, {:invalid, :store}}
      end
    end
  end

  def owner(%__MODULE__{owner: pid}), do: pid

  # Internal steps of this Piece: they take code, not records, and write the
  # lease records of every lease operation. Like a direct Store call, they are
  # outside the supported Contract.
  @doc false
  def single(backend, key, fun), do: call(backend, {:single, key, fun})

  @doc false
  def sweep(backend, keys, limit, fun, free_fun),
    do: call(backend, {:sweep, keys, limit, fun, free_fun})

  def read(backend, key), do: call(backend, {:read, key})

  @doc "Nonce confirmation, read-only but serialized through the owner."
  def confirm(backend, _store, key, expected, nonce, rows),
    do: call(backend, {:confirm, key, expected, nonce, rows})

  @doc "Retention on a leased stream, serialized through the owner (the ready Store's `retain/5`)."
  def retain(backend, stream, expected, through, nonce),
    do: call(backend, {:retain, stream, expected, through, nonce})

  @doc """
  The holder's Store append (write/4), serialized through the owner like every
  other Store call. An owner failure or exit during the call is an unknown
  outcome: `{:indeterminate, info}` with the request and its records for
  `Elzoo.Lease.confirm/2`, never a definite error. Rows of a lease kind are
  refused with `{:error, {:invalid, :records}}` before the owner call.
  """
  def store_write(backend, key, revision, rows, outbox, request) do
    if lease_row?(rows) do
      {:error, {:invalid, :records}}
    else
      case call(backend, {:store_write, key, revision, rows, outbox, request}) do
        {:error, _} ->
          {:indeterminate, info} = Store.unknown(request, :unavailable)
          {:indeterminate, Map.put(info, :records, rows)}

        result ->
          result
      end
    end
  end

  # Total: rows that are not maps with a kind are left to the Store.
  defp lease_row?([%{kind: kind} | rest]), do: Record.lease_kind?(kind) or lease_row?(rest)
  defp lease_row?([_ | rest]), do: lease_row?(rest)
  defp lease_row?(_), do: false

  # A modifying call waits for the owner without a timeout: a GenServer call
  # timeout would not cancel the queued request, so a definite failure could
  # be reported for a request that still commits. Only the read-only call
  # times out (`:contended`).
  defp call(backend, {:read, _} = message) do
    read_call(backend, message)
  end

  defp call(backend, {:confirm, _, _, _, _} = message) do
    read_call(backend, message)
  end

  defp call(backend, message) do
    GenServer.call(backend.owner, message, :infinity)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp read_call(backend, message) do
    GenServer.call(backend.owner, message, backend.timeout + 5_000)
  catch
    :exit, {:timeout, _} -> {:error, :contended}
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def init(state) do
    case :global.register_name({__MODULE__, state.memory}, self()) do
      :yes -> {:ok, state}
      :no -> {:stop, :duplicate_owner}
    end
  end

  @impl true
  def handle_call({:single, key, fun}, _from, state) do
    reply =
      guarded(fn ->
        hook(state, :before_lock, key)

        with {:ok, head} <- head(state, key),
             {:ok, now} <- Clock.sample(state.clock) do
          hook(state, :after_clock, key)

          ctx = %{
            key: key,
            revision: head.revision,
            low_water: head.low_water,
            latest: latest(state, key, head),
            now: now
          }

          case fun.(ctx) do
            {:refuse, result} -> result
            {:write, rows, request, result} -> append(state, key, head, rows, request, result)
          end
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:sweep, keys, limit, fun, free_fun}, _from, state) do
    acc0 = %{held: [], refused: %{}, skipped_locked: [], skipped: []}
    reply = guarded(fn -> sweep_keys(Enum.sort(keys), state, limit, fun, free_fun, acc0) end)
    {:reply, reply, state}
  end

  def handle_call({:read, key}, _from, state) do
    reply =
      guarded(fn ->
        with {:ok, head} <- head(state, key), {:ok, now} <- Clock.sample(state.clock) do
          {:ok,
           %{
             key: key,
             revision: head.revision,
             low_water: head.low_water,
             latest: latest(state, key, head),
             now: now
           }}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:confirm, key, expected, nonce, rows}, _from, state) do
    reply =
      guarded(fn ->
        hook(state, :before_confirm, key)
        Log.confirm(state.store, key, expected, nonce, rows)
      end)

    {:reply, reply, state}
  end

  def handle_call({:retain, stream, expected, through, nonce}, _from, state) do
    {:reply, guarded(fn -> Memory.retain(state.store, stream, expected, through, nonce) end), state}
  end

  def handle_call({:store_write, key, revision, rows, outbox, request}, _from, state) do
    reply =
      guarded(fn ->
        hook(state, :before_write, key)
        Store.write(state.store, :append, [key, revision, rows, outbox], request)
      end)

    {:reply, reply, state}
  end

  # ── sweep ────────────────────────────────────────────────────────────

  # Walks the sorted candidates once: `rest` is always the keys after `key`,
  # so a failure reports exactly the keys it did not evaluate.
  defp sweep_keys([], _state, _limit, _fun, _free_fun, acc), do: {:claimed, acc}

  defp sweep_keys([key | rest] = keys, state, limit, fun, free_fun, acc) do
    if length(acc.held) >= limit do
      {:claimed, %{acc | skipped: acc.skipped ++ keys}}
    else
      case sweep_key(key, state, fun, free_fun) do
        {:refused, refusal} ->
          sweep_keys(rest, state, limit, fun, free_fun, %{
            acc
            | refused: Map.put(acc.refused, key, refusal)
          })

        {:held, held} ->
          sweep_keys(rest, state, limit, fun, free_fun, %{acc | held: acc.held ++ [held]})

        {:failed, failure} ->
          {:partial,
           %{committed: acc.held, refused: acc.refused, failed: {key, failure}, not_evaluated: rest}}
      end
    end
  end

  defp sweep_key(key, state, fun, free_fun) do
    case head(state, key) do
      {:ok, %{revision: 0}} -> {:refused, free_fun.(key)}
      {:ok, head} -> sweep_sampled(key, head, state, fun)
      {:error, reason} -> {:failed, {:error, reason}}
    end
  end

  defp sweep_sampled(key, head, state, fun) do
    case Clock.sample(state.clock) do
      {:ok, now} ->
        hook(state, :after_clock, key)

        case sweep_latest(state, key, head) do
          {:ok, latest} ->
            ctx = %{
              key: key,
              revision: head.revision,
              low_water: head.low_water,
              latest: latest,
              now: now
            }

            case fun.(ctx) do
              {:refuse, refusal} ->
                {:refused, refusal}

              {:write, rows, request, held} ->
                case append(state, key, head, rows, request, held) do
                  %{live: _} = h -> {:held, h}
                  failure -> {:failed, failure}
                end
            end

          {:error, reason} ->
            {:failed, {:error, reason}}
        end

      {:error, reason} ->
        {:failed, {:error, reason}}
    end
  end

  # A failed record read is this key's failure, so the sweep keeps the claims
  # it already committed ({:partial, ...}) instead of losing them to guarded/1.
  defp sweep_latest(state, key, head) do
    {:ok, latest(state, key, head)}
  catch
    :throw, :unavailable -> {:error, :unavailable}
  end

  # ── section internals ────────────────────────────────────────────────

  defp append(state, key, head, rows, request, result) do
    hook(state, :before_write, key)

    case Store.write(state.store, :append, [key, head.revision, rows, []], request) do
      {:committed, _} ->
        observed =
          case head(state, key) do
            {:ok, %{low_water: low}} -> low != head.low_water
            _ -> true
          end

        flag(result, observed)

      {:conflict, %{observed: observed}} ->
        {:lease_refused, %{reason: :lost_race, holder: nil, status: nil, revision: observed}}

      {:rejected, reason} ->
        {:error, {:rejected, reason}}

      {:indeterminate, info} ->
        {:indeterminate, Map.put(info, :records, rows)}
    end
  end

  defp flag({tag, map}, true) when is_map(map), do: {tag, Map.put(map, :retention_observed, true)}
  defp flag(%{} = map, true), do: Map.put(map, :retention_observed, true)
  defp flag(other, _), do: other

  defp head(state, key) do
    case Store.read(state.store, :head, [key]) do
      {:ok, head} -> {:ok, head}
      {:error, reason} -> {:error, if(reason == :malformed, do: :malformed, else: :unavailable)}
    end
  end

  defp latest(state, key, head), do: latest(state, key, head, head.low_water + 1, nil)

  defp latest(state, key, head, from, best) do
    case Log.read(state.store, key, from, @page) do
      {:ok, rows, _} ->
        candidate =
          rows
          |> Enum.filter(fn row ->
            is_map(row) and is_integer(Map.get(row, :sequence)) and row.sequence <= head.revision and
              Record.lease_kind?(Map.get(row, :kind))
          end)
          |> Enum.max_by(& &1.sequence, fn -> nil end)

        best =
          if candidate && (best == nil or candidate.sequence > best.sequence),
            do: candidate,
            else: best

        last =
          Enum.reduce(rows, from - 1, fn r, acc ->
            if is_map(r) and is_integer(Map.get(r, :sequence)), do: max(acc, r.sequence), else: acc
          end)

        if length(rows) == @page and last >= from and last < head.revision,
          do: latest(state, key, head, last + 1, best),
          else: best

      _ ->
        throw(:unavailable)
    end
  end

  defp guarded(fun) do
    fun.()
  rescue
    _ -> {:error, :unavailable}
  catch
    :throw, :unavailable -> {:error, :unavailable}
    :throw, :malformed -> {:error, :malformed}
    _, _ -> {:error, :unavailable}
  end

  defp hook(%{hook: nil}, _, _), do: :ok
  defp hook(state, phase, key), do: state.hook.(phase, %{key: key, owner: self()})
end
