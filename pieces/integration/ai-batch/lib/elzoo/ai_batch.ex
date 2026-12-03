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

  # The stop wait: how long the caller waits for the guard's `:DOWN` once it
  # has a result or has sent the stop. A real guard's cleanup is a kill and a
  # monitor wait, which takes far less; 5,000 ms (the guard's go wait) leaves
  # room for a loaded host while capping how long a process that is not the
  # guard (a forged identification) or a suspended guard can hold the call.
  @stop_wait_ms 5_000

  @doc false
  def stop_wait_ms, do: @stop_wait_ms

  # Past the stop wait the caller does not return while the callback may run:
  # it kills the verified callback first and waits for its `:DOWN`, then kills
  # the guard, so the guard's supervisor never sees its child end while the
  # provider still runs; both waits together take at most `@kill_wait_ms`.
  # Only a callback on another node, or one inside a long NIF or
  # dirty-scheduler call, can outlive the call then.
  @kill_wait_ms 1_000

  @doc false
  def kill_wait_ms, do: @kill_wait_ms

  @doc false
  # One provider callback, bounded by `total_timeout_ms`, without linking to or
  # changing the calling process (the send task for submit and cancel, the
  # host's process for status and results). See the README mechanism list.
  #
  # - By default (`call_supervisor: nil`) the caller starts a guard with
  #   `spawn_monitor/1`; it takes no slot of any supervisor.
  # - With `call_supervisor` the guard is started as a temporary child of the
  #   named `Task.Supervisor` (`shutdown: :infinity`), after an exact check of
  #   the target. Its first act is `{ref, :ready, self()}`; the caller commits
  #   (monitor, then `{ref, :go}`) only when the pid of the `{:ok, pid}` reply
  #   is the pid that so identified itself. Otherwise no go was sent to anyone
  #   and the guard is started with `spawn_monitor/1`, with a new `ref`.
  # - `ref` is an alias of the caller, new for each attempt; every message of
  #   the guard to the caller goes to it. The alias is removed, and the
  #   messages tagged with it are flushed, whenever an attempt is abandoned or
  #   the call ends, so nothing of the call stays in the caller's mailbox.
  # - The guard traps exits, monitors the caller and runs the callback in a
  #   process linked to the guard and monitored by it; it learns the end of
  #   that process from the monitor's `:DOWN`, which the callback cannot
  #   remove. It acts only on that `:DOWN`, the caller's `:DOWN`, the caller's
  #   stop, and an `:EXIT` from its own supervisor (the head of its
  #   `$ancestors`); other trappable exit signals are ignored.
  # - Every wait of the caller for the guard's `:DOWN` is bounded by
  #   `@stop_wait_ms`; past it the caller kills the guard and the callback
  #   (whose pid the guard reported before the callback ran) and waits at most
  #   `@kill_wait_ms` for both.
  #
  # A result is `{:returned, result}`; `:crashed` and `:overrun` are the two
  # failures. The callback process gets the caller in `$callers`.
  def bounded(%Config{total_timeout_ms: total} = c, fun) do
    caller = self()
    callers = [caller | Process.get(:"$callers", [])]
    {guard, monitor, ref} = start_guard(c, caller, callers, fun)
    deadline = System.monotonic_time(:millisecond) + total

    try do
      await(guard, monitor, ref, deadline, nil)
    after
      abandon(ref)
    end
  end

  # `call` is nil until the guard has reported its callback's process and the
  # caller has verified, monitored and authorized it: `{pid, monitor,
  # killable}` (a local pid linked to the guard is killable; a pid on the
  # guard's remote node is monitored but never killed by the caller).
  defp await(guard, monitor, ref, deadline, call) do
    receive do
      {^ref, :call, pid} when call == nil ->
        case authorize(guard, ref, pid) do
          {:ok, call} ->
            await(guard, monitor, ref, deadline, call)

          :error ->
            # A report that names no process of this guard: a crash of the
            # attempt. The named process is never signalled.
            send(guard, {ref, :stop})
            Process.demonitor(monitor, [:flush])
            :crashed
        end

      {^ref, result} ->
        # The result is returned even when the guard's :DOWN does not come
        # within the stop wait; the callback and the guard are then killed.
        _ = await_down(guard, monitor, call)
        release(call)
        result

      {:DOWN, ^monitor, :process, _, _} ->
        # The guard ended without reporting (a kill from another process):
        # a callback that traps exits or unlinked itself would outlive it, so
        # the verified callback is killed too, within `@kill_wait_ms`.
        kill_call(call, System.monotonic_time(:millisecond) + @kill_wait_ms)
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

  # The guard reports its callback's process before that process runs any
  # provider code; it runs only on the caller's own `{ref, :run}`, sent after
  # the caller monitors it. The pid must be a local process linked to the
  # guard, or, for a guard on another node, a process of that node.
  defp authorize(guard, ref, pid) when is_pid(pid) do
    cond do
      node(pid) == node() and node(guard) == node() ->
        case Process.info(pid, :links) do
          {:links, links} -> if guard in links, do: run_call(ref, pid, true), else: :error
          nil -> :error
        end

      node(pid) != node() and node(pid) == node(guard) ->
        run_call(ref, pid, false)

      true ->
        :error
    end
  end

  defp authorize(_guard, _ref, _pid), do: :error

  defp run_call(ref, pid, killable) do
    call_monitor = Process.monitor(pid)
    send(pid, {ref, :run})
    {:ok, {pid, call_monitor, killable}}
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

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

  # Kills the verified local callback and waits for its `:DOWN` until
  # `deadline`. A callback on another node is not killed by the caller.
  defp kill_call({pid, call_monitor, true}, deadline) do
    Process.exit(pid, :kill)
    await_killed(call_monitor, deadline)
  end

  defp kill_call(_call, _deadline), do: :ok

  defp release(nil), do: :ok
  defp release({_pid, call_monitor, _}), do: Process.demonitor(call_monitor, [:flush])

  defp await_killed(monitor, deadline) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      remaining(deadline) -> Process.demonitor(monitor, [:flush])
    end
  end

  # Ends an attempt: once its alias is removed no message sent to it is
  # delivered, so a flush of the messages already delivered leaves the
  # mailbox clean. Nothing is sent to anyone here.
  defp abandon(ref) do
    :erlang.unalias(ref)
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {^ref, _} -> flush(ref)
      {^ref, _, _} -> flush(ref)
    after
      0 -> :ok
    end
  end

  # Starts the guard under the named Task.Supervisor when the target passes
  # the check, `start_child` returns `{:ok, pid}` of a process other than the
  # caller, and that pid identifies itself as this attempt's guard; then
  # commits to it with `{ref, :go}`. Otherwise the attempt is abandoned and
  # the guard is started with `spawn_monitor/1`, with a new ref; no error of
  # the first attempt reaches the caller.
  defp start_guard(%Config{call_supervisor: named, total_timeout_ms: total}, caller, callers, fun) do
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
  # `total` ms of the reply (a bound of the identification only; the
  # `start_child` request itself is not bounded). A guard that identified
  # itself while the reply named another process is told to stop (a
  # message); the process the reply named gets nothing. This protects
  # against a supervisor that starts the wrong process or replies with the
  # wrong pid by mistake; it does not authenticate the guard against a
  # hostile supervisor, which can read `ref` from the function it is given.
  # After its reply such a target can hold the call for at most this bound,
  # the call bound, `@stop_wait_ms` and `@kill_wait_ms`, and it never causes
  # a second callback; it can also forge a result (the trusted-supervisor
  # Limit).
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

    run(caller_monitor, supervisor, ref, callers, fun)
  end

  # The callback's process is linked to the guard (so it ends with the guard)
  # and monitored by it from its start: the guard waits for its `:DOWN`,
  # which the callback cannot remove, not for its `:EXIT`, which an unlink
  # would remove. It runs the callback only on the caller's `{ref, :run}`,
  # which the caller sends after it has verified and monitored this pid.
  defp run(caller_monitor, supervisor, ref, callers, fun) do
    guard = self()

    {call, call_monitor} =
      Process.spawn(
        fn ->
          Process.put(:"$callers", callers)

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

    # The caller verifies and monitors this pid, then sends `{ref, :run}`
    # itself: no provider code runs before the caller can kill it.
    send(ref, {ref, :call, call})

    receive do
      {^ref, :result, result} ->
        receive do
          {:DOWN, ^call_monitor, :process, _, _} -> :ok
        end

        send(ref, {ref, result})

      {:DOWN, ^call_monitor, :process, _, _} ->
        send(ref, {ref, :crashed})

      # A result that the callback sent before the kill ended it may sit
      # behind the stop: it is still forwarded, ahead of the guard's :DOWN,
      # and taken by after_stop/1.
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
      # matched): kill the callback, wait for it, end with that reason.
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
