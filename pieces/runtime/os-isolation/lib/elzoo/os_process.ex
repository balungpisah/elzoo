# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess do
  @moduledoc """
  OS-process Adapter: run one external command per request with bounded concurrency,
  an absolute deadline and group-scoped termination performed by erlexec's port program.

  The Adapter never sends a signal itself. erlexec spawns the command as a process-group
  leader, enforces the deadline (SIGTERM to the group, then SIGKILL after `grace_s`),
  stops the group when the owning BEAM process dies or the VM exits, and reports the
  leader's wait status. Elzoo owns admission, the bounded queue, the deadline conversion,
  the output bound, the group observation with `pgrep` and the result schema.
  A termination the provider performs on request (cancel, owner death) is reported as
  `unknown`, because the provider masks the ending signal on those paths.
  """
  use Supervisor
  alias Elzoo.OsProcess.{Adapter, Config, OwnersSup, QueueHeir, Result}

  @type result :: map()

  @doc "Start one Adapter instance (a supervisor). See `Elzoo.OsProcess.Config` for options."
  def start_link(opts) do
    with {:ok, config} <- Config.validate(opts) do
      case config.name do
        nil -> Supervisor.start_link(__MODULE__, config)
        name -> Supervisor.start_link(__MODULE__, config, name: name)
      end
    end
  end

  @impl true
  def init(config) do
    tid = :ets.new(:elzoo_os_process_runs, [:set, :public, read_concurrency: true])
    {:ok, queue_heir} = QueueHeir.start_link()
    config = %{config | tid: tid, queue_heir: queue_heir}

    children = [
      Supervisor.child_spec({OwnersSup, queue_heir}, id: DynamicSupervisor),
      {Adapter, config}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Submit one command. Returns `{:ok, ref}` or `{:error, {:invalid_spec, field}}`.
  The result arrives as `{Elzoo.OsProcess, ref, result}` in the caller's mailbox.
  """
  def submit(sup, spec, opts) do
    case GenServer.call(adapter(sup), {:submit, spec, opts, self()}, :infinity) do
      {:ok, ref, _bounds} -> {:ok, ref}
      other -> other
    end
  end

  @doc """
  Submit and wait for the result: `{:ok, result}` or `{:error, reason}`.

  The wait is derived from the request: queue timeout + the admitted run limit (time to
  `deadline_unix_ms`, capped by `max_run_ms`) + the instance's grace and observation bounds
  + 5 s. A caller may shorten it with `await_ms` (`:infinity` or an integer of
  0..4_294_967_295 milliseconds; another value is `{:error, {:invalid_spec, :await_ms}}`
  before any submit); when the wait ends first, the run is
  cancelled (acceptance only) and `{:error, {:no_result, ref}}` is returned; the late result
  message `{Elzoo.OsProcess, ref, result}` still arrives and must be consumed or ignored.
  Declared residual: an owner killed between retiring its run as finished and sending the
  result sends nothing, so the wait ends with `{:error, {:no_result, ref}}` and no late
  message arrives.
  """
  def run(sup, spec, opts) do
    # await_ms is checked before the submit: an invalid one dispatches no command.
    with :ok <- validate_await(opts),
         adapter = adapter(sup),
         {:ok, ref, bounds} <- GenServer.call(adapter, {:submit, spec, opts, self()}, :infinity) do
      bound =
        case Keyword.get(opts, :await_ms) do
          nil -> await_bound(bounds, opts)
          await_ms -> await_ms
        end

      receive do
        {__MODULE__, ^ref, result} -> {:ok, result}
      after
        bound ->
          cancel_result = cancel_best_effort(sup, ref)

          receive do
            {__MODULE__, ^ref, result}
            when not (cancel_result == {:ok, :requested} and
                          result == %{status: :rejected, reason: :cancelled}) ->
              {:ok, result}
          after
            0 -> {:error, {:no_result, ref}}
          end
      end
    end
  end

  defp cancel_best_effort(sup, ref) do
    case adapter(sup) do
      pid when is_pid(pid) -> GenServer.call(pid, {:cancel, ref}, :infinity)
      _ -> :ok
    end
  catch
    # Best-effort cancellation during run/3 timeout: any Adapter crash or supervisor shutdown
    # (including nested exit reasons such as {:noproc, {GenServer, :call, ...}}) must not exit
    # the caller before checking the mailbox and returning {:error, {:no_result, ref}}.
    :exit, _ -> :ok
  end

  # nil (absent), :infinity or an integer of 0..4_294_967_295 milliseconds. Options that
  # are not a keyword list are refused by the submit.
  defp validate_await(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      case Keyword.get(opts, :await_ms) do
        nil -> :ok
        :infinity -> :ok
        ms when is_integer(ms) and ms >= 0 and ms <= 4_294_967_295 -> :ok
        _ -> {:error, {:invalid_spec, :await_ms}}
      end
    else
      :ok
    end
  end

  defp await_bound(bounds, opts) do
    now_unix = Map.get_lazy(bounds, :now_unix_ms, fn -> System.os_time(:millisecond) end)

    run_limit =
      [
        opts[:max_run_ms],
        opts[:deadline_unix_ms] && max(opts[:deadline_unix_ms] - now_unix, 0)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.min(fn -> 0 end)

    min(
      bounds.queue_timeout_ms + run_limit + bounds.grace_ms + bounds.observe_timeout_ms + 5_000,
      4_294_967_295
    )
  end

  @doc "Request termination of a queued or running command. Acceptance, not application."
  def cancel(sup, ref), do: GenServer.call(adapter(sup), {:cancel, ref}, :infinity)

  @doc "Inspection of one run: `%{status, os_pid, owner}` or `nil`."
  def info(sup, ref) when is_reference(ref) do
    with pid when is_pid(pid) <- adapter(sup),
         tid when tid != nil <- GenServer.call(pid, :tid),
         [{^ref, owner, _submitter, os_pid, status}] <- :ets.lookup(tid, ref) do
      %{status: status, os_pid: os_pid, owner: owner}
    else
      _ -> nil
    end
  end

  def info(_sup, _ref), do: nil

  @doc "Inspection: `%{in_flight, queued, capacity}`. Not telemetry."
  def snapshot(sup), do: GenServer.call(adapter(sup), :snapshot)

  @doc "The instance's time bounds used by `run/3`: `%{queue_timeout_ms, grace_ms, observe_timeout_ms}`."
  def bounds(sup), do: GenServer.call(adapter(sup), :bounds)

  @doc "Map an Adapter result to the core/envelope delivery result; see `Elzoo.OsProcess.Result`."
  defdelegate to_delivery_result(result, request), to: Result

  @doc false
  def adapter(sup) do
    sup
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {Adapter, pid, _, _} when is_pid(pid) -> pid
      _ -> nil
    end)
  end
end
