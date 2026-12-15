# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcessTest do
  @moduledoc """
  Real-process scenarios for runtime/os-isolation through erlexec 2.6.0. Row IDs refer to the
  transition table in the Piece README. Group death is asserted by this test's own `pgrep -g`.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Elzoo.OsProcess

  @sh "/bin/sh"
  @fixture Path.join(__DIR__, "os_process_fixture.sh")
  @pgrep System.find_executable("pgrep")
  @kill System.find_executable("kill")
  @moduletag timeout: 60_000

  setup_all do
    :ok = Elzoo.OsProcess.Provider.ensure_started()
    :ok
  end

  defp start(opts \\ []) do
    defaults = [
      max_concurrent: 2,
      queue_limit: 2,
      queue_timeout_ms: 2_000,
      grace_s: 1,
      observe_timeout_ms: 2_000
    ]

    start_supervised!({OsProcess, Keyword.merge(defaults, opts)}, id: make_ref())
  end

  defp spec(mode, args \\ [], extra \\ %{}),
    do: Map.merge(%{executable: @sh, args: [@fixture, mode | Enum.map(args, &to_string/1)]}, extra)

  defp result(ref, timeout \\ 20_000) do
    receive do
      {OsProcess, ^ref, result} -> result
    after
      timeout -> flunk("no result for #{inspect(ref)} within #{timeout} ms")
    end
  end

  defp members(os_pid) do
    case System.cmd(@pgrep, ["-g", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split("\n", trim: true) |> Enum.map(&String.to_integer/1)
      {_, 1} -> []
    end
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      if fun.(),
        do: :ok,
        else:
          (
            Process.sleep(25)
            :wait
          )
    end)
    |> Enum.find(fn r -> r == :ok or System.monotonic_time(:millisecond) >= deadline end)
  end

  defp wait_empty(os_pid, timeout_ms \\ 4_000),
    do: wait_until(fn -> members(os_pid) == [] end, timeout_ms)

  defp kill_group(os_pid),
    do: System.cmd(@kill, ["-s", "KILL", "--", "-#{os_pid}"], stderr_to_stdout: true)

  defp kill_pid(pid), do: System.cmd(@kill, ["-s", "KILL", "#{pid}"], stderr_to_stdout: true)

  # Only this VM's port program: its OS pid comes from the provider server's Port, never from a
  # name match or Linux-only /proc walk, so it works on both macOS and Linux.
  defp exec_port_pid do
    port = :sys.get_state(:exec) |> elem(1)
    {:os_pid, pid} = :erlang.port_info(port, :os_pid)
    pid
  end

  defp os_pid_of(sup, ref),
    do:
      wait_until(fn -> match?(%{os_pid: p} when is_integer(p), OsProcess.info(sup, ref)) end, 5_000) &&
        OsProcess.info(sup, ref).os_pid

  defp tmp_script(name, body) do
    path =
      Path.join(
        System.tmp_dir!(),
        "elzoo-os-process-#{name}-#{System.unique_integer([:positive])}.sh"
      )

    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end

  # ---- T1 and Config

  test "T1 malformed spec and options are rejected synchronously" do
    sup = start()

    assert {:error, {:invalid_spec, :executable}} =
             OsProcess.submit(sup, %{executable: "sh"}, max_run_ms: 100)

    assert {:error, {:invalid_spec, :deadline}} = OsProcess.submit(sup, spec("exit", [0]), [])

    assert {:error, {:invalid_spec, :env}} =
             OsProcess.submit(sup, spec("exit", [0], %{env: %{other: 1}}), max_run_ms: 100)

    assert {:error, {:invalid_spec, :args}} =
             OsProcess.submit(sup, %{executable: @sh, args: [1]}, max_run_ms: 100)

    assert {:error, {:invalid_spec, :cwd}} =
             OsProcess.submit(sup, spec("exit", [0], %{cwd: "relative"}), max_run_ms: 100)

    assert {:error, {:invalid_spec, :max_run_ms}} =
             OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 0)

    assert {:error, {:invalid_spec, :request}} =
             OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 100, request: %{"x" => "y"})

    assert {:error, {:invalid_spec, :deadline_too_far}} =
             OsProcess.submit(sup, spec("exit", [0]),
               deadline_unix_ms: System.os_time(:millisecond) + 5_000_000_000
             )
  end

  test "Config: every setting is validated; hot update is not offered" do
    assert {:error, {:invalid_config, :max_concurrent}} =
             OsProcess.start_link(max_concurrent: 0, queue_limit: 0, queue_timeout_ms: 1)

    assert {:error, {:invalid_config, :queue_limit}} =
             OsProcess.start_link(max_concurrent: 1, queue_limit: -1, queue_timeout_ms: 1)

    assert {:error, {:invalid_config, :queue_timeout_ms}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 4_294_967_296
             )

    assert {:error, {:invalid_config, :grace_s}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               grace_s: 0
             )

    assert {:error, {:invalid_config, :observe_timeout_ms}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               observe_timeout_ms: 0
             )

    assert {:error, {:invalid_config, :max_output_bytes}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               max_output_bytes: 0
             )

    assert {:error, {:tool_unavailable, :pgrep}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               pgrep_path: "/nonexistent/pgrep"
             )

    assert {:error, {:invalid_config, :now_unix_ms}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               now_unix_ms: :no
             )

    assert {:error, {:invalid_config, :provider_user}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               provider_user: ""
             )

    assert {:error, {:invalid_config, :test_hooks}} =
             OsProcess.start_link(
               max_concurrent: 1,
               queue_limit: 0,
               queue_timeout_ms: 1,
               test_hooks: %{a: 1}
             )

    assert {:error, {:invalid_config, :options}} = OsProcess.start_link(%{})
    sup = start()
    assert %{in_flight: 0, queued: 0, capacity: 2} = OsProcess.snapshot(sup)
  end

  # ---- normal completion (T11)

  test "T11 normal exit: exit code 0, merged stdout and stderr, group empty, os_pid reported" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("stderr"), max_run_ms: 5_000)

    assert %{
             status: :completed,
             exit_code: 0,
             output: output,
             truncated: false,
             leftovers: :none,
             os_pid: os_pid
           } = result(ref)

    assert output =~ "out" and output =~ "err"
    assert members(os_pid) == []
  end

  test "T11 non-zero exit is completed, not an error" do
    sup = start()

    assert {:ok, %{status: :completed, exit_code: 7}} =
             OsProcess.run(sup, spec("exit", [7]), max_run_ms: 5_000)
  end

  test "T11 a command that ends itself with SIGTERM is completed with 143" do
    sup = start()

    assert {:ok, %{status: :completed, exit_code: 143}} =
             OsProcess.run(sup, spec("self-term"), max_run_ms: 5_000)
  end

  # ---- deadline (T14, T15, T16, C1, C3)

  test "T14 deadline, SIGTERM honoured: the provider's reported signal is an observation in unknown, never a stage; group empty" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 300)
    os_pid = os_pid_of(sup, ref)

    assert %{
             status: :unknown,
             reason: :signal_after_deadline,
             signal: :sigterm,
             exit_code: 143,
             members: [],
             os_pid: ^os_pid
           } = result = result(ref)

    refute Map.has_key?(result, :stage)
    assert members(os_pid) == []
  end

  test "T15/C1 deadline, SIGTERM ignored: the provider escalates to SIGKILL; the reported signal is sigkill, never sigterm" do
    sup = start(grace_s: 1)
    {:ok, ref} = OsProcess.submit(sup, spec("ignore-term", [30]), max_run_ms: 300)
    os_pid = os_pid_of(sup, ref)

    assert %{
             status: :unknown,
             reason: :signal_after_deadline,
             signal: :sigkill,
             exit_code: 137,
             output: "ignoring\n"
           } = result(ref)

    assert members(os_pid) == []
  end

  test "B1 a command that signals itself after the deadline is unknown, the same as the provider's signal" do
    sup = start(grace_s: 3)
    {:ok, ref} = OsProcess.submit(sup, spec("late-self-term", ["0.8"]), max_run_ms: 200)
    os_pid = os_pid_of(sup, ref)

    assert %{status: :unknown, reason: :signal_after_deadline, signal: :sigterm} = result(ref)
    assert members(os_pid) == []
  end

  test "T16 deadline with a background member in the group: the whole group is gone" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("child", [30]), max_run_ms: 400)
    os_pid = os_pid_of(sup, ref)
    assert :ok = wait_until(fn -> length(members(os_pid)) >= 2 end, 2_000)
    assert %{status: :unknown, reason: :signal_after_deadline} = result(ref)
    assert members(os_pid) == []
  end

  test "C3 natural exit during the provider's grace is completed, not terminated" do
    sup = start(grace_s: 3)
    {:ok, ref} = OsProcess.submit(sup, spec("natural-exit", ["0.5"]), max_run_ms: 150)
    assert %{status: :completed, exit_code: 0, output: "ignoring\n"} = result(ref)
  end

  test "T12 a member that closed stdout and lingers after the leader exit is reaped by the provider's at-exit TERM" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("linger", [30]), max_run_ms: 5_000)
    assert %{status: :completed, exit_code: 0, leftovers: leftovers, os_pid: os_pid} = result(ref)
    assert leftovers in [:none, :reaped]
    assert members(os_pid) == []
  end

  test "T13 a TERM-ignoring member that outlives observe_timeout_ms is reported as unknown{group_alive} with members (D4)" do
    sup = start(grace_s: 5, observe_timeout_ms: 400)
    {:ok, ref} = OsProcess.submit(sup, spec("linger-ignore", [30]), max_run_ms: 5_000)

    assert %{
             status: :unknown,
             reason: :group_alive,
             members: [_ | _] = pids,
             os_pid: os_pid,
             exit_code: 0
           } = result(ref)

    on_exit(fn -> kill_group(os_pid) end)
    assert Enum.all?(pids, &is_integer/1)
    kill_group(os_pid)
    assert :ok = wait_empty(os_pid)
  end

  test "T13b erlexec 2.6.8 escalates at-exit group cleanup to SIGKILL after grace_s" do
    sup = start(grace_s: 1, observe_timeout_ms: 3_000)
    {:ok, ref} = OsProcess.submit(sup, spec("linger-ignore", [30]), max_run_ms: 5_000)

    assert %{status: :completed, exit_code: 0, leftovers: :reaped, os_pid: os_pid} = result(ref)
    assert members(os_pid) == []
  end

  test "T15 a deadline command that ignores TERM and exits leaves the group empty before the result arrives" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("ignore-term", [30]), max_run_ms: 200)
    os_pid = os_pid_of(sup, ref)
    result = result(ref)
    assert %{status: :unknown, reason: :signal_after_deadline} = result
    assert members(os_pid) == []
  end

  # ---- queue and admission (T2–T8)

  test "T2/T8 a deadline already passed is expired, not dispatched" do
    sup = start()

    {:ok, ref} =
      OsProcess.submit(sup, spec("exit", [0]), deadline_unix_ms: System.os_time(:millisecond) - 1)

    assert %{status: :expired} = result(ref)
    assert OsProcess.info(sup, ref) == nil
  end

  test "T3/T4 queue_full and queue_timeout are distinct rejections" do
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 300)
    {:ok, running} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 10_000)
    os_pid = os_pid_of(sup, running)
    {:ok, queued} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 1_000)
    {:ok, third} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 1_000)
    assert %{status: :rejected, reason: :queue_full} = result(third)
    assert %{status: :rejected, reason: :queue_timeout} = result(queued)
    assert %{in_flight: 1, queued: 0} = OsProcess.snapshot(sup)
    assert {:ok, :requested} = OsProcess.cancel(sup, running)
    assert %{status: :unknown, reason: :provider_masked_stop, cause: :cancel} = result(running)
    assert members(os_pid) == []
  end

  test "T5 the deadline wins over the queue: a queued request expires, never completes" do
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 5_000)
    {:ok, running} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 10_000)
    _ = os_pid_of(sup, running)

    {:ok, queued} =
      OsProcess.submit(sup, spec("exit", [0]), deadline_unix_ms: System.os_time(:millisecond) + 300)

    assert %{status: :expired} = result(queued)
    assert {:ok, :requested} = OsProcess.cancel(sup, running)
    assert %{status: :unknown} = result(running)
  end

  test "T7 cancelling a queued request yields rejected{cancelled}; the slot flow continues" do
    sup = start(max_concurrent: 1, queue_limit: 2, queue_timeout_ms: 5_000)
    {:ok, running} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 10_000)
    _ = os_pid_of(sup, running)
    {:ok, queued} = OsProcess.submit(sup, spec("exit", [3]), max_run_ms: 5_000)
    {:ok, queued2} = OsProcess.submit(sup, spec("exit", [4]), max_run_ms: 5_000)
    assert {:ok, :requested} = OsProcess.cancel(sup, queued)
    assert %{status: :rejected, reason: :cancelled} = result(queued)
    assert {:ok, :requested} = OsProcess.cancel(sup, running)
    assert %{status: :unknown, cause: :cancel} = result(running)
    assert %{status: :completed, exit_code: 4} = result(queued2)
    assert {:error, :unknown_run} = OsProcess.cancel(sup, queued2)
  end

  test "T6 a submitter that dies while queued is dropped" do
    sup = start(max_concurrent: 1, queue_limit: 2, queue_timeout_ms: 5_000)
    {:ok, running} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 10_000)
    _ = os_pid_of(sup, running)
    parent = self()

    pid =
      spawn(fn ->
        {:ok, ref} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
        send(parent, {:queued, ref})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:queued, _}, 2_000
    assert %{queued: 1} = OsProcess.snapshot(sup)
    Process.exit(pid, :kill)
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).queued == 0 end, 2_000)
    assert {:ok, :requested} = OsProcess.cancel(sup, running)
    assert %{status: :unknown} = result(running)
  end

  test "capacity conservation: six submits on two slots never exceed two in flight and all settle" do
    sup = start(max_concurrent: 2, queue_limit: 4, queue_timeout_ms: 10_000)

    refs =
      for _ <- 1..6, do: elem(OsProcess.submit(sup, spec("sleep", ["0.2"]), max_run_ms: 5_000), 1)

    peaks =
      Stream.repeatedly(fn ->
        Process.sleep(20)
        OsProcess.snapshot(sup).in_flight
      end)
      |> Enum.take(20)

    assert Enum.max(peaks) <= 2
    for ref <- refs, do: assert(%{status: :completed, exit_code: 0} = result(ref))

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 2} end,
               2_000
             )
  end

  # ---- review findings on PR #120 (F1-F5)

  test "F1/F5 cancelling queued requests prunes the FIFO while a slot stays occupied; a repeated cancel is idempotent" do
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 30_000)
    {:ok, running} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 60_000)
    _ = os_pid_of(sup, running)

    refs =
      for _ <- 1..50 do
        {:ok, ref} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
        assert {:ok, :requested} = OsProcess.cancel(sup, ref)
        assert %{status: :rejected, reason: :cancelled} = result(ref)
        assert {:ok, :already_requested} = OsProcess.cancel(sup, ref)
        ref
      end

    state = :sys.get_state(OsProcess.adapter(sup))
    assert :queue.len(state.queue) == 0
    assert state.queued == %{}
    assert %{queued: 0, in_flight: 1} = OsProcess.snapshot(sup)
    assert {:ok, :already_requested} = OsProcess.cancel(sup, hd(refs))
    assert {:ok, :requested} = OsProcess.cancel(sup, running)
    assert %{status: :unknown} = result(running)
  end

  test "F2 an owner death keeps its slot until the group is observed empty; the queued command waits" do
    sup =
      start(
        max_concurrent: 1,
        queue_limit: 1,
        queue_timeout_ms: 30_000,
        grace_s: 5,
        observe_timeout_ms: 15_000
      )

    {:ok, first} = OsProcess.submit(sup, spec("ignore-term", [30]), max_run_ms: 60_000)
    os_pid = os_pid_of(sup, first)
    %{owner: owner} = OsProcess.info(sup, first)
    {:ok, second} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)
    Process.exit(owner, :kill)
    Process.sleep(200)
    # the TERM-ignoring group is still alive during the provider's grace: the second must not start
    assert members(os_pid) != []
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)
    assert OsProcess.info(sup, second) == nil
    assert %{status: :unknown, reason: :owner_exit, members: []} = result(first, 30_000)
    assert members(os_pid) == []
    assert %{status: :completed, exit_code: 0} = result(second)
  end

  test "F2 bound passed: an owner death whose group outlives the observation bound is unknown{owner_exit} with its members, and the slot is released" do
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 30_000, grace_s: 1)
    {:ok, first} = OsProcess.submit(sup, spec("ignore-term", [30]), max_run_ms: 60_000)
    os_pid = os_pid_of(sup, first)
    %{owner: owner} = OsProcess.info(sup, first)
    {:ok, second} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)

    # Pause the provider's port program: it cannot send the group's SIGTERM or SIGKILL until it is
    # resumed. The cleanup is registered before anything is stopped, so a test that dies midway
    # cannot leave it stopped: first on_exit, then a detached OS watchdog, then the stop.
    port_pid = exec_port_pid()
    on_exit(fn -> System.cmd(@kill, ["-CONT", "#{port_pid}"], stderr_to_stdout: true) end)

    {_, 0} =
      System.cmd(
        @sh,
        ["-c", "sh -c 'sleep 20; kill -CONT #{port_pid}' >/dev/null 2>&1 </dev/null &"],
        stderr_to_stdout: true
      )

    {_, 0} = System.cmd(@kill, ["-STOP", "#{port_pid}"], stderr_to_stdout: true)

    killed_at = System.monotonic_time(:millisecond)
    Process.exit(owner, :kill)

    assert %{status: :unknown, reason: :owner_exit, members: [_, _ | _] = pids} = result(first)
    # grace_s * 1000 + observe_timeout_ms, counted from the owner's death
    assert System.monotonic_time(:millisecond) - killed_at >= 3_000
    assert members(os_pid) -- pids == []
    assert pids -- members(os_pid) == []

    # the observer notifies before it exits, so the released slot is awaited, not read once
    assert :ok =
             wait_until(
               fn ->
                 OsProcess.snapshot(sup) == %{in_flight: 1, queued: 0, capacity: 1}
               end,
               2_000
             )

    {_, 0} = System.cmd(@kill, ["-CONT", "#{port_pid}"], stderr_to_stdout: true)
    assert %{status: :completed, exit_code: 0} = result(second)
    assert :ok = wait_empty(os_pid)
  end

  test "F3 run/3 waits for the request's own bound; a shorter await_ms cancels and reports the ref" do
    sup = start(queue_timeout_ms: 1_000, grace_s: 1, observe_timeout_ms: 500)

    assert %{queue_timeout_ms: 1_000, grace_ms: 1_000, observe_timeout_ms: 500} =
             OsProcess.bounds(sup)

    assert {:ok, %{status: :completed, exit_code: 0}} =
             OsProcess.run(sup, spec("sleep", ["0.2"]), max_run_ms: 10_000)

    assert {:error, {:no_result, ref}} =
             OsProcess.run(sup, spec("sleep", [30]), max_run_ms: 60_000, await_ms: 300)

    assert %{status: :unknown, reason: :provider_masked_stop, cause: :cancel} = result(ref)
  end

  test "F4 a SIGTERM the command sends itself before the deadline instant is completed 143, not a timeout" do
    sup = start()

    assert {:ok, %{status: :completed, exit_code: 143}} =
             OsProcess.run(sup, spec("self-term"), max_run_ms: 1_500)
  end

  test "F6 an Adapter restart while an owner-death observation runs keeps that slot counted" do
    sup =
      start(
        max_concurrent: 1,
        queue_limit: 1,
        queue_timeout_ms: 30_000,
        grace_s: 6,
        observe_timeout_ms: 15_000
      )

    {:ok, first} = OsProcess.submit(sup, spec("ignore-term", [30]), max_run_ms: 60_000)
    os_pid = os_pid_of(sup, first)
    %{owner: owner} = OsProcess.info(sup, first)
    adapter = OsProcess.adapter(sup)
    Process.exit(owner, :kill)
    assert :ok = wait_until(fn -> map_size(:sys.get_state(adapter).observing) == 1 end, 2_000)
    Process.exit(adapter, :kill)

    assert :ok =
             wait_until(
               fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != adapter end,
               2_000
             )

    assert %{in_flight: 1} = OsProcess.snapshot(sup)
    {:ok, second} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)
    assert members(os_pid) != []
    assert %{status: :unknown, reason: :owner_exit, members: []} = result(first, 30_000)
    refute_receive {OsProcess, ^first, _}, 300
    assert members(os_pid) == []
    assert %{status: :completed, exit_code: 0} = result(second)
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 2_000)
  end

  test "F7 a slow step between exec:run and registration does not turn a provider timeout into completed" do
    sup = start(test_hooks: %{after_run: fn -> Process.sleep(250) end})
    {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 300)
    assert %{status: :unknown, reason: :signal_after_deadline, signal: :sigterm} = result(ref)
  end

  test "R2 a cancel accepted while exec:run is still in progress stops the group once os_pid is known" do
    sup = start(test_hooks: %{before_run: fn -> Process.sleep(400) end})
    {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
    assert {:ok, :requested} = OsProcess.cancel(sup, ref)
    assert {:ok, :already_requested} = OsProcess.cancel(sup, ref)

    assert %{status: :unknown, reason: :provider_masked_stop, cause: :cancel, os_pid: os_pid} =
             result(ref)

    assert is_integer(os_pid)
    assert members(os_pid) == []
  end

  test "R2 a submitter that dies while exec:run is still in progress: the group is stopped" do
    before = :exec.which_children()
    parent = self()
    gate = make_ref()

    sup =
      start(
        test_hooks: %{
          before_run: fn ->
            send(parent, {:before_run, self(), gate})

            receive do
              {^gate, :run} -> :ok
            end
          end,
          after_run: fn ->
            send(parent, {:after_run, self(), gate})

            receive do
              {^gate, :observe} -> :ok
            end
          end
        }
      )

    pid =
      spawn(fn ->
        {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
        send(parent, {:ref, ref})

        receive do
          :never -> :ok
        end
      end)

    ref =
      receive do
        {:ref, r} -> r
      after
        2_000 -> flunk("no ref")
      end

    owner =
      receive do
        {:before_run, owner, ^gate} -> owner
      after
        2_000 -> flunk("owner did not reach the spawn gate")
      end

    on_exit(fn ->
      send(owner, {gate, :run})
      send(owner, {gate, :observe})

      :exec.which_children()
      |> Kernel.--(before)
      |> Enum.each(&kill_group/1)
    end)

    Process.exit(pid, :kill)
    # Let the command start after the submitter has died, then hold the owner before it can
    # consume the DOWN. This proves that a real group exists and gives the test its group id
    # before it verifies the linked-owner stop.
    send(owner, {gate, :run})

    assert_receive {:after_run, ^owner, ^gate}, 5_000
    os_pids = :exec.which_children() -- before
    assert os_pids != []
    assert Enum.all?(os_pids, &(members(&1) != []))

    send(owner, {gate, :observe})
    assert :ok = wait_until(fn -> Enum.all?(os_pids, &(members(&1) == [])) end, 5_000)
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)
    assert :ok = wait_until(fn -> OsProcess.info(sup, ref) == nil end, 5_000)
  end

  test "T10 the provider refuses the request before fork: rejected{spawn_failed}, no child exists" do
    sup = start()
    before = :exec.which_children()

    assert {:ok, %{status: :rejected, reason: :spawn_failed}} =
             OsProcess.run(sup, spec("exit", [0], %{env: %{inherit: [], set: [{"EMPTY", ""}]}}),
               max_run_ms: 2_000
             )

    assert :exec.which_children() -- before == []
  end

  test "T8/T30 the deadline passes while the slot frees: dispatch-time expiry, and the late queue timer is ignored" do
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 10_000)
    {:ok, running} = OsProcess.submit(sup, spec("sleep", ["0.3"]), max_run_ms: 5_000)

    {:ok, queued} =
      OsProcess.submit(sup, spec("exit", [0]), deadline_unix_ms: System.os_time(:millisecond) + 900)

    # the second request really waits in the queue behind the first
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)
    adapter = OsProcess.adapter(sup)
    :ok = :sys.suspend(adapter)
    # the running command finishes (owner DOWN enters the mailbox) before the queued deadline;
    # the queue timer message for the deadline enters the mailbox after it
    assert %{status: :completed} = result(running)
    Process.sleep(1_200)
    :ok = :sys.resume(adapter)
    assert %{status: :expired} = result(queued)
    refute_receive {OsProcess, ^queued, _}, 500
    assert %{in_flight: 0, queued: 0} = OsProcess.snapshot(sup)
    assert OsProcess.info(sup, queued) == nil
  end

  test "R3 a cancel after the leader has exited is refused: the provider can no longer stop the group" do
    sup = start(grace_s: 5, observe_timeout_ms: 1_500)
    {:ok, ref} = OsProcess.submit(sup, spec("linger-ignore", [30]), max_run_ms: 20_000)
    assert :ok = wait_until(fn -> match?(%{status: :exited}, OsProcess.info(sup, ref)) end, 5_000)
    %{os_pid: os_pid} = OsProcess.info(sup, ref)
    on_exit(fn -> kill_group(os_pid) end)
    assert {:error, :already_exited} = OsProcess.cancel(sup, ref)
    assert %{status: :unknown, reason: :group_alive, members: [_ | _]} = result(ref)
    kill_group(os_pid)
    assert :ok = wait_empty(os_pid)
  end

  test "R5 a cancel that reaches the Adapter after the result was sent, before the owner's exit, answers unknown_run" do
    parent = self()
    gate = make_ref()

    sup =
      start(
        test_hooks: %{
          after_result: fn ->
            send(parent, {:after_result, self(), gate})

            receive do
              {^gate, :go} -> :ok
            end
          end
        }
      )

    # The owner is held right after its send, so the Adapter still lists the run as running.
    held = fn ->
      receive do
        {:after_result, owner, ^gate} -> owner
      after
        10_000 -> flunk("the owner did not reach the after_result hook")
      end
    end

    release = fn owner, ref ->
      send(owner, {gate, :go})
      assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)
      refute_receive {OsProcess, ^ref, _}, 300
      assert {:error, :unknown_run} = OsProcess.cancel(sup, ref)
    end

    # completed: before the fix the live state answered already_exited
    {:ok, done} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
    owner = held.()
    assert %{status: :completed, exit_code: 0} = result(done)
    assert Process.alive?(owner)
    assert {:error, :unknown_run} = OsProcess.cancel(sup, done)
    release.(owner, done)

    # a cancel already requested: before the fix already_requested
    {:ok, cancelled} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, cancelled)
    assert {:ok, :requested} = OsProcess.cancel(sup, cancelled)
    owner = held.()
    assert %{status: :unknown, reason: :provider_masked_stop, cause: :cancel} = result(cancelled)
    assert Process.alive?(owner)
    assert {:error, :unknown_run} = OsProcess.cancel(sup, cancelled)
    release.(owner, cancelled)
    assert members(os_pid) == []

    # rejected{spawn_failed} before any OS pid: before the fix requested
    {:ok, failed} = OsProcess.submit(sup, %{executable: "/nonexistent/bin/x"}, max_run_ms: 5_000)
    owner = held.()
    assert %{status: :rejected, reason: :spawn_failed} = result(failed)
    assert Process.alive?(owner)
    assert {:error, :unknown_run} = OsProcess.cancel(sup, failed)
    release.(owner, failed)
  end

  test "R6 an owner killed between retiring its row and sending gives no result; run/3 ends with no_result" do
    sup = start(test_hooks: %{after_retire: fn -> Process.exit(self(), :kill) end})

    assert {:error, {:no_result, ref}} =
             OsProcess.run(sup, spec("exit", [0]), max_run_ms: 5_000, await_ms: 1_500)

    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)
    refute_receive {OsProcess, ^ref, _}, 300
    assert OsProcess.info(sup, ref) == nil
  end

  test "R7 an owner killed right after sending its result gives exactly that result" do
    sup = start(test_hooks: %{after_result: fn -> Process.exit(self(), :kill) end})
    {:ok, ref} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
    assert %{status: :completed, exit_code: 0} = result(ref)
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)
    refute_receive {OsProcess, ^ref, _}, 300
    assert OsProcess.info(sup, ref) == nil
  end

  # ---- spawn failure (T9) and exec failure after validation (B5)

  test "T9 pre-dispatch validation: missing file, no execute bit, missing cwd are rejected{spawn_failed}" do
    sup = start()

    assert {:ok, %{status: :rejected, reason: :spawn_failed}} =
             OsProcess.run(sup, %{executable: "/nonexistent/bin/x"}, max_run_ms: 1_000)

    noexec = tmp_script("noexec", "exit 0\n")
    File.chmod!(noexec, 0o644)

    assert {:ok, %{status: :rejected, reason: :spawn_failed}} =
             OsProcess.run(sup, %{executable: noexec}, max_run_ms: 1_000)

    assert {:ok, %{status: :rejected, reason: :spawn_failed}} =
             OsProcess.run(sup, spec("exit", [0], %{cwd: "/nonexistent/dir"}), max_run_ms: 1_000)
  end

  test "B5 an exec failure after validation is reported by the provider as exit 1 (declared residual)" do
    sup = start()
    bad = tmp_script("badinterp", "")
    File.write!(bad, "#!/nonexistent/interpreter\nexit 0\n")

    assert {:ok, %{status: :completed, exit_code: 1}} =
             OsProcess.run(sup, %{executable: bad}, max_run_ms: 2_000)
  end

  # ---- cancellation and caller death (T17, T18, T19)

  test "T17/T18 cancel stops the group through the provider; the result is unknown{provider_masked_stop}; duplicates are idempotent" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("child", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, ref)
    assert :ok = wait_until(fn -> length(members(os_pid)) >= 2 end, 2_000)
    assert {:ok, :requested} = OsProcess.cancel(sup, ref)
    assert {:ok, :already_requested} = OsProcess.cancel(sup, ref)

    assert %{
             status: :unknown,
             reason: :provider_masked_stop,
             cause: :cancel,
             members: [],
             os_pid: ^os_pid
           } = result(ref)

    assert members(os_pid) == []
    assert {:error, :unknown_run} = OsProcess.cancel(sup, ref)
  end

  test "T19 a submitter that dies while running stops the group; no result is delivered" do
    sup = start()
    parent = self()

    pid =
      spawn(fn ->
        {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
        send(parent, {:ref, ref})

        receive do
          :never -> :ok
        end
      end)

    ref =
      receive do
        {:ref, r} -> r
      after
        2_000 -> flunk("no ref")
      end

    os_pid = os_pid_of(sup, ref)
    Process.exit(pid, :kill)
    assert :ok = wait_empty(os_pid)
    assert :ok = wait_until(fn -> OsProcess.info(sup, ref) == nil end, 5_000)
  end

  # ---- owner, Adapter and provider failures (T20–T25)

  test "T20 a provider that stops reporting yields unknown{no_exit_notification} at the safety bound" do
    sup = start(grace_s: 1, observe_timeout_ms: 500)
    {:ok, ref} = OsProcess.submit(sup, spec("sleep", ["0.3"]), max_run_ms: 300)
    os_pid = os_pid_of(sup, ref)
    :ok = :sys.suspend(:exec)
    on_exit(fn -> :sys.resume(:exec) end)
    assert %{status: :unknown, reason: :no_exit_notification, os_pid: ^os_pid} = result(ref, 10_000)
    :sys.resume(:exec)
    assert :ok = wait_empty(os_pid)
  end

  test "T21a an owner that dies before the os_pid is recorded yields unknown{owner_exit_before_registration}; the provider stops the child" do
    sup = start(test_hooks: %{before_register: fn -> Process.exit(self(), :kill) end})
    before = :exec.which_children()
    {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
    assert %{status: :unknown, reason: :owner_exit_before_registration} = result(ref)
    new = :exec.which_children() -- before
    assert :ok = wait_until(fn -> Enum.all?(new, &(members(&1) == [])) end, 5_000)
    assert %{in_flight: 0} = OsProcess.snapshot(sup)
  end

  test "T21b an owner killed after registration: the provider stops the group, the Adapter observes and reports unknown{owner_exit}" do
    sup = start(observe_timeout_ms: 15_000)
    {:ok, ref} = OsProcess.submit(sup, spec("child", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, ref)
    %{owner: owner} = OsProcess.info(sup, ref)
    assert :ok = wait_until(fn -> length(members(os_pid)) >= 2 end, 2_000)

    log =
      capture_log(fn ->
        Process.exit(owner, :kill)
        assert %{status: :unknown, reason: :owner_exit, members: [], os_pid: ^os_pid} = result(ref)
      end)

    assert members(os_pid) == []
    refute log =~ "os_process_fixture"
    assert %{in_flight: 0} = OsProcess.snapshot(sup)
  end

  test "T22 the Adapter dies and restarts: a running command still replies and the slot count is rebuilt" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("sleep", ["0.6"]), max_run_ms: 5_000)
    _ = os_pid_of(sup, ref)
    adapter = OsProcess.adapter(sup)
    Process.exit(adapter, :kill)

    assert :ok =
             wait_until(
               fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != adapter end,
               2_000
             )

    assert %{in_flight: 1} = OsProcess.snapshot(sup)
    assert %{status: :completed, exit_code: 0} = result(ref)
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 2_000)
  end

  test "R4 an Adapter restart drops a finished unconfirmed row without a second result" do
    sup = start()
    adapter = OsProcess.adapter(sup)
    tid = GenServer.call(adapter, :tid)
    owner = spawn(fn -> :ok end)
    ref = make_ref()

    assert :ok = wait_until(fn -> not Process.alive?(owner) end, 2_000)
    :ets.insert(tid, {ref, owner, self(), 1, {:finished, :exit_unconfirmed}})
    Process.exit(adapter, :kill)

    assert :ok =
             wait_until(
               fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != adapter end,
               2_000
             )

    assert OsProcess.info(sup, ref) == nil
    refute_receive {OsProcess, ^ref, _}, 300
    assert %{in_flight: 0} = OsProcess.snapshot(sup)
  end

  test "T23 the Adapter and the owner die together: the provider stops the group" do
    sup = start()
    {:ok, ref} = OsProcess.submit(sup, spec("child", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, ref)
    %{owner: owner} = OsProcess.info(sup, ref)
    Process.exit(OsProcess.adapter(sup), :kill)
    Process.exit(owner, :kill)
    assert :ok = wait_empty(os_pid)
  end

  test "T26 a failing observation tool yields unknown{observation_failed}; the provider's cleanup already ran" do
    failing = tmp_script("failpgrep", "exit 3\n")
    sup = start(pgrep_path: failing)
    {:ok, ref} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)

    assert %{status: :unknown, reason: :observation_failed, exit_code: 0, os_pid: os_pid} =
             result(ref)

    assert members(os_pid) == []
  end

  test "C2 observation-channel control: a tool that always reports empty makes the Adapter report its observation, not the truth" do
    fake = tmp_script("fakepgrep", "exit 1\n")
    sup = start(pgrep_path: fake)
    {:ok, ref} = OsProcess.submit(sup, spec("linger-ignore", [30]), max_run_ms: 5_000)
    assert %{status: :completed, exit_code: 0, leftovers: :none, os_pid: os_pid} = result(ref)
    on_exit(fn -> kill_group(os_pid) end)
    assert members(os_pid) != []
    kill_group(os_pid)
    assert :ok = wait_empty(os_pid)
  end

  # ---- output, environment, cwd (T27, T28)

  test "T27 output beyond max_output_bytes is dropped and flagged" do
    sup = start(max_output_bytes: 10_000)

    assert {:ok, %{status: :completed, exit_code: 0, output: output, truncated: true}} =
             OsProcess.run(sup, spec("spew", [200_000]), max_run_ms: 10_000)

    assert byte_size(output) <= 10_000
  end

  test "T28 the child environment is the allowlist only; cwd is applied" do
    System.put_env("ELZOO_OS_PROCESS_SECRET", "s3cret-value")
    on_exit(fn -> System.delete_env("ELZOO_OS_PROCESS_SECRET") end)
    sup = start()
    env = %{inherit: ["HOME", "ABSENT_NAME"], set: [{"KEEP", "yes"}]}

    {:ok, %{status: :completed, output: output}} =
      OsProcess.run(
        sup,
        spec("env", ["HOME", "KEEP", "ELZOO_OS_PROCESS_SECRET", "PATH"], %{env: env}),
        max_run_ms: 5_000
      )

    assert output =~ "HOME=#{System.get_env("HOME")}"
    assert output =~ "KEEP=yes"
    assert output =~ "ELZOO_OS_PROCESS_SECRET=__unset__"
    # sh sets a default PATH when none is inherited: the VM's PATH must not be visible.
    refute output =~ "PATH=#{System.get_env("PATH")}\n"

    {:ok, %{status: :completed, output: cwd_out}} =
      OsProcess.run(sup, spec("cwd", [], %{cwd: System.tmp_dir!()}), max_run_ms: 5_000)

    assert String.trim(cwd_out) == Path.expand(System.tmp_dir!()) or
             String.trim(cwd_out) =~ String.trim_trailing(System.tmp_dir!(), "/")
  end

  test "no observation channel carries the command line, environment or output of a run" do
    System.put_env("ELZOO_OS_PROCESS_SECRET2", "very-secret-env")
    on_exit(fn -> System.delete_env("ELZOO_OS_PROCESS_SECRET2") end)
    sup = start()

    log =
      capture_log(fn ->
        {:ok, ref} =
          OsProcess.submit(
            sup,
            spec("echo", ["very-secret-arg"], %{
              env: %{inherit: ["ELZOO_OS_PROCESS_SECRET2"], set: []}
            }),
            max_run_ms: 5_000
          )

        assert %{status: :completed} = result(ref)
        {:ok, ref2} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
        _ = os_pid_of(sup, ref2)
        %{owner: owner} = OsProcess.info(sup, ref2)
        Process.exit(owner, :kill)
        assert %{status: :unknown, reason: :owner_exit} = result(ref2)
      end)

    refute log =~ "very-secret"
    refute log =~ "os_process_fixture"
  end

  # ---- escaped daemon (T29, D5)

  test "T29 a descendant that leaves the group is a residual: it outlives the result and is not a member" do
    elixir = System.find_executable("elixir")
    assert is_binary(elixir), "elixir executable required for the escape fixture"
    sup = start(max_output_bytes: 65_536)

    script =
      ~s|p = Port.open({:spawn_executable, "/bin/sleep"}, [args: ["30"]]); {:os_pid, os} = :erlang.port_info(p, :os_pid); IO.puts(os)|

    env = %{inherit: ["HOME", "PATH", "LANG", "LC_ALL"], set: []}

    {:ok, %{status: :completed, exit_code: 0, output: output, os_pid: os_pid}} =
      OsProcess.run(sup, %{executable: elixir, args: ["-e", script], env: env},
        max_run_ms: 30_000,
        await_ms: 40_000
      )

    escaped = output |> String.trim() |> String.split("\n") |> List.last() |> String.to_integer()
    on_exit(fn -> kill_pid(escaped) end)

    assert match?({_, 0}, System.cmd("ps", ["-p", Integer.to_string(escaped)])),
           "escaped process should be alive"

    refute escaped in members(os_pid)
    assert members(os_pid) == []
    kill_pid(escaped)
  end

  # ---- provider protocol (P1) and consumer priv dir (GD1-consumer)

  test "P1 with link, erlexec produces no synthetic DOWN; the linked EXIT carries the decoded status" do
    Process.flag(:trap_exit, true)

    {:ok, proxy, os_pid} =
      :exec.run([~c"/bin/sh", ~c"-c", ~c"exit 5"], [{:group, 0}, :kill_group, :link, :monitor])

    assert_receive {:EXIT, ^proxy, {:exit_status, status}}, 5_000
    assert {:exit, 5} = Elzoo.OsProcess.Result.decode_wait_status(status)
    refute_receive {:DOWN, ^os_pid, :process, _, _}, 200
  end

  test "GD1-consumer: the provider's port program is found from the provider priv dir on the code path" do
    priv = :code.priv_dir(:erlexec)
    assert is_list(priv)
    assert File.dir?(priv)
    [exe] = Path.wildcard(Path.join(to_string(priv), "**/exec-port"))
    assert File.regular?(exe)
    assert is_pid(Process.whereis(:exec))
  end

  # ---- Wave 1 security & lifecycle hardening

  test "Wave 1: invalid UTF-8 in env.set name or value is rejected at submit without crashing Owner" do
    sup = start()

    for bad_set <- [
          [{<<0xFF>>, "ok"}],
          [{"OK", <<0xFF>>}],
          [{"GOOD", "ok"}, {"BAD", <<0xC3, 0x28>>}]
        ] do
      assert {:error, {:invalid_spec, :env}} =
               OsProcess.submit(sup, spec("exit", [0], %{env: %{set: bad_set}}), max_run_ms: 5_000)
    end

    assert %{in_flight: 0, queued: 0} = OsProcess.snapshot(sup)
  end

  test "Wave 1: format_status redacts env, args, and output on both Owner and Adapter" do
    sup = start(max_concurrent: 1, queue_limit: 2, queue_timeout_ms: 5_000)
    env_secret = "SUPER_SECRET_ENV_VALUE_98765"
    arg_secret = "SUPER_SECRET_ARG_VALUE_54321"

    {:ok, ref1} =
      OsProcess.submit(
        sup,
        spec("sleep", ["5", arg_secret], %{env: %{set: [{"SECRET_TOKEN", env_secret}]}}),
        max_run_ms: 10_000
      )

    _ = os_pid_of(sup, ref1)
    %{owner: owner} = OsProcess.info(sup, ref1)

    {:ok, ref2} =
      OsProcess.submit(
        sup,
        spec("echo", [arg_secret], %{env: %{set: [{"QUEUED_SECRET", env_secret}]}}),
        max_run_ms: 10_000
      )

    owner_status = inspect(:sys.get_status(owner), limit: :infinity, printable_limit: :infinity)

    adapter_status =
      inspect(:sys.get_status(OsProcess.adapter(sup)), limit: :infinity, printable_limit: :infinity)

    refute owner_status =~ env_secret
    refute owner_status =~ arg_secret
    refute adapter_status =~ env_secret
    refute adapter_status =~ arg_secret

    # Direct format_status/1 verification: :message and :log redact stdout/stderr/submit payloads,
    # and absent :message key is never injected into status maps.
    out_secret = "SENSITIVE_STDOUT_SECRET_777"

    owner_fmt =
      Elzoo.OsProcess.Owner.format_status(%{
        state: %{request: %{args: [arg_secret], env: [env_secret]}, output: out_secret},
        message: {:stdout, 123, out_secret},
        log: [{:in, {:stderr, 123, out_secret}}]
      })

    owner_fmt_str = inspect(owner_fmt, limit: :infinity)
    refute owner_fmt_str =~ out_secret
    refute owner_fmt_str =~ arg_secret
    refute owner_fmt_str =~ env_secret
    refute Map.has_key?(Elzoo.OsProcess.Owner.format_status(%{state: %{}}), :message)

    adapter_fmt =
      Elzoo.OsProcess.Adapter.format_status(%{
        state: %{queued: %{}},
        message: {:submit, %{args: [arg_secret]}, [max_run_ms: 1], self()},
        log: [
          {:in, {:"$gen_call", {self(), make_ref()}, {:submit, %{env: env_secret}, [], self()}}}
        ]
      })

    adapter_fmt_str = inspect(adapter_fmt, limit: :infinity)
    refute adapter_fmt_str =~ arg_secret
    refute adapter_fmt_str =~ env_secret
    refute Map.has_key?(Elzoo.OsProcess.Adapter.format_status(%{state: %{queued: %{}}}), :message)

    assert {:ok, :requested} = OsProcess.cancel(sup, ref2)
    assert %{status: :rejected, reason: :cancelled} = result(ref2)
    assert {:ok, :requested} = OsProcess.cancel(sup, ref1)
    assert %{status: :unknown} = result(ref1)
  end

  test "Wave 1: unrelated or forged :DOWN monitor references are ignored by Adapter and Owner" do
    sup = start(max_concurrent: 1, queue_limit: 2, queue_timeout_ms: 5_000)
    {:ok, ref1} = OsProcess.submit(sup, spec("sleep", ["0.5"]), max_run_ms: 5_000)
    _ = os_pid_of(sup, ref1)
    %{owner: owner} = OsProcess.info(sup, ref1)
    adapter = OsProcess.adapter(sup)

    {:ok, ref2} = OsProcess.submit(sup, spec("exit", [0]), max_run_ms: 5_000)
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)

    # Forged DOWN messages with wrong monitor refs must not drop running, queued, or submitter state.
    send(adapter, {:DOWN, make_ref(), :process, owner, :killed})
    send(adapter, {:DOWN, make_ref(), :process, self(), :killed})
    send(owner, {:DOWN, make_ref(), :process, self(), :killed})

    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup)
    assert %{status: :completed, exit_code: 0} = result(ref1)
    assert %{status: :completed, exit_code: 0} = result(ref2)

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               2_000
             )
  end

  test "Wave 1: pre-deadline self-SIGTERM stays completed even when pgrep observation outlasts max_run_ms" do
    real_pgrep = System.find_executable("pgrep")
    assert is_binary(real_pgrep)
    slow_pgrep = tmp_script("slowpgrep", "sleep 0.6\nexec #{real_pgrep} \"$@\"\n")
    sup = start(pgrep_path: slow_pgrep, observe_timeout_ms: 5_000)

    # Leader terminates itself with SIGTERM immediately (~10ms), well before max_run_ms (400ms),
    # while pgrep observation takes 600ms (> 400ms). Because terminated_at is stamped before
    # :observe polling, the outcome must stay :completed (exit_code 143), not :signal_after_deadline.
    assert {:ok, %{status: :completed, exit_code: 143}} =
             OsProcess.run(sup, spec("self-term", []), max_run_ms: 400, await_ms: 5_000)
  end

  test "H6 env.inherit names follow the env.set name rule: refused at submit, the Owner never crashes" do
    sup = start()

    for bad <- [["A=B"], [""], ["A\0B"], [<<0xFF>>], [:path], [1], "PATH"] do
      assert {:error, {:invalid_spec, :env}} =
               OsProcess.submit(sup, spec("exit", [0], %{env: %{inherit: bad}}), max_run_ms: 5_000),
             inspect(bad)

      assert {:error, {:invalid_spec, :env}} =
               OsProcess.run(sup, spec("exit", [0], %{env: %{inherit: bad}}), max_run_ms: 5_000),
             inspect(bad)
    end

    refute_receive {OsProcess, _, _}, 200
    assert %{in_flight: 0, queued: 0} = OsProcess.snapshot(sup)

    # a valid name still passes
    assert {:ok, %{status: :completed, exit_code: 0}} =
             OsProcess.run(sup, spec("exit", [0], %{env: %{inherit: ["PATH"]}}), max_run_ms: 5_000)
  end

  test "H6 run/3 checks await_ms before the submit: an invalid one dispatches no command" do
    sup = start()
    adapter = OsProcess.adapter(sup)

    for bad <- [-1, 4_294_967_296, 1.5, "5", :bad] do
      assert {:error, {:invalid_spec, :await_ms}} =
               OsProcess.run(sup, spec("sleep", [30]), max_run_ms: 20_000, await_ms: bad),
             inspect(bad)

      assert %{in_flight: 0, queued: 0} = OsProcess.snapshot(sup)
    end

    refute_receive {OsProcess, _, _}, 200
    assert OsProcess.adapter(sup) == adapter

    # the accepted values: :infinity, an integer, and absent or nil (the derived bound)
    for await <- [:infinity, 5_000, nil] do
      assert {:ok, %{status: :completed, exit_code: 0}} =
               OsProcess.run(sup, spec("exit", [0]), max_run_ms: 5_000, await_ms: await)
    end
  end

  # The Adapter is killed between the observer's registry row and its start signal (once).
  test "an observer whose row is written before its Adapter dies still reports and frees its slot" do
    once = :atomics.new(1, [])

    hook = fn ->
      if :atomics.add_get(once, 1, 1) == 1, do: Process.exit(self(), :kill)
    end

    sup =
      start(max_concurrent: 1, observe_timeout_ms: 5_000, test_hooks: %{after_observer_row: hook})

    {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, ref)
    %{owner: owner} = OsProcess.info(sup, ref)
    adapter = OsProcess.adapter(sup)

    capture_log(fn ->
      Process.exit(owner, :kill)
      assert %{status: :unknown, reason: :owner_exit, os_pid: ^os_pid} = result(ref, 10_000)
    end)

    assert OsProcess.adapter(sup) != adapter
    refute_receive {OsProcess, ^ref, _}, 300
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)
    assert {:ok, %{status: :completed}} = OsProcess.run(sup, spec("exit", [0]), max_run_ms: 5_000)
  end

  # The Adapter is killed after it spawned the observer and before the row (once): that
  # observer is counted by nobody and ends; the restarted Adapter observes the group itself.
  test "an observer whose row is not written when its Adapter dies ends, and the run reports once" do
    once = :atomics.new(1, [])
    test = self()

    hook = fn ->
      if :atomics.add_get(once, 1, 1) == 1 do
        {:monitors, monitors} = Process.info(self(), :monitors)
        for {:process, pid} <- monitors, do: send(test, {:observer, pid})
        Process.exit(self(), :kill)
      end
    end

    sup =
      start(max_concurrent: 1, observe_timeout_ms: 5_000, test_hooks: %{before_observer_row: hook})

    {:ok, ref} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, ref)
    %{owner: owner} = OsProcess.info(sup, ref)

    capture_log(fn ->
      Process.exit(owner, :kill)
      assert_receive {:observer, first}, 5_000
      monitor = Process.monitor(first)
      assert %{status: :unknown, reason: :owner_exit, os_pid: ^os_pid} = result(ref, 10_000)
      assert_receive {:DOWN, ^monitor, :process, ^first, reason}, 2_000
      assert reason in [:normal, :noproc]
    end)

    refute_receive {OsProcess, ^ref, _}, 300
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)
  end

  defp owners_sup_pid(sup) do
    sup
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {DynamicSupervisor, pid, _, _} when is_pid(pid) -> pid
      _ -> nil
    end)
  end

  test "T33 Race (a): OwnersSup killed with running and queued requests preserves FIFO order and max_concurrent" do
    dir = Path.join(System.tmp_dir!(), "elzoo-t33-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    order_file = Path.join(dir, "order.txt")

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 2,
        queue_timeout_ms: 15_000,
        grace_s: 1,
        observe_timeout_ms: 3_000
      )

    {:ok, ref1} = OsProcess.submit(sup, spec("sleep", [30]), max_run_ms: 20_000)
    os_pid = os_pid_of(sup, ref1)

    append_spec = fn label ->
      %{executable: @sh, args: ["-c", "echo #{label} >> #{order_file}; echo #{label}"]}
    end

    run_task =
      Task.async(fn ->
        OsProcess.run(sup, append_spec.("first"), max_run_ms: 10_000, await_ms: :infinity)
      end)

    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).queued == 1 end, 2_000)
    {:ok, ref3} = OsProcess.submit(sup, append_spec.("second"), max_run_ms: 10_000)
    assert %{in_flight: 1, queued: 2, capacity: 1} = OsProcess.snapshot(sup)

    old_dsup = owners_sup_pid(sup)
    old_adapter = OsProcess.adapter(sup)
    assert is_pid(old_dsup)

    capture_log(fn ->
      Process.exit(old_dsup, :kill)

      assert :ok =
               wait_until(
                 fn ->
                   dsup = owners_sup_pid(sup)
                   adapter = OsProcess.adapter(sup)
                   is_pid(dsup) and dsup != old_dsup and is_pid(adapter) and adapter != old_adapter
                 end,
                 5_000
               )

      assert %{status: :unknown, reason: :owner_exit, os_pid: ^os_pid, members: []} =
               result(ref1, 10_000)

      assert members(os_pid) == []

      assert {:ok, %{status: :completed, exit_code: 0, output: "first\n"}} =
               Task.await(run_task, 15_000)

      assert %{status: :completed, exit_code: 0, output: "second\n"} = result(ref3, 15_000)
    end)

    assert File.read!(order_file) == "first\nsecond\n"
    refute_receive {OsProcess, _, _}, 300

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               5_000
             )
  end

  test "T34a Adapter :kill preserves queued requests in FIFO order and settles expired/timed-out entries on recovery" do
    dir = Path.join(System.tmp_dir!(), "elzoo-t34a-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    order_file = Path.join(dir, "order.txt")
    parent = self()

    hold_once = :atomics.new(1, [])

    after_snapshot = fn ->
      if :atomics.add_get(hold_once, 1, 1) == 1 do
        send(parent, {:recovering, self()})

        receive do
          :continue -> :ok
        after
          5_000 -> :ok
        end
      end
    end

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 4,
        queue_timeout_ms: 10_000,
        test_hooks: %{after_snapshot: after_snapshot}
      )

    {:ok, ref1} = OsProcess.submit(sup, spec("sleep", ["0.6"]), max_run_ms: 10_000)
    _ = os_pid_of(sup, ref1)

    append_spec = fn label ->
      %{executable: @sh, args: ["-c", "echo #{label} >> #{order_file}; echo #{label}"]}
    end

    {:ok, ref2} = OsProcess.submit(sup, append_spec.("one"), max_run_ms: 10_000)
    {:ok, ref3} = OsProcess.submit(sup, append_spec.("two"), max_run_ms: 10_000)

    {:ok, ref_exp} =
      OsProcess.submit(sup, spec("exit", [0]), deadline_unix_ms: System.os_time(:millisecond) + 120)

    assert %{in_flight: 1, queued: 3} = OsProcess.snapshot(sup)

    capture_log(fn ->
      Process.exit(OsProcess.adapter(sup), :kill)
      assert_receive {:recovering, recovering}, 5_000
      # Let ref_exp's deadline pass before recovery processes queue_tid.
      Process.sleep(160)
      send(recovering, :continue)

      assert %{status: :expired} = result(ref_exp, 5_000)
      assert %{status: :completed, exit_code: 0} = result(ref1, 10_000)
      assert %{status: :completed, exit_code: 0, output: "one\n"} = result(ref2, 10_000)
      assert %{status: :completed, exit_code: 0, output: "two\n"} = result(ref3, 10_000)
    end)

    assert File.read!(order_file) == "one\ntwo\n"
    refute_receive {OsProcess, _, _}, 300

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               5_000
             )

    # Also verify queue_timeout settled on recovery.
    qt_once = :atomics.new(1, [])

    qt_hook = fn ->
      if :atomics.add_get(qt_once, 1, 1) == 1 do
        Process.sleep(220)
      end
    end

    sup_qt =
      start(
        max_concurrent: 1,
        queue_limit: 1,
        queue_timeout_ms: 150,
        test_hooks: %{after_snapshot: qt_hook}
      )

    {:ok, r_run} = OsProcess.submit(sup_qt, spec("sleep", ["0.4"]), max_run_ms: 10_000)
    _ = os_pid_of(sup_qt, r_run)
    {:ok, r_qt} = OsProcess.submit(sup_qt, spec("exit", [0]), max_run_ms: 10_000)
    assert %{in_flight: 1, queued: 1} = OsProcess.snapshot(sup_qt)

    capture_log(fn ->
      Process.exit(OsProcess.adapter(sup_qt), :kill)
      assert %{status: :rejected, reason: :queue_timeout} = result(r_qt, 5_000)
      assert %{status: :completed, exit_code: 0} = result(r_run, 10_000)
    end)

    refute_receive {OsProcess, ^r_qt, _}, 200

    # Drain must recheck queue_deadline_mono before dispatching (when recovery drain carries past
    # queue_deadline_mono before handle_info processes the timer), preserving expired precedence.
    dir_drain =
      Path.join(System.tmp_dir!(), "elzoo-t34a-drain-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir_drain)
    on_exit(fn -> File.rm_rf!(dir_drain) end)
    marker_qt = Path.join(dir_drain, "must-not-run-qt")
    marker_exp = Path.join(dir_drain, "must-not-run-exp")
    drain_calls = :atomics.new(1, [])

    sup_drain =
      start(
        max_concurrent: 2,
        queue_limit: 2,
        queue_timeout_ms: 400,
        test_hooks: %{
          before_drain: fn ->
            # Calls 1 and 2 are the initial staged submits for d1 and d2; call 3 is recovery drain.
            if :atomics.add_get(drain_calls, 1, 1) == 3, do: Process.sleep(450)
          end
        }
      )

    {:ok, d1} = OsProcess.submit(sup_drain, spec("sleep", ["0.08"]), max_run_ms: 5_000)
    {:ok, d2} = OsProcess.submit(sup_drain, spec("sleep", ["0.08"]), max_run_ms: 5_000)
    _ = os_pid_of(sup_drain, d1)
    _ = os_pid_of(sup_drain, d2)

    {:ok, d_qt} =
      OsProcess.submit(
        sup_drain,
        %{executable: @sh, args: ["-c", "touch #{marker_qt}"]},
        max_run_ms: 10_000
      )

    {:ok, d_exp} =
      OsProcess.submit(
        sup_drain,
        %{executable: @sh, args: ["-c", "touch #{marker_exp}"]},
        deadline_unix_ms: System.os_time(:millisecond) + 300
      )

    assert %{in_flight: 2, queued: 2} = OsProcess.snapshot(sup_drain)
    adapter_drain = OsProcess.adapter(sup_drain)
    :erlang.suspend_process(adapter_drain)

    on_exit(fn ->
      if Process.alive?(adapter_drain), do: :erlang.resume_process(adapter_drain)
    end)

    # Wait for d1 and d2 to finish and retire while Adapter is suspended; then kill Adapter well
    # before 300ms so recover/1 restores both entries and before_drain sleeps past both deadlines.
    assert %{status: :completed, exit_code: 0} = result(d1, 5_000)
    assert %{status: :completed, exit_code: 0} = result(d2, 5_000)

    capture_log(fn ->
      Process.exit(adapter_drain, :kill)
      assert %{status: :rejected, reason: :queue_timeout} = result(d_qt, 5_000)
      assert %{status: :expired} = result(d_exp, 5_000)
    end)

    refute File.exists?(marker_qt)
    refute File.exists?(marker_exp)
    refute_receive {OsProcess, ^d_qt, _}, 200
    refute_receive {OsProcess, ^d_exp, _}, 200
  end

  test "T34b Adapter :kill between :starting insert and queue_tid delete keeps entry queued and runs once" do
    once = :atomics.new(1, [])

    hook = fn ->
      if :atomics.add_get(once, 1, 1) == 1, do: Process.exit(self(), :kill)
    end

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 0,
        queue_timeout_ms: 5_000,
        test_hooks: %{after_starting_insert: hook}
      )

    old_adapter = OsProcess.adapter(sup)

    capture_log(fn ->
      {:ok, ref} = OsProcess.submit(sup, spec("echo", ["handoff-ok"]), max_run_ms: 5_000)
      assert %{status: :completed, exit_code: 0, output: "handoff-ok\n"} = result(ref, 10_000)
      refute_receive {OsProcess, ^ref, _}, 300
    end)

    assert OsProcess.adapter(sup) != old_adapter

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               5_000
             )
  end

  test "T34c Adapter :kill between staging reply and :drain with queue_limit: 0 still executes (and times out if blocked past queue_timeout_ms)" do
    once = :atomics.new(1, [])

    hook = fn ->
      if :atomics.add_get(once, 1, 1) == 1, do: Process.exit(self(), :kill)
    end

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 0,
        queue_timeout_ms: 5_000,
        test_hooks: %{before_drain: hook}
      )

    old_adapter = OsProcess.adapter(sup)

    capture_log(fn ->
      {:ok, ref} = OsProcess.submit(sup, spec("echo", ["staged-ok"]), max_run_ms: 5_000)
      assert %{status: :completed, exit_code: 0, output: "staged-ok\n"} = result(ref, 10_000)
      refute_receive {OsProcess, ^ref, _}, 300
    end)

    assert OsProcess.adapter(sup) != old_adapter

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               5_000
             )

    # Recovered :staged entry with queue_limit: 0 that exceeds queue_timeout_ms while the slot
    # is held after restart settles as rejected{queue_timeout}.
    once_qt = :atomics.new(1, [])
    parent = self()

    sup2 =
      start(
        max_concurrent: 1,
        queue_limit: 0,
        queue_timeout_ms: 150,
        test_hooks: %{
          before_drain: fn ->
            if :atomics.add_get(once_qt, 1, 1) == 1 do
              send(parent, {:hold_before_drain, self()})

              receive do
                :die -> Process.exit(self(), :kill)
              after
                5_000 -> :ok
              end
            end
          end
        }
      )

    tid2 = GenServer.call(OsProcess.adapter(sup2), :tid)
    blocker = spawn_link(fn -> Process.sleep(5_000) end)
    on_exit(fn -> Process.exit(blocker, :kill) end)

    capture_log(fn ->
      {:ok, ref} = OsProcess.submit(sup2, spec("exit", [0]), max_run_ms: 5_000)
      assert_receive {:hold_before_drain, adapter2}, 2_000
      :ets.insert(tid2, {make_ref(), blocker, self(), 999_999, :running})
      send(adapter2, :die)
      assert %{status: :rejected, reason: :queue_timeout} = result(ref, 5_000)
      refute_receive {OsProcess, ^ref, _}, 200
    end)
  end

  test "T35 Race (c): callback settles expired queued entry then hits dying OwnersSup without duplicate answer or not_dispatched" do
    dispatches = :atomics.new(1, [])
    handles = :ets.new(:t35_handles, [:set, :public])

    hook = fn ->
      if :atomics.add_get(dispatches, 1, 1) == 2 do
        [{:sup, sup}] = :ets.lookup(handles, :sup)
        [{:dsup, dsup}] = :ets.lookup(handles, :dsup)
        # Hold the supervisor across the kill so Adapter reaches DynamicSupervisor.start_child/2
        # against the dead OwnersSup in the same callback that just expired ref2.
        :erlang.suspend_process(sup)
        Process.exit(dsup, :kill)

        Stream.repeatedly(fn -> Process.alive?(dsup) end)
        |> Enum.find(&(not &1))

        spawn(fn ->
          Process.sleep(20)
          if Process.alive?(sup), do: :erlang.resume_process(sup)
        end)
      end
    end

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 3,
        queue_timeout_ms: 10_000,
        grace_s: 1,
        test_hooks: %{before_start_child: hook}
      )

    on_exit(fn ->
      if Process.alive?(sup) do
        try do
          :erlang.resume_process(sup)
        rescue
          _ -> :ok
        end
      end
    end)

    :ets.insert(handles, {:sup, sup})
    :ets.insert(handles, {:dsup, owners_sup_pid(sup)})

    {:ok, ref1} = OsProcess.submit(sup, spec("sleep", ["0.15"]), max_run_ms: 5_000)
    _ = os_pid_of(sup, ref1)

    {:ok, ref2} =
      OsProcess.submit(sup, spec("exit", [0]), deadline_unix_ms: System.os_time(:millisecond) + 200)

    {:ok, ref3} = OsProcess.submit(sup, spec("echo", ["third"]), max_run_ms: 10_000)
    {:ok, ref4} = OsProcess.submit(sup, spec("echo", ["fourth"]), max_run_ms: 10_000)
    assert %{in_flight: 1, queued: 3} = OsProcess.snapshot(sup)

    # Suspend Adapter briefly while ref1 exits and ref2 passes its deadline so ref1's owner :DOWN
    # is processed first in one callback: drain expires ref2, then dispatches ref3 into dead dsup.
    adapter = OsProcess.adapter(sup)
    :erlang.suspend_process(adapter)

    on_exit(fn ->
      if Process.alive?(adapter), do: :erlang.resume_process(adapter)
    end)

    assert %{status: :completed, exit_code: 0} = result(ref1, 5_000)
    Process.sleep(250)

    capture_log(fn ->
      :erlang.resume_process(adapter)

      assert %{status: :expired} = result(ref2, 5_000)

      assert %{status: :unknown, reason: :owner_exit_before_registration} =
               result(ref3, 10_000)

      assert %{status: :completed, exit_code: 0, output: "fourth\n"} = result(ref4, 10_000)
    end)

    refute_receive {OsProcess, ^ref2, _}, 300
    refute_receive {OsProcess, ^ref3, _}, 300
    refute_receive {OsProcess, ^ref4, _}, 300

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               5_000
             )
  end

  test "T36 Race (d): dispatch after Adapter restart succeeds while the instance supervisor is suspended" do
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 5_000)
    old_adapter = OsProcess.adapter(sup)

    capture_log(fn ->
      Process.exit(old_adapter, :kill)

      assert :ok =
               wait_until(
                 fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != old_adapter end,
                 2_000
               )
    end)

    adapter = OsProcess.adapter(sup)
    :erlang.suspend_process(sup)

    on_exit(fn ->
      if Process.alive?(sup), do: :erlang.resume_process(sup)
    end)

    assert {:ok, ref, _bounds} =
             GenServer.call(
               adapter,
               {:submit, spec("echo", ["no-sup-deadlock"]), [max_run_ms: 5_000], self()},
               2_000
             )

    assert %{status: :completed, exit_code: 0, output: "no-sup-deadlock\n"} = result(ref, 5_000)
    :erlang.resume_process(sup)

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               2_000
             )
  end

  test "T37 Race (e): run/3 survives Adapter restart on default bound and short timeout, and does not lose a late result" do
    # Default derived bound (await_ms omitted) while Adapter restarts mid-run.
    sup = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 5_000)
    old_adapter = OsProcess.adapter(sup)

    task1 =
      Task.async(fn ->
        OsProcess.run(sup, spec("sleep", ["0.4"]), max_run_ms: 5_000)
      end)

    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 1 end, 2_000)

    capture_log(fn ->
      Process.exit(old_adapter, :kill)

      assert :ok =
               wait_until(
                 fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != old_adapter end,
                 2_000
               )
    end)

    assert {:ok, %{status: :completed, exit_code: 0}} = Task.await(task1, 10_000)

    # Short await_ms while Adapter restarts mid-wait: cancel reaches the new Adapter (no :noproc).
    adapter2 = OsProcess.adapter(sup)

    task2 =
      Task.async(fn ->
        OsProcess.run(sup, spec("sleep", ["30"]), max_run_ms: 20_000, await_ms: 300)
      end)

    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 1 end, 2_000)

    capture_log(fn ->
      Process.exit(adapter2, :kill)

      assert :ok =
               wait_until(
                 fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != adapter2 end,
                 2_000
               )
    end)

    assert {:error, {:no_result, ref2}} = Task.await(task2, 5_000)
    assert is_reference(ref2)
    assert :ok = wait_until(fn -> OsProcess.snapshot(sup).in_flight == 0 end, 5_000)

    # Adapter crashes with a nested exit reason (e.g., dying OwnersSup mid-start_child) while
    # run/3's timeout cancel is in flight: run/3 still returns {:error, {:no_result, ref}}.
    hold_cancel = :atomics.new(1, [])
    parent = self()

    sup_nested =
      start(
        max_concurrent: 1,
        queue_limit: 0,
        queue_timeout_ms: 5_000,
        test_hooks: %{
          after_run: fn ->
            if :atomics.add_get(hold_cancel, 1, 1) == 1, do: send(parent, :nested_running)
          end
        }
      )

    task_nested =
      Task.async(fn ->
        OsProcess.run(sup_nested, spec("sleep", ["30"]), max_run_ms: 20_000, await_ms: 100)
      end)

    assert_receive :nested_running, 5_000
    nested_adapter = OsProcess.adapter(sup_nested)
    :erlang.suspend_process(nested_adapter)

    on_exit(fn ->
      if Process.alive?(nested_adapter), do: :erlang.resume_process(nested_adapter)
    end)

    # Wait until run/3's await_ms fires and its {:cancel, ref} call sits in nested_adapter's mailbox,
    # then exit nested_adapter with a nested {:noproc, {GenServer, :call, ...}} reason.
    assert :ok =
             wait_until(
               fn ->
                 case Process.info(nested_adapter, :message_queue_len) do
                   {:message_queue_len, n} -> n >= 1
                   _ -> false
                 end
               end,
               2_000
             )

    capture_log(fn ->
      Process.exit(nested_adapter, {:noproc, {GenServer, :call, [self(), :x, 0]}})
      :erlang.resume_process(nested_adapter)
      assert {:error, {:no_result, ref_nested}} = Task.await(task_nested, 5_000)
      assert is_reference(ref_nested)
    end)

    # Instance stopped mid-wait: cancel catches :noproc/:shutdown cleanly.
    {:ok, ephem} =
      OsProcess.start_link(
        max_concurrent: 1,
        queue_limit: 0,
        queue_timeout_ms: 5_000,
        grace_s: 1,
        observe_timeout_ms: 1_000
      )

    task3 =
      Task.async(fn ->
        OsProcess.run(ephem, spec("sleep", ["30"]), max_run_ms: 20_000, await_ms: 250)
      end)

    assert :ok = wait_until(fn -> OsProcess.snapshot(ephem).in_flight == 1 end, 2_000)
    Supervisor.stop(ephem)
    assert {:error, {:no_result, _ref3}} = Task.await(task3, 5_000)

    # Late result already in mailbox when await_ms expires is returned rather than lost.
    assert {:ok, %{status: :expired}} =
             OsProcess.run(sup, spec("exit", [0]),
               deadline_unix_ms: System.os_time(:millisecond) - 10,
               await_ms: 0
             )

    # Queued run/3 hitting await_ms keeps the {:error, {:no_result, ref}} contract and leaves its
    # cancellation-generated rejected{cancelled} in the caller's mailbox.
    {:ok, blocker_ref} = OsProcess.submit(sup, spec("sleep", ["10"]), max_run_ms: 20_000)
    _ = os_pid_of(sup, blocker_ref)

    assert {:error, {:no_result, queued_ref}} =
             OsProcess.run(sup, spec("exit", [0]), max_run_ms: 5_000, await_ms: 80)

    assert %{status: :rejected, reason: :cancelled} = result(queued_ref, 2_000)
    assert {:ok, :requested} = OsProcess.cancel(sup, blocker_ref)
    assert %{status: :unknown} = result(blocker_ref, 5_000)
  end

  test "T38 Race (f) CAS: Owner held before select_replace loses to recovery select_delete, returns :ignore, spawns nothing and sends no second message" do
    dir = Path.join(System.tmp_dir!(), "elzoo-t38-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    marker = Path.join(dir, "spawned.txt")

    parent = self()
    once = :atomics.new(1, [])

    before_claim = fn ->
      if :atomics.add_get(once, 1, 1) == 1 do
        send(parent, {:owner_before_claim, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end
      end
    end

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 0,
        queue_timeout_ms: 5_000,
        test_hooks: %{before_claim: before_claim}
      )

    old_adapter = OsProcess.adapter(sup)

    {:ok, ref} =
      OsProcess.submit(
        sup,
        %{executable: @sh, args: ["-c", "touch #{marker}"]},
        max_run_ms: 5_000
      )

    assert_receive {:owner_before_claim, owner_pid}, 5_000
    owner_mon = Process.monitor(owner_pid)

    capture_log(fn ->
      Process.exit(old_adapter, :kill)

      assert :ok =
               wait_until(
                 fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != old_adapter end,
                 5_000
               )

      assert %{status: :unknown, reason: :owner_exit_before_registration} = result(ref, 5_000)
    end)

    send(owner_pid, :release)
    assert_receive {:DOWN, ^owner_mon, :process, ^owner_pid, :normal}, 5_000
    refute_receive {OsProcess, ^ref, _}, 400
    refute File.exists?(marker)
    assert %{in_flight: 0, queued: 0, capacity: 1} = OsProcess.snapshot(sup)
  end

  test "T39 Race (f) error path: Owner killed after select_replace and before init returns settles via select_delete == 0" do
    once = :atomics.new(1, [])

    after_claim = fn ->
      if :atomics.add_get(once, 1, 1) == 1, do: Process.exit(self(), :kill)
    end

    sup =
      start(
        max_concurrent: 1,
        queue_limit: 1,
        queue_timeout_ms: 5_000,
        test_hooks: %{after_claim: after_claim}
      )

    adapter = OsProcess.adapter(sup)

    capture_log(fn ->
      {:ok, ref} = OsProcess.submit(sup, spec("echo", ["never"]), max_run_ms: 5_000)
      assert %{status: :unknown, reason: :owner_exit_before_registration} = result(ref, 5_000)
      refute_receive {OsProcess, ^ref, _}, 300
    end)

    assert OsProcess.adapter(sup) == adapter
    assert %{in_flight: 0, queued: 0, capacity: 1} = OsProcess.snapshot(sup)

    assert {:ok, %{status: :completed, exit_code: 0, output: "after-t39\n"}} =
             OsProcess.run(sup, spec("echo", ["after-t39"]), max_run_ms: 5_000)
  end

  test "T40 crash-proof recovery on foreign runs_tid rows and queue_tid isolation from :tid/info/2" do
    sup = start(max_concurrent: 1, queue_limit: 2, queue_timeout_ms: 5_000)
    adapter = OsProcess.adapter(sup)
    tid = GenServer.call(adapter, :tid)

    # Non-reference metadata key is never exposed by info/2.
    assert OsProcess.info(sup, :__owners_sup__) == nil

    # Plant foreign and malformed rows into public runs_tid.
    dead = spawn(fn -> :ok end)
    assert :ok = wait_until(fn -> not Process.alive?(dead) end, 2_000)
    :ets.insert(tid, {:foreign_key, :value})
    :ets.insert(tid, {"string_key", 1, 2, 3})
    :ets.insert(tid, {make_ref(), :malformed})
    :ets.insert(tid, {make_ref(), dead, :not_a_pid, "bad_os_pid", :running})

    secret_arg = "T40_SECRET_QUEUE_ARG"
    secret_env = "T40_SECRET_QUEUE_ENV"

    {:ok, ref1} = OsProcess.submit(sup, spec("sleep", ["0.5"]), max_run_ms: 10_000)
    _ = os_pid_of(sup, ref1)

    {:ok, ref2} =
      OsProcess.submit(
        sup,
        spec("echo", [secret_arg], %{env: %{set: [{"T40_SECRET", secret_env}]}}),
        max_run_ms: 10_000
      )

    # queue_tid is separate from runs_tid (:tid / info/2 never expose queued args or env).
    assert OsProcess.info(sup, ref2) == nil
    runs_dump = inspect(:ets.tab2list(tid), limit: :infinity, printable_limit: :infinity)
    refute runs_dump =~ secret_arg
    refute runs_dump =~ secret_env

    capture_log(fn ->
      Process.exit(adapter, :kill)

      assert :ok =
               wait_until(
                 fn -> is_pid(OsProcess.adapter(sup)) and OsProcess.adapter(sup) != adapter end,
                 2_000
               )
    end)

    # Recovered Adapter stays alive, redacts status, and finishes both runs.
    recovered_adapter = OsProcess.adapter(sup)
    assert Process.alive?(recovered_adapter)

    status_dump =
      inspect(:sys.get_status(recovered_adapter), limit: :infinity, printable_limit: :infinity)

    refute status_dump =~ secret_arg
    refute status_dump =~ secret_env

    assert %{status: :completed, exit_code: 0} = result(ref1, 10_000)
    assert %{status: :completed, exit_code: 0, output: output2} = result(ref2, 10_000)
    assert output2 =~ secret_arg

    assert :ok =
             wait_until(
               fn -> OsProcess.snapshot(sup) == %{in_flight: 0, queued: 0, capacity: 1} end,
               5_000
             )
  end

  test "R9-13 submit/3 with improper lists or structs returns {:error, {:invalid_spec, field}} without crashing Adapter" do
    sup = start()
    adapter = OsProcess.adapter(sup)
    assert Process.alive?(adapter)

    assert {:error, {:invalid_spec, :args}} =
             OsProcess.submit(sup, %{executable: @sh, args: ["-c" | "echo"]}, max_run_ms: 1_000)

    assert {:error, {:invalid_spec, :env}} =
             OsProcess.submit(
               sup,
               %{executable: @sh, env: %{inherit: ["PATH" | "HOME"]}},
               max_run_ms: 1_000
             )

    assert {:error, {:invalid_spec, :env}} =
             OsProcess.submit(
               sup,
               %{executable: @sh, env: %{set: [{"A", "1"} | {"B", "2"}]}},
               max_run_ms: 1_000
             )

    assert {:error, {:invalid_spec, :request}} =
             OsProcess.submit(sup, %{executable: @sh}, max_run_ms: 1_000, request: %URI{})

    assert {:error, {:invalid_spec, :spec}} = OsProcess.submit(sup, %URI{}, max_run_ms: 1_000)

    # Same Adapter process stayed alive (not restarted)
    assert OsProcess.adapter(sup) == adapter
    assert Process.alive?(adapter)
  end

  test "#1763 guarded now_unix_ms clock, configured clock in run/3 await_bound, non-UTF-8 host env, and private queue_tid" do
    # 1. Failing or non-integer now_unix_ms clock returns {:error, :invalid_clock} without crashing Adapter.
    for bad_clock <- [
          fn -> raise "boom" end,
          fn -> throw(:clock_throw) end,
          fn -> exit(:clock_exit) end,
          fn -> :not_an_int end
        ] do
      sup_bad =
        start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 1_000, now_unix_ms: bad_clock)

      adapter = OsProcess.adapter(sup_bad)

      assert {:error, :invalid_clock} =
               OsProcess.submit(sup_bad, spec("exit", ["0"]), max_run_ms: 1_000)

      assert OsProcess.adapter(sup_bad) == adapter
      assert Process.alive?(adapter)
    end

    # 2. run/3 derives await_bound using the configured now_unix_ms clock (not System.os_time).
    fake_now = 1_000_000

    sup_clock =
      start(
        max_concurrent: 1,
        queue_limit: 1,
        queue_timeout_ms: 200,
        now_unix_ms: fn -> fake_now end
      )

    assert {:ok, %{status: :completed, exit_code: 0}} =
             OsProcess.run(sup_clock, spec("exit", ["0"]), deadline_unix_ms: fake_now + 2_000)

    # 3. Non-UTF-8 host env bytes in env.inherit do not crash Owner.env_list/1.
    var_name = "ELZOO_NON_UTF8_TEST_#{System.unique_integer([:positive])}"
    :os.putenv(String.to_charlist(var_name), [0xFF, 0xFE, ?A])

    try do
      sup_env = start(max_concurrent: 1, queue_limit: 1, queue_timeout_ms: 2_000)

      assert {:ok, %{status: :completed, exit_code: 0}} =
               OsProcess.run(
                 sup_env,
                 spec("exit", ["0"], %{env: %{inherit: [var_name]}}),
                 max_run_ms: 5_000
               )
    after
      :os.unsetenv(String.to_charlist(var_name))
    end

    # 4. queue_tid is :private (owned by Adapter) and deleting all rows in public runs_tid does not break dispatch.
    sup_priv = start(max_concurrent: 1, queue_limit: 2, queue_timeout_ms: 5_000)
    adapter = OsProcess.adapter(sup_priv)
    runs_tid = GenServer.call(adapter, :tid)

    # Confirm queue_tid in Adapter's ETS ownership is :private and unreadable from outside.
    adapter_tables =
      Enum.filter(:ets.all(), fn tab ->
        :ets.info(tab, :owner) == adapter and :ets.info(tab, :name) == :elzoo_os_process_queue
      end)

    assert [queue_tid] = adapter_tables
    assert :ets.info(queue_tid, :protection) == :private
    assert_raise ArgumentError, fn -> :ets.tab2list(queue_tid) end

    # Wipe public runs_tid completely; Adapter still dispatches cleanly without :__owners_sup__ in runs_tid.
    :ets.delete_all_objects(runs_tid)

    assert {:ok, %{status: :completed, exit_code: 0}} =
             OsProcess.run(sup_priv, spec("exit", ["0"]), max_run_ms: 5_000)

    # 5. Stopping the instance supervisor terminates QueueHeir and destroys :private queue_tid (no leak).
    {:ok, sup_stop} =
      OsProcess.start_link(
        max_concurrent: 1,
        queue_limit: 2,
        queue_timeout_ms: 5_000,
        grace_s: 1,
        observe_timeout_ms: 2_000
      )

    adapter_stop = OsProcess.adapter(sup_stop)
    # Ensure Adapter has completed :bootstrap before inspecting QueueHeir and queue_tid.
    assert %{capacity: 1} = OsProcess.snapshot(sup_stop)

    queue_heir =
      sup_stop
      |> Supervisor.which_children()
      |> Enum.find_value(fn
        {Elzoo.OsProcess.QueueHeir, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end)

    assert is_pid(queue_heir)
    heir_mon = Process.monitor(queue_heir)

    [stop_queue_tid] =
      Enum.filter(:ets.all(), fn tab ->
        :ets.info(tab, :owner) == adapter_stop and :ets.info(tab, :name) == :elzoo_os_process_queue
      end)

    assert :ets.info(stop_queue_tid, :heir) == queue_heir

    :ok = Supervisor.stop(sup_stop)
    assert_receive {:DOWN, ^heir_mon, :process, ^queue_heir, _reason}, 2_000
    assert :ets.info(stop_queue_tid) == :undefined
  end
end
