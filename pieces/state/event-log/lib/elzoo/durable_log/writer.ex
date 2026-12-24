# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableLog.Writer do
  @moduledoc "Single-owner shell; store CAS, not process identity, arbitrates concurrent writers."
  use GenServer
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Record, Store}

  # The largest timer OTP accepts. GenServer.call/3 sends its request before it
  # arms the timer, so a larger integer raised in the caller only after the
  # Writer had the request, with the outcome unknown to the caller.
  @max_call_timeout 4_294_967_295
  defguardp call_timeout(timeout)
            when timeout == :infinity or
                   (is_integer(timeout) and timeout >= 0 and timeout <= @max_call_timeout)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Append `records` and outbox `items` through the Writer. `timeout` is
  `:infinity` or `0..4_294_967_295` ms here and in `query/3` and
  `checkpoint/5`; any other value raises `FunctionClauseError` before a
  request is sent.
  """
  def append(writer, records, items \\ [], timeout \\ 5_000) when call_timeout(timeout),
    do: GenServer.call(writer, {:append, records, items}, timeout)

  @doc """
  Run `fun.(model)` inside the Writer and reply with its result only, so the
  caller copies the answer and not the replay state. A `fun` that raises,
  throws or exits replies `{:error, :query_failed}`; the Writer keeps its state.
  """
  def query(writer, fun, timeout \\ 5_000) when call_timeout(timeout),
    do: GenServer.call(writer, {:query, fun}, timeout)

  @doc """
  Take a checkpoint of the Writer's model for `stream` at fold `version`,
  `encode` turning the model into bytes, through the `take` function of the
  Writer's `:checkpoint` option (GenServer's 5,000 ms default limit). On a
  Writer started without `:checkpoint` (or with `checkpoint: nil`) it replies
  `{:rejected, :checkpoint_not_configured}` for any stream, and the Writer
  keeps running. On a configured Writer it replies
  `{:rejected, :invalid_stream}` for another stream, and otherwise what
  `take` replies; an indeterminate write stops the Writer, as before.
  """
  def checkpoint(writer, stream, version, encode, timeout \\ 5_000) when call_timeout(timeout),
    do: GenServer.call(writer, {:checkpoint, stream, version, encode}, timeout)

  @impl true
  def init(opts) do
    {module, config} = Keyword.fetch!(opts, :store)

    state = %{
      store: {module, Map.put(Map.new(config), :repair_owner, self())},
      stream: Keyword.fetch!(opts, :stream),
      fold: Keyword.fetch!(opts, :fold),
      limits: Keyword.fetch!(opts, :limits),
      checkpoint: Keyword.get(opts, :checkpoint),
      start: Keyword.get(opts, :start, :replay),
      replay: nil
    }

    with true <- Codec.fold_valid?(state.fold),
         :ok <- checkpoint_option(state.checkpoint),
         :ok <- start_option(state),
         :ok <- reconcile(state.store, state.stream, Keyword.get(opts, :reconcile)),
         {:ok, replay} <- load(state, true),
         :ok <- healthy(replay) do
      {:ok, %{state | replay: replay}}
    else
      false -> {:stop, :invalid_fold}
      :invalid_checkpoint -> {:stop, :invalid_checkpoint}
      :invalid_start -> {:stop, :invalid_start}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:query, fun}, _, state) when is_function(fun, 1) do
    reply =
      try do
        fun.(state.replay.model)
      catch
        _, _ -> {:error, :query_failed}
      end

    {:reply, reply, state}
  end

  def handle_call({:query, _}, _, state), do: {:reply, {:error, :invalid_query}, state}

  def handle_call({:append, records, items}, _, state) do
    expected = elem(state.replay.cursor, 0)
    request = %{stream: state.stream, expected: expected, records: records, outbox: items}

    case Log.preflight(request, state.fold, state.limits) do
      :ok ->
        # A Store without lookup/3 cannot keep keys: it would commit the
        # record and drop its key. A Store that exports lookup/3 but cannot
        # store keys refuses the append itself.
        if keyed?(records) and not keeps_keys?(state.store),
          do: {:reply, {:rejected, :lookup_unsupported}, state},
          else: append_validated(state, expected, records, items)

      rejected ->
        {:reply, rejected, state}
    end
  end

  def handle_call({:checkpoint, _, _, _}, _, %{checkpoint: nil} = state),
    do: {:reply, {:rejected, :checkpoint_not_configured}, state}

  def handle_call({:checkpoint, stream, version, encode}, _, state) do
    if stream == state.stream do
      reply =
        state.checkpoint.take.({state.store, state.replay, state.limits}, stream, version, encode)

      case reply do
        {:indeterminate, info} -> {:stop, {:shutdown, {:indeterminate_write, info}}, reply, state}
        _ -> {:reply, reply, state}
      end
    else
      {:reply, {:rejected, :invalid_stream}, state}
    end
  end

  defp append_validated(state, expected, records, items) do
    nonce = :crypto.strong_rand_bytes(16)

    records =
      Enum.with_index(records, expected + 1)
      |> Enum.map(fn {record, sequence} ->
        {kind, version, payload, key} =
          case record do
            {kind, version, payload} -> {kind, version, payload, nil}
            {_, _, _, _} -> record
          end

        row = %Record{
          stream: state.stream,
          sequence: sequence,
          kind: kind,
          schema_version: version,
          payload: payload,
          nonce: nonce
        }

        row = %{row | digest: Log.digest(row)}
        # The key is an extra map entry on a keyed record only; an unkeyed
        # record is exactly the struct it always was.
        if key == nil, do: row, else: Map.put(row, :lookup_key, key)
      end)

    items =
      Enum.with_index(items, 1)
      |> Enum.map(fn {{destination, payload}, position} ->
        item = %{
          stream: state.stream,
          sequence: expected + length(records),
          position: position,
          destination: destination,
          payload: payload,
          nonce: nonce,
          state: :pending,
          ack_nonce: nil,
          ack_digest: nil,
          idempotency_key: Codec.item_key(state.stream, expected + length(records), position)
        }

        Map.put(item, :digest, Codec.hash(Codec.item_bytes(item)))
      end)

    request = %{
      operation: :append,
      stream: state.stream,
      expected: expected,
      target: expected + length(records),
      nonce: nonce,
      digest: Codec.hash(Enum.map(records, &Log.canonical_bytes/1))
    }

    reply = Store.write(state.store, :append, [state.stream, expected, records, items], request)

    case reply do
      {:committed, revision} ->
        fold = state.fold |> Map.put(:limits, state.limits) |> Map.put(:resume, state.replay)
        replay = Log.replay(records, revision, fold)
        # A head-start Writer never replays a record below its cursor again,
        # so it keeps no identity witnesses: its state stays constant in size.
        replay = if state.start == :head, do: %{replay | seen: %{}}, else: replay

        case healthy(replay) do
          :ok -> {:reply, reply, %{state | replay: replay}}
          {:error, reason} -> {:stop, {:shutdown, reason}, reply, %{state | replay: replay}}
        end

      {:conflict, conflict} ->
        case load(state, false) do
          {:ok, replay} ->
            case healthy(replay) do
              :ok ->
                {:reply, {:conflict, conflict.observed}, %{state | replay: replay}}

              {:error, reason} ->
                {:stop, {:shutdown, reason}, {:conflict, conflict.observed}, state}
            end

          {:error, reason} ->
            {:stop, {:shutdown, reason}, {:conflict, conflict.observed}, state}
        end

      {:rejected, _} ->
        {:reply, reply, state}

      {:indeterminate, info} ->
        {:stop, {:shutdown, {:indeterminate_write, info}}, reply, state}
    end
  end

  defp reconcile(store, stream, request) do
    try do
      reconcile_request(store, stream, request)
    catch
      _, _ -> {:error, {:storage, :unfenced}}
    end
  end

  defp reconcile_request(_, _, nil), do: :ok

  defp reconcile_request(
         store,
         stream,
         %{operation: :append, expected: expected, nonce: nonce, records: records} = request
       ) do
    if Map.get(request, :stream) == stream do
      case Log.confirm(store, stream, expected, nonce, records) do
        {:committed, _} -> :ok
        :superseded -> :ok
        _ -> {:error, {:storage, :unfenced}}
      end
    else
      {:error, {:storage, :unfenced}}
    end
  end

  defp reconcile_request(store, stream, %{operation: operation, stream: stream} = request) do
    result =
      case operation do
        :put_checkpoint -> Log.confirm_checkpoint(store, Map.get(request, :checkpoint, %{}))
        :retain -> Log.confirm_retention(store, request)
        :ack -> Log.confirm_ack(store, request)
        :repair_torn_tail -> Log.confirm_repair(store, request)
        _ -> {:unknown, :unfenced}
      end

    case result do
      {:committed, _} -> :ok
      :superseded -> :ok
      _ -> {:error, {:storage, :unfenced}}
    end
  end

  defp reconcile_request(_, _, _), do: {:error, {:storage, :unfenced}}

  defp load(state, repair?) do
    result =
      with {:ok, head} <- Store.read(state.store, :head, [state.stream]) do
        case state.checkpoint do
          nil when state.start == :head ->
            from_head(state, head)

          nil ->
            read_replay(state, 1, [])

          %{fold_version: version, decode: decode, recover: recover} ->
            recover.(
              state.store,
              state.stream,
              Map.put(state.fold, :limits, state.limits),
              version,
              decode
            )
        end
      end

    case result do
      %{cursor: {_, true, diagnostics}} -> {:error, {:replay_damaged, diagnostics}}
      %{tail: :torn} when repair? -> repair(state)
      %{tail: :torn} -> {:error, {:storage, :unfenced}}
      %{cursor: _} = replay -> {:ok, replay}
      {:error, reason} -> {:error, {:storage, reason}}
    end
  end

  defp repair(state) do
    with {:ok, head} <- Store.read(state.store, :head, [state.stream]),
         {:ok, _,
          %{
            capabilities: %{append_visibility: :staged_uncommitted_tail},
            staged_tail: %{nonce: staged_nonce}
          }} <- Log.read(state.store, state.stream, head.revision + 1, 2) do
      nonce = :crypto.strong_rand_bytes(16)

      request =
        Codec.receipt(
          :repair_torn_tail,
          state.stream,
          head.revision,
          head.revision,
          nonce,
          staged_nonce
        )

      case Store.write(
             state.store,
             :repair_torn_tail,
             [state.stream, head.revision, staged_nonce, nonce],
             request
           ) do
        {:committed, _} -> load(state, false)
        {:conflict, _} -> load(state, false)
        {:indeterminate, info} -> {:error, {:shutdown, {:indeterminate_write, info}}}
        {:rejected, reason} -> {:error, {:storage, reason}}
      end
    else
      {:error, reason} -> {:error, {:storage, reason}}
      _ -> {:error, {:storage, :unfenced}}
    end
  end

  # start: :head reads no record below the head: the replay state starts at
  # the head revision with the fold's initial model. Only the row above the
  # head is read, to find a staged torn tail for repair.
  # The head read and the read above it are two Store calls: when other
  # writers commit between them, the read returns a later head and rows at or
  # below it; when they also retain past the head, the read is pruned. Start
  # from the later head and read above it again, until the two agree, so no
  # committed record is replayed at or below the cursor (where it would look
  # like damage without a witness). After the first read above the head it
  # re-reads at most @head_rereads times, then stops with :unavailable.
  @head_rereads 16

  defp from_head(state, head, rereads \\ @head_rereads) do
    case Log.read(state.store, state.stream, head.revision + 1, 2) do
      {:ok, rows, read_head} when read_head.revision == head.revision ->
        fold = state.fold |> Map.put(:limits, state.limits)

        fold =
          Map.put(fold, :resume, %{
            model: fold.initial,
            cursor: {head.revision, false, []},
            seen: %{}
          })

        Log.replay(rows, read_head, fold)

      {:ok, _rows, read_head} ->
        reread(state, {:ok, read_head}, rereads)

      {:error, {:pruned, low}} when low > head.revision ->
        reread(state, Store.read(state.store, :head, [state.stream]), rereads)

      other ->
        other
    end
  end

  defp reread(_state, _head, 0), do: {:error, :unavailable}
  defp reread(state, {:ok, head}, rereads), do: from_head(state, head, rereads - 1)
  defp reread(_state, other, _rereads), do: other

  # A stream longer than this many full 1,000-row pages is refused with
  # :replay_too_long, a deterministic bound that is never reported as the
  # transient :unavailable.
  @max_replay_pages 10_000

  defp read_replay(state, from, acc, pages \\ @max_replay_pages)
  defp read_replay(_state, _from, _acc, 0), do: {:error, :replay_too_long}

  defp read_replay(state, from, acc, pages) do
    with {:ok, rows, head} <- Log.read(state.store, state.stream, from, 1_000) do
      last =
        Enum.reduce(rows, from - 1, fn row, seq ->
          if is_map(row) and is_integer(Map.get(row, :sequence)),
            do: max(seq, row.sequence),
            else: seq
        end)

      # Pages are kept newest first and joined once: acc ++ rows per page
      # copied the whole prefix each time (#1125).
      if length(rows) == 1_000 and last >= from and last <= head.revision,
        do: read_replay(state, last + 1, [rows | acc], pages - 1),
        else:
          Log.replay(
            [rows | acc] |> Enum.reverse() |> Enum.concat(),
            head,
            state.fold |> Map.delete(:resume) |> Map.put(:limits, state.limits)
          )
    end
  end

  # The :checkpoint option names its recover/5 and take/4 functions
  # (normally &Elzoo.Checkpoint.recover/5 and &Elzoo.Checkpoint.take/4);
  # any other value, the older two-key shape included, stops init.
  defp checkpoint_option(nil), do: :ok

  defp checkpoint_option(%{fold_version: version, decode: decode, recover: recover, take: take})
       when is_function(decode, 1) and
              is_function(recover, 5) and is_function(take, 4) do
    # The fold version a checkpoint can hold: 1..2,147,483,647.
    if Codec.small_uint?(version), do: :ok, else: :invalid_checkpoint
  end

  defp checkpoint_option(_), do: :invalid_checkpoint

  defp keyed?(records), do: Enum.any?(records, &match?({_, _, _, _}, &1))

  defp keeps_keys?({module, _}),
    do: Code.ensure_loaded?(module) and function_exported?(module, :lookup, 3)

  defp start_option(%{start: :replay}), do: :ok
  defp start_option(%{start: :head, checkpoint: nil}), do: :ok
  defp start_option(_), do: :invalid_start

  defp healthy(%{cursor: {_, false, _}}), do: :ok
  defp healthy(%{cursor: {_, true, diagnostics}}), do: {:error, {:replay_damaged, diagnostics}}
end
