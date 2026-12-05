# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CureConsumerCaseHelperTest do
  @moduledoc """
  ELZ-289: the copied-consumer harness with controlled consumers (one small Mix project each, no Piece). A
  run that exits 0 without the end of its own suite is rejected, a completed run is accepted, and a consumer
  whose owning test ExUnit kills stops with its actual descendants. ELZ-291: also while a descendant forks.
  """
  use ExUnit.Case, async: true

  alias Elzoo.CureConsumerCase

  @helper Path.expand("support/cure_consumer_case_test_helper.exs", __DIR__)

  # ELZ-291: forks continuously. Each fork copies 60,000 mappings (of alternating protection, so they cannot
  # merge; below Linux's default limit of 65,530 per process) and takes tens of milliseconds, so a stop
  # signal often arrives while a fork is in flight. Each child appends its PID to the file named by argv[1],
  # then becomes `sleep 60`. Only the two newest children are kept, so the cleanup walk is short and often
  # ends before a fork in flight has returned. An alarm (not inherited by a fork) ends the forker after
  # 120 s if the run that owns it is interrupted.
  @forker ~S"""
  import mmap, os, shutil, signal, sys
  signal.alarm(120)
  log = os.open(sys.argv[1], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
  sleep = shutil.which("sleep")
  maps = [mmap.mmap(-1, 4096, prot=mmap.PROT_READ | (i % 2) * mmap.PROT_WRITE) for i in range(60000)]
  children = []
  while True:
      pid = os.fork()
      if pid == 0:
          os.write(log, b"%d\n" % os.getpid())
          os.execv(sleep, ["sleep", "60"])
      children.append(pid)
      if len(children) > 2:
          old = children.pop(0)
          os.kill(old, signal.SIGKILL)
          os.waitpid(old, 0)
  """

  # A consumer project whose one test prints a nested suite's summary line, then runs `body`.
  defp consumer!(body) do
    destination = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(destination) end)
    File.write!(Path.join(destination, "mix.exs"), CureConsumerCase.project([], false))
    File.mkdir!(Path.join(destination, "test"))

    File.write!(
      Path.join(destination, "test/test_helper.exs"),
      CureConsumerCase.consumer_test_helper(:error)
    )

    File.write!(Path.join(destination, "test/controlled_test.exs"), """
    defmodule ControlledTest do
      use ExUnit.Case

      test "controlled" do
        IO.puts("Result: 63 passed")
        #{body}
      end
    end
    """)

    destination
  end

  test "a consumer that exits 0 after a nested Result line, before its own summary, is rejected" do
    # The VM handles SIGTERM with init:stop/0 and exits 0 in the middle of the test.
    destination =
      consumer!(~S"""
      System.cmd("kill", ["-TERM", System.pid()])
      Process.sleep(:infinity)
      """)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=interrupted")
      end

    assert error.message =~ "the consumer VM exited 0, but its own mix test did not finish"
    assert error.message =~ "Result: 63 passed"
    refute error.message =~ "Result: 1 passed"
  end

  # ELZ-463: a consumer whose copied lib/ holds `lib` (a module source), run through the harness.
  defp lib_consumer!(lib, body \\ "") do
    destination = consumer!(body)
    File.mkdir!(Path.join(destination, "lib"))
    File.write!(Path.join(destination, "lib/rare.ex"), lib)
    destination
  end

  @uncopied_call "defmodule Rare do\n  def rare(x), do: Elzoo.NotCopied.go(x)\nend\n"

  test "a lib call into a module the closure lacks fails the consumer, although no test calls it" do
    destination = lib_consumer!(@uncopied_call)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=uncopied_lib")
      end

    assert error.message =~ "Elzoo.NotCopied.go/1"
  end

  test "a test-file call into a module the closure lacks fails the consumer, although the branch never runs" do
    destination =
      consumer!(~S"""
      if System.get_env("ELZOO_NEVER_SET_#{System.unique_integer([:positive])}"),
        do: Elzoo.NotCopied.go(1)
      """)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=uncopied_test")
      end

    assert error.message =~ "Elzoo.NotCopied.go/1"
  end

  # ELZ-463 with ELZ-542: the aggregate shards run the consumer with `slowest_modules:`, and the
  # whole-catalogue test with `compile_only: true`; both commands keep warnings fatal.
  test "a test-file call into a module the closure lacks fails the consumer run with slowest_modules" do
    destination =
      consumer!(~S"""
      if System.get_env("ELZOO_NEVER_SET_#{System.unique_integer([:positive])}"),
        do: Elzoo.NotCopied.go(1)
      """)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=uncopied_shard",
          slowest_modules: 5
        )
      end

    assert error.message =~ "Elzoo.NotCopied.go/1"
  end

  test "a lib call into a module the closure lacks fails the compile-only consumer" do
    destination = lib_consumer!(@uncopied_call)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=uncopied_compile",
          compile_only: true
        )
      end

    assert error.message =~ "Elzoo.NotCopied.go/1"
  end

  # ELZ-463, review third pass: the guard of own-consumer limits reads each test's `:timeout` as ExUnit compiled
  # it, so a nested module, an inactive conditional and a reassignment are Elixir's own answer.
  @timeout_fixture_a ~S"""
  defmodule Elzoo.TimeoutFixtureATest do
    use ExUnit.Case
    @limit_ms 600_000

    defmodule Nested do
      @limit_ms 1_000
      def limit, do: @limit_ms
    end

    @tag timeout: @limit_ms
    test "after a nested module", do: :ok

    if System.get_env("ELZOO_NEVER_SET_TIMEOUT_FIXTURE") do
      @limit_ms 1_000
    end

    @tag timeout: @limit_ms
    test "after an inactive conditional", do: :ok

    @limit_ms 2_000
    @tag timeout: @limit_ms
    test "after a reassignment", do: :ok

    @tag [timeout: 3_000]
    test "list form", do: :ok

    @tag slow: true, timeout: :infinity
    test "infinity", do: :ok

    @tag timeout:
           if(System.get_env("ELZOO_NEVER_SET_TIMEOUT_FIXTURE") == "full", do: 9_000_000, else: 4_000)
    test "environment selected", do: :ok

    test "no tag", do: :ok
  end
  """

  @timeout_fixture_b ~S"""
  defmodule Elzoo.TimeoutFixtureBTest do
    use ExUnit.Case
    @moduletag timeout: 5_000
    test "module tag", do: :ok

    describe "group" do
      @describetag timeout: 6_000
      test "describe tag", do: :ok
    end
  end
  """

  test "declared timeouts are the ones ExUnit compiled: nested module, inactive conditional, every tag form" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    a = Path.join(dir, "a_test.exs")
    b = Path.join(dir, "b_test.exs")
    File.write!(a, @timeout_fixture_a)
    File.write!(b, @timeout_fixture_b)

    assert Enum.sort(CureConsumerCase.declared_timeouts([a, b])) ==
             Enum.sort([
               {a, 600_000},
               {a, 600_000},
               {a, 2_000},
               {a, 3_000},
               {a, :infinity},
               {a, 4_000},
               {b, 5_000},
               {b, 6_000}
             ])

    File.write!(a, "this is not Elixir (")

    assert_raise RuntimeError, ~r/compiling 1 test files for their timeouts failed/, fn ->
      CureConsumerCase.declared_timeouts([a])
    end
  end

  @timeout_fixture_no_tag ~S"""
  defmodule Elzoo.TimeoutFixtureNoTagTest do
    use ExUnit.Case
    test "no explicit tag", do: flunk("UNEXPECTED_FIXTURE_EXECUTION")
  end
  """

  test "compiled coverage is independent of preseeded timeout map keys" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    tagged = Path.join(dir, "tagged_test.exs")
    untagged = Path.join(dir, "untagged_test.exs")
    File.write!(tagged, @timeout_fixture_b)
    ran = Path.join(dir, "test_body_ran")
    File.write!(untagged, timeout_fixture_with_marker(ran))

    diagnostic =
      ExUnit.CaptureIO.capture_io(fn ->
        assert Enum.sort(CureConsumerCase.declared_timeouts([tagged, untagged])) ==
                 [{tagged, 5_000}, {tagged, 6_000}]
      end)

    assert diagnostic =~ "missing=2 compiled=2"
    assert diagnostic =~ "phase=timeout_require event=end elapsed_ms="
    assert diagnostic =~ "phase=timeout_readback event=start"
    refute diagnostic =~ dir
    refute File.exists?(ran)

    # The map still has both requested keys; only the actual file callback
    # distinguishes the omitted, untagged file from a compiled untagged file.
    assert_raise RuntimeError, ~r/coverage mismatch: requested 2, completed 1/, fn ->
      CureConsumerCase.declared_timeouts([tagged, untagged], File.cwd!(), compile_files: [tagged])
    end

    # A different file without ExUnit tests adds no timeout-map entry.
    # Replacing the requested untagged file with this one leaves the two
    # preseeded keys and completed count unchanged, but not file identity.
    unexpected = Path.join(dir, "unexpected_no_tag.exs")

    File.write!(unexpected, """
    defmodule Elzoo.TimeoutUnexpectedFixture do
      def value, do: :ok
    end
    """)

    assert_raise RuntimeError, ~r/coverage mismatch: requested 2, completed 2/, fn ->
      CureConsumerCase.declared_timeouts([tagged, untagged], File.cwd!(),
        compile_files: [tagged, unexpected]
      )
    end

    File.write!(untagged, "System.halt(0)")

    assert_raise RuntimeError,
                 ~r/compiling 1 test files for their timeouts failed \(exit 0\)/,
                 fn ->
                   CureConsumerCase.declared_timeouts([untagged])
                 end
  end

  defp timeout_fixture_with_marker(path) do
    String.replace(
      @timeout_fixture_no_tag,
      ~S|flunk("UNEXPECTED_FIXTURE_EXECUTION")|,
      "File.write!(#{inspect(path)}, \"ran\")"
    )
  end

  test "loaded and missing metadata agree; the all-loaded path does not launch a child" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    a = Path.join(dir, "a_test.exs")
    b = Path.join(dir, "b_test.exs")
    File.write!(a, @timeout_fixture_b)
    ran = Path.join(dir, "test_body_ran")
    File.write!(b, timeout_fixture_with_marker(ran))
    owner = Path.join(dir, "owner.exs")

    File.write!(owner, """
    Code.require_file(#{inspect(@helper)})
    ExUnit.start(autorun: false, seed: 0, exclude: [:test], include: [owner: true])
    Code.require_file(#{inspect(a)})

    defmodule MetadataOwnerTest do
      use ExUnit.Case
      @tag owner: true
      test "owner" do
        root = #{inspect(File.cwd!())}
        a = #{inspect(a)}
        b = #{inspect(b)}
        assert Enum.sort(Elzoo.CureConsumerCase.declared_timeouts([a, b], root)) ==
          [{a, 5_000}, {a, 6_000}]
        Code.require_file(b)
        assert Enum.sort(Elzoo.CureConsumerCase.declared_timeouts([a, b], root)) ==
          [{a, 5_000}, {a, 6_000}]
      end
    end

    result = ExUnit.run()
    System.halt(if result.failures == 0, do: 0, else: 1)
    """)

    {output, status} =
      System.cmd("elixir", ["-pa", Mix.Project.compile_path(), owner],
        cd: dir,
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "loaded=1 missing=1 compiled=1"
    assert output =~ "loaded=2 missing=0 compiled=0"
    assert length(Regex.scan(~r/phase=timeout_launch event=start/, output)) == 1
    refute File.exists?(ran)
  end

  # ELZ-463, review fourth pass: the child that compiles unloaded test files is owned like a consumer VM, so it
  # ends when ExUnit kills its caller on the caller's limit.
  test "the timeouts child ends when its owning test is killed on its limit" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    pid_file = Path.join(dir, "child.pid")

    # Give the compiler observations real repository-relative labels, not
    # merely the redaction used for files outside the repository.
    relative_dir = Path.basename(dir)
    fixtures = Path.join(File.cwd!(), relative_dir)
    on_exit(fn -> File.rm_rf!(fixtures) end)
    File.mkdir!(fixtures)
    done = Path.join(fixtures, "done_test.exs")
    held = Path.join(fixtures, "slow_test.exs")

    # The trailing partial write occurs before the actual each_file callback.
    # The held source also writes without a newline, so interleaving the two
    # compiler workers cannot repair the missing marker boundary.
    ready = Path.join(dir, "source_finished")

    File.write!(
      done,
      @timeout_fixture_b <>
        """
        IO.write("ORDINARY_PARTIAL_COMPILER_OUTPUT")
        File.write!(#{inspect(ready)}, "ready")
        """
    )

    File.write!(held, """
    # Wait for the other source's explicit signal, not elapsed time.
    Stream.repeatedly(fn ->
      Process.sleep(10)
      File.exists?(#{inspect(ready)})
    end) |> Enum.find(& &1)

    IO.write("UNRETAINED_TIMEOUT_OUTPUT_SENTINEL")
    port = Port.open({:spawn_executable, System.find_executable("sleep")}, [:exit_status, args: ["120"]])
    {:os_pid, descendant} = Port.info(port, :os_pid)
    File.write!(#{inspect(pid_file)}, System.pid() <> " " <> Integer.to_string(descendant))
    Process.sleep(120_000)

    defmodule Elzoo.SlowTimeoutFixtureTest do
      use ExUnit.Case
      test "never compiled", do: :ok
    end
    """)

    output = timeout_owner!(dir, [done, held], :timeout_require, 20_000)

    # Check the actual process tree even if a later diagnostic assertion fails.
    assert File.exists?(pid_file), "the child did not reach the fixture before its owner was killed"
    assert kill_running(String.split(File.read!(pid_file)), 0) == []
    diagnostic = assert_timeout_progress(output, "timeout_guard", :timeout_require)

    assert diagnostic =~
             "missing=2 compiled=1 last=#{relative_dir}/done_test.exs remaining_sample=#{relative_dir}/slow_test.exs "

    refute diagnostic =~ "ORDINARY_PARTIAL_COMPILER_OUTPUT"
    refute diagnostic =~ "UNRETAINED_TIMEOUT_OUTPUT_SENTINEL"
    refute diagnostic =~ dir
    refute diagnostic =~ File.cwd!()
  end

  test "the killed pre-child timeout owner retains progress and removes scratch without launching a port" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    fixture = Path.join(dir, "not_loaded_test.exs")
    File.write!(fixture, @timeout_fixture_no_tag)

    output = timeout_owner!(dir, [fixture], :timeout_pre_child, 1_500)
    diagnostic = assert_timeout_progress(output, "timeout_guard", :timeout_pre_child)
    assert diagnostic =~ "missing=1 compiled=0"
    refute output =~ "phase=timeout_launch event=start"
    refute diagnostic =~ dir
  end

  defp timeout_owner!(dir, files, phase, limit) do
    owner = Path.join(dir, "owner.exs")

    File.write!(owner, """
    Code.require_file(#{inspect(@helper)})
    ExUnit.start(autorun: false, seed: 0)

    defmodule TimeoutsOwnerTest do
      use ExUnit.Case

      @tag timeout: #{limit}
      test "owner" do
        Elzoo.CureConsumerCase.declared_timeouts(#{inspect(files)}, #{inspect(File.cwd!())},
          before_child: fn progress, scratch ->
            :persistent_term.put(:held_progress, progress)
            :persistent_term.put(:held_scratch, scratch)
            if #{phase == :timeout_pre_child}, do: Process.sleep(:infinity)
          end)
      end
    end

    ExUnit.run()
    IO.puts("PROGRESS HOLDER STOPPED=" <> to_string(not Process.alive?(:persistent_term.get(:held_progress))))
    IO.puts("SCRATCH REMOVED=" <> to_string(not File.exists?(:persistent_term.get(:held_scratch))))
    """)

    {output, _} =
      System.cmd("elixir", ["-pa", Mix.Project.compile_path(), owner],
        cd: dir,
        stderr_to_stdout: true
      )

    assert output =~ "test timed out after #{limit}ms", output
    assert output =~ "PROGRESS HOLDER STOPPED=true"
    assert output =~ "SCRATCH REMOVED=true"
    output
  end

  test "the same consumer without the uncopied call passes" do
    destination = lib_consumer!("defmodule Rare do\n  def rare(x), do: x\nend\n")
    output = CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=copied_only")
    assert output =~ "Result: 1 passed"
  end

  test "a copied assertion failure cannot be accepted as a completed consumer" do
    destination = consumer!("assert 1 == 2")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=assertion_failure")
      end

    assert error.message =~ "assert 1 == 2"
    assert error.message =~ "Result: 0/1 passed"
  end

  test "a normally completed consumer is accepted and distinguishes compile and test execution" do
    destination = consumer!("")

    diagnostic =
      ExUnit.CaptureIO.capture_io(fn ->
        output = CureConsumerCase.run_consumer_suite!(destination, [], [], "", "consumer=completed")
        assert output =~ "Result: 63 passed"
        assert output =~ "Result: 1 passed"
      end)

    assert diagnostic =~ "phase=consumer_compile event=start"
    assert diagnostic =~ "phase=consumer_compile event=end elapsed_ms="
    assert diagnostic =~ "phase=consumer_test event=start"
    assert diagnostic =~ "phase=consumer_test event=end elapsed_ms="
    assert diagnostic =~ "status=completed"
    assert diagnostic =~ "slowest=ControlledTest test controlled:"
  end

  test "a killed real CaseTemplate setup owner reports its phase and removes its destination and holder" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    owner = Path.join(dir, "setup_owner.exs")

    File.write!(owner, """
    Code.require_file(#{inspect(@helper)})
    ExUnit.start(autorun: false, seed: 0)

    defmodule SetupOwnerTest do
      use Elzoo.CureConsumerCase

      def hold_setup(progress, destination) do
        :persistent_term.put(:held_progress, progress)
        :persistent_term.put(:held_destination, destination)
        IO.puts("SETUP_ENTERED_WITH_DESTINATION=" <> to_string(File.regular?(Path.join(destination, "mix.exs"))))
        Process.sleep(:infinity)
      end

      @tag timeout: 1_500
      @tag consumer_id: "held-setup"
      @tag consumer_setup_probe: {__MODULE__, :hold_setup}
      test "owner", _context do
        flunk("setup unexpectedly completed")
      end
    end

    ExUnit.run()
    progress = :persistent_term.get(:held_progress)
    destination = :persistent_term.get(:held_destination)
    IO.puts("PROGRESS HOLDER STOPPED=" <> to_string(is_pid(progress) and not Process.alive?(progress)))
    IO.puts("DESTINATION REMOVED=" <> to_string(not File.exists?(destination)))
    # Independent cleanup after the observations, even if the ordinary cleanup failed.
    if is_pid(progress) and Process.alive?(progress), do: Process.exit(progress, :kill)
    File.rm_rf!(destination)
    """)

    {output, _} =
      System.cmd("elixir", ["-pa", Mix.Project.compile_path(), owner],
        cd: dir,
        stderr_to_stdout: true
      )

    assert output =~ "SETUP_ENTERED_WITH_DESTINATION=true"
    assert output =~ "test timed out after 1500ms"
    assert_timeout_progress(output, "consumer=held-setup", :fixture_setup)
    assert output =~ "PROGRESS HOLDER STOPPED=true"
    assert output =~ "DESTINATION REMOVED=true"
    refute output =~ "phase=plan_write event=start"
    refute output =~ "phase=consumer_compile event=start"
  end

  test "the progress holder stops when its owner dies before registering any cleanup callback" do
    test = self()

    owner =
      spawn(fn ->
        {:ok, holder} =
          Elzoo.CureConsumerProgress.start(self(), "consumer=owner_before_cleanup", :fixture_setup)

        send(test, {:holder, holder})
        Process.sleep(:infinity)
      end)

    assert_receive {:holder, holder}, 5_000
    ref = Process.monitor(holder)

    try do
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}, 5_000
    after
      if Process.alive?(owner), do: Process.exit(owner, :kill)
      if Process.alive?(holder), do: Process.exit(holder, :kill)
    end
  end

  test "a killed planning owner retains its pre-port phase and stops the progress holder" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    owner = Path.join(dir, "planning_owner.exs")

    File.write!(owner, """
    Code.require_file(#{inspect(@helper)})
    ExUnit.start(autorun: false, seed: 0)

    defmodule PlanningOwnerTest do
      use ExUnit.Case

      @tag timeout: 1_500
      test "owner" do
        Elzoo.CureConsumerCase.assert_cure_consumer(%{}, ["planning"],
          before_plan: fn progress ->
            :persistent_term.put(:held_progress, progress)
            IO.puts("PLANNING_ENTERED_WITHOUT_PORT")
            Process.sleep(:infinity)
          end
        )
      end
    end

    ExUnit.run()
    IO.puts("PROGRESS HOLDER STOPPED=" <> to_string(not Process.alive?(:persistent_term.get(:held_progress))))
    """)

    {output, _} =
      System.cmd("elixir", ["-pa", Mix.Project.compile_path(), owner],
        cd: dir,
        stderr_to_stdout: true
      )

    assert output =~ "PLANNING_ENTERED_WITHOUT_PORT"
    assert output =~ "test timed out after 1500ms"
    assert_timeout_progress(output, "consumer=planning", :plan_write)
    assert output =~ "PROGRESS HOLDER STOPPED=true"
    refute output =~ "phase=consumer_compile event=start"
  end

  test "a killed copied-compilation owner retains compile phase and stops its descendants" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)

    rows =
      killed_owner!(
        dir,
        ~S|Task.start(fn -> System.cmd("sh", ["-c", "sleep 600 & sleep 600"]) end)|,
        ~S|Enum.count(rows, &(elem(&1, 2) == "sleep")) == 2|,
        :consumer_compile
      )

    assert Enum.count(rows, &(List.last(&1) == "sleep")) == 2
    assert kill_running(Enum.map(rows, &hd/1), 0) == []
  end

  test "a consumer whose owning test is killed on its timeout stops with its descendants" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)

    # A port child (OTP gives it a session of its own) with a background grandchild.
    rows =
      killed_owner!(
        dir,
        ~S|Task.start(fn -> System.cmd("sh", ["-c", "sleep 600 & sleep 600"]) end)|,
        ~S|Enum.count(rows, &(elem(&1, 2) == "sleep")) == 2|
      )

    left = kill_running(Enum.map(rows, &hd/1), 0)

    # The consumer VM, its port helper erl_child_setup, the port child sh and its two sleep children.
    assert Enum.map(rows, &List.last/1)
           |> Enum.frequencies()
           |> Map.take(~w(sh sleep erl_child_setup)) ==
             %{"sh" => 1, "sleep" => 2, "erl_child_setup" => 1}

    assert left == [], "still running after the owner was killed: #{inspect(left)}"
  end

  test "a consumer whose owning test is killed while a descendant forks stops with every child" do
    dir = CureConsumerCase.create_destination!()
    on_exit(fn -> File.rm_rf!(dir) end)
    forked = Path.join(dir, "forked")

    # A port child that forks continuously; the tree is recorded once two of its children run `sleep`.
    rows =
      killed_owner!(
        dir,
        "Task.start(fn -> System.cmd(\"python3\", #{inspect(["-I", "-c", @forker, forked])}) end)",
        ~S|Enum.count(rows, &(elem(&1, 2) == "sleep")) >= 2|
      )

    children = String.split(File.read!(forked))

    # A killed forker can take a moment to end (it unmaps 60,000 mappings); an escaped child is a `sleep 60`.
    left = kill_running(Enum.map(rows, &hd/1) ++ children, 40)
    # A child logged after the first read (a forker that cleanup missed went on forking) counts too.
    later = String.split(File.read!(forked)) -- children
    left = if later != [], do: left ++ kill_running(later, 0), else: left

    assert length(children) >= 3

    assert left == [],
           "still running after the owner was killed: #{inspect(left)} of #{length(children)} forked"
  end

  # Runs a consumer whose test evaluates `start`, waits until `ready` holds for `rows`, its OS process tree
  # ({pid, ppid, comm} of its own OS PID and every descendant's, from `ps`), writes that tree to a record in
  # `dir` and keeps writing output (the end of its output pipe would end it before its children). Its owner
  # is an inner ExUnit test that ExUnit kills on its timeout. Returns the recorded rows as [pid, ppid, comm].
  defp killed_owner!(dir, start, ready, phase \\ :consumer_test) do
    record = Path.join(dir, "descendants")

    # Independent safety cleanup if a diagnostic assertion fails before the
    # caller checks the recorded tree. The ordinary checks below still
    # observe the actual harness cleanup before this fallback runs.
    on_exit(fn ->
      recorded =
        case File.read(record) do
          {:ok, data} ->
            for line <- String.split(data, "\n", trim: true),
                [pid | _] <- [String.split(line)],
                do: pid

          _ ->
            []
        end

      forked =
        case File.read(Path.join(dir, "forked")) do
          {:ok, data} -> String.split(data)
          _ -> []
        end

      pids = Enum.uniq(recorded ++ forked)
      if pids != [], do: kill_running(pids, 0)
    end)

    tree =
      String.replace(
        ~S"""
        root = System.pid()

        tree = fn ->
          {table, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid=,comm="])
          rows = for line <- String.split(table, "\n", trim: true),
                     [pid, ppid, comm | _] <- [String.split(line)], Path.basename(comm) != "ps",
                     do: {pid, ppid, Path.basename(comm)}
          seen = Enum.reduce(1..10, MapSet.new([root]), fn _, seen ->
            Enum.reduce(rows, seen, fn {pid, ppid, _}, seen ->
              if ppid in seen, do: MapSet.put(seen, pid), else: seen
            end)
          end)
          Enum.filter(rows, fn {pid, _, _} -> pid in seen end)
        end

        rows = Enum.find_value(1..200, fn _ ->
          rows = tree.()
          if READY, do: rows, else: Process.sleep(50) && nil
        end)

        File.write!(RECORD, Enum.map_join(rows, "\n", fn {pid, ppid, comm} -> "#{pid} #{ppid} #{comm}" end))
        IO.puts("UNRETAINED_OUTPUT_SENTINEL")
        Stream.repeatedly(fn -> IO.write("."); Process.sleep(2) end) |> Stream.run()
        """,
        ["READY", "RECORD"],
        fn
          "READY" -> ready
          "RECORD" -> inspect(record)
        end
      )

    destination =
      if phase == :consumer_compile do
        destination = consumer!("")
        File.mkdir!(Path.join(destination, "lib"))
        File.write!(Path.join(destination, "lib/held_compile.ex"), start <> "\n" <> tree)
        destination
      else
        consumer!(start <> "\n" <> tree)
      end

    owner = Path.join(dir, "owner.exs")

    File.write!(owner, """
    Code.require_file(#{inspect(@helper)})
    ExUnit.start(autorun: false, seed: 0)

    defmodule OwnerTimeoutTest do
      use ExUnit.Case

      # The only short limit: this controlled owner is meant to be killed on it.
      @tag timeout: 10_000
      test "owner" do
        Elzoo.CureConsumerCase.with_consumer_progress("consumer=owner", :consumer_bootstrap, fn progress ->
          :persistent_term.put(:held_progress, progress)
          Elzoo.CureConsumerCase.run_consumer_suite!(#{inspect(destination)}, [], [], "", "consumer=owner", progress: progress)
        end)
      end
    end

    ExUnit.run()
    IO.puts("PROGRESS HOLDER STOPPED=" <> to_string(not Process.alive?(:persistent_term.get(:held_progress))))
    """)

    {output, _} =
      System.cmd("elixir", ["-pa", Mix.Project.compile_path(), owner],
        cd: dir,
        stderr_to_stdout: true
      )

    assert output =~ "test timed out after 10000ms", output
    diagnostic = assert_timeout_progress(output, "consumer=owner", phase)
    assert output =~ "PROGRESS HOLDER STOPPED=true"
    refute diagnostic =~ "UNRETAINED_OUTPUT_SENTINEL"
    refute diagnostic =~ destination

    if phase == :consumer_test do
      assert diagnostic =~ "active=ControlledTest test controlled:"
    else
      refute output =~ "phase=consumer_test event=start"
    end

    assert File.exists?(record),
           "the consumer recorded no descendants before its owner was killed\n" <> output

    for line <- File.read!(record) |> String.split("\n"), do: String.split(line)
  end

  defp assert_timeout_progress(output, label, phase) do
    assert [diagnostic] =
             output
             |> String.split("\n")
             |> Enum.filter(
               &String.starts_with?(&1, "ELZOO CONSUMER PROGRESS #{label} status=owner_terminated")
             )

    assert diagnostic =~ "phase=#{phase} "
    assert [_, elapsed] = Regex.run(~r/phase_elapsed_ms=(\d+)/, diagnostic)
    assert String.to_integer(elapsed) > 0
    assert byte_size(diagnostic) < 4_096
    diagnostic
  end

  # `ps` rows ("pid stat command") of the PIDs of `pids` that still run, killed so none outlives the case. A
  # zombie has ended and waits only to be reaped. With `tries`, a process gets up to `tries` × 50 ms to end.
  defp kill_running(pids, tries) do
    {table, _} = System.cmd("ps", ["-o", "pid=,stat=,comm=", "-p", Enum.join(pids, ",")])

    left =
      for line <- String.split(table, "\n", trim: true),
          [pid, stat | _] <- [String.split(line)],
          not String.starts_with?(stat, "Z"),
          do: {pid, String.trim(line)}

    left_pids = Enum.map(left, &elem(&1, 0))

    cond do
      left == [] ->
        []

      tries > 0 ->
        Process.sleep(50)
        kill_running(left_pids, tries - 1)

      true ->
        System.cmd("kill", ["-KILL" | left_pids], stderr_to_stdout: true)
        Enum.map(left, &elem(&1, 1))
    end
  end
end
