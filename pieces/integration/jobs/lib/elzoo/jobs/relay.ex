# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Jobs.Relay do
  @moduledoc """
  Polls one ELZ-009 outbox stream with the unchanged single-stream
  `Elzoo.Outbox.pending/3` and hands each pending item to `handle`.
  `handle` returns `:done` (the item is acked), `{:skip, reason}` (left
  pending) or `{:dead_letter, reason}`. A dead-lettered item, or a skip whose
  atom reason is listed in `dead_letter_reasons`, is acked only after the
  `dead_letter` sink returned `:ok`; without a sink, or when the sink fails,
  it stays pending and is reported as `{:skip, {:dead_letter, reason}}`
  (`:no_dead_letter_sink` without a sink). A skipped item does not stop the
  pass: later items of the same page are still handled. Because `pending/3`
  returns the oldest `limit` items and has no offset, a full page of
  permanently skipped items blocks later items (stated limit). A pass that
  makes no progress backs off exponentially up to `max_backoff_ms`. Delivery to
  `handle` is at-least-once.

  Config (construction time, fixed): `store`, `stream`, `handle`, `limit`,
  `interval_ms` (`:manual` disables the timer), `max_backoff_ms`,
  `dead_letter` (arity-2 sink) and `dead_letter_reasons` (atoms; a non-empty
  list without a `dead_letter` sink is refused at start). Control: OTP
  start/stop only.
  """
  use GenServer
  import Bitwise, only: [bsl: 2]
  alias Elzoo.Outbox

  @max_backoff_exp 10

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Run one pass now; returns `{:ok, %{acked: keys, skipped: [{key, reason}], dead_lettered: [{key, reason}]}}` or `{:error, reason}`."
  def run_once(relay, timeout \\ 15_000), do: GenServer.call(relay, :run_once, timeout)

  @max_timer_ms 4_294_967_295

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    interval = Keyword.get(opts, :interval_ms, 1_000)

    default_max_backoff =
      if is_integer(interval) and interval > 0,
        do: min(max(interval * 16, 30_000), @max_timer_ms),
        else: nil

    max_backoff = Keyword.get(opts, :max_backoff_ms, default_max_backoff)
    dead_letter = Keyword.get(opts, :dead_letter)
    dead_letter_reasons = Keyword.get(opts, :dead_letter_reasons, [])

    state = %{
      store: Keyword.fetch!(opts, :store),
      stream: Keyword.fetch!(opts, :stream),
      handle: Keyword.fetch!(opts, :handle),
      limit: Keyword.get(opts, :limit, 100),
      interval: interval,
      max_backoff: max_backoff,
      dead_letter: dead_letter,
      dead_letter_reasons: dead_letter_reasons,
      failures: 0
    }

    if valid_options?(state) do
      {:ok, schedule(state)}
    else
      {:stop, :invalid_options}
    end
  end

  defp valid_options?(state) do
    is_function(state.handle, 1) and
      is_integer(state.limit) and state.limit > 0 and
      (is_nil(state.dead_letter) or is_function(state.dead_letter, 2)) and
      is_list(state.dead_letter_reasons) and not List.improper?(state.dead_letter_reasons) and
      Enum.all?(state.dead_letter_reasons, &is_atom/1) and
      (state.dead_letter_reasons == [] or is_function(state.dead_letter, 2)) and
      (state.interval == :manual or
         (is_integer(state.interval) and state.interval in 1..@max_timer_ms and
            is_integer(state.max_backoff) and state.max_backoff in state.interval..@max_timer_ms))
  end

  @impl true
  def handle_call(:run_once, _, state) do
    {result, next_state} = run_pass(state)
    {:reply, result, next_state}
  end

  @impl true
  def handle_info(:tick, state) do
    {_result, next_state} = run_pass(state)
    {:noreply, schedule(next_state)}
  end

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  # `handle` and `dead_letter` run in this process, so a reply they stopped
  # waiting for, a monitor's :DOWN or any other term can arrive here later.
  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(%{interval: :manual} = state), do: state

  defp schedule(state) do
    Process.send_after(self(), :tick, next_delay(state))
    state
  end

  defp next_delay(%{failures: 0, interval: interval}), do: interval

  defp next_delay(%{failures: n, interval: interval, max_backoff: max_backoff}) do
    min(max_backoff, interval * bsl(1, min(n, @max_backoff_exp)))
  end

  defp run_pass(state) do
    started = System.monotonic_time()
    result = pass(state)
    duration = System.monotonic_time() - started
    emit_pass(result, duration)

    next_failures =
      case result do
        {:error, _} ->
          min(state.failures + 1, @max_backoff_exp)

        {:ok, %{acked: [], dead_lettered: [], skipped: [_ | _]}} ->
          min(state.failures + 1, @max_backoff_exp)

        {:ok, _} ->
          0
      end

    {result, %{state | failures: next_failures}}
  end

  defp pass(state) do
    case Outbox.pending(state.store, state.stream, state.limit) do
      {:ok, items} ->
        {outcomes_rev, ack_pairs_rev} =
          Enum.reduce(items, {[], []}, fn item, {outcomes, acks} ->
            case classify(state, item) do
              :done ->
                nonce = :crypto.strong_rand_bytes(16)
                {[{:done, item.idempotency_key} | outcomes], [{item.idempotency_key, nonce} | acks]}

              {:dead_letter, reason} ->
                case deliver_dead_letter(state, item, reason) do
                  :ok ->
                    nonce = :crypto.strong_rand_bytes(16)

                    {[{:dead_letter, item.idempotency_key, reason} | outcomes],
                     [{item.idempotency_key, nonce} | acks]}

                  {:error, dl_reason} ->
                    {[{:skip, item.idempotency_key, {:dead_letter, dl_reason}} | outcomes], acks}
                end

              {:skip, reason} ->
                {[{:skip, item.idempotency_key, reason} | outcomes], acks}
            end
          end)

        ack_results = Outbox.ack_batch(state.store, Enum.reverse(ack_pairs_rev))

        {acked_rev, skipped_rev, dl_rev} =
          outcomes_rev
          |> Enum.reverse()
          |> Enum.reduce({[], [], []}, fn
            {:done, key}, {a, s, d} ->
              case Map.fetch!(ack_results, key) do
                {:committed, _} -> {[key | a], s, d}
                other -> {a, [{key, {:ack, other}} | s], d}
              end

            {:dead_letter, key, reason}, {a, s, d} ->
              case Map.fetch!(ack_results, key) do
                {:committed, _} ->
                  emit_dead_letter(reason)
                  {a, s, [{key, reason} | d]}

                other ->
                  {a, [{key, {:ack, other}} | s], d}
              end

            {:skip, key, reason}, {a, s, d} ->
              {a, [{key, reason} | s], d}
          end)

        {:ok,
         %{
           acked: Enum.reverse(acked_rev),
           skipped: Enum.reverse(skipped_rev),
           dead_lettered: Enum.reverse(dl_rev)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp classify(state, item) do
    case safe(state.handle, item) do
      {:skip, reason} when is_atom(reason) ->
        if reason in state.dead_letter_reasons, do: {:dead_letter, reason}, else: {:skip, reason}

      other ->
        other
    end
  end

  # No sink: never ack (an ack would drop the item); it stays pending.
  defp deliver_dead_letter(%{dead_letter: nil}, _item, _reason),
    do: {:error, :no_dead_letter_sink}

  defp deliver_dead_letter(%{dead_letter: fun}, item, reason) do
    case fun.(item, reason) do
      :ok -> :ok
      {:error, err} -> {:error, err}
      other -> {:error, {:invalid_dead_letter_result, other}}
    end
  rescue
    exception -> {:error, {:exception, exception.__struct__}}
  catch
    kind, _ -> {:error, {:caught, kind}}
  end

  defp safe(handle, item) do
    case handle.(item) do
      :done -> :done
      {:skip, reason} -> {:skip, reason}
      {:dead_letter, reason} -> {:dead_letter, reason}
      other -> {:skip, {:invalid_handle_result, other}}
    end
  rescue
    exception -> {:skip, {:exception, exception.__struct__}}
  catch
    kind, _ -> {:skip, {:caught, kind}}
  end

  defp emit_pass({:ok, %{acked: a, skipped: s, dead_lettered: d}}, duration) do
    :telemetry.execute(
      [:elzoo, :jobs, :relay, :pass],
      %{duration: duration, acked: length(a), skipped: length(s), dead_lettered: length(d)},
      %{outcome: :ok}
    )
  end

  defp emit_pass({:error, _}, duration) do
    :telemetry.execute(
      [:elzoo, :jobs, :relay, :pass],
      %{duration: duration, acked: 0, skipped: 0, dead_lettered: 0},
      %{outcome: :error}
    )
  end

  defp emit_dead_letter(reason) do
    :telemetry.execute(
      [:elzoo, :jobs, :relay, :dead_letter],
      %{count: 1},
      %{reason: bounded_reason(reason)}
    )
  end

  defp bounded_reason(reason) when is_atom(reason), do: reason
  defp bounded_reason(_), do: :other
end
