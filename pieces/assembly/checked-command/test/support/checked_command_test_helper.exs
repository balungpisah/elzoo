# SPDX-License-Identifier: Apache-2.0
sql_helper =
  Enum.find(
    [
      Path.expand("durable_log_postgres_test_helper.exs", __DIR__),
      Path.expand(
        "../../../../integration/sql/test/support/durable_log_postgres_test_helper.exs",
        __DIR__
      )
    ],
    &File.regular?/1
  ) || raise "CheckedCommand PostgreSQL test support is unavailable"

Code.require_file(sql_helper)

defmodule Elzoo.CheckedCommandTest.Probe do
  @moduledoc false
  # A Store wrapper for the scenarios: it delegates every callback to the
  # wrapped Memory or PostgreSQL Store and records a summary of each call. It
  # can run a hook before an operation (a barrier), answer one operation once
  # with `{:error, :unavailable}` without reaching the Store, and read one
  # outbox row as absent (a row that the Store lost).
  @behaviour Elzoo.DurableLog.Store
  alias Elzoo.DurableLog.{Postgres, PostgresHarness}

  def wrap({_module, config} = inner) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          calls: [],
          observer: nil,
          observations: [],
          hooks: %{},
          faults: MapSet.new(),
          reply_losses: MapSet.new(),
          hidden: MapSet.new()
        }
      end)

    {__MODULE__, %{inner: inner, agent: agent, fold: config.fold, limits: config.limits}}
  end

  def calls({__MODULE__, config}), do: Agent.get(config.agent, &Enum.reverse(&1.calls))
  def reset({__MODULE__, config}), do: Agent.update(config.agent, &%{&1 | calls: []})

  # Separate opt-in observations keep the existing call summaries unchanged.
  def observe({__MODULE__, config}, caller),
    do: Agent.update(config.agent, &%{&1 | observer: caller, observations: []})

  def observations({__MODULE__, config}),
    do: Agent.get(config.agent, &Enum.reverse(&1.observations))

  def hook({__MODULE__, config}, operation, fun),
    do: Agent.update(config.agent, &%{&1 | hooks: Map.put(&1.hooks, operation, fun)})

  def unhook({__MODULE__, config}, operation),
    do: Agent.update(config.agent, &%{&1 | hooks: Map.delete(&1.hooks, operation)})

  def fault({__MODULE__, config}, operation),
    do: Agent.update(config.agent, &%{&1 | faults: MapSet.put(&1.faults, operation)})

  def reply_loss({__MODULE__, config}, operation),
    do: Agent.update(config.agent, &%{&1 | reply_losses: MapSet.put(&1.reply_losses, operation)})

  def hide_ack({__MODULE__, config}, key),
    do: Agent.update(config.agent, &%{&1 | hidden: MapSet.put(&1.hidden, key)})

  def unhide_ack({__MODULE__, config}, key),
    do: Agent.update(config.agent, &%{&1 | hidden: MapSet.delete(&1.hidden, key)})

  # The same Store after a restart: PostgreSQL drops every pooled connection;
  # the Memory process keeps its state.
  def reopen({__MODULE__, %{inner: {Postgres, _} = inner} = config}),
    do: {__MODULE__, %{config | inner: PostgresHarness.hook(inner, :reopen, [])}}

  def reopen(store), do: store

  @impl true
  def capabilities({__MODULE__, %{inner: {module, _} = inner}}), do: module.capabilities(inner)

  for {name, args} <- [
        head: [:stream],
        read: [:stream, :from, :limit],
        read_at: [:stream, :sequence],
        latest_checkpoint: [:stream, :version],
        read_checkpoint: [:stream, :sequence, :version],
        pending: [:stream, :limit],
        read_ack: [:id],
        read_maintenance: [:stream, :operation],
        append: [:stream, :expected, :records, :items],
        put_checkpoint: [:checkpoint],
        retain: [:stream, :expected, :through, :nonce],
        ack: [:id, :nonce],
        repair_torn_tail: [:stream, :expected, :staged, :nonce]
      ] do
    variables = Enum.map(args, &Macro.var(&1, nil))
    @impl true
    def unquote(name)(store, unquote_splicing(variables)),
      do: call(store, unquote(name), [unquote_splicing(variables)])
  end

  defp call({__MODULE__, %{inner: {module, _} = inner} = config}, operation, args) do
    state = Agent.get(config.agent, & &1)
    if hook = Map.get(state.hooks, operation), do: hook.(args)
    state = Agent.get(config.agent, & &1)

    result =
      cond do
        MapSet.member?(state.faults, operation) ->
          Agent.update(config.agent, &%{&1 | faults: MapSet.delete(&1.faults, operation)})
          {:error, :unavailable}

        MapSet.member?(state.reply_losses, operation) ->
          Agent.update(
            config.agent,
            &%{&1 | reply_losses: MapSet.delete(&1.reply_losses, operation)}
          )

          _committed = apply(module, operation, [inner | args])
          {:indeterminate, %{cause: :unavailable}}

        operation == :read_ack and MapSet.member?(state.hidden, hd(args)) ->
          {:ok, :absent}

        true ->
          apply(module, operation, [inner | args])
      end

    caller = self()

    Agent.update(config.agent, fn state ->
      state = %{state | calls: [summary(operation, args, result) | state.calls]}

      if state.observer == caller do
        %{state | observations: [{caller, operation, args, result} | state.observations]}
      else
        state
      end
    end)

    result
  end

  defp summary(:read, [_stream, from, _limit], {:ok, rows, _head}),
    do: {:read, from, length(rows)}

  defp summary(operation, _args, result)
       when operation in [:append, :put_checkpoint, :retain, :ack] and is_tuple(result),
       do: {operation, elem(result, 0)}

  defp summary(operation, _args, _result), do: {operation}
