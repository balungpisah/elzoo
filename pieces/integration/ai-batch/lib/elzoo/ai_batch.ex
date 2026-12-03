# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiBatch do
  @moduledoc """
  The provider-neutral batch job-mode interface over text requests: trusted
  construction (`configure/1`); submit and cancel as writes through `core/effect`
  admission (`admit_submit/2`, `admit_cancel/2`) and the `delivery/effect-intent`
  owner (`Elzoo.AiBatch.SubmitAdapter`, `Elzoo.AiBatch.CancelAdapter`); status and
  result pages as call-scoped reads (`status/2`, `results/4`) joined by item id
  (`Elzoo.AiBatch.Join`). The Contract is in the Piece documentation.
  """
  alias Elzoo.AiBatch.{Binding, Config, Join, Provider, Submission}
  alias Elzoo.AiModel.Job
  alias Elzoo.AiText.Outcome

  @capability "integration/ai-batch"
  @submit_schema "elzoo/ai-batch-submission"
  @cancel_schema "elzoo/ai-batch-cancel"
  @max_bigint 9_223_372_036_854_775_807
  @mib 1_048_576
  @options [
    :submit_binding,
    :cancel_binding,
    :tenant,
    :provider,
    :provider_config,
    :credentials,
    :submissions,
    :models,
    :max_output_tokens,
    :max_items,
    :max_create_wire_bytes,
    :max_submission_bytes,
    :max_item_bytes,
    :page_size,
    :max_line_bytes,
    :max_scan_bytes,
    :receive_timeout_ms,
    :store_timeout_ms,
    :total_timeout_ms,
    :call_supervisor,
    :sink
  ]
  @read_reasons [
    :invalid_request,
    :credentials_unavailable,
    :authentication_failed,
    :permission_denied,
    :not_found,
    :too_large,
    :throttled,
    :overloaded,
    :timeout,
    :transport,
    :provider_error,
    :malformed_response
  ]

  @doc "Reasons a `status/2` call may return; `results/4` adds `results_reasons/0`."
  def read_reasons, do: @read_reasons

  def results_reasons,
    do: @read_reasons ++ [:malformed_page, :result_line_limit, :result_scan_limit]

  @doc """
  Builds the trusted Config. Options: `submit_binding` and `cancel_binding`
  (modules using `Elzoo.AiBatch.Binding` with operation `:submit` and `:cancel`),
  `tenant`, `provider` (a module implementing `Elzoo.AiBatch.Provider`),
  `provider_config` (its construction term), `credentials` (the injected
  credential Need, a zero-arity function returning `{:ok, binary}`),
  `submissions` (the submission lookup capability `{module, server}`: `module`
  implements `Elzoo.AiBatch.SubmissionStore` and `server` is a pid or a
  registered name, normally `{Elzoo.AiBatch.Staging, pid}`; a function or any
  other term is refused, so the Config cannot hold staged bytes), `models` (allowlist, 1..64), `sink` (see
  `Elzoo.AiBatch.Sink`) and the bounds, each an integer:

  - `max_output_tokens`: 1..1,000,000, default 64,000 (per item);
  - `max_items`: 1..the provider's `max_items` (default the provider's);
  - `max_create_wire_bytes`: 1..the provider's `max_create_wire_bytes` (default
    the provider's), measured on the exact encoded create body;
  - `max_submission_bytes`: 1..1,073,741,824, default 268,435,456 (the
    declaration payload and its canonical form);
  - `max_item_bytes`: 1..65,536, default 65,536 (each item's canonical request);
  - `page_size`: 1..1,000, default 100 (result lines per page);
  - `max_line_bytes`: 1..16 MiB, default 1 MiB (one result line);
  - `max_scan_bytes`: 1..1 GiB, default 64 MiB (all bytes read by one results
    call, including skipped lines);
  - `receive_timeout_ms`: 1..600,000, default 120,000;
  - `store_timeout_ms`: 1..60,000, default 5,000 (one submission-store fetch,
    run in an isolated task that is killed at the bound);
  - `total_timeout_ms`: 1..3,600,000, default 600,000: the whole of each
    provider call (`submit`, `cancel`, `status`, `results`), run in a process
    of its own (never the caller, never linked to it) and killed at the bound. `receive_timeout_ms` stays the
    provider's inactivity bound of one wait for data; no ordering rule binds
    the two.

  `call_supervisor` (optional) names where the guard of each provider call
  starts: `nil` (the default; the caller starts it with `spawn_monitor/1` and
  no supervisor's stop waits for the call), `:owner` (the `Task.Supervisor` at
  the head of the caller's `$ancestors`), a pid, or a name of a
  `Task.Supervisor` (an atom other than `nil`, `true`, `false` and `:owner`,
  `{:global, n}`, `{:via, mod, n}` with `mod` an atom, or `{name, node}` with
  both atoms). With it, each call in flight takes one temporary child slot of
  that supervisor, and a stop of that supervisor waits for the call to end; a
  value that does not name a live `Task.Supervisor`, or a refused start, falls
  back to the default. Any other value is refused.

  Fixed for the Config's lifetime; no hot update.
  """
  def configure(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts) and Enum.all?(Keyword.keys(opts), &(&1 in @options)),
         {:ok, _} <- Binding.load(opts[:submit_binding], :submit),
         {:ok, _} <- Binding.load(opts[:cancel_binding], :cancel),
         true <- Outcome.verify(),
         true <- Elzoo.AiModel.text?(opts[:tenant], 256),
         provider when is_atom(provider) <- opts[:provider],
         true <- Code.ensure_loaded?(provider) and function_exported?(provider, :capabilities, 0),
         caps = provider.capabilities(),
         true <- Provider.valid_capabilities?(caps),
         true <- Code.ensure_loaded?(caps.item_provider),
         true <- Elzoo.AiText.Provider.valid_capabilities?(caps.item_provider.capabilities()),
         true <- is_function(opts[:credentials], 0) and is_function(opts[:sink], 2),
         true <- Elzoo.AiBatch.SubmissionStore.valid?(opts[:submissions]),
         models when is_list(models) and length(models) in 1..64 <- opts[:models],
         true <- Enum.all?(models, &Elzoo.AiModel.text?(&1, 256)),
         {:ok, out} <- bound(opts, :max_output_tokens, 1_000_000, 64_000),
         {:ok, items} <- bound(opts, :max_items, caps.max_items, caps.max_items),
         {:ok, wire} <-
           bound(
             opts,
             :max_create_wire_bytes,
             caps.max_create_wire_bytes,
             caps.max_create_wire_bytes
           ),
         {:ok, sub} <- bound(opts, :max_submission_bytes, 1024 * @mib, 256 * @mib),
         {:ok, item} <- bound(opts, :max_item_bytes, 65_536, 65_536),
         {:ok, page} <- bound(opts, :page_size, 1_000, 100),
         {:ok, line} <- bound(opts, :max_line_bytes, 16 * @mib, @mib),
         {:ok, scan} <- bound(opts, :max_scan_bytes, 1024 * @mib, 64 * @mib),
         {:ok, timeout} <- bound(opts, :receive_timeout_ms, 600_000, 120_000),
         {:ok, store_timeout} <- bound(opts, :store_timeout_ms, 60_000, 5_000),
         {:ok, total} <- bound(opts, :total_timeout_ms, 3_600_000, 600_000),
         call_supervisor = Keyword.get(opts, :call_supervisor),
         true <- call_supervisor?(call_supervisor) do
      {:ok,
       %Config{
         submit_binding: opts[:submit_binding],
         cancel_binding: opts[:cancel_binding],
         tenant: opts[:tenant],
         provider: provider,
         provider_config: Keyword.get(opts, :provider_config),
         credentials: opts[:credentials],
         submissions: opts[:submissions],
         models: models,
         max_output_tokens: out,
         max_items: items,
         max_create_wire_bytes: wire,
         max_submission_bytes: sub,
         max_item_bytes: item,
         page_size: page,
         max_line_bytes: line,
         max_scan_bytes: scan,
         receive_timeout_ms: timeout,
         store_timeout_ms: store_timeout,
         total_timeout_ms: total,
         call_supervisor: call_supervisor,
         sink: opts[:sink],
         seal_key: :crypto.strong_rand_bytes(32)
       }}
    else
      _ -> {:error, :configuration}
    end
  rescue
    _ -> {:error, :configuration}
  end

  def configure(_), do: {:error, :configuration}

  defp call_supervisor?(nil), do: true
  defp call_supervisor?(:owner), do: true
  defp call_supervisor?(pid) when is_pid(pid), do: true
  defp call_supervisor?(name) when is_atom(name), do: name not in [true, false]
  defp call_supervisor?({:global, _}), do: true
  defp call_supervisor?({:via, mod, _}) when is_atom(mod), do: true
  defp call_supervisor?({name, node}) when is_atom(name) and is_atom(node), do: true
  defp call_supervisor?(_), do: false

  defp bound(opts, key, max, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n >= 1 and n <= max -> {:ok, n}
      _ -> :error
    end
  end

  @doc false
  def bounds(%Config{} = c),
    do: %{
      max_submission_bytes: c.max_submission_bytes,
      max_item_bytes: c.max_item_bytes,
      max_items: c.max_items
    }

  @doc false
  # The text interface's Config for the neutral item checks (no binding, sink or
  # credential: Elzoo.AiText.check/2 reads only the allowlist, output cap,
  # tenant and provider).
  def text_config(%Config{} = c) do
    struct!(Elzoo.AiText.Config,
      binding: nil,
      tenant: c.tenant,
      provider: c.provider.capabilities().item_provider,
      provider_config: nil,
      credentials: nil,
      models: c.models,
      max_request_bytes: c.max_item_bytes,
      max_output_tokens: c.max_output_tokens,
      receive_timeout_ms: c.receive_timeout_ms,
      sink: nil,
      seal_key: nil
    )
  end

  ## submit

  @doc """
  Admits a submit declaration: untrusted classification, capability
  `integration/ai-batch`, operation `submit`, command schema
  `elzoo/ai-batch-submission` version 1, explicit `idempotency_key` (the dispatch
  identity) and `deadline_unix_ms`, payload the submission JSON
  (`Elzoo.AiBatch.Submission`). The provider create body is prepared **once**,
  here. Returns `{:ok, %{key, identity, arguments, deadline, binding_digest,
  manifest_digest, staged, submission}}`: `arguments` is the manifest naming the
  exact create body by length and SHA-256 (with the provider's non-secret
  request metadata); `staged` is that exact body, which the host stages in its
  submission store (`Elzoo.AiBatch.Staging.put/2`) before starting
  `Elzoo.EffectIntent` with `adapter_context: config`; `submission` is the
  canonical submission, from which the caller builds its result join
  (`Elzoo.AiBatch.Join.new/2`). Or `{:error, {:refused,
  reason, %{retry_after: nil, orphans: []}}}` with `reason` in
  `:invalid_request | :unsupported_feature | :too_large`, or
  `{:error, :declaration}`. It never creates an intent, reads the credential or
  sends a request.
  """
  def admit_submit(%Config{} = c, declaration) do
    with {:ok, command, ref, deadline} <- command(declaration, "submit", @submit_schema),
         payload when is_binary(payload) <- command["payload"],
         {:ok, b} <- Binding.load(c.submit_binding, :submit),
         {:ok, _} <- Elzoo.EffectIntent.Binding.recovery_deadline(deadline, b.recovery_grace_ms) do
      with {:ok, submission, canonical} <- Submission.decode(payload, bounds(c)),
           {:ok, wire} <- prepare(c, submission) do
        manifest =
          Submission.manifest(submission.model, length(submission.items), wire.body, wire.meta)

        identity = [c.tenant, b.provider_account, b.id, b.operation, ref]

        {:ok,
         %{
           key: Elzoo.EffectIntent.Model.key(identity),
           identity: identity,
           arguments: manifest,
           deadline: deadline,
           binding_digest: b.digest,
           manifest_digest: Submission.sha256(manifest),
           staged: wire.body,
           submission: canonical
         }}
      else
        {:error, reason} when reason in [:invalid_request, :unsupported_feature, :too_large] ->
          refused(reason)

        _ ->
          refused(:invalid_request)
      end
    else
      _ -> {:error, :declaration}
    end
  rescue
    _ -> {:error, :declaration}
  end

  def admit_submit(_, _), do: {:error, :declaration}

  defp refused(reason), do: {:error, {:refused, reason, %{retry_after: nil, orphans: []}}}

  @doc """
  The neutral checks of admission: declared and valid provider options; each
  item through `Elzoo.AiText.check/2` (the same checks and pure translation as
  a synchronous call); the provider's pure `prepare/2`, which yields the exact
  create body and its non-secret metadata; and that body against
  `max_create_wire_bytes`. Returns `{:ok, %{body, meta}}` or `{:error, reason}`.
  The Adapter does not call it: it sends the staged body the manifest names.
  """
  def prepare(%Config{} = c, submission) do
    caps = c.provider.capabilities()
    text = text_config(c)

    with true <-
           options_valid?(submission.provider_options, caps.options) || {:error, :invalid_request},
         {:ok, items} <- items(text, submission.items),
         {:ok, %{body: body, meta: meta}} when is_binary(body) <-
           c.provider.prepare(%{submission | items: items}, c.provider_config),
         true <- Submission.meta?(meta) || {:error, :invalid_request} do
      if byte_size(body) <= c.max_create_wire_bytes,
        do: {:ok, %{body: body, meta: meta}},
        else: {:error, :too_large}
    else
      {:refused, r} when r in [:invalid_request, :unsupported_feature, :too_large] -> {:error, r}
      {:error, r} when r in [:invalid_request, :unsupported_feature, :too_large] -> {:error, r}
      _ -> {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  defp items(text, items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case Elzoo.AiText.check(text, item.request) do
        {:ok, wire} -> {:cont, {:ok, [Map.put(item, :wire, wire) | acc]}}
        {:error, r} -> {:halt, {:error, r}}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp options_valid?(options, declared) do
    Enum.all?(options, fn {k, v} ->
      case Map.fetch(declared, k) do
        {:ok, validator} -> validator.(v) == :ok
        :error -> false
      end
    end)
  end

  ## cancel

  @doc """
  Admits a cancel declaration: capability `integration/ai-batch`, operation
  `cancel`, command schema `elzoo/ai-batch-cancel` version 1, `idempotency_key`
  the caller's cancel identity (1..120 bytes), payload
  `{"version": 1, "job_ref": {"provider", "provider_job_id", "submitted_at"}}`
  naming a job of this provider (job id 1..128 bytes). The intent identity's
  request reference joins the job id and the cancel identity, so one cancel
  identity names one job. Returns `{:ok, %{key, identity, arguments, deadline}}`,
  `{:error, {:refused, :invalid_request, %{retry_after: nil}}}` or
  `{:error, :declaration}`.
  """
  def admit_cancel(%Config{} = c, declaration) do
    with {:ok, command, ref, deadline} <- command(declaration, "cancel", @cancel_schema),
         true <- byte_size(ref) <= 120,
         payload when is_binary(payload) <- command["payload"],
         {:ok, b} <- Binding.load(c.cancel_binding, :cancel),
         {:ok, _} <- Elzoo.EffectIntent.Binding.recovery_deadline(deadline, b.recovery_grace_ms) do
      case cancel_arguments(c, payload) do
        {:ok, job_ref, canonical} ->
          id = job_ref.provider_job_id

          identity = [
            c.tenant,
            b.provider_account,
            b.id,
            b.operation,
            "#{byte_size(id)}:#{id}:#{ref}"
          ]

          {:ok,
           %{
             key: Elzoo.EffectIntent.Model.key(identity),
             identity: identity,
             arguments: canonical,
             deadline: deadline
           }}

        _ ->
          {:error, {:refused, :invalid_request, %{retry_after: nil}}}
      end
    else
      _ -> {:error, :declaration}
    end
  rescue
    _ -> {:error, :declaration}
  end

  def admit_cancel(_, _), do: {:error, :declaration}

  @doc false
  def cancel_arguments(%Config{} = c, payload)
      when is_binary(payload) and byte_size(payload) <= 4096 do
    with {:ok, %{"version" => 1, "job_ref" => %{} = r} = v} when map_size(v) == 2 <-
           Jason.decode(payload),
         true <- Enum.sort(Map.keys(r)) == ["provider", "provider_job_id", "submitted_at"],
         {:ok, job_ref} <- job_ref(c, r) do
      {:ok, job_ref, Elzoo.AiText.Request.canonical(v)}
    else
      _ -> {:error, :invalid_request}
    end
  end

  def cancel_arguments(_, _), do: {:error, :invalid_request}

  defp job_ref(c, %{"provider" => p, "provider_job_id" => id, "submitted_at" => at}),
    do: job_ref(c, %{provider: p, provider_job_id: id, submitted_at: at})

  defp job_ref(c, %{} = ref) do
    with {:ok, ref} <- Job.validate_ref(ref),
         true <- ref.provider == c.provider.capabilities().provider,
         true <- byte_size(ref.provider_job_id) <= 128 do
      {:ok, ref}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp job_ref(_, _), do: {:error, :invalid_request}

  defp command(declaration, operation, schema) do
    with {:ok, _} <- Elzoo.Effect.validate(declaration),
         "untrusted" <- declaration["classification"],
         @capability <- declaration["capability_id"],
         ^operation <- declaration["operation"],
         command = declaration["command"],
         ^schema <- command["schema_id"],
         1 <- command["schema_version"],
         ref when is_binary(ref) <- command["idempotency_key"],
         true <- Elzoo.AiModel.text?(ref, 256),
         deadline when is_integer(deadline) and deadline >= 0 and deadline <= @max_bigint <-
           command["deadline_unix_ms"] do
      {:ok, command, ref, deadline}
    else
      _ -> {:error, :declaration}
    end
  end

  ## reads

  @doc """
  Reads the job's state: `{:ok, %{state: job_state}}` or `{:error, reason}` with
  `reason` in `read_reasons/0`. One request; the credential comes from the
  injected Need.
  """
  def status(%Config{} = c, job_ref) do
    with {:ok, ref} <- job_ref(c, job_ref),
         {:ok, secret} <- credential(c) do
      case bounded(c, fn -> c.provider.status(ref.provider_job_id, call_opts(c, secret)) end) do
        :overrun ->
          {:error, :timeout}

        :crashed ->
          {:error, :provider_error}

        {:returned, {:ok, state}} ->
          case Job.validate_state(state) do
            {:ok, state} -> {:ok, %{state: state}}
            _ -> {:error, :malformed_response}
          end

        {:returned, {:failure, tag, _meta}} ->
          {:error, read_reason(tag)}

        _ ->
          {:error, :provider_error}
      end
    end
  rescue
    _ -> {:error, :provider_error}
  catch
    _, _ -> {:error, :provider_error}
  end

  def status(_, _), do: {:error, :invalid_request}

  @doc """
  Reads one bounded page of results from `cursor` (the ordinal of the first
  result line; it must equal the join's next cursor) and joins it to the
  submitted items by item id. Returns `{:ok, %{items, next: cursor | :done,
  join}}`, items `{item_id, {:succeeded, completed} | {:errored, class} |
  :cancelled | :expired}` (`class` in `:invalid_request | :provider_error |
  :malformed_response`), or `{:error, reason}` with `reason` in
  `results_reasons/0`; on an error the join is unchanged.
  """
  def results(%Config{} = c, job_ref, cursor, %Join{} = join)
      when is_integer(cursor) and cursor >= 0 do
    with true <- (cursor == join.next and not join.done) || {:error, :invalid_request},
         {:ok, ref} <- job_ref(c, job_ref),
         {:ok, secret} <- credential(c) do
      page_opts = %{
        cursor: cursor,
        page_size: c.page_size,
        max_line_bytes: c.max_line_bytes,
        max_scan_bytes: c.max_scan_bytes
      }

      case bounded(c, fn ->
             c.provider.results(ref.provider_job_id, page_opts, call_opts(c, secret))
           end) do
        :overrun ->
          {:error, :timeout}

        :crashed ->
          {:error, :provider_error}

        {:returned, {:ok, %{lines: lines, done: done}}}
        when is_list(lines) and is_boolean(done) ->
          page(c, join, cursor, lines, done)

        {:returned, {:failure, tag, _}} when tag in [:result_line_limit, :result_scan_limit] ->
          {:error, tag}

        {:returned, {:failure, tag, _}} ->
          {:error, read_reason(tag)}

        _ ->
          {:error, :malformed_response}
      end
    end
  rescue
    _ -> {:error, :provider_error}
  catch
    _, _ -> {:error, :provider_error}
  end

  def results(_, _, _, _), do: {:error, :invalid_request}

  defp page(c, join, cursor, lines, done) do
    with true <- length(lines) <= c.page_size || {:error, :malformed_page},
         true <-
           Enum.all?(lines, &match?({id, _} when is_binary(id), &1)) || {:error, :malformed_page},
         {:ok, joined} <- Join.add(join, cursor, lines, done) do
      caps = c.provider.capabilities()
      item_provider = caps.item_provider

      items =
        Enum.map(lines, fn {id, result} ->
          {:ok, request} = Join.request(joined, id)
          {id, item(caps, item_provider, request, result)}
        end)

      if Enum.all?(items, fn {_, r} -> r != :invalid end),
        do: {:ok, %{items: items, next: if(done, do: :done, else: joined.next), join: joined}},
        else: {:error, :malformed_page}
    end
  end

  defp item(caps, item_provider, request, {:succeeded, exchange}) do
    with {:ok, raw} <- item_provider.decode(exchange, request),
         {:completed, completed} <- Elzoo.AiBatch.Completion.complete(caps, request, raw) do
      {:succeeded, completed}
    else
      _ -> {:errored, :malformed_response}
    end
  rescue
    _ -> {:errored, :malformed_response}
  end

  defp item(_, _, _, {:errored, class}) when class in [:invalid_request, :provider_error],
    do: {:errored, class}

  defp item(_, _, _, :cancelled), do: :cancelled
  defp item(_, _, _, :expired), do: :expired
  defp item(_, _, _, _), do: :invalid

  @doc false
  def read_reason(tag) do
    case Outcome.contract(tag) do
      {:ok, {_, reason}} when reason != :credentials_unavailable -> reason
      _ -> :provider_error
    end
  end

  @doc false
  # One provider callback, bounded by `total_timeout_ms`, without linking to or
  # changing the calling process (the send task for submit and cancel, the
  # host's process for status and results). See the README mechanism list.
  #
  # - By default (`call_supervisor: nil`) the caller starts a guard with
  #   `spawn_monitor/1`; it takes no slot of any supervisor.
  # - With `call_supervisor` the guard is started as a temporary child of the
  #   named `Task.Supervisor` (`shutdown: :infinity`), after an exact check of
  #   the target; on any failure of that start the guard is started with
  #   `spawn_monitor/1`. A guard started under a supervisor waits for the
  #   caller's `{ref, :go}` (sent once `start_child` returned `{:ok, guard}`)
  #   before it starts the callback, so a start whose outcome is unknown never
  #   runs the callback; `ref` is new for each attempt.
  # - The guard traps exits, monitors the caller and runs the callback in a
  #   process linked to the guard only. It acts only on its callback's
  #   `:EXIT`, the caller's `:DOWN`, the caller's stop, and an `:EXIT` from its
  #   own supervisor (the head of its `$ancestors`); other trappable exit
  #   signals are ignored.
  #
  # A result is `{:returned, result}`; `:crashed` and `:overrun` are the two
  # failures. The callback process gets the caller in `$callers`.
  def bounded(%Config{total_timeout_ms: total, call_supervisor: named}, fun) do
    caller = self()
    callers = [caller | Process.get(:"$callers", [])]
    {guard, monitor, ref} = start_guard(named, caller, callers, fun)
    deadline = System.monotonic_time(:millisecond) + total

    receive do
      {^ref, result} ->
        await_down(monitor)
        result

      {:DOWN, ^monitor, :process, _, _} ->
        :crashed
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        send(guard, {ref, :stop})
        await_down(monitor)
        after_stop(ref)
    end
  end

  @doc false
  # After the stop and the guard's `:DOWN`: a result or a crash report that
  # the guard sent before it read the stop is already in the caller's mailbox
  # (it was sent before the guard ended), so it is taken; otherwise the call
  # is an overrun. A function of its own so that a test can load the mailbox
  # first and check each case.
  def after_stop(ref) do
    receive do
      {^ref, result} -> result
    after
      0 -> :overrun
    end
  end

  # Starts the guard under the named Task.Supervisor when the target passes
  # the check and `start_child` returns `{:ok, guard}`; then commits to it
  # with `{ref, :go}`. Otherwise the guard is started with `spawn_monitor/1`,
  # with a new ref, and no error of the first attempt reaches the caller.
  defp start_guard(named, caller, callers, fun) do
    with {:ok, target} <- target(named),
         ref = make_ref(),
         {:ok, guard} when is_pid(guard) and guard != caller <-
           start_child(target, caller, ref, callers, fun) do
      monitor = Process.monitor(guard)
      send(guard, {ref, :go})
      {guard, monitor, ref}
    else
      _ -> plain_guard(caller, callers, fun)
    end
  end

  defp plain_guard(caller, callers, fun) do
    ref = make_ref()
    {guard, monitor} = spawn_monitor(fn -> guard(caller, ref, callers, fun, :plain) end)
    {guard, monitor, ref}
  end

  defp start_child(target, caller, ref, callers, fun) do
    Task.Supervisor.start_child(
      target,
      fn -> guard(caller, ref, callers, fun, :supervised) end,
      restart: :temporary,
      shutdown: :infinity
    )
  catch
    _, _ -> :error
  end

  # The target of `start_child`, or `:plain`. `:owner` is the head of the
  # caller's `$ancestors`; a name is resolved once with `GenServer.whereis/1`.
  # A local pid must be a live `Task.Supervisor` (its `$initial_call`, read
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

  defp await_down(monitor) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    end
  end

  # @go_wait_ms bounds how long a guard started under a supervisor waits for
  # the caller's commitment before it ends without starting the callback.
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
      receive do
        {^ref, :go} ->
          :ok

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

  defp run(caller, caller_monitor, supervisor, ref, callers, fun) do
    guard = self()

    call =
      spawn_link(fn ->
        Process.put(:"$callers", callers)

        result =
          try do
            {:returned, fun.()}
          catch
            _, _ -> :crashed
          end

        send(guard, {ref, :result, result})
      end)

    receive do
      {^ref, :result, result} ->
        receive do
          {:EXIT, ^call, _} -> :ok
        end

        send(caller, {ref, result})

      {:EXIT, ^call, _} ->
        send(caller, {ref, :crashed})

      {^ref, :stop} ->
        stop(call)

      {:DOWN, ^caller_monitor, :process, _, _} ->
        stop(call)

      # Only the guard's own supervisor (nil for a plain guard, so never
      # matched): kill the callback, wait for it, end with that reason.
      {:EXIT, ^supervisor, reason} when is_pid(supervisor) ->
        stop(call)
        exit(reason)
    end
  end

  defp stop(call) do
    Process.exit(call, :kill)

    receive do
      {:EXIT, ^call, _} -> :ok
    end
  end

  @doc false
  def call_opts(%Config{} = c, secret),
    do: %{
      credential: secret,
      receive_timeout_ms: c.receive_timeout_ms,
      provider_config: c.provider_config
    }

  @doc false
  # The injected Need: {:ok, binary} of 1..1024 printable ASCII bytes without
  # whitespace. Anything else, or a raise/throw/exit, is credentials_unavailable.
  # The value is never inspected or interpolated.
  def credential(%Config{credentials: need}) do
    case need.() do
      {:ok, secret} when is_binary(secret) and byte_size(secret) in 1..1024 ->
        if printable?(secret), do: {:ok, secret}, else: {:error, :credentials_unavailable}

      _ ->
        {:error, :credentials_unavailable}
    end
  rescue
    _ -> {:error, :credentials_unavailable}
  catch
    _, _ -> {:error, :credentials_unavailable}
  end

  defp printable?(<<>>), do: true
  defp printable?(<<ch, rest::binary>>) when ch in 0x21..0x7E, do: printable?(rest)
  defp printable?(_), do: false
end
