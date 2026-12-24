# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ProviderStream do
  @moduledoc """
  The partial output of one Anthropic Messages call, partial tool-call
  arguments included, offered to one local sink one acknowledged frame at a
  time, and one result assembled inside a byte bound.

  `run(payload, sink, settings)` makes at most one POST and returns when the
  call has ended. It blocks the calling process. The call runs in a process
  that is never linked to the caller (`runtime/bounded-call`); the HTTP worker
  is linked to that process, and each sink call runs through
  `runtime/bounded-call` from it. No reply, `:DOWN` or `:EXIT` message is left
  in the caller. The scope is ended after every outcome of the bounded
  call, also on the backstop path: it kills each worker and waits up to 5,000 ms
  to see each end. A worker whose end is not seen inside that wait has been
  sent an untrappable kill; that it is dead at return then rests on the
  scheduler delivering the signal, not on an observed exit. The result is
  `{:complete, result}`, `{:incomplete, reason}`,
  `{:refused, reason}` or `{:error, :configuration}`; each reason is a fixed
  atom and no result holds provider text other than the assembled output.

  One exception to both: a refusal by a provider status is
  `{:refused, reason, %{status: status, error_type: error_type}}`, where
  `error_type` is `nil` or the `error.type` of the error body, kept only as 1
  to 64 bytes of `[a-z][a-z0-9_]*`. The message text of that body is never
  returned. The optional setting `on_refusal` hands the status, headers and raw
  body of such an answer once, as an `Elzoo.ProviderStream.Refusal`, to a
  function that runs in a child of the scope; nothing it does changes the result.
  """
  alias Elzoo.DataStream.{Framer, Transport}
  alias Elzoo.ProviderStream.{Frame, Protocol, Refusal, Request}

  @keys [
    :credentials,
    :models,
    :total_timeout_ms,
    :receive_timeout_ms,
    :ack_timeout_ms,
    :max_result_bytes,
    :on_refusal,
    :on_refusal_timeout_ms,
    :max_error_body_bytes,
    :attempt_id,
    :reuse_connections
  ]
  @required [:credentials, :models, :max_result_bytes]
  @max_error_body 16_384
  @defaults [
    total_timeout_ms: 60_000,
    receive_timeout_ms: 5_000,
    ack_timeout_ms: 1_000,
    on_refusal: nil,
    max_error_body_bytes: @max_error_body,
    attempt_id: nil,
    reuse_connections: true
  ]
  @refused [
    :provider_invalid_request,
    :authentication_failed,
    :billing_error,
    :permission_denied,
    :not_found,
    :conflict,
    :provider_too_large,
    :throttled,
    :overloaded
  ]
  @max_received 4_194_304

  def run(payload, sink, settings), do: run(payload, sink, settings, :production)

  @doc false
  # Private entry for tests: `{:loopback, origin, ca}` through Transport.endpoint/1.
  def run(payload, sink, settings, seam) do
    case config(settings) do
      {:ok, c} when is_function(sink, 1) ->
        deadline = System.monotonic_time(:millisecond) + c.total_timeout_ms

        case Request.prepare(payload, c.models) do
          {:ok, body, model} -> bounded(body, model, sink, c, deadline, seam)
          {:error, reason} -> {:refused, reason}
        end

      _ ->
        {:error, :configuration}
    end
  end

  # The exchange runs as one runtime/bounded-call function, never linked to the
  # caller. The bound is a backstop only: the loop's own deadline ends every
  # path first. One scope process per call owns the HTTP worker and every sink
  # call: they run only as its children, started through it. The scope kills a
  # requester's children when that requester ends, and on the caller's death or
  # at run/3's return it refuses new children, kills all it has, waits for their
  # exits and exits. The scope tells the caller each child's pid before that
  # child runs anything; once the scope is gone (or killed at its bound), the
  # caller kills every child it was told of and awaits its end, bounded, so a
  # child that traps exits is also dead when run/3 returns.
  defp bounded(body, model, sink, c, deadline, seam) do
    scope = scope_start(self())

    exchange = fn ->
      Process.flag(:trap_exit, true)
      exchange(body, model, sink, c, deadline, seam, scope)
    end

    result =
      case Elzoo.BoundedCall.run(exchange, c.total_timeout_ms + c.ack_timeout_ms + 5_000) do
        {:ok, result} -> result
        {:error, :crashed} -> {:incomplete, :adapter_error}
        {:error, :timeout} -> {:incomplete, :timeout}
      end

    scope_end(scope)
    result
  end

  @scope_ms 5_000

  @doc false
  # Starts the scope of one call; it watches `caller` and tells it each child's
  # pid as {ref, :child, pid}. Returns {scope, ref}. Public only for tests.
  def scope_start(caller) do
    ref = make_ref()

    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        scope({caller, ref}, Process.monitor(caller), %{})
      end)

    {pid, ref}
  end

  @doc false
  # Runs `fun` as a child of `scope` and returns {:ok, pid}, or :refused once
  # the scope is closing or gone. The child's $callers starts with the
  # requester, whose end also ends the child. Public only for tests.
  def scope_child({scope, _}, fun) do
    ref = Process.monitor(scope)
    send(scope, {:start, self(), ref, fun, Process.get(:"$callers", [])})

    receive do
      {^ref, :started, pid} ->
        Process.demonitor(ref, [:flush])
        {:ok, pid}

      {^ref, :refused} ->
        Process.demonitor(ref, [:flush])
        :refused

      {:DOWN, ^ref, :process, _, _} ->
        :refused
    end
  end

  @doc false
  # Closes the scope and waits until it is gone: its own wait is bounded by
  # @scope_ms, and a scope that has not ended 1,000 ms after that is killed.
  # Then every child the scope told of is killed (a kill cannot be trapped)
  # and its end awaited, up to @scope_ms; every :child message is consumed.
  # Public only for tests.
  def scope_end({scope, ref}) do
    down = Process.monitor(scope)
    send(scope, :close)

    receive do
      {:DOWN, ^down, :process, _, _} -> :ok
    after
      @scope_ms + 1_000 ->
        Process.exit(scope, :kill)
        receive do: ({:DOWN, ^down, :process, _, _} -> :ok)
    end

    # The scope sent every :child message before it ended, so all are here.
    children = told(ref, [])
    watched = Enum.map(children, &{&1, Process.monitor(&1)})
    Enum.each(children, &Process.exit(&1, :kill))
    last = System.monotonic_time(:millisecond) + @scope_ms

    Enum.each(watched, fn {_, monitor} ->
      receive do
        {:DOWN, ^monitor, :process, _, _} -> :ok
      after
        max(last - System.monotonic_time(:millisecond), 0) ->
          Process.demonitor(monitor, [:flush])
      end
    end)
  end

  defp told(ref, children) do
    receive do
      {^ref, :child, pid} -> told(ref, [pid | children])
    after
      0 -> children
    end
  end

  # children: child pid => the monitor of its requester. A child waits for its
  # go, which the scope sends only after it has told the caller the child's
  # pid, so the caller knows every child that may run anything.
  defp scope(owner, watch_caller, children) do
    receive do
      {:start, from, ref, fun, callers} ->
        if Process.alive?(from) do
          start(owner, watch_caller, children, {from, ref, fun, callers})
        else
          # The requester ended (a sink call stopped at its bound) while its
          # start was queued: nothing is started for it.
          scope(owner, watch_caller, children)
        end

      {:EXIT, child, _} ->
        {watch, children} = Map.pop(children, child)
        if watch, do: Process.demonitor(watch, [:flush])
        scope(owner, watch_caller, children)

      {:DOWN, ^watch_caller, :process, _, _} ->
        closing(children)

      {:DOWN, watch, :process, _, _} ->
        for {child, ^watch} <- children, do: Process.exit(child, :kill)
        scope(owner, watch_caller, children)

      :close ->
        closing(children)
    end
  end

  defp start({caller, tell} = owner, watch_caller, children, {from, ref, fun, callers}) do
    watch = Process.monitor(from)
    go = make_ref()
    child = spawn_link(fn -> scope_body(go, from, callers, fun) end)
    send(caller, {tell, :child, child})
    send(child, {go, :go})
    send(from, {ref, :started, child})
    scope(owner, watch_caller, Map.put(children, child, watch))
  end

  @doc false
  # The body of a scope child: it runs nothing until the scope's go, which the
  # scope sends only after it has told the caller the child's pid. Then it
  # links itself to its requester and runs only if that requester is alive, so
  # a requester that ended meanwhile (a sink call stopped at its bound) gets
  # nothing run, and one killed later takes a child that does not trap exits
  # with it at once. Public only for tests.
  def scope_body(go, from, callers, fun) do
    receive do: ({^go, :go} -> :ok)

    if linked?(from) do
      Process.put(:"$callers", [from | callers])
      fun.()
    else
      :not_run
    end
  end

  defp linked?(from) do
    Process.link(from) and Process.alive?(from)
  catch
    _, _ -> false
  end

  # Refuses every later start, kills every child and waits for their exits.
  defp closing(children) do
    Enum.each(Map.keys(children), &Process.exit(&1, :kill))
    wait_children(Map.keys(children), System.monotonic_time(:millisecond) + @scope_ms)
  end

  defp wait_children(left, last) do
    receive do
      {:start, from, ref, _fun, _callers} ->
        send(from, {ref, :refused})
        wait_children(left, last)

      {:EXIT, child, _} ->
        wait_children(List.delete(left, child), last)
    after
      if(left == [], do: 0, else: max(last - System.monotonic_time(:millisecond), 0)) ->
        refuse_queued()
    end
  end

  defp refuse_queued do
    receive do
      {:start, from, ref, _fun, _callers} ->
        send(from, {ref, :refused})
        refuse_queued()
    after
      0 -> :ok
    end
  end

  # Runs in the sink call's own process: the sink runs as a child of the scope,
  # and its answer comes back here; a child that ends without one is a failed
  # sink, and a refused start runs nothing.
  defp scoped_call(scope, fun) do
    me = self()
    tag = make_ref()

    case scope_child(scope, fn -> send(me, {tag, :answer, fun.()}) end) do
      {:ok, child} ->
        monitor = Process.monitor(child)

        receive do
          {^tag, :answer, answer} ->
            Process.demonitor(monitor, [:flush])
            answer

          {:DOWN, ^monitor, :process, _, _} ->
            receive do
              {^tag, :answer, answer} -> answer
            after
              0 -> :sink_failed
            end
        end

      :refused ->
        :sink_failed
    end
  end

  defp config(settings) do
    with true <- is_list(settings) and Keyword.keyword?(settings),
         keys = Keyword.keys(settings),
         true <- length(keys) == length(Enum.uniq(keys)),
         true <- Enum.all?(keys, &(&1 in @keys)) and Enum.all?(@required, &(&1 in keys)),
         c = Map.new(Keyword.merge(@defaults, settings)),
         true <- is_function(c.credentials, 0),
         true <- is_list(c.models) and length(c.models) in 1..16,
         true <- length(c.models) == length(Enum.uniq(c.models)),
         true <- Enum.all?(c.models, &Elzoo.AiModel.text?(&1, 256)),
         true <- integer?(c.max_result_bytes, 1_048_576),
         true <- integer?(c.total_timeout_ms, 300_000),
         true <- integer?(c.receive_timeout_ms, min(30_000, c.total_timeout_ms)),
         true <- integer?(c.ack_timeout_ms, min(10_000, c.total_timeout_ms)),
         true <- is_boolean(c.reuse_connections),
         true <- is_nil(c.on_refusal) or is_function(c.on_refusal, 1),
         true <- integer?(c.max_error_body_bytes, 65_536),
         # The default follows a short total, so it never makes a call invalid.
         c = Map.put_new(c, :on_refusal_timeout_ms, min(1_000, c.total_timeout_ms)),
         true <- integer?(c.on_refusal_timeout_ms, min(10_000, c.total_timeout_ms)) do
      {:ok, c}
    else
      _ -> {:error, :configuration}
    end
  rescue
    _ -> {:error, :configuration}
  end

  defp integer?(n, max), do: is_integer(n) and n >= 1 and n <= max

  defp exchange(body, model, sink, c, deadline, seam, scope) do
    parent = self()
    tag = make_ref()

    case scope_child(scope, fn -> http(parent, tag, body, c, seam) end) do
      {:ok, http} -> exchange_loop(http, tag, sink, c, deadline, model, scope)
      :refused -> {:incomplete, :adapter_error}
    end
  end

  defp exchange_loop(http, tag, sink, c, deadline, model, scope) do
    loop(%{
      tag: tag,
      http: http,
      monitor: Process.monitor(http),
      sink: sink,
      scope: scope,
      callback_ref: make_ref(),
      seq: 0,
      ack_timeout_ms: c.ack_timeout_ms,
      refusal:
        Map.take(c, [:on_refusal, :on_refusal_timeout_ms, :max_error_body_bytes, :attempt_id]),
      deadline: deadline,
      model: model,
      request_id: :absent,
      protocol: Protocol.new(c.max_result_bytes)
    })
  end

  defp loop(%{tag: tag, http: http, monitor: monitor} = s) do
    receive do
      {^tag, ^http, {:headers, status, headers, fields}} ->
        case Transport.headers(status, headers) do
          {:ok, request_id, _} ->
            reply(%{s | request_id: request_id}, :ok)

          {:error, reason, _} when reason in @refused ->
            if Map.get(headers, "content-encoding", []) in [[], ["identity"]],
              do: refusal(s, reason, status, fields),
              else: encoded_refusal(s, reason, status, fields)

          {:error, reason, _} ->
            close(s, {:incomplete, reason})
        end

      {^tag, ^http, {:block, raw}} ->
        case Protocol.block(s.protocol, raw) do
          {:ok, p, nil} -> reply(%{s | protocol: p}, :ok)
          {:ok, p, {kind, payload}} -> offer(%{s | protocol: p}, kind, payload)
          {:stop, p} -> reply(%{s | protocol: p}, :halt)
          {:error, reason} -> close(s, {:incomplete, reason})
        end

      {^tag, ^http, {:fail, reason}} ->
        close(s, {:incomplete, reason})

      {^tag, ^http, {:done, outcome}} ->
        done(s, outcome)

      {:DOWN, ^monitor, :process, _, _} ->
        # The worker is already dead; its only DOWN is taken here.
        flush(s.tag)
        {:incomplete, :adapter_error}
    after
      remaining(s) -> close(s, {:incomplete, :timeout})
    end
  end

  defp reply(s, message) do
    send(s.http, {s.tag, message})
    loop(s)
  end

  # A refusing status: nothing was streamed and nothing will be. The worker
  # sends the error body in parts, inside the call's deadline. Only the error
  # type of a whole body of at most @max_error_body bytes enters the result,
  # never its text. A body that is missing, slow, too large or not the expected
  # JSON leaves `error_type: nil` and the refusal stands with its status.
  #
  # `tell_at` is when on_refusal is called with what is there, so that a slow
  # body leaves it time before the deadline; the reading goes on for the error
  # type. It is nil when there is nothing (more) to call.
  defp refusal(%{refusal: %{on_refusal: nil}} = s, reason, status, fields) do
    send(s.http, {s.tag, {:error_body, @max_error_body}})
    error_body(s, {reason, status, fields}, "", nil)
  end

  defp refusal(s, reason, status, fields) do
    send(s.http, {s.tag, {:error_body, max(@max_error_body, s.refusal.max_error_body_bytes)}})
    left = remaining(s)
    tell_at = s.deadline - min(s.refusal.on_refusal_timeout_ms, div(left, 2))
    error_body(s, {reason, status, fields}, "", tell_at)
  end

  defp error_body(%{tag: tag, http: http, monitor: monitor} = s, answer, body, tell_at) do
    {reason, status, fields} = answer

    receive do
      {^tag, ^http, {:error_part, part}} ->
        error_body(s, answer, body <> part, tell_at)

      {^tag, ^http, {:done, :error_body_end}} ->
        state = if whole?(fields, body), do: :complete, else: :interrupted
        tell(s, answer, body, state, tell_at)
        close(s, refused(reason, status, error_type(body)))

      {^tag, ^http, _} ->
        tell(s, answer, body, :interrupted, tell_at)
        close(s, refused(reason, status, nil))

      {:DOWN, ^monitor, :process, _, _} ->
        flush(tag)
        tell(s, answer, body, :interrupted, tell_at)
        refused(reason, status, nil)
    after
      max((tell_at || s.deadline) - System.monotonic_time(:millisecond), 0) ->
        if tell_at do
          tell(s, answer, body, :interrupted, tell_at)
          error_body(s, answer, body, nil)
        else
          close(s, refused(reason, status, nil))
        end
    end
  end

  @doc false
  # The client also reports a normal end when the peer just closes. The end of a
  # response shows a whole body only under one plain framing: one
  # content-length equal to the bytes received, or one `chunked` coding, whose
  # last chunk the client has then seen. Each other form is not shown whole.
  # Values are compared as bytes: only spaces and tabs around them are allowed,
  # and only ASCII letters match in either case. Public only for tests.
  def whole?(fields, body) do
    case for {name, _} = field <- fields, name in ["content-length", "transfer-encoding"], do: field do
      [{"content-length", value}] ->
        case Regex.run(~r/\A[ \t]*([0-9]+)[ \t]*\z/, value) do
          [_, length] -> String.to_integer(length) == byte_size(body)
          nil -> false
        end

      [{"transfer-encoding", value}] ->
        Regex.match?(~r/\A[ \t]*chunked[ \t]*\z/i, value)

      _ ->
        false
    end
  end

  # A body with a content encoding is not read: the request closes at once.
  defp encoded_refusal(s, reason, status, fields) do
    result = close(s, refused(reason, status, nil))
    if s.refusal.on_refusal, do: call_refusal(s, status, fields, "", :cut)
    result
  end

  defp tell(_, _, _, _, nil), do: :ok

  defp tell(s, {_, status, fields}, body, state, _) do
    limit = s.refusal.max_error_body_bytes

    if byte_size(body) > limit,
      do: call_refusal(s, status, fields, binary_part(body, 0, limit), :cut),
      else: call_refusal(s, status, fields, body, state)
  end

  # Runs like a sink call. Its return, failure or timeout is dropped: the
  # provider's answer stands. A deadline already reached leaves it no time.
  defp call_refusal(s, status, fields, body, state) do
    fun = s.refusal.on_refusal

    refusal = %Refusal{
      attempt_id: s.refusal.attempt_id,
      status: status,
      headers: fields,
      body: body,
      body_state: state
    }

    run = fn ->
      scoped_call(s.scope, fn ->
        call(fun, refusal)
        :ok
      end)
    end

    case min(s.refusal.on_refusal_timeout_ms, remaining(s)) do
      0 -> :ok
      limit -> Elzoo.BoundedCall.run(run, limit)
    end

    :ok
  end

  defp refused(reason, status, error_type),
    do: {:refused, reason, %{status: status, error_type: error_type}}

  defp error_type(body) when byte_size(body) <= @max_error_body do
    with {:ok, %{"error" => %{"type" => type}}} when is_binary(type) <- Jason.decode(body),
         true <- Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, type) do
      :binary.copy(type)
    else
      _ -> nil
    end
  end

  defp error_type(_), do: nil

  defp done(%{protocol: %{phase: :stopped}} = s, :source_stop) do
    monitor = s.monitor

    receive do
      {:DOWN, ^monitor, :process, _, :normal} ->
        flush(s.tag)
        {:complete, Protocol.result(s.protocol, s.model, s.request_id)}

      {:DOWN, ^monitor, :process, _, _} ->
        flush(s.tag)
        {:incomplete, :adapter_error}
    end
  end

  defp done(s, :credentials_unavailable), do: close(s, {:refused, :credentials_unavailable})
  defp done(s, :source_stop), do: close(s, {:incomplete, :malformed_response})
  defp done(s, reason), do: close(s, {:incomplete, reason})

  # One frame offered; nothing else is decoded or read until its sink call
  # answers, because the HTTP worker waits for the reply to this block. The sink
  # call runs through runtime/bounded-call: a sink whose process ends, a kill
  # included, is :sink_failed at once.
  defp offer(s, kind, payload) do
    frame = %Frame{
      callback_ref: s.callback_ref,
      seq: s.seq,
      chunk: %{seq: s.seq, kind: kind, payload: payload}
    }

    s = %{s | seq: s.seq + 1}
    {sink, scope} = {s.sink, s.scope}
    run = fn -> scoped_call(scope, fn -> call(sink, frame) end) end

    case Elzoo.BoundedCall.run(run, min(s.ack_timeout_ms, remaining(s))) do
      {:ok, {:ack, ref, seq}} when ref == frame.callback_ref and seq == frame.seq ->
        reply(s, :ok)

      {:ok, {:cancel, :caller_cancelled}} ->
        close(s, {:incomplete, :caller_cancelled})

      {:ok, {:error, :disconnected}} ->
        close(s, {:incomplete, :disconnected})

      {:ok, _} ->
        close(s, {:incomplete, :sink_failed})

      {:error, :crashed} ->
        close(s, {:incomplete, :sink_failed})

      {:error, :timeout} ->
        close(s, {:incomplete, if(remaining(s) == 0, do: :timeout, else: :sink_timeout)})
    end
  end

  defp call(fun, argument) do
    fun.(argument)
  rescue
    _ -> :sink_failed
  catch
    _, _ -> :sink_failed
  end

  # Kills the HTTP worker (its socket closes with it) and returns the result.
  defp close(s, result) do
    kill(s.http, s.monitor)
    flush(s.tag)
    result
  end

  defp kill(pid, monitor) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    end
  end

  defp flush(tag) do
    receive do
      {^tag, _, _} -> flush(tag)
    after
      0 -> :ok
    end
  end

  defp remaining(s), do: max(s.deadline - System.monotonic_time(:millisecond), 0)

  ## HTTP worker

  defp http(parent, tag, body, c, seam) do
    outcome =
      try do
        case key(c.credentials) do
          {:ok, key} -> exchange_http(parent, tag, body, key, c, seam)
          :error -> :credentials_unavailable
        end
      rescue
        _ -> :adapter_error
      catch
        _, _ -> :adapter_error
      end

    send(parent, {tag, self(), {:done, outcome}})
  end

  defp exchange_http(parent, tag, body, key, c, seam) do
    ask = fn message ->
      send(parent, {tag, self(), message})

      receive do
        {^tag, answer} -> answer
      end
    end

    block = fn raw, nil ->
      case ask.({:block, raw}) do
        :ok -> {:ok, nil}
        :halt -> {:halt, nil}
      end
    end

    # Req's into callback sees only data. Use its synchronous HTTP/1 backend
    # directly so the exchange owns the final status before the first byte.
    receive_part = fn
      {:status, status}, _ ->
        {:cont, {:status, status}}

      {:headers, _}, {:status, status} when status in 100..199 and status != 101 ->
        {:cont, :waiting}

      {:headers, fields}, {:status, status} ->
        headers = Req.Response.new(headers: fields).headers

        case ask.({:headers, status, headers, fields}) do
          :ok -> {:cont, {:stream, Framer.new(), 0}}
          {:error_body, limit} -> {:cont, {:error_body, limit}}
        end

      # Finch reports the trailers of a body without data as headers.
      {:headers, _}, {:error_body, _} = acc ->
        {:cont, acc}

      # `left` is what may still be read; the part that passes it is the last,
      # and the body is then longer than each limit of the exchange.
      {:data, bytes}, {:error_body, left} ->
        send(parent, {tag, self(), {:error_part, bytes}})
        left = left - byte_size(bytes)
        {if(left < 0, do: :halt, else: :cont), {:error_body, left}}

      {:data, bytes}, {:stream, framer, received} ->
        received = received + byte_size(bytes)
        if received > @max_received, do: ask.({:fail, :receive_limit})

        case Framer.feed(framer, bytes, nil, block) do
          {:ok, f, _} -> {:cont, {:stream, f, received}}
          {:halt, _, _} -> {:halt, :source_stop}
          {:error, reason, _, _} -> ask.({:fail, reason})
        end

      {:trailers, _}, acc ->
        {:cont, acc}
    end

    request = Transport.request(body, key, c, nil, seam)

    case stream_http(request, receive_part, c.reuse_connections) do
      {:ok, {:stream, framer, _}} ->
        case Framer.eof(framer, nil, block) do
          {:halt, _, _} -> :source_stop
          {:error, reason, _, _} -> reason
          {:ok, _, _} -> :missing_completion
        end

      {:ok, :source_stop} ->
        :source_stop

      {:ok, {:error_body, _}} ->
        :error_body_end

      {:error, %{reason: :timeout}, _} ->
        :timeout

      _ ->
        :transport
    end
  end

  defp stream_http(request, receive_part, reuse?) do
    {opts, pool} = Keyword.split(request.options.finch, [:pool_timeout])
    # Finch checks a used connection's idle time at checkout and drops it when it
    # is over this bound. The option is part of the pool's name, so these calls
    # never share a pool with calls that reuse connections.
    pool = if reuse?, do: pool, else: Keyword.put(pool, :conn_max_idle_time, 0)
    name = Req.Finch.pool_name(pool)
    child = {Finch, name: name, pools: %{default: pool}}

    case DynamicSupervisor.start_child(Req.FinchSupervisor, child) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    request.method
    |> Finch.build(request.url, Req.get_headers_list(request), request.body)
    |> Finch.stream_while(name, :waiting, receive_part, [
      {:receive_timeout, request.options.receive_timeout} | opts
    ])
  end

  defp key(credentials) do
    case credentials.() do
      {:ok, k} when is_binary(k) and byte_size(k) in 1..1024 ->
        if Regex.match?(~r/\A[\x21-\x7e]+\z/, k), do: {:ok, k}, else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
