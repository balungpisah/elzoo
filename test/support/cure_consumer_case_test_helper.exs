# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CureConsumerProgress do
  @moduledoc false
  use GenServer

  def start(owner, label, phase) do
    GenServer.start(__MODULE__, {owner, label, phase})
  end

  def get_and_update(pid, fun), do: GenServer.call(pid, {:get_and_update, fun})
  def update(pid, fun), do: GenServer.call(pid, {:update, fun})
  def finish(pid, status, timeout \\ 5_000), do: GenServer.call(pid, {:finish, status}, timeout)

  def init({owner, label, phase}) do
    # Monitor from init, not from the owner after start: owner death even
    # before the on_exit callback is installed cannot orphan this holder.
    ref = Process.monitor(owner)
    now = System.monotonic_time(:millisecond)

    {:ok,
     {ref,
      %{
        label: label,
        started: now,
        phase: phase,
        since: now,
        completed: %{},
        active: %{},
        slowest: nil,
        timeout_files: nil
      }}}
  end

  def handle_call({:get_and_update, fun}, _, {ref, state}) do
    {reply, next} = fun.(state)
    {:reply, reply, {ref, next}}
  end

  def handle_call({:update, fun}, _, {ref, state}),
    do: {:reply, :ok, {ref, fun.(state)}}

  def handle_call({:finish, status}, _, {_, state} = held) do
    report(state, status)
    {:stop, :normal, :ok, held}
  end

  def handle_info({:DOWN, ref, :process, _, _}, {ref, state} = held) do
    report(state, :owner_terminated)
    {:stop, :normal, held}
  end

  defp report(s, status) do
    device = if status == :owner_terminated, do: :stderr, else: :stdio
    now = System.monotonic_time(:millisecond)
    elapsed = max(now - s.since, 0)

    completed =
      s.completed |> Enum.sort() |> Enum.map_join(",", fn {phase, ms} -> "#{phase}:#{ms}" end)

    active =
      s.active
      |> Enum.sort()
      |> Enum.map_join(",", fn {name, at} -> "#{name}:#{max(now - at, 0)}ms" end)

    slowest =
      case s.slowest do
        nil -> "none"
        {name, ms} -> "#{name}:#{ms}ms"
      end

    IO.puts(
      device,
      "ELZOO CONSUMER PHASE #{s.label} phase=#{s.phase} event=end elapsed_ms=#{elapsed} monotonic_ms=#{now}"
    )

    files =
      case s.timeout_files do
        nil ->
          ""

        f ->
          " ids=#{f.ids} loaded=#{f.loaded} missing=#{f.missing} compiled=#{f.compiled}" <>
            " last=#{f.last || "none"} remaining_sample=#{Enum.join(Enum.take(f.remaining, 4), ",")}" <>
            " long_sample=#{Enum.join(f.long, ",")}"
      end

    IO.puts(
      device,
      "ELZOO CONSUMER PROGRESS #{s.label} status=#{status} phase=#{s.phase} phase_elapsed_ms=#{elapsed} total_elapsed_ms=#{max(now - s.started, 0)} completed=#{completed} active=#{active} slowest=#{slowest}#{files}"
    )
  end
end

