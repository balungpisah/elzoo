# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableJob.Submitter do
  @moduledoc """
  ELZ-010-owned process serializing submits for one queue onto the submission
  stream `jobs/<queue>`. Each `requested` record carries its job_key as its
  lookup key (ELZ-455), so a submit or `known?` is one indexed Store lookup
  and the Store refuses a second record with the same key; nothing grows with
  the number of keys. The Writer starts at the head (`start: :head`) and
  replays nothing. A second Submitter for the same queue is fenced by the
  stream CAS. Traps exits so a Writer that stops on an indeterminate write is
  replaced lazily.
  """
  use GenServer
  alias Elzoo.DurableJob.Run
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Store, Writer}

  # A key looked up only to learn whether the Store has lookup keys.
  @probe "elzoo-durable-job-migration-probe"

  defguardp call_timeout(timeout) when timeout == :infinity or timeout in 0..4_294_967_295

  def start_link(opts) do
    timeout = Keyword.get(opts, :writer_timeout_ms, Elzoo.DurableJob.writer_timeout_ms())
    unless call_timeout(timeout), do: raise(ArgumentError, "invalid writer_timeout_ms")
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "Default call timeouts derive from `Elzoo.DurableJob.writer_timeout_ms/0`."
  def submit(server, request, timeout \\ 3 * Elzoo.DurableJob.writer_timeout_ms() + 5_000)
      when call_timeout(timeout),
      do: GenServer.call(server, {:submit, request}, timeout)

  def known?(server, job_key, timeout \\ Elzoo.DurableJob.writer_timeout_ms() + 5_000)
      when call_timeout(timeout),
      do: GenServer.call(server, {:known, job_key}, timeout)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       store: Keyword.fetch!(opts, :store),
       queue: Keyword.fetch!(opts, :queue),
       stream: Run.submission_stream(Keyword.fetch!(opts, :queue)),
       writer_timeout: Keyword.get(opts, :writer_timeout_ms, Elzoo.DurableJob.writer_timeout_ms()),
       writer: nil
     }}
  end

  @impl true
  def handle_call({:known, key}, _, state) do
    with {:ok, state} <- ensure(state) do
      case find(state, key) do
        {:ok, :absent} -> {:reply, {:ok, false}, state}
        {:ok, _digest} -> {:reply, {:ok, true}, state}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:submit, request}, _, state) do
    {reply, state} = submit_loop(state, request, 3)
    {:reply, reply, state}
  end

  @impl true
  def handle_info({:EXIT, pid, _}, %{writer: pid} = state), do: {:noreply, %{state | writer: nil}}
  def handle_info(_message, state), do: {:noreply, state}

  defp submit_loop(state, _request, 0), do: {{:error, :contended}, state}

  defp submit_loop(state, request, rounds) do
    with {:ok, state} <- ensure(state) do
      key = request["job_key"]

      case find(state, key) do
        {:ok, :absent} -> submit_new(state, request, rounds, key, :error)
        {:ok, digest} -> submit_new(state, request, rounds, key, {:ok, digest})
        {:error, reason} -> {{:error, reason}, state}
      end
    else
      {:error, reason, state} -> {{:error, reason}, state}
    end
  end

  defp submit_new(state, request, rounds, key, found) do
    case found do
      {:ok, digest} ->
        if digest == Run.digest(request),
          do: {{:duplicate, key}, state},
          else: {{:error, :job_key_conflict}, state}

      # A key that is not stored is the only case that compares the deadline
      # with the clock reading of the submit; a stored key is answered above.
      :error
      when :erlang.map_get("deadline_ms", request) <= :erlang.map_get("submitted_ms", request) ->
        {{:error, {:invalid, :deadline_ms}}, state}

      :error ->
        payload = Run.encode(request)

        case append(state, payload, key) do
          {:committed, _} -> {{:ok, %{phase: :submitted}}, state}
          {:conflict, _} -> submit_loop(state, request, rounds - 1)
          # Another Submitter committed this key first; the next round finds it.
          {:rejected, :duplicate_lookup_key} -> submit_loop(state, request, rounds - 1)
          {:indeterminate, info} -> {{:indeterminate, info}, %{state | writer: nil}}
          {:rejected, reason} -> {{:error, {:rejected, reason}}, state}
          {:exit, cause} -> {{:indeterminate, unknown(state, key, cause)}, drop(state)}
        end
    end
  end

  # The append was sent: an exit (timeout) leaves its commit unknown. The
  # Writer is killed so a late reply cannot reach a replaced Writer.
  defp append(state, payload, key) do
    Writer.append(
      state.writer,
      [{"requested", Run.version(), payload, key}],
      [{"jobs", payload}],
      state.writer_timeout
    )
  catch
    :exit, {:timeout, _} -> {:exit, :timeout}
    :exit, _ -> {:exit, :exit}
  end

  defp unknown(state, key, cause),
    do: %{operation: :submit, queue: state.queue, job_key: key, cause: cause}

  defp drop(%{writer: pid} = state) when is_pid(pid) do
    Process.exit(pid, :kill)
    %{state | writer: nil}
  end

  defp drop(state), do: state

  # The request digest of the committed submission of `key`, or :absent: one
  # indexed Store lookup. A row that fails validation or whose payload is not
  # a request for `key` is :damaged.
  defp find(state, key) do
    case Log.lookup(state.store, state.stream, key, Run.submission_fold(), Run.limits()) do
      {:ok, :absent} ->
        {:ok, :absent}

      {:ok, row} ->
        case Run.submission(row, key) do
          {:ok, digest} -> {:ok, digest}
          :error -> {:error, :damaged}
        end

      {:error, {:damaged, _}} ->
        {:error, :damaged}

      # A key that no request can hold (submit refuses it before the lookup)
      # is not stored: known? is {:ok, false}, as before ELZ-455.
      {:error, :invalid_lookup_key} ->
        {:ok, :absent}

      {:error, :lookup_unsupported} ->
        {:error, :unmigrated}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  defp ensure(%{writer: pid} = state) when is_pid(pid), do: {:ok, state}

  defp ensure(state) do
    case Writer.start_link(
           store: state.store,
           stream: state.stream,
           fold: Run.submission_fold(),
           limits: Run.limits(),
           start: :head
         ) do
      {:ok, pid} ->
        case migrated(state) do
          :ok -> {:ok, %{state | writer: pid}}
          {:error, reason} -> {:error, reason, drop(%{state | writer: pid})}
        end

      {:error, reason} ->
        receive do
          {:EXIT, _, _} -> :ok
        after
          0 -> :ok
        end

        {:error, init_error(reason), state}
    end
  end

  # At each Writer start: a stream written before lookup keys (ELZ-455) whose
  # keys were not backfilled would let a duplicate of an old key through. A
  # backfill sets every key of a stream at once, so the last record decides:
  # its job_key must find that same record (its sequence). A Store without
  # lookup keys is refused the same way. Only the last record is checked.
  defp migrated(state) do
    lookup = &Log.lookup(state.store, state.stream, &1, Run.submission_fold(), Run.limits())

    case Store.read(state.store, :head, [state.stream]) do
      {:ok, %{revision: revision, low_water: low}} when revision <= low ->
        case lookup.(@probe) do
          {:ok, _} -> :ok
          {:error, :lookup_unsupported} -> {:error, :unmigrated}
          {:error, _} -> {:error, :unavailable}
        end

      {:ok, head} ->
        with {:ok, key} <- last_key(state, head.revision) do
          case lookup.(key) do
            {:ok, %{sequence: sequence}} when sequence == head.revision -> :ok
            {:ok, _} -> {:error, :unmigrated}
            {:error, :lookup_unsupported} -> {:error, :unmigrated}
            {:error, {:damaged, _}} -> {:error, :damaged}
            {:error, _} -> {:error, :unavailable}
          end
        end

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  defp last_key(state, revision) do
    case Store.read(state.store, :read_at, [state.stream, revision]) do
      {:ok, row, _} when is_map(row) ->
        with :ok <- Log.validate_row(row, Run.submission_fold(), Run.limits()),
             {:ok, key} <- Run.submission_key(row) do
          {:ok, key}
        else
          _ -> {:error, :damaged}
        end

      {:ok, :absent, _} ->
        {:error, :damaged}

      _ ->
        {:error, :unavailable}
    end
  end

  defp init_error({:replay_damaged, _}), do: :damaged
  defp init_error(_), do: :unavailable
end