end

defmodule Elzoo.CheckedCommandTest.Support do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ecto.Adapters.SQL
  alias Elzoo.{Approval, Authorization, CheckedCommand, PayloadSchema}
  alias Elzoo.CheckedCommand.{Projection, Values}
  alias Elzoo.CheckedCommandTest.Probe
  alias Elzoo.DurableLog.{Memory, Postgres, PostgresHarness, TestRepo}
  alias Elzoo.DurableLog.Codec, as: LogCodec

  @sql_helper sql_helper
  @hash :binary.copy(<<7>>, 32)
  @port %{
    "id" => "command",
    "direction" => "input",
    "schema_id" => "command/write",
    "schema_version" => 1
  }
  @limits %{max_record_bytes: 1_048_576, max_batch_size: 1, max_checkpoint_bytes: 2_097_152}
  @scenario %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 64, outbox: nil}

  def sql_helper, do: @sql_helper
  def hash, do: @hash
  def port, do: @port
  def limits, do: @limits

  def setup_repo! do
    case TestRepo.start_link(url: PostgresHarness.database_url!(), pool_size: 20, log: false) do
      {:ok, repo} ->
        Process.unlink(repo)
        :ok = PostgresHarness.reachable!(TestRepo)

        on_exit(fn ->
          if Process.alive?(repo), do: Supervisor.stop(repo)
        end)

      {:error, {:already_started, _}} ->
        :ok = PostgresHarness.reachable!(TestRepo)
    end

    :ok
  end

  def setup_postgres! do
    {:ok, controller} = PostgresHarness.start_link([])
    Process.unlink(controller)
    prefix = "cc_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    _ = SQL.query!(TestRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)

    :ok =
      Ecto.Migrator.up(TestRepo, 1, Elzoo.DurableLog.TestMigration, prefix: prefix, log: false)

    store = PostgresHarness.attach(TestRepo, prefix, fold(), @limits, controller)

    on_exit(fn ->
      PostgresHarness.cleanup(controller)

      _ =
        SQL.query!(TestRepo, "DROP SCHEMA #{Postgres.identifier(prefix)} CASCADE", [], log: false)

      Agent.stop(controller)
    end)

    %{store: store, controller: controller, prefix: prefix}
  end

  def fold do
    %{
      initial: %{},
      kinds: %{
        "checked_command" => :state_bearing,
        "checked_command_maintenance" => :state_bearing
      },
      versions: [1, 2],
      destinations: ["notify"],
      reduce: fn model, _sequence, _kind, _payload -> model end
    }
  end

  def policy(verdict \\ :allow) do
    rule =
      case verdict do
        :ask ->
          %{
            id: "review",
            effect_class: "publish",
            verdict: :ask,
            requirement: %{name: "human", version: 1, scope: :once}
          }

        _ ->
          %{id: "allow", effect_class: "publish", verdict: verdict}
      end

    %{id: "policy", version: 1, content_hash: @hash, effect_classes: ["publish"], rules: [rule]}
  end

  def context(opts \\ []) do
    Map.merge(
      %{
        tenant: "tenant-1",
        actor: "actor-1",
        policy: policy(),
        own: [%{target: "resource-1", field: "state", value: {:text, "ready"}}],
        parent: :none,
        facts: {:record, [{"region", {:text, "west"}}]},
        now: 100
      },
      Map.new(opts)
    )
  end

  def request(opts \\ []) do
    Map.merge(
      %{
        operation_id: "operation-1",
        resource: "resource-1",
        expected_revision: 0,
        payload: %{"value" => "ready"},
        issued_at_ms: 100
      },
      Map.new(opts)
    )
  end

  def descriptor(opts \\ []) do
    {:ok, schema} = PayloadSchema.build(@port, %{})
    observer = Keyword.get(opts, :observer, self())

    prepare =
      Keyword.get(opts, :prepare, fn snapshot, request, facts ->
        send(
          observer,
          {:prepared,
           %{
             operation_id: request.operation_id,
             payload: request.payload,
             snapshot: snapshot,
             facts: facts
           }}
        )

        {:ok, [%{target: request.resource, field: "state", value: {:text, "ready"}}],
         {:record, [{"accepted", true}]}}
      end)

    gate =
      Keyword.get(opts, :gate, fn frame, frame_context ->
        send(observer, {:gate, frame, frame_context})
        :allow
      end)

    Map.merge(
      %{
        id: "checked/write",
        version: 1,
        content_hash: @hash,
        effect_class: "publish",
        port: @port,
        schema: schema,
        prepare: prepare,
        gate: %{call: gate},
        approval: %{verifiers: ["command-reviewer"], max_age: 3_600_000},
        outbox: "notify"
      },
      Keyword.get(opts, :descriptor, %{})
    )
  end

  def new_handle(store, opts \\ []) do
    descriptor = descriptor(opts)
    {:ok, handle} = CheckedCommand.new(store, descriptor)
    {handle, descriptor}
  end

  def probe_memory(limits \\ @limits) do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: limits, append_visibility: :atomic)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    Probe.wrap(Memory.store(pid, %{fold: fold()}))
  end

  def probe_postgres(%{prefix: prefix, controller: controller}, limits \\ @limits),
    do: Probe.wrap(PostgresHarness.attach(TestRepo, prefix, fold(), limits, controller))

  def stream(tenant \\ "tenant-1"), do: CheckedCommand.Codec.stream(tenant)

  def store_head(store, tenant \\ "tenant-1") do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream(tenant)])
    Map.take(head, [:revision, :low_water])
  end

  def projection!(store, tenant \\ "tenant-1") do
    assert {:ok, projection} = Projection.load(store, tenant)
    projection
  end

  def put_checkpoint!(store, projection, fold_version \\ 2) do
    checkpoint =
      projection
      |> Projection.checkpoint(Projection.model(projection))
      |> Map.put(:fold_version, fold_version)
      |> Map.delete(:digest)

    checkpoint = Map.put(checkpoint, :digest, LogCodec.hash(LogCodec.checkpoint_bytes(checkpoint)))

    request = %{
      operation: :put_checkpoint,
      stream: checkpoint.stream,
      expected: checkpoint.sequence,
      target: checkpoint.sequence,
      nonce: checkpoint.nonce,
      digest: checkpoint.digest
    }

    assert {:committed, sequence} =
             Elzoo.DurableLog.Store.write(store, :put_checkpoint, [checkpoint], request)

    assert sequence == projection.revision
    checkpoint
  end

  def scenario_writes(resource, %{"remove" => true}), do: [Values.removal_write(resource)]

  def scenario_writes(resource, %{"fill" => letter} = payload) do
    for n <- 1..16 do
      %{
        target: resource,
        field: "f-" <> String.pad_leading(Integer.to_string(n), 2, "0"),
        value: {:text, String.duplicate(letter, Map.get(payload, "width", 4_000))}
      }
    end
  end

  def scenario_writes(resource, %{"value" => value}),
    do: [%{target: resource, field: "state", value: {:text, value}}]

  def scenario_response(%{"pad" => true}),
    do:
      {:record,
       [
         {"a", {:text, String.duplicate("a", 4_000)}},
         {"b", {:text, String.duplicate("b", 4_000)}}
       ]}

  def scenario_response(_payload), do: {:record, [{"accepted", true}]}

  # Writes field "state" (`"value"`), removes the resource (`"remove"`), or
  # writes 16 large fields (`"fill"`); `"pad"` answers with an 8 KB response.
  def scenario_prepare do
    fn _snapshot, request, _facts ->
      case request.payload do
        %{"remove" => true} ->
          {:ok, [{:remove, request.resource}], {:record, [{"removed", true}]}}

        payload ->
          {:ok, scenario_writes(request.resource, payload), scenario_response(payload)}
      end
    end
  end

  def scenario_handle(store, descriptor, prepare \\ nil) do
    {handle, _descriptor} =
      new_handle(store,
        prepare: prepare || scenario_prepare(),
        gate: fn _frame, _context -> :allow end,
        descriptor: Map.merge(@scenario, Map.new(descriptor))
      )

    handle
  end

  def run(handle, operation_id, resource, expected, payload, now, opts \\ []) do
    tenant = Keyword.get(opts, :tenant, "tenant-1")

    command_context =
      context(tenant: tenant, own: scenario_writes(resource, payload), now: now)
      |> Map.merge(Map.new(Keyword.get(opts, :context, [])))

    CheckedCommand.execute(
      handle,
      command_context,
      request(
        operation_id: operation_id,
        resource: resource,
        expected_revision: expected,
        payload: payload,
        issued_at_ms: Keyword.get(opts, :issued, now)
      )
    )
  end

  def ask(handle, operation_id, resource, expected, now, opts \\ []) do
    command_context = Keyword.merge([policy: policy(:ask)], Keyword.get(opts, :context, []))

    run(
      handle,
      operation_id,
      resource,
      expected,
      %{"value" => "ready"},
      now,
      Keyword.put(opts, :context, command_context)
    )
  end

  def approve(handle, operation_id, key, resource, now, opts \\ []) do
    tenant = Keyword.get(opts, :tenant, "tenant-1")
    own = Keyword.get(opts, :own, scenario_writes(resource, %{"value" => "ready"}))

    release_context =
      context(tenant: tenant, policy: policy(:ask), own: own, now: now)
      |> Map.merge(%{approver: %{identity: "human", authority: own}, revoked: []})
      |> Map.merge(Map.new(Keyword.get(opts, :context, [])))

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "evidence-" <> operation_id,
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: now,
      expiry: Keyword.get(opts, :expiry, now + 1_000)
    }

    CheckedCommand.release(handle, release_context, {tenant, "actor-1", operation_id}, %{
      purpose: :command,
      tenant: tenant,
      evidence: evidence
    })
  end

  def result(handle, operation_id, tenant \\ "tenant-1"),
    do:
      CheckedCommand.result(
        handle,
        %{tenant: tenant, actor: "actor-1"},
        {tenant, "actor-1", operation_id}
      )

  def read_resource(handle, resource, tenant \\ "tenant-1"),
    do:
      CheckedCommand.resource(
        handle,
        %{tenant: tenant, actor: "actor-1", resources: [resource]},
        resource
      )

  def ack_all(store, tenant \\ "tenant-1") do
    {:ok, items} = Elzoo.Outbox.pending(store, stream(tenant), 1_000)

    for item <- items,
        do: assert({:committed, _} = Elzoo.Outbox.ack(store, item.idempotency_key, item.nonce))

    items
  end

  def request_entry({run, action_id, name, version, revision}, binding, status) do
    {:ApprRequest,
     {:ApprKey, :binary.bin_to_list(run), :binary.bin_to_list(action_id), :binary.bin_to_list(name),
      version, revision},
     {:ApprBinding, Authorization.encode_action(binding.action),
      Authorization.encode_writes(binding.escrowed), Authorization.encode_identity(binding.policy),
      Authorization.encode_requirement(binding.requirement)}, status}
  end

  def pending_approval_lines(count, issued) do
    writes = scenario_writes("r-line", %{"value" => "ready"})
    response = {:record, [{"accepted", true}]}
    portable_payload = {:record, [{"value", {:text, "ready"}}]}
    facts = {:record, [{"region", {:text, "west"}}]}
    descriptor_id = {"checked/write", 1, @hash}

    base_proposal = %{
      tenant: "tenant-1",
      resource: "r-line",
      action_id: "p-1",
      payload: portable_payload,
      writes: writes,
      proposer: "actor-1",
      effect_class: "publish"
    }

    base_auth = %{proposer: "actor-1", effect_class: "publish", own: writes, parent: :none}
    {:ok, base_decision} = Authorization.decide(policy(:ask), base_proposal, base_auth)
    base_binding = Map.take(base_decision, [:action, :escrowed, :policy, :requirement])

    entries =
      for n <- 1..count do
        operation_id = "p-#{n}"
        identity = {"tenant-1", "actor-1", operation_id}
        owner = Values.approval_owner(identity)
        key = {owner, operation_id, "human", 1, 1}
        action = %{base_decision.action | action_id: operation_id}
        decision = %{base_decision | action: action}
        binding = %{base_binding | action: action}

        {:ok, canonical} =
          CheckedCommand.Codec.canonical_request(
            "tenant-1",
            "actor-1",
            operation_id,
            descriptor_id,
            "r-line",
            0,
            portable_payload,
            facts,
            issued
          )

        receipt = %{
          origin: 2,
          identity: identity,
          descriptor: descriptor_id,
          canonical: canonical,
          canonical_digest: :crypto.hash(:sha256, canonical),
          resource: "r-line",
          expected_revision: 0,
          payload: %{"value" => "ready"},
          portable_payload: portable_payload,
          facts: facts,
          prepared: {writes, response},
          mutation_binding: CheckedCommand.Codec.mutation_binding(canonical, writes, response),
          decision: decision,
          outcome: {:approval_pending, %{key: key, requirement: decision.requirement}},
          issued_at_ms: issued
        }

        {{identity, receipt}, request_entry(key, binding, :ApprOpen)}
      end

    {Map.new(entries, &elem(&1, 0)), Enum.map(entries, &elem(&1, 1))}
  end

  def exercise_pending_approval_room(store) do
    descriptor = %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)
    w = 100_000

    assert {:completed, %{revision: 1}} =
             run(handle, "setup-pending", "resource-1", 0, %{"value" => "ready"}, w)

    {receipts, requests} = pending_approval_lines(65_534, w)
    base = projection!(store)

    near_full = %{
      base
      | receipts: Map.merge(base.receipts, receipts),
        approval: %Approval.State{cure: {:ApprState, requests, [], [], [], []}}
    }

    put_checkpoint!(store, near_full)

    # The 65,535th pending ASK leaves room for release and replay.
    assert {:approval_pending, %{key: key_65535}} = ask(handle, "ask-65535", "r-65535", 0, w)

    # The 65,536th pending ASK cannot fit without blocking release/replay.
    assert {:refused, :capacity} = ask(handle, "ask-65536", "r-65536", 0, w)
    assert store_head(store).revision == 2
    assert {:unknown, :not_observed} = result(handle, "ask-65536")

    # Every admitted pending ASK (including the 65,535th) can still release and replay.
    assert {:completed, %{revision: 1}} = approve(handle, "ask-65535", key_65535, "r-65535", w)

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert {:completed, %{revision: 1}} = result(handle, "ask-65535")

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "ready"}}}} =
             read_resource(handle, "r-65535")
  end
end
