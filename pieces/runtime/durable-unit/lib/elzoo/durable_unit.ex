# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.DurableUnit do
  @moduledoc "Input-before-transition Unit with retained identities and committed outbox offers."
  use GenServer, restart: :transient
  # The bound of every Writer call that no caller limits: GenServer's default.
  @writer_timeout 5_000
  alias Elzoo.{Checkpoint, Outbox}
  alias Elzoo.DurableLog.{Codec, Store, Writer}

  @writer_stop_grace_ms 500
  @allowed_options [
    :name,
    :operator,
    :store,
    :stream,
    :offer,
    :retention_count,
    :max_record_bytes,
    :max_checkpoint_bytes,
    :on_transition_failure,
    :checkpoint_every
  ]

  def start_link(opts) do
    if valid_keyword_opts?(opts, @allowed_options) and valid_server_name?(opts),
      do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name])),
      else: {:error, :invalid_options}
  end

  defp valid_server_name?(opts) do
    case Keyword.fetch(opts, :name) do
      :error -> true
      {:ok, nil} -> true
      {:ok, name} when is_atom(name) and not is_boolean(name) -> true
      {:ok, {:global, _}} -> true
      {:ok, {:via, mod, _}} when is_atom(mod) and mod not in [nil, true, false] -> true
      _ -> false
    end
  end

  def step(server, input_id, input), do: GenServer.call(server, {:step, input_id, input})

  @doc """
  Like `step/3`, with a call limit: `timeout` (milliseconds or `:infinity`)
  bounds this call and also each of the Unit's own Writer calls for this
  step. Only the bound moves: an exit of a Writer call is still
  `{:indeterminate, :storage_unknown}`, and an exit of this call is uncertain.
  """
  def step(server, input_id, input, timeout)
      when timeout == :infinity or (is_integer(timeout) and timeout >= 0),
      do: GenServer.call(server, {:step, input_id, input, timeout}, timeout)

  def snapshot(server), do: GenServer.call(server, :snapshot)

  @doc "Like `snapshot/1`, with a call limit (milliseconds or `:infinity`)."
  def snapshot(server, timeout)
      when timeout == :infinity or (is_integer(timeout) and timeout >= 0),
      do: GenServer.call(server, :snapshot, timeout)

  def checkpoint(server), do: GenServer.call(server, :checkpoint)
  def offer_pending(server), do: GenServer.call(server, :offer_pending)

  def limits(opts) do
    %{
      max_batch_size: 1,
      max_record_bytes: Keyword.fetch!(opts, :max_record_bytes),
      max_checkpoint_bytes: Keyword.fetch!(opts, :max_checkpoint_bytes)
    }
  end

  @doc "Lookup key written for the first occurrence of an input ID on stores that support lookup/3."
  def input_lookup_key(id) when is_binary(id), do: "in:" <> id

  def fold(opts) do
    {_, _, initial} = Keyword.fetch!(opts, :operator)
    retention = Keyword.fetch!(opts, :retention_count)

    %{
      initial: %{state: initial, pending: nil, completed: []},
      kinds: %{
        "input" => :state_bearing,
        "result" => :state_bearing,
        "rejected" => :state_bearing
      },
      versions: [1],
      destinations: ["outputs"],
      reduce: fn model, kind, 1, bytes ->
        case {kind, decode(bytes), model.pending} do
          {"input", {id, input}, nil} ->
            true = input_id?(id) and not List.keymember?(model.completed, id, 0)
            %{model | pending: {id, input}}

          {"result", {id, next}, {id, input}} ->
            completed = Enum.take(model.completed ++ [{id, digest(input), :applied}], -retention)
            %{model | state: next, pending: nil, completed: completed}

          {"rejected", {id, _reason}, {id, input}} ->
            completed = Enum.take(model.completed ++ [{id, digest(input), :rejected}], -retention)
            %{model | pending: nil, completed: completed}
        end
      end
    }
  end

  # start_link/1 returns once the options are valid. Recovery runs in the started Unit, in
  # handle_continue/2, before any call or input is handled, so a supervisor's start or stop of
  # a recovering Unit does not wait for its pattern step.
  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    case validate_options(opts) do
      :ok -> {:ok, %{opts: opts, writer: nil}, {:continue, :recover}}
      {:error, :invalid_options} -> {:stop, :invalid_options}
    end
  catch
    _, _ -> {:stop, {:shutdown, :durable_unit_recovery_failed}}
  end

  # The recovery that init/1 did before, in the same order and with the same results. A failure
  # is the Unit's exit with the same {:shutdown, reason}, so a transient child is not restarted.
  @impl true
  def handle_continue(:recover, %{opts: opts} = state) do
    with {:ok, writer} <-
           Writer.start_link(
             store: Keyword.fetch!(opts, :store),
             stream: Keyword.fetch!(opts, :stream),
             fold: fold(opts),
             limits: limits(opts),
             checkpoint: %{
               fold_version: 1,
               decode: fn bytes -> {:ok, decode(bytes)} end,
               recover: &Checkpoint.recover/5,
               take: &Checkpoint.take/4
             }
           ) do
      store = Keyword.fetch!(opts, :store)
      stream = Keyword.fetch!(opts, :stream)

      state = %{
        writer: writer,
        store: store,
        stream: stream,
        operator: Keyword.fetch!(opts, :operator),
        max_record_bytes: Keyword.fetch!(opts, :max_record_bytes),
        offer: Keyword.fetch!(opts, :offer),
        on_transition_failure: Keyword.get(opts, :on_transition_failure, :stop),
        checkpoint_every: Keyword.get(opts, :checkpoint_every),
        applied_since_checkpoint: 0,
        lookup_supported?: lookup_supported?(store, stream),
        model: model(writer)
      }

      case finish_pending(state) do
        {:ok, _outcome, state} ->
          offer_pass(state)
          {:noreply, state}

        {:stop, reason, _, state} ->
          {:stop, {:shutdown, reason}, state}
      end
    else
      _ -> {:stop, {:shutdown, :durable_unit_recovery_failed}, state}
    end
  catch
    _, _ -> {:stop, {:shutdown, :durable_unit_recovery_failed}, state}
  end

  @impl true
  def handle_call(:snapshot, _, state), do: {:reply, state.model.state, state}
  def handle_call(:offer_pending, _, state), do: {:reply, offer_pass(state), state}

  def handle_call(:checkpoint, _, state) do
    case writer_call(fn -> Checkpoint.take(state.writer, state.stream, 1, &encode/1) end) do
      {:indeterminate, info} ->
        {:stop, {:shutdown, :durable_unit_indeterminate}, {:indeterminate, info}, state}

      reply ->
        {:reply, reply, state}
    end
  end

  def handle_call({:step, id, input}, from, state),
    do: handle_call({:step, id, input, @writer_timeout}, from, state)

  def handle_call({:step, id, input, timeout}, _, state) do
    case intake(state, id, input, timeout) do
      {:ok, reply, state} -> {:reply, reply, state}
      {:stop, reason, reply, state} -> {:stop, {:shutdown, reason}, reply, state}
    end
  end

  @impl true
  def handle_info({:durable_unit_input, id, input}, state) do
    case intake(state, id, input, @writer_timeout) do
      {:ok, _, state} -> {:noreply, state}
      {:stop, reason, _, state} -> {:stop, {:shutdown, reason}, state}
    end
  end

  def handle_info({:EXIT, writer, _}, %{writer: writer} = state),
    do: {:stop, {:shutdown, :durable_unit_indeterminate}, state}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state), do: stop_writer(state)

  defp intake(state, id, input, timeout) do
    bytes = encode({id, input})

    cond do
      not input_id?(id) ->
        {:ok, {:error, :invalid_input}, state}

      byte_size(bytes) > state.max_record_bytes ->
        {:ok, {:error, :input_too_large}, state}

      true ->
        case List.keyfind(state.model.completed, id, 0) do
          nil ->
            case append_input(state, id, bytes, timeout) do
              {:ok, state} ->
                case finish_pending(state, timeout) do
                  {:ok, :applied, state} ->
                    offer_pass(state)
                    maybe_checkpoint(state, {:ok, :applied}, timeout)

                  # Only applied transitions count toward checkpoint_every.
                  {:ok, :quarantined, state} ->
                    {:ok, {:error, :durable_unit_transition_failed}, state}

                  stopped ->
                    stopped
                end

              {:stop, :durable_unit_storage_rejected, reply, state} ->
                {:ok, reply, state}

              stopped ->
                stopped
            end

          completed ->
            {:ok, completed_reply(completed, digest(input)), state}
        end
    end
  end

  # A retained input ID answers by its recorded outcome; a different input is a collision.
  # A checkpoint taken before outcomes were recorded holds {id, digest}: an applied result.
  defp completed_reply({id, hash}, input_hash),
    do: completed_reply({id, hash, :applied}, input_hash)

  defp completed_reply({_, hash, _}, input_hash) when hash != input_hash,
    do: {:error, :input_id_conflict}

  defp completed_reply({_, _, :applied}, _), do: {:ok, :duplicate}
  defp completed_reply({_, _, :rejected}, _), do: {:error, :durable_unit_transition_failed}

  defp append_input(state, id, bytes, timeout) do
    if state.lookup_supported? do
      case append_record(state, {"input", 1, bytes, input_lookup_key(id)}, [], timeout) do
        {:stop, :durable_unit_storage_rejected, {:error, {:rejected, :duplicate_lookup_key}}, state} ->
          # Evicted input ID re-applied: the first occurrence keeps the lookup key.
          append_record(state, {"input", 1, bytes}, [], timeout)

        {:stop, :durable_unit_storage_rejected, {:error, {:rejected, :lookup_unsupported}}, state} ->
          append_record(%{state | lookup_supported?: false}, {"input", 1, bytes}, [], timeout)

        other ->
          other
      end
    else
      append_record(state, {"input", 1, bytes}, [], timeout)
    end
  end

  defp finish_pending(state, timeout \\ @writer_timeout)
  defp finish_pending(%{model: %{pending: nil}} = state, _timeout), do: {:ok, :idle, state}

  defp finish_pending(state, timeout) do
    case transition(state) do
      {:ok, result, items} ->
        case append(state, "result", result, items, timeout) do
          {:ok, state} -> {:ok, :applied, state}
          stopped -> stopped
        end

      :error ->
        if state.on_transition_failure == :quarantine do
          {id, _input} = state.model.pending
          rejected = encode({id, :transition_failed})

          if byte_size(rejected) <= state.max_record_bytes do
            case append(state, "rejected", rejected, [], timeout) do
              {:ok, state} -> {:ok, :quarantined, state}
              stopped -> stopped
            end
          else
            failure(state, :durable_unit_transition_failed)
          end
        else
          failure(state, :durable_unit_transition_failed)
        end
    end
  end

  defp maybe_checkpoint(%{checkpoint_every: nil} = state, reply, _timeout), do: {:ok, reply, state}

  defp maybe_checkpoint(state, reply, timeout) do
    count = state.applied_since_checkpoint + 1

    if count >= state.checkpoint_every do
      case writer_call(fn ->
             Checkpoint.take(state.writer, state.stream, 1, &encode/1, timeout)
           end) do
        {:indeterminate, info} ->
          {:stop, :durable_unit_indeterminate, {:indeterminate, info},
           %{state | applied_since_checkpoint: 0}}

        _ ->
          {:ok, reply, %{state | applied_since_checkpoint: 0}}
      end
    else
      {:ok, reply, %{state | applied_since_checkpoint: count}}
    end
  end

  defp transition(state) do
    {module, function, _} = state.operator
    {id, input} = state.model.pending
    {:Transition, next, output} = apply(module, function, [state.model.state, input])
    result = encode({id, next})

    items =
      case output do
        :none -> []
        {:some, value} -> [{"outputs", encode(value)}]
      end

    if byte_size(result) <= state.max_record_bytes and
         Enum.all?(items, fn {_, bytes} -> byte_size(bytes) <= state.max_record_bytes end),
       do: {:ok, result, items},
       else: :error
  catch
    _, _ -> :error
  end

  defp append(state, kind, bytes, items, timeout),
    do: append_record(state, {kind, 1, bytes}, items, timeout)

  defp append_record(state, record, items, timeout) do
    case writer_call(fn ->
           with {:committed, _} <-
                  Writer.append(state.writer, [record], items, timeout) do
             {:ok, model(state.writer, timeout)}
           end
         end) do
      {:ok, model} ->
        {:ok, %{state | model: model}}

      {:conflict, _} ->
        failure(state, :durable_unit_conflict)

      {:rejected, reason} ->
        {:stop, :durable_unit_storage_rejected, {:error, {:rejected, reason}}, state}

      {:indeterminate, info} ->
        {:stop, :durable_unit_indeterminate, {:indeterminate, info}, state}
    end
  end

  defp lookup_supported?(store, stream) do
    if keeps_keys?(store) do
      case Store.read(store, :lookup, [stream, "__elzoo_du_probe__"]) do
        {:error, :lookup_unsupported} -> false
        _ -> true
      end
    else
      false
    end
  end

  defp keeps_keys?({module, _}),
    do: Code.ensure_loaded?(module) and function_exported?(module, :lookup, 3)

  # The model only, not the Writer's cursor or seen index. A query that fails
  # inside the Writer is a failed read like an exit of the call: init maps it
  # to a recovery failure and writer_call/1 to {:indeterminate, :storage_unknown}.
  defp model(writer, timeout \\ @writer_timeout) do
    case Writer.query(writer, & &1, timeout) do
      {:error, :query_failed} -> exit(:query_failed)
      model -> model
    end
  end

  defp writer_call(call) do
    call.()
  catch
    :exit, _ -> {:indeterminate, :storage_unknown}
  end

  defp failure(state, reason), do: {:stop, reason, {:error, reason}, state}

  defp offer_pass(state) do
    case Outbox.pending(state.store, state.stream, 64) do
      {:ok, items} ->
        Enum.reduce_while(items, {:ok, 0}, fn item, {:ok, count} ->
          # Stores may return maps; callers always receive the existing Item type.
          case state.offer.(struct!(Outbox.Item, Map.delete(item, :__struct__))) do
            :ok -> {:cont, {:ok, count + 1}}
            _ -> {:halt, {:error, :offer_unavailable}}
          end
        end)

      _ ->
        {:error, :offer_unavailable}
    end
  catch
    _, _ -> {:error, :offer_unavailable}
  end

  # Recovery may end before a Writer has started.
  defp stop_writer(%{writer: nil}), do: :ok

  defp stop_writer(%{writer: writer}) when is_pid(writer) do
    ref = Process.monitor(writer)
    Process.exit(writer, :shutdown)

    receive do
      {:DOWN, ^ref, :process, ^writer, _reason} ->
        :ok
    after
      @writer_stop_grace_ms ->
        Process.exit(writer, :kill)

        receive do
          {:DOWN, ^ref, :process, ^writer, _reason} -> :ok
        end
    end
  end

  defp validate_options(opts) do
    true = valid_keyword_opts?(opts, @allowed_options) and valid_server_name?(opts)
    {module, function, _} = Keyword.fetch!(opts, :operator)
    {store, _} = Keyword.fetch!(opts, :store)
    on_failure = Keyword.get(opts, :on_transition_failure, :stop)
    checkpoint_every = Keyword.get(opts, :checkpoint_every)

    if plain_atom?(module) and plain_atom?(function) and plain_atom?(store) and
         Codec.stream?(Keyword.fetch!(opts, :stream)) and
         is_function(Keyword.fetch!(opts, :offer), 1) and
         on_failure in [:stop, :quarantine] and
         (checkpoint_every == nil or (is_integer(checkpoint_every) and checkpoint_every > 0)) and
         Enum.all?([:retention_count, :max_record_bytes, :max_checkpoint_bytes], fn key ->
           value = Keyword.fetch!(opts, key)
           is_integer(value) and value > 0
         end),
       do: :ok,
       else: {:error, :invalid_options}
  catch
    _, _ -> {:error, :invalid_options}
  end

  defp valid_keyword_opts?(opts, allowed) do
    is_list(opts) and proper_list?(opts) and Keyword.keyword?(opts) and
      unique_keys?(opts) and Enum.all?(Keyword.keys(opts), &(&1 in allowed))
  end

  defp unique_keys?(opts) do
    keys = Keyword.keys(opts)
    length(keys) == length(Enum.uniq(keys))
  end

  defp plain_atom?(term), do: is_atom(term) and term not in [nil, true, false]

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

  defp input_id?(id), do: Codec.text?(id) and byte_size(id) in 1..160
  defp digest(input), do: :crypto.hash(:sha256, encode(input))
  defp encode(term), do: :erlang.term_to_binary({1, term}, [:deterministic, {:minor_version, 2}])

  defp decode(bytes) do
    {1, term} = :erlang.binary_to_term(bytes, [:safe])
    term
  end
end
