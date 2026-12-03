# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiEmbedding.Adapter do
  @moduledoc """
  The `delivery/effect-intent` Adapter for one embedding call. Order inside the
  send task: binding and argument checks; the credential Need (a failure is the
  only attested no-send, `credentials_unavailable`); the provider's pure
  `translate/2`; exactly one `call/2`; `decode/2` or `classify_failure/1`; the
  interface's own checks of the response; the volatile sink; the envelope. The
  Adapter never retries.

  Response checks (any defect is `unknown{malformed_response}`, never a shorter
  or partial list): exactly one item per input; the indices exactly
  `0..length(inputs)-1`; every vector exactly the expected dimension; every
  element a finite number within the float32 range (integers are taken as
  floats); the served model equal to the requested model; a valid usage value
  and provenance. Only then are the items sorted by their validated index, so
  input order is list order, and the normalization is computed
  (`Elzoo.AiEmbedding.Descriptor.normalization/1`): a vector outside the fixed
  tolerance completes with `normalization: :none`.

  The completed envelope carries only a digest of the typed outcome and a
  process-local seal; vectors, input texts, credentials and raw provider bodies
  never enter EffectIntent state. Failure details are fixed atoms.
  """
  alias Elzoo.AiModel.{Provenance, Usage}
  alias Elzoo.AiEmbedding.{Binding, Config, Descriptor, Outcome, Request, Sink}

  @schema "elzoo/ai-embedding-request-v1"
  @value_schema "elzoo/ai-embedding-result"

  def failure_tags, do: Outcome.tags()
  def schema, do: @schema

  def validate(bytes, @schema) do
    case Request.decode(bytes) do
      {:ok, _, ^bytes} -> :ok
      _ -> {:error, :schema}
    end
  end

  def validate(_, _), do: {:error, :schema}

  def send_effect(req) do
    with %{context: %Config{} = c, key: key, attempt_id: attempt_id} <- req,
         {:ok, b} <- Binding.load(c.binding),
         true <- b.digest == req.binding,
         true <- is_binary(req.arguments),
         {:ok, request, _} <- Request.decode(req.arguments, c.max_request_bytes),
         {:ok, wire} <- Elzoo.AiEmbedding.check(c, request) do
      case credential(c) do
        {:ok, secret} ->
          outcome = exchange(c, request, wire, secret)
          finish(c, key, attempt_id, outcome)

        :error ->
          finish(c, key, attempt_id, {:failure, :credentials_unavailable, %{}})
      end
    else
      _ -> failure(:adapter_error)
    end
  rescue
    _ -> failure(:adapter_error)
  catch
    _, _ -> failure(:adapter_error)
  end

  # The injected Need: {:ok, binary} of 1..1024 printable ASCII bytes, without
  # whitespace or control characters. Anything else, or a raise/throw/exit, is
  # credentials_unavailable. The value is never inspected or interpolated.
  defp credential(%Config{credentials: need}) do
    case need.() do
      {:ok, secret} when is_binary(secret) and byte_size(secret) in 1..1024 ->
        if printable?(secret), do: {:ok, secret}, else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp printable?(<<>>), do: true
  defp printable?(<<c, rest::binary>>) when c in 0x21..0x7E, do: printable?(rest)
  defp printable?(_), do: false

  # Exactly one provider call. Every exception after the credential was read is
  # adapter_error (unknown): bytes may have reached transport.
  defp exchange(c, request, wire, secret) do
    provider = c.provider
    call_opts = %{credential: secret, receive_timeout_ms: c.receive_timeout_ms}

    case bounded_call(c, fn -> provider.call(wire, call_opts) end) do
      :overrun ->
        {:failure, :timeout, %{}}

      {:returned, {:ok, exchange}} ->
        decode(c, provider, request, exchange)

      {:returned, {:transport, _} = t} ->
        {:failure, provider_tag(provider.classify_failure(t)), %{}}

      _ ->
        {:failure, :adapter_error, %{}}
    end
  rescue
    _ -> {:failure, :adapter_error, %{}}
  catch
    _, _ -> {:failure, :adapter_error, %{}}
  end

  # `call/2` runs bounded by `total_timeout_ms` (Req's receive timeout bounds
  # only one wait for data), without linking to or changing the send task. See
  # the README call path for the mechanism.
  #
  # - By default (`call_supervisor: nil`) the send task starts a guard with
  #   `spawn_monitor/1`; it takes no slot of any supervisor.
  # - With `call_supervisor` the guard is started as a temporary child of the
  #   named `Task.Supervisor` (`shutdown: :infinity`), after an exact check of
  #   the target; on any failure of that start the guard is started with
  #   `spawn_monitor/1`. A guard started under a supervisor waits for the send
  #   task's `{ref, :go}` (sent once `start_child` returned `{:ok, guard}`)
  #   before it starts the call, so a start whose outcome is unknown never runs
  #   `call/2`; `ref` is new for each attempt.
  # - The guard traps exits, monitors the send task and runs `call/2` in a
  #   process linked to the guard only. It acts only on its call process's
  #   `:EXIT`, the send task's `:DOWN`, the send task's stop, and an `:EXIT`
  #   from its own supervisor (the head of its `$ancestors`); other trappable
  #   exit signals are ignored.
  # - The guard forwards a result only after the call process ended.
  #
  # A result is `{:returned, result}`, so no value the provider returns reads
  # as a bound; `:crashed` and `:overrun` are the two failures. The call
  # process gets the send task in `$callers`.
  defp bounded_call(%Config{total_timeout_ms: total} = c, fun) do
    caller = self()
    callers = [caller | Process.get(:"$callers", [])]
    {guard, monitor, ref} = start_guard(c, callers, fun)
    deadline = System.monotonic_time(:millisecond) + total

    try do
      await(guard, monitor, ref, deadline)
    after
      abandon(ref)
    end
  end

  # The send task's wait. `call` is the call process once the guard has
  # reported it and the send task has verified, monitored and authorized it:
  # `{:local, pid, monitor}` (the send task may kill it) or
  # `{:remote, pid, monitor}` (on the guard's node; never killed from here).
  defp await(guard, monitor, ref, deadline, call \\ nil) do
    receive do
      {^ref, :call, pid} when call == nil ->
        case authorize(pid, guard, ref) do
          {:ok, call} ->
            await(guard, monitor, ref, deadline, call)

          :forged ->
            # Not a call process of this guard: a crash of this attempt; the
            # named pid gets no signal and no message.
            send(guard, {ref, :stop})
            Process.demonitor(monitor, [:flush])
            :crashed
        end

      {^ref, result} ->
        # A result is returned even when the guard's :DOWN does not come in
        # time; the call and then the guard are killed first.
        _ = await_down(guard, monitor, call)
        release(call)
        result

      # The guard ended without a report (killed from outside, for example):
      # a call that traps exits or has unlinked itself would live on, so the
      # verified call is killed before the crash is returned.
      {:DOWN, ^monitor, :process, _, _} ->
        kill_call(call, System.monotonic_time(:millisecond) + kill_wait_ms())
        release(call)
        :crashed
    after
      remaining(deadline) ->
        send(guard, {ref, :stop})
        # Also past the stop wait, a result already in the mailbox is taken.
        _ = await_down(guard, monitor, call)
        release(call)
        after_stop(ref)
    end
  end

  # A reported call pid is accepted only when it is a call process of this
  # guard: on this node, linked to the guard; or on the guard's own other
  # node (it cannot be checked from here, so it is never killed from here).
  # The send task monitors it and only then lets it run `call/2`, so no
  # provider code runs before the send task holds and watches the pid.
  defp authorize(pid, guard, ref) do
    kind =
      cond do
        not is_pid(pid) or pid == self() -> nil
        node(pid) == node() and node(guard) == node() -> linked_to(pid, guard)
        node(pid) != node() and node(pid) == node(guard) -> :remote
        true -> nil
      end

    case kind do
      nil ->
        :forged

      kind ->
        call_monitor = Process.monitor(pid)
        send(pid, {ref, :run})
        {:ok, {kind, pid, call_monitor}}
    end
  end

  defp linked_to(pid, guard) do
    case Process.info(pid, :links) do
      {:links, links} -> if guard in links, do: :local
      _ -> nil
    end
  end

  defp release(nil), do: :ok
  defp release({_, _, call_monitor}), do: Process.demonitor(call_monitor, [:flush])

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @doc false
  # After the stop and the guard's `:DOWN`: a result or a crash report that
  # the guard sent before it read the stop is already in the send task's
  # mailbox (it was sent before the guard ended), so it is taken; otherwise
  # the call is an overrun. A function of its own so that a test can load the
  # mailbox first and check each case.
  def after_stop(ref) do
    receive do
      {^ref, result} -> result
    after
      0 -> :overrun
    end
  end

  # The stop wait: how long the send task waits for the guard's `:DOWN` once
  # it has a result or has sent the stop. A real guard's cleanup is a kill
  # and a monitor wait, which takes far less; 5,000 ms (the same as the
  # guard's go wait) leaves room for a loaded host while capping what a
  # process that is not the guard (a forged identification) can hold the
  # send.
  @stop_wait_ms 5_000

  @doc false
  def stop_wait_ms, do: @stop_wait_ms

  # Past the stop wait the send task does not return while the call may run:
  # it kills the verified local call process first and waits for its :DOWN,
  # then kills the guard, so the guard's supervisor never sees its child end
  # while the provider still runs; both waits together last at most
  # `@kill_wait_ms`. Only a call on a node that cannot be reached, a call on
  # the remote guard's node, or one stuck in a long NIF or dirty call can
  # outlive the send then.
  @kill_wait_ms 1_000

  @doc false
  def kill_wait_ms, do: @kill_wait_ms

  defp await_down(guard, monitor, call) do
    receive do
      {:DOWN, ^monitor, :process, _, _} ->
        :ok
    after
      @stop_wait_ms ->
        deadline = System.monotonic_time(:millisecond) + @kill_wait_ms
        kill_call(call, deadline)
        Process.exit(guard, :kill)
        await_killed(monitor, deadline)
        :expired
    end
  end

  # Kills a verified local call process and waits for it until `deadline`.
  defp kill_call({:local, pid, call_monitor}, deadline) do
    Process.exit(pid, :kill)
    await_killed(call_monitor, deadline)
  end

  defp kill_call(_, _deadline), do: :ok

  defp await_killed(monitor, deadline) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      remaining(deadline) -> Process.demonitor(monitor, [:flush])
    end
  end

  # Ends an attempt's alias: once it is removed no message sent to it is
  # delivered, so a flush of the messages already delivered leaves the
  # mailbox clean. A guard that identified itself but was not committed to is
  # told to stop (a message, never an exit signal).
  defp abandon(ref) do
    :erlang.unalias(ref)
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {^ref, :ready, pid} ->
        send(pid, {ref, :stop})
        flush(ref)

      {^ref, _} ->
        flush(ref)

      {^ref, _, _} ->
        flush(ref)
    after
      0 -> :ok
    end
  end

  # Starts the guard under the named Task.Supervisor when the target passes
  # the check, `start_child` returns `{:ok, pid}`, and that pid identifies
  # itself as this attempt's guard; then commits to it with `{ref, :go}`.
  # Otherwise the attempt is abandoned (its alias removed and its messages
  # flushed) and the guard is started with `spawn_monitor/1`, with a new ref;
  # no error of the first attempt reaches the send.
  defp start_guard(%Config{call_supervisor: named, total_timeout_ms: total}, callers, fun) do
    caller = self()

    case target(named) do
      {:ok, target} ->
        ref = :erlang.alias()

        case committed(target, caller, ref, callers, fun, total) do
          {:ok, guard} ->
            monitor = Process.monitor(guard)
            send(guard, {ref, :go})
            {guard, monitor, ref}

          :error ->
            abandon(ref)
            plain_guard(caller, callers, fun)
        end

      :plain ->
        plain_guard(caller, callers, fun)
    end
  end

  defp committed(target, caller, ref, callers, fun, total) do
    with {:ok, pid} when is_pid(pid) and pid != caller <-
           start_child(target, caller, ref, callers, fun),
         {:ok, guard} <- identified(pid, ref, total) do
      {:ok, guard}
    else
      _ -> :error
    end
  end

  # The guard's first act is `{ref, :ready, self()}`. The start commits only
  # when the pid of the reply is the pid that so identified itself, within
  # `total` ms (a bound of the identification only; the `start_child` request
  # itself is not bounded). Otherwise no go was sent to anyone, so no call ran
  # for this attempt and the fallback makes the only call. This protects
  # against a supervisor that starts the wrong process or replies with the
  # wrong pid by mistake; it does not authenticate the guard against a hostile
  # supervisor, which can read `ref` from the function it is given. After its
  # reply to `start_child` (a request with no bound of its own), such a target
  # can hold the send for at most the identification bound plus the call
  # bound plus `@stop_wait_ms` plus `@kill_wait_ms`: up to
  # 2 x `total_timeout_ms` + 6,000 ms when the forged identification comes
  # late. It never causes a second call. Such a target can also forge a
  # result, which is returned (the trusted-supervisor Limit).
  defp identified(pid, ref, total) do
    receive do
      {^ref, :ready, ^pid} ->
        {:ok, pid}

      {^ref, :ready, other} ->
        send(other, {ref, :stop})
        :error
    after
      total -> :error
    end
  end

  defp plain_guard(caller, callers, fun) do
    ref = :erlang.alias()
    {guard, monitor} = spawn_monitor(fn -> guard(caller, ref, callers, fun, :plain) end)
    {guard, monitor, ref}
  end

  defp start_child(target, caller, ref, callers, fun) do
    case Task.Supervisor.start_child(
           target,
           fn -> guard(caller, ref, callers, fun, :supervised) end,
           restart: :temporary,
           shutdown: :infinity
         ) do
      {:ok, _} = ok -> ok
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  # The target of `start_child`, or `:plain`. `:owner` is the head of the send
  # task's `$ancestors`; a name is resolved once with `GenServer.whereis/1`. A
  # local pid must be a live `Task.Supervisor` (its `$initial_call`, read
  # without calling it); a remote pid or a remote `{name, node}` is used as
  # given. `start_child` is then sent to that resolved target, never to a
  # local name again.
  defp target(nil), do: :plain

  # `:owner` needs a live local `Task.Supervisor` at the head: a head on
  # another node takes the fallback without any call to it.
  defp target(:owner) do
    case Process.get(:"$ancestors") do
      [head | _] when is_pid(head) and node(head) == node() -> checked(head)
      _ -> :plain
    end
  end

  defp target(pid) when is_pid(pid), do: checked(pid)

  defp target(name) do
    case GenServer.whereis(name) do
      pid when is_pid(pid) -> checked(pid)
      {n, node} = remote when is_atom(n) and is_atom(node) and node != node() -> {:ok, remote}
      _ -> :plain
    end
  catch
    _, _ -> :plain
  end

  defp checked(pid) do
    cond do
      node(pid) != node() -> {:ok, pid}
      task_supervisor?(pid) -> {:ok, pid}
      true -> :plain
    end
  end

  defp task_supervisor?(pid) do
    :erlang.process_info(pid, {:dictionary, :"$initial_call"}) ==
      {{:dictionary, :"$initial_call"}, {:supervisor, Task.Supervisor, 1}}
  end

  # How long a guard started under a supervisor waits for the send task's
  # commitment before it ends without starting the call.
  @go_wait_ms 5_000

  defp guard(caller, ref, callers, fun, mode) do
    Process.flag(:trap_exit, true)
    caller_monitor = Process.monitor(caller)

    supervisor =
      case mode do
        :supervised -> hd(Process.get(:"$ancestors"))
        :plain -> nil
      end

    if mode == :supervised do
      send(ref, {ref, :ready, self()})

      receive do
        {^ref, :go} ->
          :ok

        {^ref, :stop} ->
          exit(:normal)

        {:EXIT, ^supervisor, reason} ->
          exit(if reason == :killed, do: :shutdown, else: reason)

        {:DOWN, ^caller_monitor, :process, _, _} ->
          exit(:normal)
      after
        @go_wait_ms -> exit(:normal)
      end
    end

    run(caller, caller_monitor, supervisor, ref, callers, fun)
  end

  # The call process is linked to the guard (so it ends with the guard) and
  # monitored by it from its start: the guard waits for its `:DOWN`, which the
  # work cannot remove, not for its `:EXIT`, which an unlink would remove.
  defp run(_caller, caller_monitor, supervisor, ref, callers, fun) do
    guard = self()

    {call, call_monitor} =
      Process.spawn(
        fn ->
          Process.put(:"$callers", callers)

          # The gate: the provider runs only after the send task has
          # received this process's pid, verified it and monitored it; the
          # send task itself sends the run.
          receive do
            {^ref, :run} -> :ok
          end

          result =
            try do
              {:returned, fun.()}
            catch
              _, _ -> :crashed
            end

          send(guard, {ref, :result, result})
        end,
        [:link, :monitor]
      )

    # The send task verifies and monitors this pid, then lets it run.
    send(ref, {ref, :call, call})

    receive do
      {^ref, :result, result} ->
        receive do
          {:DOWN, ^call_monitor, :process, _, _} -> :ok
        end

        send(ref, {ref, result})

      {:DOWN, ^call_monitor, :process, _, _} ->
        send(ref, {ref, :crashed})

      # A result the call sent before it was killed may sit behind the stop:
      # it is still forwarded, ahead of the guard's :DOWN, and taken by
      # after_stop/1.
      {^ref, :stop} ->
        stop(call, call_monitor)

        receive do
          {^ref, :result, result} -> send(ref, {ref, result})
        after
          0 -> :ok
        end

      {:DOWN, ^caller_monitor, :process, _, _} ->
        stop(call, call_monitor)

      # Only the guard's own supervisor (nil for a plain guard, so never
      # matched): kill the call process, wait for it, end with that reason.
      {:EXIT, ^supervisor, reason} when is_pid(supervisor) ->
        stop(call, call_monitor)
        exit(reason)
    end
  end

  defp stop(call, call_monitor) do
    Process.exit(call, :kill)

    receive do
      {:DOWN, ^call_monitor, :process, _, _} -> :ok
    end
  end

  defp decode(c, provider, request, exchange) do
    case provider.decode(exchange, request) do
      {:ok, raw} -> complete(c, request, raw)
      {:failure, tag} -> {:failure, provider_tag(tag), %{}}
      {:failure, tag, meta} -> {:failure, provider_tag(tag), meta(meta)}
      _ -> {:failure, :malformed_response, %{}}
    end
  end

  defp provider_tag(tag), do: if(tag in Outcome.provider_tags(), do: tag, else: :adapter_error)

  defp meta(%{retry_after: s}) when is_integer(s) and s >= 0 and s <= 86_400, do: %{retry_after: s}
  defp meta(_), do: %{}

  # The interface's own checks of a provider's decoded response.
  defp complete(c, request, raw) do
    caps = c.provider.capabilities()
    n = length(request.inputs)
    dims = Elzoo.AiEmbedding.expected_dimensions(c, request)

    with %{} <- raw,
         items when is_list(items) and length(items) == n <- raw[:items],
         {:ok, embeddings} <- embeddings(items, n, dims),
         true <- raw[:provider_model] == request.model,
         {:ok, usage} <- Usage.validate(raw[:usage]),
         {:ok, provenance} <-
           Provenance.validate(%{
             model_ref: %{
               provider: caps.provider,
               model_id: request.model,
               wire_surface: caps.wire_surface
             },
             provider_model: raw.provider_model,
             response_id: Map.get(raw, :response_id, :absent),
             request_id: Map.get(raw, :request_id, :absent),
             provider_piece: caps.piece
           }),
         descriptor = %{
           provider: caps.provider,
           model: request.model,
           dimensions: dims,
           dtype: :float32,
           normalization: Descriptor.normalization(Enum.map(embeddings, & &1.vector))
         },
         {:ok, _} <- Descriptor.validate(descriptor) do
      {:completed,
       %{embeddings: embeddings, descriptor: descriptor, usage: usage, provenance: provenance}}
    else
      _ -> {:failure, :malformed_response, %{}}
    end
  end

  # Exactly the index set 0..n-1, each vector of `dims` finite float32-range
  # numbers; sorted by the validated index.
  defp embeddings(items, n, dims) do
    parsed =
      Enum.map(items, fn
        %{index: i, vector: v} when is_integer(i) and i >= 0 and i < n and is_list(v) ->
          if length(v) == dims, do: {i, floats(v)}, else: :error

        _ ->
          :error
      end)

    with true <- Enum.all?(parsed, &match?({_, {:ok, _}}, &1)),
         indices = Enum.map(parsed, &elem(&1, 0)),
         true <- Enum.sort(indices) == Enum.to_list(0..(n - 1)) do
      {:ok,
       parsed
       |> Enum.sort_by(&elem(&1, 0))
       |> Enum.map(fn {i, {:ok, v}} -> %{index: i, vector: v} end)}
    else
      _ -> :error
    end
  end

  defp floats(v) do
    max = Descriptor.float32_max()

    Enum.reduce_while(v, {:ok, []}, fn
      x, {:ok, acc} when is_number(x) and abs(x) <= max -> {:cont, {:ok, [x * 1.0 | acc]}}
      _, _ -> {:halt, :error}
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp finish(c, key, attempt_id, {:completed, _} = outcome) do
    _ = Sink.deliver(c.sink, key, attempt_id, outcome)
    digest = digest(outcome)

    %{
      "version" => 1,
      "message_id" => key,
      "correlation_id" => key,
      "attempt_id" => attempt_id,
      "outcome" => "completed",
      "dispatch" => "dispatched",
      "value" => %{"outcome_digest" => digest, "seal" => seal(c, key, attempt_id, digest)},
      "value_schema_id" => @value_schema,
      "value_schema_version" => 1
    }
  end

  defp finish(c, key, attempt_id, {:failure, tag, meta}) do
    {:ok, contract} = Outcome.contract(tag)

    delivered =
      case contract do
        {:refused, reason} -> {:refused, reason, Map.merge(%{retry_after: nil}, meta)}
        {:unknown, reason} -> {:unknown, reason}
      end

    _ = Sink.deliver(c.sink, key, attempt_id, delivered)
    failure(tag)
  end

  # Detail is a fixed atom: never provider text, a body or an exception.
  defp failure(tag), do: {:error, tag, :ai_embedding}

  defp digest(outcome),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(outcome, [:deterministic]))
      |> Base.encode16(case: :lower)

  @doc "No provider status query in this slice: an unknown outcome stays unknown until reconciliation."
  def poll(_req), do: {:unavailable, :no_status_query}

  def validate_result(
        %{
          "outcome" => "completed",
          "value_schema_id" => @value_schema,
          "value_schema_version" => 1,
          "value" => %{"outcome_digest" => d, "seal" => s} = v
        },
        _req
      ) do
    if map_size(v) == 2 and hex64?(d) and hex64?(s), do: :ok, else: :error
  end

  def validate_result(_, _), do: :error

  def authenticate({:unavailable, :no_status_query}, _), do: :ok

  # Process-local integrity of this Adapter's own result, not provider
  # authentication: a forged or post-restart completion fails.
  def authenticate(
        %{"attempt_id" => attempt_id, "value" => %{"outcome_digest" => d, "seal" => s}},
        %{key: key, attempt_id: attempt_id, context: %Config{} = c}
      )
      when is_binary(s) do
    expected = seal(c, key, attempt_id, d)

    if byte_size(s) == byte_size(expected) and :crypto.hash_equals(s, expected),
      do: :ok,
      else: :error
  rescue
    _ -> :error
  end

  def authenticate(_, _), do: :error

  defp hex64?(v), do: is_binary(v) and byte_size(v) == 64 and v =~ ~r/\A[0-9a-f]+\z/

  defp seal(%Config{seal_key: k}, key, attempt_id, digest) do
    data = Enum.map([key, attempt_id, digest], &<<byte_size(&1)::32, &1::binary>>)
    :crypto.mac(:hmac, :sha256, k, data) |> Base.encode16(case: :lower)
  end
end