defmodule Elzoo.CureConsumerCase do
  @moduledoc """
  Shared harness for the copied-consumer tests (ELZ-049).

  The helpers below moved verbatim from `test/export_test.exs`, where every consumer ran in one
  `async: false` module. Database-free consumers now run from three `async: true` modules, so
  up to three consumer VMs run at the same time (two where `max_cases` is 2, see
  test/test_helper.exs). Consumers that need PostgreSQL stay in
  sequence in `Elzoo.ExportTest`: the CI job prepares one disposable database.
  ELZ-582 places request-route-retry there too, without a database Need, to
  avoid overlap with the async skill differential and consumer groups.
  """
  use ExUnit.CaseTemplate
  alias Elzoo.CureConsumerProgress, as: Progress

  @root File.cwd!()

  # Consumers whose copy closure names a PostgreSQL provider (postgrex, ecto_sql, oban). They
  # share `ELZOO_TEST_DATABASE_URL`, so they run in sequence. `integration/ai-text` (ELZ-091) copies
  # integration/sql through delivery/effect-intent.
  @postgres_consumer_ids ~w(integration/sql integration/jobs assembly/durable-job integration/ai-text state/scheduler)

  # ELZ-091: the per-ID consumer of the provider-neutral AI text interface. Its closure must hold no
  # provider Piece and no provider library: the interface works without any provider.
  @ai_text_id "integration/ai-text"
  @forbidden_providers ~w(req_llm plug)
  @no_provider_check """
  for module <- [ReqLLM, Plug, Plug.Conn, Elzoo.AiText.Anthropic] do
    unless :code.which(module) == :non_existing,
      do: raise("provider code is loadable in the ai-text consumer: " <> inspect(module))
  end
  IO.puts("ai-text consumer: no provider module, ReqLLM or Plug loadable")
  """

  # Database-free consumers, in three groups balanced by the measured `total` seconds on main
  # `0a42370` (the first fast runner job 128581094645): about 65 s, 65 s and 60 s in sequence. The
  # group of a consumer changes only its position in the run, never its test.
  @database_free_groups %{
    a: ~w(delivery/routing core/selection state/checkpoint
         delivery/request-reply delivery/dead-letter runtime/host),
    b: ~w(assembly/ingest-json-unit runtime/adapter core/wiring core/assembly state/event-log
         delivery/transformation core/edge core/operator),
    c: ~w(workflow/state-machine delivery/retry-timeout delivery/windowed-idempotency state/outbox
         delivery/idempotency core/envelope delivery/backpressure core/port)
  }

  @consumer_test_modules [
    Elzoo.ExportTest,
    Elzoo.ConsumerGroupATest,
    Elzoo.ConsumerGroupBTest,
    Elzoo.ConsumerGroupCTest
  ]

  def postgres_consumer_ids, do: @postgres_consumer_ids
  def database_free_groups, do: @database_free_groups
  def database_free_group(name), do: Map.fetch!(@database_free_groups, name)
  def consumer_test_modules, do: @consumer_test_modules
  def postgres_providers, do: ~w(postgrex ecto_sql oban postgresql)

  # ELZ-218: the text of the `test/test_helper.exs` of a copied consumer, in one place. A default
  # `assert_receive` asserts that a message arrives, not a time, so the consumer gets 5,000 ms as
  # test/test_helper.exs does (ELZ-189 chose that value). `refute_receive` keeps its default.
  def consumer_test_helper({:ok, ms}),
    do: "ExUnit.start(seed: 0, timeout: #{ms}, assert_receive_timeout: 5_000)\n"

  def consumer_test_helper(:error), do: "ExUnit.start(seed: 0, assert_receive_timeout: 5_000)\n"

  using do
    quote do
      import Elzoo.CureConsumerCase,
        only: [assert_cure_consumer: 2, assert_cure_consumer: 3, timed: 2, project: 2]

      require Elzoo.CureConsumerCase
    end
  end

  defp destination_path do
    Path.join(
      System.tmp_dir!(),
      "elzoo-consumer-" <> Base.encode16(:crypto.strong_rand_bytes(16))
    )
  end

  def create_destination! do
    destination = destination_path()
    File.mkdir!(destination)
    destination
  end

  setup context do
    # Named per-ID tests use the same owner for CaseTemplate setup and the
    # body. Establish the diagnostic before destination creation or Registry
    # loading, and register path cleanup before doing the first write.
    progress =
      case context[:consumer_id] || context[:new_piece_consumer] do
        id when is_binary(id) ->
          start_progress("consumer=" <> id, :fixture_setup)

        _ ->
          if context[:timeout_guard], do: start_progress("timeout_guard", :guard_fixture_setup)
      end

    destination = destination_path()
    on_exit(fn -> File.rm_rf!(destination) end)
    File.mkdir!(destination)
    File.write!(Path.join(destination, "mix.exs"), project([], false))

    # The controlled setup timeout holds this actual setup, before the
    # Registry is loaded and before the test body/any consumer port exists.
    case context[:consumer_setup_probe] do
      {module, function} -> apply(module, function, [progress, destination])
      nil -> :ok
    end

    {:ok,
     destination: destination, registry: Elzoo.Registry.load!(@root), consumer_progress: progress}
  end

  # Per-test limit for the concurrent database-free groups. Measured basis (PR #90, run
  # 42454973591): with three concurrent consumer VMs on the two-core machine B runner under
  # about 30 minutes of sustained load, `assembly/request-route-retry` rose from 35.8 s
  # (sequential) to 99.1 s in the last completed repeat, and two later repeats went over the 120 s
  # limit by an unknown amount. 240 s is 2x that 120 s lower bound. The two-VM setup that
  # test/test_helper.exs now enforces on that runner (`max_cases`) is to be measured by the PR's
  # later repeat series. Most sequential consumers keep the 120 s default; the
  # ELZ-582 database-free serial exception retains its own measured limit in ExportTest.
  @concurrent_timeout 240_000
  def concurrent_timeout, do: @concurrent_timeout

  @doc """
  Defines one per-ID consumer test for each ID. The name and the `consumer_id` tag are the same
  in every module, so `--exclude consumer_id:<id>` (ELZ-038) keeps working. `:timeout` is the
  per-test limit (default 120 s; the concurrent groups pass `concurrent_timeout/0`).
  """
  defmacro consumer_tests(ids, opts \\ []) do
    quote bind_quoted: [ids: ids, opts: opts] do
      for id <- ids do
        @tag timeout: Keyword.get(opts, :timeout, 120_000)
        @tag consumer_id: id
        test "#{id} carries its own checks into an independent consumer", ctx do
          assert_cure_consumer(ctx, [unquote(id)])
        end
      end
    end
  end

  # ELZ-045: observation only. One line per step, monotonic clock. Printed on
  # success, assertion failure, raise or exit; not when ExUnit kills the test
  # process on a tag timeout.
  def timed(label, fun) do
    started = System.monotonic_time(:millisecond)

    try do
      fun.()
    after
      seconds = (System.monotonic_time(:millisecond) - started) / 1000
      IO.puts("ELZOO TIMING #{label} seconds=#{:erlang.float_to_binary(seconds, decimals: 1)}")
    end
  end

  defp consumer_label(ids),
    do: "consumer=" <> if(length(ids) == 1, do: hd(ids), else: "aggregate(#{length(ids)})")

  # The holder monitors the owner starting in its init; on_exit also joins
  # the holder so the diagnostic has been emitted before the external test VM
  # may exit, even when the ExUnit owner was killed in setup.
  defp start_progress(label, phase) do
    {:ok, progress} = Progress.start(self(), label, phase)

    ExUnit.Callbacks.on_exit(fn ->
      ref = Process.monitor(progress)

      if Process.alive?(progress) do
        try do
          Progress.finish(progress, :owner_terminated, 500)
        catch
          :exit, _ -> :ok
        end
      end

      receive do
        {:DOWN, ^ref, :process, ^progress, _} -> :ok
      after
        1_000 ->
          Process.exit(progress, :kill)
          Process.demonitor(ref, [:flush])
      end
    end)

    IO.puts(
      "ELZOO CONSUMER PHASE #{label} phase=#{phase} event=start monotonic_ms=#{System.monotonic_time(:millisecond)}"
    )

    progress
  end

  @doc false
  def with_consumer_progress(label, phase, fun, existing \\ nil) do
    progress = existing || start_progress(label, phase)
    progress_phase(progress, phase)
    finish_consumer_progress(progress, fn -> fun.(progress) end)
  end

  defp finish_consumer_progress(progress, fun) do
    try do
      fun.()
    catch
      kind, reason ->
        try do
          Progress.finish(progress, kind)
        catch
          :exit, _ -> :ok
        end

        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        Progress.finish(progress, :completed)
        result
    end
  end

  @doc false
  def progress_phase(progress, phase) do
    now = System.monotonic_time(:millisecond)

    case Progress.get_and_update(progress, fn s ->
           if s.phase == phase do
             {nil, s}
           else
             elapsed = max(now - s.since, 0)

             {{s.label, s.phase, elapsed},
              %{s | phase: phase, since: now, completed: Map.put(s.completed, s.phase, elapsed)}}
           end
         end) do
      nil ->
        :ok

      {label, previous, elapsed} ->
        IO.puts(
          "ELZOO CONSUMER PHASE #{label} phase=#{previous} event=end elapsed_ms=#{elapsed} monotonic_ms=#{now}"
        )

        IO.puts("ELZOO CONSUMER PHASE #{label} phase=#{phase} event=start monotonic_ms=#{now}")
    end
  catch
    # Port cleanup still owns the real process tree, even if a progress
    # holder has already stopped; a diagnostic must never close its output
    # pipe or abandon that tree.
    :exit, _ -> :ok
    :error, _ -> :ok
  end

  def assert_cure_consumer(ctx, ids, opts \\ []) do
    label = consumer_label(ids)

    run = fn progress ->
      timed("#{label} total", fn -> assert_cure_consumer_steps(ctx, ids, opts, label, progress) end)
    end

    case ctx[:consumer_progress] do
      nil ->
        with_consumer_progress(label, :plan_write, run)

      progress ->
        progress_phase(progress, :plan_write)
        finish_consumer_progress(progress, fn -> run.(progress) end)
    end
  end

  defp assert_cure_consumer_steps(ctx, ids, opts, label, progress) do
    plan =
      timed("#{label} plan_write", fn ->
        # The controlled pre-port owner test holds this actual planning
        # boundary, after the retained diagnostic has been registered.
        if before_plan = opts[:before_plan], do: before_plan.(progress)
        plan = Elzoo.Export.plan!(ctx.registry, ids, ctx.destination)
        Elzoo.Export.write!(plan)
        plan
      end)

    progress_phase(progress, :setup)

    File.write!(
      Path.join(ctx.destination, "mix.exs"),
      project(
        consumer_applications(plan),
        Map.has_key?(plan.providers, "cure"),
        source_dependencies!(plan, Mix.Project.deps_paths())
      )
    )

    # ELZ-091: the merged install configuration of the selection, written as the generated install
    # file tells a consumer to. Without a declared line no config file is written (today's layout).
    settings = configuration_settings(plan)

    if plan.configuration != [] do
      File.mkdir_p!(Path.join(ctx.destination, "config"))

      File.write!(
        Path.join(ctx.destination, "config/config.exs"),
        Enum.join(["import Config" | plan.configuration], "\n") <> "\n"
      )
    end

    ai_text_only? = ids == [@ai_text_id]
    if ai_text_only?, do: assert_no_ai_text_provider!(plan)

    helper = consumer_test_helper(Keyword.fetch(opts, :inner_timeout))

    File.write!(Path.join(ctx.destination, "test/test_helper.exs"), helper)

    # ELZ-153: the consumer of an added Piece (small gate) gives the inner run only the test files that
    # the plan wrote for that ID. The closure is planned, written and compiled as for every consumer; the
    # test files of its dependencies stay on disk and are not loaded. No option: every test file runs.
    # ELZ-542: an aggregate shard gives a list of IDs; the inner run takes the test files of each of them.
    inner_tests =
      case Keyword.fetch(opts, :only_tests_of) do
        {:ok, id} when is_binary(id) -> own_test_files!(plan, id)
        {:ok, [_ | _] = own} -> own |> Enum.flat_map(&own_test_files!(plan, &1)) |> Enum.uniq()
        :error -> []
      end

    compile_only? = Keyword.get(opts, :compile_only, false)

    # Reuse only compiled upstream dependency artifacts. A fresh VM gets no
    # elzoo ebin, project sources, or runtime application. The fixture keeps
    # these injected upstream code paths for compiler/test use. Compilation may
    # start Cure; the second VM below tests runtime without the compiler. This
    # is not a cold dependency-fetch or release-assembly test.
    graph = Mix.Project.deps_tree()

    roots =
      for {_, p} <- plan.providers,
          p["source"] != "platform",
          do: String.to_existing_atom(p["package"])

    apps = provider_closure(roots, graph, MapSet.new())

    paths =
      Path.wildcard(Path.join([@root, "_build", "test", "lib", "*", "ebin"]))
      |> Enum.filter(&MapSet.member?(apps, Path.basename(Path.dirname(&1))))

    output =
      run_consumer_suite!(
        ctx.destination,
        paths,
        inner_tests,
        if(ai_text_only?, do: @no_provider_check, else: ""),
        label,
        Keyword.take(opts, [:slowest_modules, :compile_only]) ++ [progress: progress]
      )

    # ELZ-542: the whole-catalogue consumer compiles and starts every ready Piece; it runs no inner test.
    unless compile_only? do
      assert output =~ "passed"
      refute output =~ "0 tests"
    end

    refute File.exists?(Path.join(ctx.destination, "lib/elzoo/application.ex"))

    if ai_text_only? do
      assert output =~ "ai-text consumer: no provider module, ReqLLM or Plug loadable"
      assert_no_provider_behaviour!(ctx.destination)
    end

    if settings != [] do
      progress_phase(progress, :runtime_configuration)
      assert_configuration_before_start!(ctx, paths, settings, label, plan)
    end

    runtime_paths =
      [
        Path.join(ctx.destination, "_build/test/lib/consumer/ebin")
        | Enum.reject(paths, &(Path.basename(Path.dirname(&1)) == "cure"))
      ]

    runtime = """
    if :code.which(Cure.Compiler) != :non_existing, do: raise("compiler leaked into runtime")
    {:ok, _} = Application.ensure_all_started(:consumer)
    if :code.which(:"Cure.Elzoo.Composition") != :non_existing do
      {:Transition, 0, :none} = apply(:"Cure.Elzoo.Composition", :discard, [0, :input])
    end
    if :code.which(Elzoo.WindowedIdempotency) != :non_existing do
      {:ok, state} = Elzoo.WindowedIdempotency.new(3, 2)
      message = {:Message, 1, 1, 1, 10}
      {:ok, {next, {:some, ^message}}, :fresh} = Elzoo.WindowedIdempotency.receive(state, message)
      {:ok, {^next, :none}, :duplicate} = Elzoo.WindowedIdempotency.receive(next, message)
      if :code.which(Elzoo.Application) != :non_existing,
        do: raise("Elzoo.Application leaked into windowed consumer")
    end
    if :code.which(Elzoo.Backpressure) != :non_existing do
      {:ok, initial} = Elzoo.Backpressure.new(1)
      {:ok, full, :admitted} = Elzoo.Backpressure.admit(initial)
      {:ok, ^full, :saturated} = Elzoo.Backpressure.admit(full)
      {:ok, ^initial} = Elzoo.Backpressure.release(full)
    end
    if :code.which(Elzoo.DurableLog.Memory) != :non_existing do
      if :code.which(Elzoo.Application) != :non_existing or :code.which(Ash) != :non_existing,
        do: raise("application or Ash leaked into durable-state consumer")
      fold = %{initial: 0, kinds: %{"added" => :state_bearing}, versions: [1],
        destinations: ["sink"], reduce: fn n, _, _, _ -> n + 1 end}
      limits = %{max_record_bytes: 64, max_batch_size: 8, max_checkpoint_bytes: 10_000}
      Process.put(:consumer_memories, [])
      factory = fn ->
        {:ok, pid} = Elzoo.DurableLog.Memory.start_link(fold: fold, limits: limits)
        Process.put(:consumer_memories, [pid | Process.get(:consumer_memories)])
        {Elzoo.DurableLog.Memory.store(pid), %{fold: fold, limits: limits,
          record: {"added", 1, "event"}, destination: "sink", encode: &Integer.to_string/1,
          hook: &Elzoo.DurableLog.Memory.conformance_hook/3}}
      end
      try do
        for {name, check} <- Elzoo.DurableLog.Conformance.checks() do
          case check.(factory) do
            :ok -> :ok
            error -> raise("compiler-free Memory check failed: " <> inspect({name, error}))
          end
        end
        {store, opts} = factory.()
        checkpoint =
          if :code.which(Elzoo.Checkpoint) != :non_existing,
            do: [checkpoint: %{fold_version: 1, decode: fn bytes -> {:ok, String.to_integer(bytes)} end,
              recover: Function.capture(Elzoo.Checkpoint, :recover, 5),
              take: Function.capture(Elzoo.Checkpoint, :take, 4)}],
            else: []
        {:ok, writer} = Elzoo.DurableLog.Writer.start_link([store: store, stream: "consumer",
          fold: fold, limits: limits] ++ checkpoint)
        try do
          {:committed, 1} = Elzoo.DurableLog.Writer.append(writer, [opts.record], [{"sink", "effect"}])
          if :code.which(Elzoo.Checkpoint) != :non_existing do
            {:committed, 1} = Elzoo.Checkpoint.take(writer, "consumer", 1, &Integer.to_string/1)
            %{model: 1, cursor: {1, false, []}} = Elzoo.Checkpoint.recover(store, "consumer", fold,
              1, fn bytes -> {:ok, String.to_integer(bytes)} end)
          end
          if :code.which(Elzoo.Outbox) != :non_existing do
            {:ok, [item]} = Elzoo.Outbox.pending(store, "consumer", 10)
            {:committed, 1} = Elzoo.Outbox.ack(store, item.idempotency_key, :crypto.strong_rand_bytes(16))
            {:ok, []} = Elzoo.Outbox.pending(store, "consumer", 10)
          end
        after
          GenServer.stop(writer)
        end
        IO.puts("compiler-free Memory K1–K11 passed")
      after
        Enum.each(Process.get(:consumer_memories), &GenServer.stop/1)
      end
    end
    if :code.which(Elzoo.DeadLetter) != :non_existing do
      request = %{"version" => 1, "message_id" => "dead", "schema_id" => "v",
        "schema_version" => 1, "kind" => "command",
        "producer" => %{"unit_id" => "u", "port_id" => "p"}, "payload" => "private"}
      {:ok, record} = Elzoo.DeadLetter.from_result(request, nil, 0, "deadline_before_dispatch")
      {:ok, decoded} = Elzoo.DeadLetter.decode(record)
      ^record = Elzoo.DeadLetter.encode(decoded)
    end
    if :code.which(Elzoo.RetryTimeout) != :non_existing do
      {:ok, policy} = Elzoo.RetryTimeout.policy([])
      {:ok, 40} = Elzoo.RetryTimeout.backoff(policy, 3)
      {:ok, :unresolved} = Elzoo.RetryTimeout.decide(policy, 1, :dispatched)
      {:ok, tasks} = Task.Supervisor.start_link()
      attempt = fn request ->
        %{"version" => 1, "message_id" => request["message_id"],
          "correlation_id" => request["message_id"], "attempt_id" => request["attempt_id"],
          "outcome" => "completed", "dispatch" => "dispatched", "value" => nil,
          "value_schema_id" => "v", "value_schema_version" => 1}
      end
      {:ok, runner} = Elzoo.RetryTimeout.Runner.start_link(capacity: 1, policy: policy,
        task_supervisor: tasks, attempt_timeout_ms: 1000, attempt: attempt,
        dead_letter: fn _ -> :ok end)
      request = %{"version" => 1, "message_id" => "run", "schema_id" => "v",
        "schema_version" => 1, "kind" => "command",
        "producer" => %{"unit_id" => "u", "port_id" => "p"}, "payload" => nil}
      {:ok, ref} = Elzoo.RetryTimeout.Runner.submit(runner, request)
      receive do
        {Elzoo.RetryTimeout, ^ref, {:completed, _}} -> :ok
      after
        2000 -> raise("compiler-free runner did not settle")
      end
      GenServer.stop(runner)
      Supervisor.stop(tasks)
    end
    if :code.which(:"Cure.Elzoo.Port") != :non_existing do
      {:ok, true} = Elzoo.Port.compatible(
        %{"id" => "out", "direction" => "output", "schema_id" => "count", "schema_version" => 1},
        %{"id" => "in", "direction" => "input", "schema_id" => "count", "schema_version" => 1})
    end
    if :code.which(:"Cure.Elzoo.Adapter") != :non_existing do
      {:ok, _} = Elzoo.JsonBoundary.encode("runtime without compiler")
    end
    if :code.which(:"Cure.Elzoo.Envelope") != :non_existing do
      {%{message: message}, _} = Code.eval_file("examples/shared.exs")
      {:ok, record} = Elzoo.Envelope.decode(message)
      ^message = Elzoo.Envelope.encode(record)
    end
    if :code.which(:"Cure.Elzoo.Edge") != :non_existing do
      port = fn id, direction -> %{"id" => id, "direction" => direction, "schema_id" => "count", "schema_version" => 1} end
      source = %{"unit_id" => "unit", "port" => port.("out", "output"), "delivery" => "fused", "required_route" => true}
      target = %{"unit_id" => "unit", "port" => port.("in", "input"), "delivery" => "fused", "required_route" => true}
      edge = %{"id" => "edge", "placement" => "fused", "source" => %{"unit_id" => "unit", "port_id" => "out"}, "target" => %{"unit_id" => "unit", "port_id" => "in"}}
      {:ok, true} = Elzoo.Edge.connect(edge, source, target)
    end
    if :code.which(:"Cure.Elzoo.Wiring") != :non_existing do
      {%{fused: wiring}, _} = Code.eval_file("examples/p0.exs")
      {%{message: message}, _} = Code.eval_file("examples/shared.exs")
      {:ok, ^message} = Elzoo.Wiring.accept(wiring, "ingest-dedup", message)
    end
    if :code.which(Elzoo.IngestBoundary) != :non_existing do
      Code.require_file("examples/elzoo/host.exs")
      core = :"Cure.Elzoo.Core"
      {:ok, supervisor} = Elzoo.IngestHost.start_link([
        {"pipeline", {core, :assembly, apply(core, :empty, [])}}
      ])
      try do
        units = %{"pipeline" => fn -> Elzoo.IngestHost.lookup(supervisor, "pipeline") end}
        envelope = %{
          "version" => 1, "message_id" => "compiler-free-ingress",
          "schema_id" => "example/ingest-message", "schema_version" => 1,
          "kind" => "event",
          "producer" => %{"unit_id" => "pipeline", "port_id" => "ingress.request"},
          "payload" => %{"sender" => 1, "incarnation" => 1, "sequence" => 1, "value" => 10}
        }
        {:ok, json} = Elzoo.IngestBoundary.handle(:fused, units, Jason.encode!(envelope))
        result = Jason.decode!(json)
        %{"outcome" => "completed", "dispatch" => "dispatched", "value" => 10,
          "message_id" => "compiler-free-ingress"} = result
        {:ok, ^result} = Elzoo.Envelope.validate_result(result)
      after
        Supervisor.stop(supervisor)
      end
      if :code.which(Elzoo.Application) != :non_existing,
        do: raise("Elzoo.Application leaked into the consumer")
    end
    if :code.which(:"Cure.Elzoo.RequestReply") != :non_existing do
      {%{message: message, results: results, reply: reply}, _} = Code.eval_file("examples/shared.exs")
      result = results["completed"]
      {:ok, ^result} = Elzoo.RequestReply.correlate(message, result)
      {:ok, ^result} = Elzoo.RequestReply.accept_reply(message, reply, message["reply_to"])
    end
    if :code.which(:"Cure.Elzoo.Routing") != :non_existing do
      {%{fused: wiring}, _} = Code.eval_file("examples/p0.exs")
      {%{message: message}, _} = Code.eval_file("examples/shared.exs")
      table = %{"version" => 1, "source" => message["producer"],
        "routes" => [%{"edge_id" => "ingest-dedup", "match" => %{}}]}
      {:ok, ["ingest-dedup"]} = Elzoo.Routing.route(wiring, table, message)
    end
    if :code.which(Elzoo.Transformation) != :non_existing do
      {%{message: message}, _} = Code.eval_file("examples/shared.exs")
      target = %{"unit_id" => "translated", "message_id" => "translated-1",
        "port" => %{"id" => "out", "direction" => "output", "schema_id" => "translated", "schema_version" => 1}}
      {:ok, translated} = Elzoo.Transformation.translate(message, target, fn _ -> nil end)
      nil = translated["payload"]
      "translated-1" = translated["message_id"]
    end
    if :code.which(:"Cure.Elzoo.Selection") != :non_existing do
      port = fn id, direction -> %{"id" => id, "direction" => direction, "schema_id" => "count", "schema_version" => 1} end
      requirement = %{"upstream" => port.("source", "output"), "downstream" => port.("sink", "input"), "delivery" => "fused"}
      candidate = %{"piece_id" => "candidate", "interface" => %{"input" => port.("in", "input"), "output" => port.("out", "output")}, "delivery" => "fused", "rank" => 0}
      {:ok, "candidate"} = Elzoo.Selection.select(requirement, [candidate])
      {:ok, [{0, ["candidate"]}]} = Elzoo.Selection.rank(requirement, [candidate])
    end
    if :code.which(Elzoo.RequestRouteRetry) != :non_existing do
      {:ok, %{"worker" => state}} = Elzoo.RequestRouteRetry.initial_state(:fused, 3, 1)
      {:ok, unit} = Elzoo.Unit.start_link({:"Cure.Elzoo.RequestRouteRetry", :worker, state})
      {:ok, tasks} = Task.Supervisor.start_link()
      {:ok, policy} = Elzoo.RetryTimeout.policy(max_attempts: 1)
      {:ok, runner} = Elzoo.RequestRouteRetry.start_link(placement: :fused,
        units: %{"worker" => unit}, window: 3, max_senders: 1, capacity: 1,
        policy: policy, task_supervisor: tasks, attempt_timeout_ms: 1000,
        dead_letter: fn _ -> :ok end)
      request = %{"version" => 1, "message_id" => "rr-compiler-free",
        "kind" => "command", "schema_id" => "example/rr-request", "schema_version" => 1,
        "producer" => %{"unit_id" => "client", "port_id" => "request"},
        "payload" => %{"sender" => 1, "incarnation" => 1, "sequence" => 1, "value" => 9}}
      {:ok, ref} = Elzoo.RequestRouteRetry.submit(runner, request)
      receive do
        {Elzoo.RetryTimeout, ^ref, {:completed, %{"value" => %{"decision" => "fresh", "total" => 9}}}} -> :ok
      after
        2000 -> raise("compiler-free request/route/retry did not settle")
      end
      GenServer.stop(runner)
      GenServer.stop(unit)
      Supervisor.stop(tasks)
    end
    if :code.which(:"Cure.Elzoo.JobRun") != :non_existing do
      {:ok, {:active, :begin_attempt}} = Elzoo.JobRun.step(:requested, :start, false, :retry)
      {:ok, {:active, :yield_stale}} = Elzoo.JobRun.step(:active, :stale_start, false, :retry)
      {:ok, :stale_start} = Elzoo.JobRun.start_input(7, 7, 3, 2)
      {:ok, :stale_completed} = Elzoo.JobRun.result_input(true, 1, 2)
      IO.puts("compiler-free JobRun decision passed")
    end
    if Enum.any?(Application.started_applications(), fn {app, _, _} -> app == :cure end),
      do: raise("Cure started as a runtime application")
    #{if ai_text_only?, do: @no_provider_check, else: ""}
    """

    progress_phase(progress, :runtime_vm)

    {output, status} =
      timed("#{label} runtime_vm", fn ->
        owned_cmd(
          "elixir",
          Enum.flat_map(runtime_paths, &["-pa", &1]) ++ ["--eval", runtime],
          cd: ctx.destination
        )
      end)

    assert status == 0, output

    if "state/event-log" in Enum.map(plan.pieces, & &1["id"]),
      do: assert(output =~ "compiler-free Memory K1–K11 passed")

    if "workflow/state-machine" in Enum.map(plan.pieces, & &1["id"]),
      do: assert(output =~ "compiler-free JobRun decision passed")

    if ai_text_only?,
      do: assert(output =~ "ai-text consumer: no provider module, ReqLLM or Plug loadable")

    # ELZ-542: the inner run's summary lines (with `--slowest-modules`, the slowest modules) for the caller.
    suite_summary(output)
  end

  @doc """
  ELZ-463: the `:timeout` tag of each test in `files`, as ExUnit compiled it: `[{file, timeout}]` with `file`
  as given, in file order; a test without the tag is left out. So module attribute scope, nested modules and
  conditionals are Elixir's own answer, not a reading of the source. A file that the running suite has loaded
  (a full check or one of its parts loads every test file) is read from its modules. The others are compiled
  in a child VM with ExUnit started but not running any test (`mix run --no-start`, the root
  test/support helper, then `Kernel.ParallelCompiler.require/2`); an error there fails the caller.
  """
  def declared_timeouts(files, root \\ File.cwd!(), opts \\ []) do
    case opts[:progress] do
      nil ->
        with_consumer_progress("timeout_guard", :timeout_lookup, fn progress ->
          declared_timeouts_steps(files, root, opts, progress)
        end)

      progress ->
        declared_timeouts_steps(files, root, opts, progress)
    end
  end

  defp declared_timeouts_steps(files, root, opts, progress) do
    progress_phase(progress, :timeout_lookup)
    absolute = Map.new(files, &{Path.expand(&1, root), &1})
    loaded = timeouts_of(for {module, _} <- :code.all_loaded(), do: module)
    missing = absolute |> Map.keys() |> Enum.reject(&Map.has_key?(loaded, &1)) |> Enum.sort()

    Progress.update(progress, fn s ->
      %{
        s
        | timeout_files: %{
            ids: opts[:ids] || 0,
            loaded: map_size(absolute) - length(missing),
            missing: length(missing),
            compiled: 0,
            last: nil,
            remaining: Enum.map(missing, &timeout_file_label(&1, root)),
            long: []
          }
      }
    end)

    found =
      if missing == [],
        do: loaded,
        else: Map.merge(loaded, child_timeouts(missing, root, progress, opts))

    for file <- files,
        timeout <- Map.fetch!(found, Path.expand(file, root)),
        do: {file, timeout}
  end

  @doc false
  def timeout_file_label(file, root) do
    relative = Path.relative_to(file, root)

    if Path.type(relative) == :relative and ".." not in Path.split(relative) and
         safe_timeout_file?(relative), do: relative, else: "outside-root"
  end

  defp safe_timeout_file?(file) do
    byte_size(file) in 1..160 and String.valid?(file) and
      String.match?(file, ~r/^[A-Za-z0-9_.\/-]+$/) and Path.type(file) == :relative and
      ".." not in Path.split(file)
  end

  @doc false
  def timeouts_of(modules, files \\ []) do
    for module <- modules,
        function_exported?(module, :__ex_unit__, 0),
        test <- module.__ex_unit__().tests,
        reduce: Map.new(files, &{&1, []}) do
      found ->
        timeouts = if Map.has_key?(test.tags, :timeout), do: [test.tags.timeout], else: []
        Map.update(found, test.tags.file, timeouts, &(&1 ++ timeouts))
    end
  end

  # The child runs through `owned_cmd/3`, as a consumer VM does: when the calling test ends, also when ExUnit
  # kills it on its limit, the child and its descendants are stopped, and then its scratch directory is removed.
  defp child_timeouts(files, root, progress, opts) do
    progress_phase(progress, :timeout_pre_child)
    dir = destination_path()
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)

    try do
      File.mkdir!(dir)
      if before_child = opts[:before_child], do: before_child.(progress, dir)
      script = Path.join(dir, "timeouts.exs")
      out = Path.join(dir, "timeouts.bin")
      helper = Path.join(root, "test/support/cure_consumer_case_test_helper.exs")
      token = Base.encode16(:crypto.strong_rand_bytes(8))
      profile = opts[:profile] == true

      File.write!(script, """
      [out | files] = System.argv()
      # A compiler file can write ordinary partial output; each marker must
      # begin on its own line even if the preceding output did not end one.
      mark = fn phase -> IO.puts(#{inspect("\nELZOO COPIED PHASE|" <> token <> "|")} <> phase) end
      mark.("timeout_start")
      {:ok, _} = Application.ensure_all_started(:ex_unit)
      Code.require_file(#{inspect(helper)})
      completed = :ets.new(:completed, [:set, :public])
      each_file = fn file ->
        :ets.insert(completed, {Path.expand(file)})
        mark.("timeout_file|" <> Integer.to_string(:ets.info(completed, :size)) <> "|" <>
          Elzoo.CureConsumerCase.timeout_file_label(file, #{inspect(root)}))
      end
      each_long_compilation = fn file ->
        mark.("timeout_long|" <> Elzoo.CureConsumerCase.timeout_file_label(file, #{inspect(root)}))
      end
      options = [return_diagnostics: true, each_file: each_file, each_long_compilation: each_long_compilation]
      options = if #{profile}, do: [profile: :time] ++ options, else: options
      mark.("timeout_require")
      {:ok, modules, diagnostics} = Kernel.ParallelCompiler.require(
        #{if opts[:compile_files], do: inspect(opts[:compile_files], limit: :infinity), else: "files"},
        options)
      mark.("timeout_collect")
      actual = for {file} <- :ets.tab2list(completed), do: file
      tags = Elzoo.CureConsumerCase.timeouts_of(modules, files)
      mark.("timeout_write")
      File.write!(out, :erlang.term_to_binary({tags, actual}))
      mark.("timeout_written")
      mark.("timeout_warnings|" <> Integer.to_string(length(diagnostics.compile_warnings) +
        length(diagnostics.runtime_warnings)))
      """)

      progress_phase(progress, :timeout_launch)

      {output, status} =
        owned_cmd(
          "mix",
          ["run", "--no-compile", "--no-start", "--no-deps-check", script, out | files],
          cd: root,
          env: [{"MIX_ENV", "test"}],
          progress: {progress, token}
        )

      unless status == 0 and File.exists?(out),
        do:
          raise(
            "compiling #{length(files)} test files for their timeouts failed (exit #{status}):\n#{output}"
          )

      progress_phase(progress, :timeout_readback)
      {tags, actual} = :erlang.binary_to_term(File.read!(out))

      unless Enum.sort(actual) == files and Enum.sort(Map.keys(tags)) == files do
        raise "timeout compilation coverage mismatch: requested #{length(files)}, completed #{length(actual)}"
      end

      Progress.update(progress, fn s ->
        %{s | timeout_files: %{s.timeout_files | compiled: length(actual), remaining: [], long: []}}
      end)

      if profile, do: report_timeout_profile(output, token)
      tags
    after
      File.rm_rf!(dir)
    end
  end

  # The diagnostic profile is opt-in. Forward only compiler timing summaries
  # and the four slowest safe file labels, never arbitrary buffered output.
  defp report_timeout_profile(output, token) do
    lines = String.split(output, "\n")

    for line <- lines,
        Regex.match?(
          ~r/^\[profile\] Finished (compilation cycle|group pass check) of \d+ modules in \d+ms$/,
          line
        ) do
      IO.puts("ELZOO TIMEOUT GUARD #{line}")
    end

    slow =
      for line <- lines,
          [_, compile, wait, file] <-
            Regex.scan(
              ~r/^\[profile\]\s+(\d+)ms compiling \+\s+(\d+)ms waiting while compiling (.+)$/,
              line
            ),
          safe_timeout_file?(file),
          do: {String.to_integer(compile), String.to_integer(wait), file}

    for {compile, wait, file} <- slow |> Enum.sort(:desc) |> Enum.take(4) do
      IO.puts("ELZOO TIMEOUT GUARD profile file=#{file} compile_ms=#{compile} wait_ms=#{wait}")
    end

    prefix = "ELZOO COPIED PHASE|" <> token <> "|timeout_warnings|"

    for line <- lines,
        String.starts_with?(line, prefix),
        {count, ""} <- [Integer.parse(String.replace_prefix(line, prefix, ""))] do
      IO.puts("ELZOO TIMEOUT GUARD compiler_warnings=#{count}")
    end
  end

  @doc """
  ELZ-463: the consumer compiles its copied `lib/` with `elixirc_options: [warnings_as_errors: true]`
  (`project/3`) and runs its tests with `--warnings-as-errors`, so a call into a module that the copied
  closure lacks fails the suite instead of passing as an "is undefined" warning.

  ELZ-289: runs the consumer's own `mix test` in a fresh VM and returns its output. Status 0 alone does not
  show that the suite finished: the VM exits 0 on SIGTERM (`init:stop/0`), and a nested suite prints the
  same `Result: N passed` line as the consumer's own summary. So the bootstrap prints a line with a token of
  this run after `mix test` returns, and only a run with status 0 and that line passes.
  """
  def run_consumer_suite!(destination, paths, inner_tests, prelude, label, opts \\ []) do
    case Keyword.fetch(opts, :progress) do
      {:ok, progress} ->
        progress_phase(progress, :consumer_bootstrap)
        run_consumer_suite_steps!(destination, paths, inner_tests, prelude, label, opts, progress)

      :error ->
        with_consumer_progress(label, :consumer_bootstrap, fn progress ->
          run_consumer_suite_steps!(destination, paths, inner_tests, prelude, label, opts, progress)
        end)
    end
  end

  defp run_consumer_suite_steps!(destination, paths, inner_tests, prelude, label, opts, progress) do
    bootstrap = Path.join(destination, "isolated.exs")
    finished = "ELZOO CONSUMER SUITE FINISHED " <> Base.encode16(:crypto.strong_rand_bytes(8))
    token = Base.encode16(:crypto.strong_rand_bytes(8))
    formatters = ["--formatter", "ExUnit.CLIFormatter", "--formatter", "ElzooConsumerProgress"]
    formatter = if opts[:compile_only], do: "", else: progress_formatter(token)

    # ELZ-542: `compile_only: true` compiles the consumer (warnings are errors) instead of running its tests;
    # ELZ-463: both test commands run with `--warnings-as-errors`. `slowest_modules: n` adds
    # `--slowest-modules n` to the inner run and prints its summary on success too.
    command =
      cond do
        opts[:compile_only] ->
          ["compile", "--warnings-as-errors", "--no-deps-check"]

        n = opts[:slowest_modules] ->
          [
            "test",
            "--no-deps-check",
            "--warnings-as-errors",
            "--slowest-modules",
            Integer.to_string(n)
          ] ++ formatters ++ inner_tests

        true ->
          ["test", "--no-deps-check", "--warnings-as-errors"] ++ formatters ++ inner_tests
      end

    File.write!(bootstrap, """
    unless :code.which(Elzoo.Registry) == :non_existing and :code.which(:"Cure.Elzoo.Core") == :non_existing,
      do: raise("Elzoo leaked into the consumer code path")
    #{prelude}
    #{formatter}
    IO.puts(#{inspect("ELZOO COPIED PHASE|" <> token <> "|compile")})
    Mix.CLI.main(#{inspect(command, limit: :infinity)})
    IO.puts("\n" <> #{inspect("ELZOO COPIED PHASE|" <> token <> "|done")})
    IO.puts(#{inspect(finished)})
    """)

    args = Enum.flat_map(paths, &["-pa", &1]) ++ [bootstrap]

    {output, status} =
      timed("#{label} consumer_mix_test", fn ->
        owned_cmd("elixir", args,
          cd: destination,
          env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}],
          progress: {progress, token}
        )
      end)

    assert status == 0, output

    assert output =~ finished,
           "the consumer VM exited 0, but its own mix test did not finish (no #{finished} line):\n" <>
             output

    if opts[:slowest_modules], do: IO.puts("#{label} inner summary:\n" <> suite_summary(output))

    output
  end

  # ExUnit's suite_started event is the actual test runner boundary after
  # Mix compiles the copied project, not an inferred fraction of total time.
  # Test-file loading may overlap ExUnit execution.
  # Keep the ordinary CLI formatter as well as this small diagnostic.
  defp progress_formatter(token) do
    ~S"""
    defmodule ElzooConsumerProgress do
      use GenServer
      @prefix "ELZOO COPIED PHASE|" <> TOKEN <> "|"

      def init(_), do: {:ok, nil}

      def handle_cast({:suite_started, _}, state) do
        emit("test")
        {:noreply, state}
      end

      def handle_cast({:test_started, %ExUnit.Test{} = test}, state) do
        emit("started|" <> name(test))
        {:noreply, state}
      end

      def handle_cast({:test_finished, %ExUnit.Test{time: time} = test}, state)
          when is_integer(time) and time >= 0 do
        emit("finished|" <> name(test) <> "|" <> Integer.to_string(div(time, 1000)))
        {:noreply, state}
      end

      def handle_cast(_, state), do: {:noreply, state}

      defp name(test) do
        (inspect(test.module) <> " " <> Atom.to_string(test.name))
        |> String.replace(~r/[^A-Za-z0-9 _.:-]/, "_")
        |> String.slice(0, 160)
      end

      defp emit(line), do: IO.puts("\n" <> @prefix <> line)
    end
    """
    |> String.replace("TOKEN", inspect(token))
  end

  @doc """
  ELZ-542: the consumer's own summary: the lines from its last `Finished in` line up to, not including, the
  bootstrap's finished token (with `--slowest-modules`, the slowest modules and their times). Empty when the
  output holds no such line (a compile-only consumer).
  """
  def suite_summary(output) do
    lines = String.split(output, "\n")

    case Enum.reduce(Enum.with_index(lines), nil, fn {line, i}, last ->
           if String.starts_with?(line, "Finished in "), do: i, else: last
         end) do
      nil ->
        ""

      start ->
        lines
        |> Enum.drop(start)
        |> Enum.take_while(&(not String.starts_with?(&1, "ELZOO CONSUMER SUITE FINISHED ")))
        |> Enum.reject(&String.starts_with?(&1, "ELZOO COPIED PHASE|"))
        |> Enum.join("\n")
        |> String.trim_trailing()
    end
  end

  # ELZ-289: `System.cmd/3` (stderr merged into stdout, `:cd` and `:env` as there) for a consumer VM that the
  # calling test owns. If ExUnit kills the test, for example on its timeout, it then runs the test's
  # `on_exit` callbacks; the one registered here stops the consumer and its descendants. OTP starts each port
  # program in a session of its own, so the consumer's own port children are outside its process group: the
  # callback follows the OS process tree instead. The port belongs to an unlinked process, so the consumer's
  # output pipe stays open until the tree is stopped (a closed pipe ends a writing consumer, and its children
  # would then leave the tree). After a normal exit the callback is replaced by a no-op.
  #
  # ELZ-291: the cleanup waits at most this long, for the whole tree, for signalled processes to stop. ExUnit
  # bounds an on_exit callback by its test's limit; this stays below the controlled owner cases' 10 s.
  @stop_bound_ms 5_000

  defp owned_cmd(command, args, opts) do
    env =
      for {name, value} <- Keyword.get(opts, :env, []),
          do: {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}

    caller = self()

    {holder, monitor} =
      spawn_monitor(fn ->
        port =
          Port.open(
            {:spawn_executable, System.find_executable(command)},
            [:binary, :exit_status, :hide, :stderr_to_stdout, args: args, cd: opts[:cd], env: env]
          )

        {:os_pid, os_pid} = Port.info(port, :os_pid)
        send(caller, {self(), :os_pid, os_pid})
        send(caller, {self(), :result, collect_port(port, [], opts[:progress], "")})
      end)

    os_pid =
      receive do
        {^holder, :os_pid, os_pid} -> os_pid
        {:DOWN, ^monitor, :process, _, reason} -> exit(reason)
      end

    ref = make_ref()

    ExUnit.Callbacks.on_exit(ref, fn ->
      unstopped = stop_process_tree(os_pid)
      Process.exit(holder, :kill)

      if unstopped != [] do
        message =
          "copied-consumer cleanup of OS PID #{os_pid}: #{Enum.join(unstopped, ", ")} neither stopped " <>
            "nor exited within #{@stop_bound_ms} ms; killed the processes found, without their children"

        # ExUnit keeps the owner's own failure (for example its timeout) and drops this callback's error.
        IO.puts(:stderr, message)
        raise message
      end
    end)

    result =
      receive do
        {^holder, :result, result} -> result
        {:DOWN, ^monitor, :process, _, reason} -> exit(reason)
      end

    ExUnit.Callbacks.on_exit(ref, fn -> :ok end)
    Process.demonitor(monitor, [:flush])
    result
  end

  defp collect_port(port, acc, progress, tail) do
    receive do
      {^port, {:data, data}} ->
        tail = collect_progress(progress, tail, data)
        collect_port(port, [acc | data], progress, tail)

      {^port, {:exit_status, status}} ->
        {IO.iodata_to_binary(acc), status}
    end
  end

  defp collect_progress(nil, _, _), do: ""

  # Parse only a run's exact marker and a bounded safe test label. Port
  # chunks may end mid-line; retain at most one marker's worth of tail,
  # independently of the existing full output/status/finished-token checks.
  defp collect_progress({progress, token}, tail, data) do
    {tail, lines} = List.pop_at(:binary.split(tail <> data, "\n", [:global]), -1)
    prefix = "ELZOO COPIED PHASE|" <> token <> "|"
    size = byte_size(prefix)

    for <<^prefix::binary-size(^size), body::binary>> <- lines, byte_size(body) <= 200 do
      copied_progress(progress, :binary.split(body, "|", [:global]))
    end

    if byte_size(tail) > 512, do: binary_part(tail, byte_size(tail) - 512, 512), else: tail
  end

  defp copied_progress(progress, ["compile"]), do: progress_phase(progress, :consumer_compile)
  defp copied_progress(progress, ["test"]), do: progress_phase(progress, :consumer_test)
  defp copied_progress(progress, ["done"]), do: progress_phase(progress, :consumer_done)

  defp copied_progress(progress, ["started", name]) do
    if safe_progress_name?(name) do
      Progress.update(progress, fn s ->
        if map_size(s.active) < 16 and s.phase == :consumer_test,
          do: %{s | active: Map.put(s.active, name, System.monotonic_time(:millisecond))},
          else: s
      end)
    end
  catch
    :exit, _ -> :ok
  end

  defp copied_progress(progress, ["finished", name, duration]) do
    with true <- safe_progress_name?(name),
         {ms, ""} when ms >= 0 and ms <= 1_800_000 <- Integer.parse(duration) do
      Progress.update(progress, fn s ->
        slowest =
          case s.slowest do
            {_, previous} when previous >= ms -> s.slowest
            _ -> {name, ms}
          end

        %{s | active: Map.delete(s.active, name), slowest: slowest}
      end)
    end
  catch
    :exit, _ -> :ok
  end

  defp copied_progress(progress, ["timeout_start"]),
    do: progress_phase(progress, :timeout_child_start)

  defp copied_progress(progress, ["timeout_require"]),
    do: progress_phase(progress, :timeout_require)

  defp copied_progress(progress, ["timeout_collect"]),
    do: progress_phase(progress, :timeout_collect)

  defp copied_progress(progress, ["timeout_write"]), do: progress_phase(progress, :timeout_write)

  defp copied_progress(progress, ["timeout_written"]),
    do: progress_phase(progress, :timeout_written)

  defp copied_progress(progress, ["timeout_file", count, file]) do
    with true <- safe_timeout_file?(file),
         {n, ""} when n >= 0 <- Integer.parse(count) do
      Progress.update(progress, fn s ->
        case s.timeout_files do
          %{missing: missing} = f when n <= missing ->
            %{
              s
              | timeout_files: %{
                  f
                  | compiled: max(f.compiled, n),
                    last: file,
                    remaining: List.delete(f.remaining, file),
                    long: List.delete(f.long, file)
                }
            }

          _ ->
            s
        end
      end)
    end
  catch
    :exit, _ -> :ok
  end

  defp copied_progress(progress, ["timeout_long", file]) do
    if safe_timeout_file?(file) do
      Progress.update(progress, fn s ->
        case s.timeout_files do
          %{long: long} = f ->
            if file in f.remaining,
              do: %{s | timeout_files: %{f | long: Enum.take(Enum.uniq([file | long]), 4)}},
              else: s

          _ ->
            s
        end
      end)
    end
  catch
    :exit, _ -> :ok
  end

  defp copied_progress(_, _), do: :ok

  defp safe_progress_name?(name),
    do:
      byte_size(name) in 1..160 and String.valid?(name) and
        String.match?(name, ~r/^[A-Za-z0-9 _.:\-]+$/)

  # Stop the tree from the root down until no new child appears (a stopped process does not fork, and its
  # children keep it as parent), then kill every stopped process. ELZ-291: `kill -STOP` returns before its
  # target stops, and a process stops only after a fork in flight has returned, so a process's children are
  # listed only once it shows as stopped or ended. If one does neither within @stop_bound_ms for the whole
  # tree, the walk ends there: what it found is killed, and the PIDs that did not stop are returned.
  defp stop_process_tree(root) do
    {pids, unstopped} =
      stop_descendants([root], [], System.monotonic_time(:millisecond) + @stop_bound_ms)

    System.cmd("kill", ["-KILL" | Enum.map(pids, &Integer.to_string/1)], stderr_to_stdout: true)
    unstopped
  end

  defp stop_descendants([], stopped, _deadline), do: {stopped, []}

  defp stop_descendants(pids, stopped, deadline) do
    System.cmd("kill", ["-STOP" | Enum.map(pids, &Integer.to_string/1)], stderr_to_stdout: true)
    stopped = pids ++ stopped

    case await_stopped(pids, deadline) do
      [] ->
        {table, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid="])

        children =
          for line <- String.split(table, "\n", trim: true),
              [pid, ppid] <- [Enum.map(String.split(line), &String.to_integer/1)],
              ppid in stopped and pid not in stopped,
              do: pid

        stop_descendants(children, stopped, deadline)

      unstopped ->
        {stopped, unstopped}
    end
  end

  # The PIDs of `pids` that still run, polled until there are none or the deadline has passed. `ps` omits an
  # ended process; a zombie (`Z`) has ended; `T` is stopped by a signal, `t` by a tracer.
  defp await_stopped(pids, deadline) do
    {table, _} = System.cmd("ps", ["-o", "pid=,stat=", "-p", Enum.join(pids, ",")])

    running =
      for line <- String.split(table, "\n", trim: true),
          [pid, stat] <- [String.split(line)],
          not String.starts_with?(stat, ["T", "t", "Z"]),
          do: String.to_integer(pid)

    cond do
      running == [] ->
        []

      System.monotonic_time(:millisecond) >= deadline ->
        running

      true ->
        Process.sleep(5)
        await_stopped(running, deadline)
    end
  end

  # The files of one ID that `mix test` loads by default in the consumer: `*_test.exs` below `test/`.
  defp own_test_files!(plan, id) do
    piece = Enum.find(plan.pieces, &(&1["id"] == id))
    assert piece, "#{id} is not in the plan"

    files =
      Enum.filter(
        piece["files"],
        &(String.starts_with?(&1, "test/") and String.ends_with?(&1, "_test.exs"))
      )

    assert files != [], "#{id} has no test file of its own for its consumer"
    files
  end

  defp assert_no_ai_text_provider!(plan) do
    ids = Enum.map(plan.pieces, & &1["id"])
    assert @ai_text_id in ids

    refute Enum.any?(ids, &String.starts_with?(&1, @ai_text_id <> "-")),
           "a provider Piece leaked into the ai-text closure: #{inspect(ids)}"

    for provider <- @forbidden_providers do
      refute Map.has_key?(plan.providers, provider), "#{provider} is in the ai-text closure"
    end
  end

  # Read the compiled consumer modules' attributes without loading them: none may implement the
  # provider behaviour (the scripted test provider lives under test/ and is not compiled to ebin).
  defp assert_no_provider_behaviour!(destination) do
    beams = Path.wildcard(Path.join(destination, "_build/test/lib/consumer/ebin/*.beam"))
    assert beams != []

    for beam <- beams do
      {:ok, {module, [attributes: attributes]}} =
        :beam_lib.chunks(String.to_charlist(beam), [:attributes])

      behaviours = Keyword.get_values(attributes, :behaviour) |> List.flatten()

      refute Elzoo.AiText.Provider in behaviours,
             "#{inspect(module)} implements Elzoo.AiText.Provider in the ai-text consumer"
    end
  end

  # ELZ-091: every {app, key, value} of the written lines, read as data (parsed, never evaluated).
  defp configuration_settings(plan) do
    for line <- plan.configuration,
        {app, settings} = configuration_line!(line),
        {key, value} <- settings,
        do: {app, key, value}
  end

  defp configuration_line!(line) do
    {:ok, parsed} = Elzoo.Registry.configuration_settings(line)
    parsed
  end

  # Mix loads config/config.exs before it compiles or starts applications (upstream contract, named
  # not proved). `mix run --no-start --no-compile` in the copied consumer shows each written value in
  # the application environment while its application is not started.
  defp assert_configuration_before_start!(ctx, paths, settings, label, plan) do
    apps = settings |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    check = """
    started = Enum.map(Application.started_applications(), &elem(&1, 0))
    for app <- #{inspect(apps)}, app in started, do: raise("configured application already started: \#{app}")
    for {app, key, value} <- #{inspect(settings, limit: :infinity)} do
      actual = Application.get_env(app, key)
      unless actual === value, do: raise("install configuration not loaded: \#{inspect({app, key, actual})}")
      IO.puts("install configuration: \#{app} \#{key}=\#{inspect(value)} before start")
    end
    """

    bootstrap = Path.join(ctx.destination, "configuration.exs")

    File.write!(bootstrap, """
    Mix.CLI.main(["run", "--no-deps-check", "--no-compile", "--no-start", "-e", #{inspect(check)}])
    """)

    {output, status} =
      timed("#{label} install_configuration", fn ->
        owned_cmd("elixir", Enum.flat_map(paths, &["-pa", &1]) ++ [bootstrap],
          cd: ctx.destination,
          env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
        )
      end)

    assert status == 0, output

    for {app, key, value} <- settings do
      assert output =~ "install configuration: #{app} #{key}=#{inspect(value)} before start"
    end

    if "integration/ai-text-anthropic" in Enum.map(plan.pieces, & &1["id"]),
      do: assert(output =~ "install configuration: req_llm load_dotenv=false before start")
  end

  defp consumer_applications(plan) do
    providers =
      for {_, p} <- plan.providers,
          p["source"] == "hex",
          p["runtime"] != false,
          p["app"] != false,
          do: p["package"]

    applications = Enum.flat_map(plan.pieces, &Map.get(&1, "applications", []))
    [:logger | Enum.map(Enum.uniq(providers ++ applications), &String.to_existing_atom/1)]
  end

  defp provider_closure([], _, seen), do: seen

  defp provider_closure([app | rest], graph, seen) do
    if MapSet.member?(seen, Atom.to_string(app)) do
      provider_closure(rest, graph, seen)
    else
      provider_closure(
        Map.get(graph, app, []) ++ rest,
        graph,
        MapSet.put(seen, Atom.to_string(app))
      )
    end
  end

  def source_dependencies!(plan, dependency_paths) do
    for {id, provider} <- Enum.sort(plan.providers),
        provider["source"] != "platform",
        provider["compile"] == false,
        provider["app"] == false do
      package = String.to_existing_atom(provider["package"])
      path = dependency_paths[package]

      unless is_binary(path) and File.dir?(path),
        do: raise(ArgumentError, "source-only provider checkout unavailable: #{id}")

      {package, [path: Path.expand(path), compile: false, app: false]}
    end
  end

  def project(applications, cure?, dependencies \\ []) do
    compilers =
      if cure?,
        do: "cure_paths: [\"cure\"], compilers: (Mix.compilers() -- [:app]) ++ [:cure, :app],",
        else: ""

    """
    defmodule Consumer.MixProject do
      use Mix.Project
      def project, do: [app: :consumer, version: "0.1.0", prune_code_paths: false, test_ignore_filters: [~r/test_helper.exs$/], elixirc_options: [warnings_as_errors: true], #{compilers} deps: #{inspect(dependencies, limit: :infinity)}]
      def application, do: [extra_applications: #{inspect(applications)}]
    end
    """
  end
end
