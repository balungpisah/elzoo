# SPDX-License-Identifier: Apache-2.0
sql_helper =
  Enum.find(
    [
      Path.expand("../support/durable_log_postgres_test_helper.exs", __DIR__),
      Path.expand(
        "../../../../integration/sql/test/support/durable_log_postgres_test_helper.exs",
        __DIR__
      )
    ],
    &File.regular?/1
  ) || raise "CheckedCommand PostgreSQL test support is unavailable"

Code.require_file(sql_helper)

defmodule Elzoo.CheckedCommandTest do
  use ExUnit.Case, async: false
  @sql_helper sql_helper

  alias Ecto.Adapters.SQL
  alias Elzoo.{Authorization, CheckedCommand, PayloadSchema}
  alias Elzoo.DurableLog.{Memory, Postgres, PostgresHarness, TestRepo}
  alias Elzoo.DurableLog.Codec, as: LogCodec
  alias Elzoo.CheckedCommand.{Projection, Values}
  alias Elzoo.Approval

  defmodule Probe do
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

  @hash :binary.copy(<<7>>, 32)
  @port %{
    "id" => "command",
    "direction" => "input",
    "schema_id" => "command/write",
    "schema_version" => 1
  }
  @limits %{max_record_bytes: 1_048_576, max_batch_size: 1, max_checkpoint_bytes: 2_097_152}
  defp fold do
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

  defp policy(verdict \\ :allow) do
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

  defp ask_policy(name, scope \\ :once) do
    %{
      policy(:ask)
      | rules: [
          %{
            id: "review",
            effect_class: "publish",
            verdict: :ask,
            requirement: %{name: name, version: 1, scope: scope}
          }
        ]
    }
  end

  defp nested_value(0, value), do: value
  defp nested_value(depth, value), do: nested_value(depth - 1, {:list, [value]})

  defp context(opts \\ []) do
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

  defp request(opts \\ []) do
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

  # Schema version 1 record bytes encoded with canonical EZC1 framing.
  defp encode_v1(record) do
    {:ok,
     CheckedCommand.Codec.encode_term(
       {:checked_command_record, 1, record.identity, record.descriptor, record.canonical,
        record.canonical_digest, record.resource, record.expected_revision, record.payload,
        record.portable_payload, record.facts, record.prepared, record.mutation_binding,
        record.decision, record.outcome, record.delta, record.approval_events}
     )}
  end

  defp encode(%{version: 1} = record), do: encode_v1(record)
  defp encode(record), do: CheckedCommand.Codec.encode_record(record)

  defp descriptor(opts \\ []) do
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

  defp new_handle(store, opts \\ []) do
    descriptor = descriptor(opts)
    {:ok, handle} = CheckedCommand.new(store, descriptor)
    {handle, descriptor}
  end

  defp memory_store do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: @limits, append_visibility: :atomic)
    Process.unlink(pid)
    {Memory.store(pid, %{fold: fold()}), pid}
  end

  defp checkpoint_fixture(store, stream) do
    {:ok, row, _head} = Elzoo.DurableLog.Store.read(store, :read_at, [stream, 1])

    checkpoint = %{
      stream: stream,
      sequence: 1,
      fold_version: 1,
      model: <<1>>,
      cursor: {1, false, []},
      seen: %{1 => row.digest},
      nonce: :crypto.strong_rand_bytes(16)
    }

    Map.put(checkpoint, :digest, LogCodec.hash(LogCodec.checkpoint_bytes(checkpoint)))
  end

  defp insert_message(messages, %{id: id, body: body} = message)
       when is_list(messages) and is_map(message) and not is_struct(message) and
              map_size(message) == 2 do
    cond do
      length(messages) >= 64 ->
        {:error, :capacity}

      not is_binary(id) or not String.valid?(id) or byte_size(id) not in 1..128 ->
        {:error, :invalid}

      :binary.match(id, <<0>>) != :nomatch ->
        {:error, :invalid}

      Enum.any?(messages, &(&1.id == id)) ->
        {:error, :duplicate}

      not is_binary(body) ->
        {:error, :invalid}

      true ->
        {:ok, messages ++ [message]}
    end
  end

  defp insert_message(_, _), do: {:error, :invalid}

  defp prepare_immutable_message(snapshot, request, _facts) do
    message = %{id: request.payload["id"], body: request.payload["body"]}

    with {:ok, messages} <- decode_messages(Map.get(snapshot.fields, "messages", {:list, []})),
         {:ok, messages} <- insert_message(messages, message) do
      writes = [
        %{
          target: request.resource,
          field: "messages",
          value: {:list, Enum.map(messages, &portable_message/1)}
        }
      ]

      {:ok, writes, {:record, [{"message_id", {:text, request.payload["id"]}}]}}
    else
      {:error, :duplicate} -> {:refused, "duplicate_message_id"}
      _ -> {:refused, "invalid_message"}
    end
  end

  defp decode_messages({:list, values}) do
    Enum.reduce_while(values, {:ok, []}, fn
      {:record, pairs}, {:ok, messages} ->
        fields = Map.new(pairs, fn {key, value} -> {key, portable_text(value)} end)

        if map_size(fields) == 2 and is_binary(fields["id"]) and is_binary(fields["body"]) do
          {:cont, {:ok, messages ++ [%{id: fields["id"], body: fields["body"]}]}}
        else
          {:halt, {:error, :invalid}}
        end

      _, _ ->
        {:halt, {:error, :invalid}}
    end)
  end

  defp decode_messages(_), do: {:error, :invalid}

  defp portable_message(%{id: id, body: body}),
    do: {:record, [{"body", {:text, body}}, {"id", {:text, id}}]}

  defp portable_text({:text, value}), do: value
  defp portable_text(_), do: nil

  defp exercise_immutable_message(store) do
    first_message = %{id: "message-1", body: "first"}

    command_context =
      context(
        own: [
          %{
            target: "resource-1",
            field: "messages",
            value: {:list, [portable_message(first_message)]}
          }
        ]
      )

    {handle, _} = new_handle(store, prepare: &prepare_immutable_message/3)
    scope = %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]}

    first =
      request(operation_id: "message-first", payload: %{"id" => "message-1", "body" => "first"})

    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, command_context, first)

    duplicate =
      request(
        operation_id: "message-duplicate",
        expected_revision: 1,
        payload: %{"id" => "message-1", "body" => "changed"}
      )

    refusal = {:conflict, {:domain, "duplicate_message_id"}}
    assert refusal == CheckedCommand.execute(handle, command_context, duplicate)
    assert {:ok, before} = CheckedCommand.resource(handle, scope, "resource-1")
    assert before.revision == 1
    assert before.fields["messages"] == {:list, [portable_message(first_message)]}

    assert {:ok, before_items} =
             Elzoo.Outbox.pending(store, CheckedCommand.Codec.stream("tenant-1"), 64)

    assert length(before_items) == 1

    reopened = new_handle(store, prepare: &prepare_immutable_message/3) |> elem(0)
    assert refusal == CheckedCommand.execute(reopened, command_context, duplicate)

    assert refusal ==
             CheckedCommand.result(
               reopened,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "message-duplicate"}
             )

    assert {:ok, ^before} = CheckedCommand.resource(reopened, scope, "resource-1")

    assert {:ok, ^before_items} =
             Elzoo.Outbox.pending(store, CheckedCommand.Codec.stream("tenant-1"), 64)
  end

  defp gate_denial_row(tenant, actor, operation_id, sequence, nonce) do
    resource = "resource-1"
    payload = %{"value" => "ready"}
    portable_payload = {:record, [{"value", {:text, "ready"}}]}
    facts = {:record, [{"region", {:text, "west"}}]}
    descriptor = {"checked/write", 1, @hash}

    {:ok, canonical} =
      CheckedCommand.Codec.canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        0,
        portable_payload,
        facts
      )

    record = %{
      identity: {tenant, actor, operation_id},
      descriptor: descriptor,
      canonical: canonical,
      canonical_digest: :crypto.hash(:sha256, canonical),
      resource: resource,
      expected_revision: 0,
      payload: payload,
      portable_payload: portable_payload,
      facts: facts,
      prepared: :none,
      mutation_binding: nil,
      decision: :none,
      outcome: {:denied, {:gate, "maintenance"}},
      delta: :none,
      approval_events: []
    }

    {:ok, encoded} = encode_v1(record)

    row = %Elzoo.DurableLog.Record{
      stream: CheckedCommand.Codec.stream(tenant),
      sequence: sequence,
      kind: "checked_command",
      schema_version: 1,
      payload: encoded,
      nonce: nonce
    }

    %{row | digest: Elzoo.DurableLog.digest(row)}
  end

  defp authorization_denial_row(tenant, actor, operation_id, sequence, nonce, reason) do
    resource = "resource-1"
    payload = %{"value" => "ready"}
    portable_payload = {:record, [{"value", {:text, "ready"}}]}
    facts = {:record, [{"region", {:text, "west"}}]}
    descriptor = {"checked/write", 1, @hash}
    writes = [%{target: resource, field: "state", value: {:text, "ready"}}]
    response = {:record, [{"accepted", true}]}

    {:ok, canonical} =
      CheckedCommand.Codec.canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        0,
        portable_payload,
        facts
      )

    authority = %{
      proposer: actor,
      effect_class: "publish",
      own: writes,
      parent: :none
    }

    proposal = %{
      tenant: tenant,
      resource: resource,
      action_id: operation_id,
      payload: portable_payload,
      writes: writes,
      proposer: actor,
      effect_class: "publish"
    }

    {:ok, decision} = Elzoo.Authorization.decide(policy(:deny), proposal, authority)

    record = %{
      identity: {tenant, actor, operation_id},
      descriptor: descriptor,
      canonical: canonical,
      canonical_digest: :crypto.hash(:sha256, canonical),
      resource: resource,
      expected_revision: 0,
      payload: payload,
      portable_payload: portable_payload,
      facts: facts,
      prepared: {writes, response},
      mutation_binding: CheckedCommand.Codec.mutation_binding(canonical, writes, response),
      decision: decision,
      outcome: {:denied, {:authorization, reason}},
      delta: :none,
      approval_events: []
    }

    {:ok, encoded} = encode_v1(record)

    row = %Elzoo.DurableLog.Record{
      stream: CheckedCommand.Codec.stream(tenant),
      sequence: sequence,
      kind: "checked_command",
      schema_version: 1,
      payload: encoded,
      nonce: nonce
    }

    %{row | digest: Elzoo.DurableLog.digest(row)}
  end

  defp exercise_identity_races(store) do
    parent = self()

    prepare = fn _snapshot, request, _facts ->
      send(parent, {:prepared_barrier, request.operation_id, self(), request.payload})

      receive do
        :continue ->
          {:ok, [%{target: request.resource, field: "state", value: {:text, "ready"}}],
           {:record, [{"accepted", true}]}}
      after
        5_000 -> {:refused, "barrier_timeout"}
      end
    end

    {handle, _} = new_handle(store, prepare: prepare)
    scope = %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]}

    equal_request = request(operation_id: "race-equal")
    equal_results = barrier_pair(handle, context(), equal_request, equal_request)
    assert Enum.all?(equal_results, &match?({:completed, %{revision: 1}}, &1))

    first =
      request(operation_id: "race-different", expected_revision: 1, payload: %{"value" => "left"})

    second =
      request(operation_id: "race-different", expected_revision: 1, payload: %{"value" => "right"})

    different_results = barrier_pair(handle, context(), first, second)

    assert Enum.count(different_results, &match?({:completed, %{revision: 2}}, &1)) == 1
    assert Enum.count(different_results, &(&1 == {:conflict, :identity})) == 1

    assert {:ok, %{revision: 2, fields: %{"state" => {:text, "ready"}}}} =
             CheckedCommand.resource(handle, scope, "resource-1")

    assert {:ok, items} = Elzoo.Outbox.pending(store, CheckedCommand.Codec.stream("tenant-1"), 64)
    assert length(items) == 2
  end

  defp barrier_pair(handle, context, first, second) do
    tasks = [
      Task.async(fn -> CheckedCommand.execute(handle, context, first) end),
      Task.async(fn -> CheckedCommand.execute(handle, context, second) end)
    ]

    arrivals =
      Enum.map(1..2, fn _ ->
        assert_receive {:prepared_barrier, operation_id, pid, _payload}, 5_000
        {operation_id, pid}
      end)

    assert Enum.all?(arrivals, fn {operation_id, _pid} -> operation_id == first.operation_id end)
    Enum.each(arrivals, fn {_operation_id, pid} -> send(pid, :continue) end)
    Enum.map(tasks, &Task.await(&1, 15_000))
  end

  defp exercise_distinct_revision_race(store) do
    parent = self()

    prepare = fn snapshot, request, _facts ->
      send(parent, {:distinct_prepared, request.operation_id, snapshot.revision, self()})

      receive do
        :continue ->
          value = request.payload["value"]

          {:ok, [%{target: request.resource, field: "state", value: {:text, value}}],
           {:record, [{"accepted", true}]}}
      after
        5_000 -> {:refused, "barrier_timeout"}
      end
    end

    {handle, _} = new_handle(store, prepare: prepare)
    first = request(operation_id: "revision-race-a", payload: %{"value" => "left"})
    second = request(operation_id: "revision-race-b", payload: %{"value" => "right"})
    first_context = context(own: [%{target: "resource-1", field: "state", value: {:text, "left"}}])

    second_context =
      context(own: [%{target: "resource-1", field: "state", value: {:text, "right"}}])

    tasks =
      [{first, first_context}, {second, second_context}]
      |> Enum.map(fn {command, command_context} ->
        Task.async(fn -> CheckedCommand.execute(handle, command_context, command) end)
      end)

    arrivals =
      Enum.map(1..2, fn _ ->
        assert_receive {:distinct_prepared, operation_id, revision, pid}, 5_000
        {operation_id, revision, pid}
      end)

    assert MapSet.new(Enum.map(arrivals, &elem(&1, 0))) ==
             MapSet.new([first.operation_id, second.operation_id])

    assert Enum.all?(arrivals, fn {_operation_id, revision, _pid} -> revision == 0 end)

    Enum.each(arrivals, fn {_operation_id, _revision, pid} -> send(pid, :continue) end)
    pairs = Enum.zip([first, second], Enum.map(tasks, &Task.await(&1, 15_000)))

    assert Enum.count(pairs, fn {_command, result} ->
             match?({:completed, %{revision: 1}}, result)
           end) == 1

    assert Enum.count(pairs, fn {_command, result} -> result == {:conflict, :stale_revision} end) ==
             1

    Enum.each(pairs, fn {command, outcome} ->
      identity = {"tenant-1", "actor-1", command.operation_id}

      assert outcome ==
               CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)
    end)

    {winning_request, _} =
      Enum.find(pairs, fn {_command, result} -> match?({:completed, _}, result) end)

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, value}}}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    assert value == winning_request.payload["value"]
    assert {:ok, items} = Elzoo.Outbox.pending(store, CheckedCommand.Codec.stream("tenant-1"), 64)
    assert length(items) == 1
  end

  defp exercise_approval_key_boundaries(store) do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(
               handle,
               context(),
               request(operation_id: "prior-command")
             )

    name128 = String.duplicate("n", 128)
    ask_context = context(policy: ask_policy(name128))
    ask_request = request(operation_id: "ask-name-128", expected_revision: 1)

    assert {:approval_pending, %{key: key}} =
             CheckedCommand.execute(handle, ask_context, ask_request)

    assert elem(key, 2) == name128
    assert elem(key, 3) == 1
    assert elem(key, 4) == 1

    assert {:approval_pending, %{key: ^key}} =
             CheckedCommand.execute(handle, ask_context, ask_request)

    assert {:approval_pending, %{key: ^key}} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", ask_request.operation_id}
             )

    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, before_head} = Elzoo.DurableLog.Store.read(store, :head, [stream])
    name129 = String.duplicate("n", 129)
    invalid_context = context(policy: ask_policy(name129))
    invalid_request = request(operation_id: "ask-name-129", expected_revision: 1)

    assert {:ok, _} = Authorization.validate_policy(invalid_context.policy)

    assert {:unavailable, :context} =
             CheckedCommand.execute(handle, invalid_context, invalid_request)

    assert {:ok, ^before_head} = Elzoo.DurableLog.Store.read(store, :head, [stream])

    assert {:unknown, :not_observed} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", invalid_request.operation_id}
             )

    for scope <- [:run, :root] do
      unsupported_context = context(policy: ask_policy(name129, scope))
      unsupported_request = request(operation_id: "ask-name-#{scope}", expected_revision: 1)

      assert {:refused, :unsupported_approval_scope} =
               CheckedCommand.execute(handle, unsupported_context, unsupported_request)

      assert {:unknown, :not_observed} =
               CheckedCommand.result(
                 handle,
                 %{tenant: "tenant-1", actor: "actor-1"},
                 {"tenant-1", "actor-1", unsupported_request.operation_id}
               )
    end

    assert {:ok, ^before_head} = Elzoo.DurableLog.Store.read(store, :head, [stream])

    assert {:completed, %{revision: 1}} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "prior-command"}
             )

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "ready"}}}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  setup_all do
    {:ok, repo} =
      TestRepo.start_link(url: PostgresHarness.database_url!(), pool_size: 20, log: false)

    Process.unlink(repo)
    :ok = PostgresHarness.reachable!(TestRepo)

    on_exit(fn ->
      if Process.alive?(repo), do: Supervisor.stop(repo)
    end)

    :ok
  end

  setup do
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

  test "Memory commits mutation and receipt; retained replay skips gate and prepare" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _descriptor} = new_handle(store)

    assert {:completed, %{revision: 1, response: {:record, [{"accepted", true}]}}} =
             CheckedCommand.execute(handle, context(), request())

    assert_receive {:gate, {:PatternStep, frame}, frame_context}

    assert frame == %{
             "type" => "request",
             "version" => 1,
             "actions" => [
               %{
                 "id" => "operation-1",
                 "kind" => "local_work",
                 "schema_id" => "command/write",
                 "schema_version" => 1,
                 "payload" => %{"value" => "ready"}
               }
             ]
           }

    assert frame_context == %{
             proposer: "actor-1",
             effect_class: "publish",
             tenant: "tenant-1"
           }

    assert_receive {:prepared,
                    %{
                      operation_id: "operation-1",
                      payload: %{"value" => "ready"},
                      snapshot: snapshot,
                      facts: prepared_facts
                    }}

    assert snapshot == %{
             tenant: "tenant-1",
             resource: "resource-1",
             revision: 0,
             fields: %{}
           }

    assert prepared_facts == %{
             tenant: "tenant-1",
             actor: "actor-1",
             data: {:record, [{"region", {:text, "west"}}]}
           }

    stream =
      "cc1:" <>
        Base.url_encode64(
          <<"cc", 1, byte_size("tenant-1")::unsigned-big-16, "tenant-1">>,
          padding: false
        )

    assert stream == Elzoo.CheckedCommand.Codec.stream("tenant-1")
    assert {:ok, [item]} = Elzoo.Outbox.pending(store, stream, 64)
    assert item.destination == "notify"
    assert {:committed, _revision} = Elzoo.Outbox.ack(store, item.idempotency_key, item.nonce)
    assert {:ok, []} = Elzoo.Outbox.pending(store, stream, 64)
    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(handle, context(policy: policy(:deny)), request())

    refute_receive {:gate, _, _}
    refute_receive {:prepared, _}

    scope = %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]}

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "ready"}}}} =
             CheckedCommand.resource(handle, scope, "resource-1")

    assert {:completed, %{revision: 1}} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "operation-1"}
             )

    assert :not_found =
             CheckedCommand.result(
               handle,
               %{tenant: "other", actor: "actor-1"},
               {"tenant-1", "actor-1", "operation-1"}
             )

    assert :not_found =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "other"},
               {"tenant-1", "actor-1", "operation-1"}
             )

    assert {:unknown, :not_observed} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "not-yet-observed"}
             )
  end

  test "unused valid checkpoint cannot replace full replay or authorize pruned history" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})

    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
    stream = Elzoo.CheckedCommand.Codec.stream("tenant-1")
    checkpoint = checkpoint_fixture(store, stream)
    assert {:committed, 1} = Memory.put_checkpoint(store, checkpoint)

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "ready"}}}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    assert {:committed, 1} = Memory.retain(store, stream, 0, 1, :crypto.strong_rand_bytes(16))

    assert {:unknown, :unresolved} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  test "resource and result scopes are checked before storage; matching absence is unknown" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)

    assert {:ok, [%{id: "message-1", body: "first"}]} =
             insert_message([], %{id: "message-1", body: "first"})

    messages = [%{id: "message-1", body: "first"}]
    assert {:error, :duplicate} = insert_message(messages, %{id: "message-1", body: "second"})
    assert messages == [%{id: "message-1", body: "first"}]

    Memory.fault(store, :head, :unavailable)

    assert {:refused, :invalid_request} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", extra: true},
               {"tenant-1", "actor-1", "missing"}
             )

    assert {:unknown, :storage} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "missing"}
             )
  end

  test "a stream of 1,024 version 1 receipts admits more identities: no operation cap" do
    limits = Map.put(@limits, :max_batch_size, 1_024)
    {:ok, pid} = Memory.start_link(fold: fold(), limits: limits, append_visibility: :atomic)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    store = Memory.store(pid, %{fold: fold()})
    nonce = :crypto.strong_rand_bytes(16)

    rows =
      Enum.map(1..1_024, fn n ->
        gate_denial_row("tenant-1", "actor-1", "operation-#{n}", n, nonce)
      end)

    assert {:committed, 1_024} =
             Memory.append(store, CheckedCommand.Codec.stream("tenant-1"), 0, rows, [])

    {handle, _} = new_handle(store)
    scope = %{tenant: "tenant-1", actor: "actor-1"}

    assert {:denied, {:gate, "maintenance"}} =
             CheckedCommand.result(handle, scope, {"tenant-1", "actor-1", "operation-1"})

    assert {:denied, {:gate, "maintenance"}} =
             CheckedCommand.execute(handle, context(), request())

    refute_receive {:gate, _, _}
    refute_receive {:prepared, _}

    for n <- 1..2 do
      assert {:completed, %{revision: ^n}} =
               CheckedCommand.execute(
                 handle,
                 context(),
                 request(operation_id: "operation-extra-#{n}", expected_revision: n - 1)
               )
    end

    assert {:denied, {:gate, "maintenance"}} =
             CheckedCommand.result(handle, scope, {"tenant-1", "actor-1", "operation-1024"})
  end

  test "expected-revision maximum is valid while above-bound values are rejected" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)
    maximum = 9_223_372_036_854_775_806

    assert {:conflict, :stale_revision} =
             CheckedCommand.execute(
               handle,
               context(),
               request(operation_id: "revision-maximum", expected_revision: maximum)
             )

    assert {:conflict, :stale_revision} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "revision-maximum"}
             )

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(
               handle,
               context(),
               request(operation_id: "revision-over-bound", expected_revision: maximum + 1)
             )

    assert {:unknown, :not_observed} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "revision-over-bound"}
             )
  end

  test "Memory barriers preserve equal identity and different-request races" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    exercise_identity_races(store)
  end

  test "Memory distinct commands racing at one resource revision retain winner and stale receipt" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    exercise_distinct_revision_race(store)
  end

  test "Memory command preparation retains immutable message duplicate refusal" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    exercise_immutable_message(store)
  end

  test "Memory rejects incompatible once approval keys before append" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    exercise_approval_key_boundaries(store)
  end

  test "unknown record versions fail closed" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)
    stream = CheckedCommand.Codec.stream("tenant-1")

    row = %Elzoo.DurableLog.Record{
      stream: stream,
      sequence: 1,
      kind: "checked_command",
      schema_version: 1,
      payload: CheckedCommand.Codec.encode_term({:checked_command_record, 2, :unknown}),
      nonce: :crypto.strong_rand_bytes(16)
    }

    row = %{row | digest: Elzoo.DurableLog.digest(row)}
    assert {:committed, 1} = Memory.append(store, stream, 0, [row], [])

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "operation-1"}
             )
  end

  test "gate denial is retained without preparation and identity conflicts skip callbacks" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    gate = fn frame, frame_context ->
      send(self(), {:gate_called, frame, frame_context})
      {:deny, "maintenance"}
    end

    {handle, _} = new_handle(store, gate: gate)
    ctx = context()
    req = request()

    assert {:denied, {:gate, "maintenance"}} = CheckedCommand.execute(handle, ctx, req)
    assert_receive {:gate_called, {:PatternStep, _}, _}
    refute_receive {:prepared, _}
    assert {:denied, {:gate, "maintenance"}} = CheckedCommand.execute(handle, ctx, req)
    refute_receive {:gate_called, _, _}

    assert {:conflict, :identity} =
             CheckedCommand.execute(handle, ctx, request(payload: %{"value" => "other"}))

    assert {:conflict, :identity} =
             CheckedCommand.execute(
               handle,
               context(facts: {:record, [{"region", {:text, "east"}}]}),
               req
             )

    assert {:conflict, :identity} =
             CheckedCommand.execute(handle, ctx, request(resource: "resource-2"))

    assert {:conflict, :identity} =
             CheckedCommand.execute(
               new_handle_variant(store, %{content_hash: :binary.copy(<<8>>, 32)}),
               ctx,
               req
             )

    refute_receive {:gate_called, _, _}
    refute_receive {:prepared, _}
  end

  test "Authorization denial and domain refusal are retained without mutation or outbox" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)

    assert {:denied, {:authorization, _reason}} =
             CheckedCommand.execute(
               handle,
               context(policy: policy(:deny)),
               request(operation_id: "authorization-denial")
             )

    domain_prepare = fn _snapshot, _request, _facts -> {:refused, "invalid_message"} end
    {domain_handle, _} = new_handle(store, prepare: domain_prepare)

    assert {:conflict, {:domain, "invalid_message"}} =
             CheckedCommand.execute(
               domain_handle,
               context(),
               request(operation_id: "domain-refusal")
             )

    assert {:ok, %{revision: 0, fields: %{}}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    assert {:ok, []} = Elzoo.Outbox.pending(store, CheckedCommand.Codec.stream("tenant-1"), 64)
  end

  test "corrupt authorization denial reasons never escape retained results" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    nonce = :crypto.strong_rand_bytes(16)

    row =
      authorization_denial_row(
        "tenant-1",
        "actor-1",
        "corrupt-reason",
        1,
        nonce,
        {:arbitrary, "record-input"}
      )

    assert {:committed, 1} =
             Memory.append(store, CheckedCommand.Codec.stream("tenant-1"), 0, [row], [])

    {handle, _} = new_handle(store)

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "corrupt-reason"}
             )
  end

  test "canonical request digest is retained and checked during replay" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    row =
      gate_denial_row(
        "tenant-1",
        "actor-1",
        "bad-canonical-digest",
        1,
        :crypto.strong_rand_bytes(16)
      )

    {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
    {:ok, payload} = encode(%{record | canonical_digest: <<0::256>>})
    row = %{row | payload: payload}
    row = %{row | digest: Elzoo.DurableLog.digest(row)}

    assert {:committed, 1} =
             Memory.append(store, CheckedCommand.Codec.stream("tenant-1"), 0, [row], [])

    {handle, _} = new_handle(store)

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "bad-canonical-digest"}
             )
  end

  test "initial ASK cannot be replayed as a completed mutation without release evidence" do
    {source, source_pid} = memory_store()
    on_exit(fn -> if Process.alive?(source_pid), do: GenServer.stop(source_pid) end)
    {source_handle, _} = new_handle(source)

    assert {:approval_pending, _} =
             CheckedCommand.execute(source_handle, context(policy: policy(:ask)), request())

    stream = CheckedCommand.Codec.stream("tenant-1")
    assert {:ok, [row], _head} = Elzoo.DurableLog.Store.read(source, :read, [stream, 1, 1])
    {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
    {writes, response} = record.prepared

    forged = %{
      record
      | outcome: {:completed, %{revision: 1, response: response}},
        delta: {record.resource, 0, 1, writes},
        approval_events: []
    }

    {:ok, payload} = encode(forged)
    forged_row = %{row | payload: payload}
    forged_row = %{forged_row | digest: Elzoo.DurableLog.digest(forged_row)}

    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    assert {:committed, 1} = Memory.append(store, stream, 0, [forged_row], [])
    {handle, _} = new_handle(store)
    scope = %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]}

    assert {:unknown, :unresolved} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, {
               "tenant-1",
               "actor-1",
               "operation-1"
             })

    assert {:unknown, :unresolved} = CheckedCommand.resource(handle, scope, "resource-1")
  end

  test "DENY replay rejects permitted, escrowed, and requirement fields" do
    for {key, value} <- [
          {:permitted, [%{target: "resource-1", field: "state", value: {:text, "ready"}}]},
          {:escrowed, [%{target: "resource-1", field: "state", value: {:text, "ready"}}]},
          {:requirement, %{name: "human", version: 1, scope: :once}}
        ] do
      {store, pid} = memory_store()

      row =
        authorization_denial_row(
          "tenant-1",
          "actor-1",
          "bad-deny-#{key}",
          1,
          :crypto.strong_rand_bytes(16),
          :authority_exceeded
        )

      {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
      decision = Map.put(record.decision, key, value)
      outcome = {:denied, {:authorization, record.decision.reason}}

      {:ok, payload} =
        encode(%{record | decision: decision, outcome: outcome})

      row = %{row | payload: payload}
      row = %{row | digest: Elzoo.DurableLog.digest(row)}
      assert {:committed, 1} = Memory.append(store, row.stream, 0, [row], [])
      {handle, _} = new_handle(store)

      assert {:unknown, :unresolved} =
               CheckedCommand.result(
                 handle,
                 %{tenant: "tenant-1", actor: "actor-1"},
                 {"tenant-1", "actor-1", "bad-deny-#{key}"}
               )

      GenServer.stop(pid)
    end
  end

  test "facts, prepared writes and responses require Authorization portable values" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)

    assert {:unavailable, :context} =
             CheckedCommand.execute(handle, context(facts: %{"region" => "west"}), request())

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(handle, context(), request(payload: {:text, "not-json"}))

    raw_write = fn _snapshot, command, _facts ->
      {:ok, [%{target: command.resource, field: "state", value: "ready"}],
       {:record, [{"accepted", true}]}}
    end

    {raw_write_handle, _} = new_handle(store, prepare: raw_write)

    assert {:refused, :domain_failure} =
             CheckedCommand.execute(
               raw_write_handle,
               context(),
               request(operation_id: "raw-write")
             )

    raw_response = fn _snapshot, command, _facts ->
      {:ok, [%{target: command.resource, field: "state", value: {:text, "ready"}}],
       %{"accepted" => true}}
    end

    {raw_response_handle, _} = new_handle(store, prepare: raw_response)

    assert {:refused, :domain_failure} =
             CheckedCommand.execute(
               raw_response_handle,
               context(),
               request(operation_id: "raw-response")
             )

    assert {:ok, %{revision: 0, fields: %{}}} =
             CheckedCommand.resource(
               raw_response_handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  test "prepared writes are normalized, coalesced and conflict-checked by Authorization" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    writes = [
      %{target: "resource-1", field: "z", value: {:text, "last"}},
      %{target: "resource-1", field: "a", value: 7},
      %{target: "resource-1", field: "a", value: 7}
    ]

    prepare = fn _snapshot, _command, _facts ->
      {:ok, writes, {:record, [{"accepted", true}]}}
    end

    {handle, _} = new_handle(store, prepare: prepare, gate: fn _frame, _context -> :allow end)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(handle, context(own: writes), request())

    assert {:ok, %{revision: 1, fields: %{"a" => 7, "z" => {:text, "last"}}}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    conflict_prepare = fn _snapshot, _command, _facts ->
      {:ok,
       [
         %{target: "resource-1", field: "a", value: 7},
         %{target: "resource-1", field: "a", value: 8}
       ], {:record, [{"accepted", true}]}}
    end

    {conflict_handle, _} = new_handle(store, prepare: conflict_prepare)

    assert {:refused, :domain_failure} =
             CheckedCommand.execute(
               conflict_handle,
               context(own: writes),
               request(operation_id: "conflicting-writes", expected_revision: 1)
             )

    assert {:ok, %{revision: 1, fields: %{"a" => 7, "z" => {:text, "last"}}}} =
             CheckedCommand.resource(
               conflict_handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    too_many_writes =
      for index <- 1..17 do
        %{target: "resource-1", field: "field-#{index}", value: index}
      end

    too_many_prepare = fn _snapshot, _command, _facts ->
      {:ok, too_many_writes, {:record, [{"accepted", true}]}}
    end

    {too_many_handle, _} = new_handle(store, prepare: too_many_prepare)

    assert {:refused, :domain_failure} =
             CheckedCommand.execute(
               too_many_handle,
               context(own: writes),
               request(operation_id: "too-many-writes", expected_revision: 1)
             )

    assert {:ok, %{revision: 1, fields: %{"a" => 7, "z" => {:text, "last"}}}} =
             CheckedCommand.resource(
               too_many_handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  test "the 64-field resource limit leaves the projection unchanged on overflow" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    writes =
      for index <- 1..64 do
        %{target: "resource-1", field: "field-#{index}", value: index}
      end

    last_write = %{target: "resource-1", field: "field-65", value: 65}
    own = writes ++ [last_write]

    chunks = Enum.chunk_every(writes, 16)

    prepare = fn _snapshot, command, _facts ->
      if command.operation_id == "overflow-fields" do
        {:ok, [last_write], {:record, [{"accepted", true}]}}
      else
        index =
          command.operation_id |> String.replace_prefix("field-chunk-", "") |> String.to_integer()

        {:ok, Enum.at(chunks, index - 1), {:record, [{"accepted", true}]}}
      end
    end

    {handle, _} = new_handle(store, prepare: prepare, gate: fn _frame, _context -> :allow end)
    command_context = context(own: own)

    for index <- 1..4 do
      assert {:completed, %{revision: ^index}} =
               CheckedCommand.execute(
                 handle,
                 command_context,
                 request(operation_id: "field-chunk-#{index}", expected_revision: index - 1)
               )
    end

    assert {:refused, :capacity} =
             CheckedCommand.execute(
               handle,
               command_context,
               request(operation_id: "overflow-fields", expected_revision: 4)
             )

    assert {:ok, %{revision: 4, fields: fields}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    assert map_size(fields) == 64
  end

  test "the encoded resource limit includes the revision and fields map" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    base_fields =
      for index <- 1..15, into: %{} do
        {"field-#{index}", {:text, String.duplicate("x", 4_096)}}
      end

    value_size =
      Enum.find(0..4_096, fn candidate ->
        fields = Map.put(base_fields, "field-16", {:text, String.duplicate("y", candidate)})

        byte_size(CheckedCommand.Codec.encode_term(%{revision: 1, fields: fields})) ==
          65_536
      end)

    assert is_integer(value_size)

    exact_writes =
      Enum.map(base_fields, fn {field, value} ->
        %{target: "resource-1", field: field, value: value}
      end) ++
        [
          %{
            target: "resource-1",
            field: "field-16",
            value: {:text, String.duplicate("y", value_size)}
          }
        ]

    overflow_write = %{target: "resource-1", field: "field-17", value: {:text, "x"}}
    own = exact_writes ++ [overflow_write]

    prepare = fn _snapshot, command, _facts ->
      writes =
        if command.operation_id == "overflow-resource-size",
          do: [overflow_write],
          else: exact_writes

      {:ok, writes, {:record, [{"accepted", true}]}}
    end

    {handle, _} = new_handle(store, prepare: prepare, gate: fn _frame, _context -> :allow end)
    command_context = context(own: own)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(
               handle,
               command_context,
               request(operation_id: "exact-resource-size")
             )

    assert {:refused, :capacity} =
             CheckedCommand.execute(
               handle,
               command_context,
               request(operation_id: "overflow-resource-size", expected_revision: 1)
             )

    assert {:ok, %{revision: 1, fields: fields}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    assert map_size(fields) == 16

    assert byte_size(CheckedCommand.Codec.encode_term(%{revision: 1, fields: fields})) ==
             65_536
  end

  defp new_handle_variant(store, descriptor_changes) do
    {:ok, handle} = CheckedCommand.new(store, descriptor(descriptor: descriptor_changes))
    handle
  end

  test "exact public maps and issue bounds are enforced at the ingress" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    descriptor = descriptor()

    assert {:error, :invalid_descriptor} =
             CheckedCommand.new(store, Map.put(descriptor, :extra, true))

    assert {:error, :invalid_descriptor} =
             CheckedCommand.new(store, %{descriptor | version: 2_147_483_648})

    assert {:ok, _} = CheckedCommand.new(store, %{descriptor | version: 2_147_483_647})

    verifiers = Enum.map(1..64, &"reviewer-#{&1}")
    approval = %{verifiers: verifiers, max_age: 60_000}
    assert {:ok, _} = CheckedCommand.new(store, %{descriptor | approval: approval})

    assert {:error, :invalid_descriptor} =
             CheckedCommand.new(store, %{
               descriptor
               | approval: %{approval | verifiers: verifiers ++ ["reviewer-65"]}
             })

    {:ok, handle} = CheckedCommand.new(store, descriptor)

    assert {:unavailable, :context} =
             CheckedCommand.execute(handle, Map.put(context(), :override, true), request())

    assert {:unavailable, :context} =
             CheckedCommand.execute(handle, context(facts: %{"region" => "west"}), request())

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(handle, context(), Map.put(request(), :tenant, "other"))

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(handle, context(), request(operation_id: <<0>>))

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(
               handle,
               context(),
               request(operation_id: String.duplicate("x", 129))
             )

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(handle, context(), request(expected_revision: -1))

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(
               handle,
               context(),
               request(expected_revision: 9_223_372_036_854_775_807)
             )

    assert {:conflict, :stale_revision} =
             CheckedCommand.execute(
               handle,
               context(),
               request(expected_revision: 9_223_372_036_854_775_806)
             )

    assert {:refused, :invalid_request} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", extra: true},
               {"tenant-1", "actor-1", "operation-1"}
             )

    assert {:refused, :invalid_request} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"], extra: true},
               "resource-1"
             )

    assert :not_found =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["other"]},
               "resource-1"
             )

    assert {:refused, :invalid_request} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: List.duplicate("r", 65)},
               "r"
             )

    assert {:ok, %{revision: 0, fields: %{}}} =
             CheckedCommand.resource(
               handle,
               %{
                 tenant: "tenant-1",
                 actor: "actor-1",
                 resources: List.duplicate("resource-1", 64)
               },
               "resource-1"
             )

    resources = Enum.map(1..63, &"resource-#{&1}") ++ ["last"]

    assert {:ok, _} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: resources},
               "last"
             )

    long_key = String.duplicate("k", 129)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(
               handle,
               context(),
               request(
                 operation_id: "json-property-keys",
                 payload: %{"" => "empty", long_key => "long"}
               )
             )
  end

  test "JSON and portable value depth and node bounds match Authorization" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    prepare = fn _snapshot, _request, _facts ->
      {:ok, [%{target: "resource-1", field: "state", value: {:text, "ready"}}],
       {:record, [{"accepted", true}]}}
    end

    {handle, _} = new_handle(store, prepare: prepare, gate: fn _frame, _context -> :allow end)

    facts_2048 = {:list, List.duplicate({:text, ""}, 2_048)}
    facts_4095 = {:list, List.duplicate({:text, ""}, 4_095)}
    facts_4097 = {:list, List.duplicate({:text, ""}, 4_096)}
    facts_depth16 = nested_value(15, {:text, ""})
    facts_depth17 = nested_value(16, {:text, ""})

    record_pairs_4096 =
      Enum.map(1..2_046, fn index -> {"f" <> Integer.to_string(index, 36), {:text, ""}} end) ++
        [{"z", {:list, [{:text, ""}]}}]

    facts_record4096 = {:record, record_pairs_4096}

    facts_record4097 =
      {:record,
       Enum.map(1..2_048, fn index -> {"f" <> Integer.to_string(index, 36), {:text, ""}} end)}

    for facts <- [facts_2048, facts_4095, facts_depth16] do
      assert {:ok, ^facts} = Authorization.validate_value(facts)
    end

    assert {:ok, _} = Authorization.validate_value(facts_record4096)

    for facts <- [facts_4097, facts_depth17, facts_record4097] do
      assert {:error, _} = Authorization.validate_value(facts)
    end

    accepted = [
      {facts_2048, "facts-2048", 0},
      {facts_4095, "facts-4095", 1},
      {facts_depth16, "facts-depth-16", 2},
      {facts_record4096, "facts-record-4096", 3}
    ]

    portable_payload = {:record, [{"value", {:text, "ready"}}]}

    Enum.each(accepted, fn {facts, operation_id, revision} ->
      {:ok, normalized_facts} = Authorization.validate_value(facts)

      {:ok, canonical} =
        CheckedCommand.Codec.canonical_request(
          "tenant-1",
          "actor-1",
          operation_id,
          {"checked/write", 1, @hash},
          "resource-1",
          revision,
          portable_payload,
          normalized_facts
        )

      assert byte_size(canonical) < 65_536

      assert {:completed, %{revision: next_revision}} =
               CheckedCommand.execute(
                 handle,
                 context(facts: facts),
                 request(operation_id: operation_id, expected_revision: revision)
               )

      assert next_revision == revision + 1
    end)

    json_list = Enum.reduce(1..14, [], fn _, nested -> [nested] end)
    json_object = Enum.reduce(1..14, %{}, fn _, nested -> [nested] end)
    json_too_deep = Enum.reduce(1..15, [], fn _, nested -> [nested] end)

    portable_list = Enum.reduce(1..14, {:list, []}, fn _, nested -> {:list, [nested]} end)
    portable_object = Enum.reduce(1..14, {:record, []}, fn _, nested -> {:list, [nested]} end)

    portable_too_deep =
      Enum.reduce(1..15, {:list, []}, fn _, nested -> {:list, [nested]} end)

    base_payload = %{"value" => "ready"}

    json_cases = [
      {Map.put(base_payload, "nested", json_list),
       {:record, [{"nested", portable_list}, {"value", {:text, "ready"}}]}, "json-depth-16-list",
       4},
      {Map.put(base_payload, "nested", json_object),
       {:record, [{"nested", portable_object}, {"value", {:text, "ready"}}]},
       "json-depth-16-object", 5}
    ]

    {:ok, canonical_facts} = Authorization.validate_value(context().facts)

    Enum.each(json_cases, fn {payload, expected_payload, operation_id, revision} ->
      assert {:ok, ^expected_payload} = Authorization.validate_value(expected_payload)

      {:ok, canonical} =
        CheckedCommand.Codec.canonical_request(
          "tenant-1",
          "actor-1",
          operation_id,
          {"checked/write", 1, @hash},
          "resource-1",
          revision,
          expected_payload,
          canonical_facts,
          100
        )

      assert byte_size(canonical) < 65_536

      assert {:completed, %{revision: next_revision}} =
               CheckedCommand.execute(
                 handle,
                 context(),
                 request(
                   operation_id: operation_id,
                   expected_revision: revision,
                   payload: payload
                 )
               )

      assert next_revision == revision + 1
      sequence = revision + 1
      stream = CheckedCommand.Codec.stream("tenant-1")
      {:ok, [row], _} = Elzoo.DurableLog.Store.read(store, :read, [stream, sequence, sequence])
      {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
      assert record.canonical == canonical
    end)

    assert {:error, _} =
             Authorization.validate_value(
               {:record, [{"nested", portable_too_deep}, {"value", {:text, "ready"}}]}
             )

    {:ok, stream_head} =
      Elzoo.DurableLog.Store.read(store, :head, [CheckedCommand.Codec.stream("tenant-1")])

    for {facts, operation_id} <- [
          {facts_4097, "facts-4097"},
          {facts_depth17, "facts-depth-17"},
          {facts_record4097, "facts-record-4097"}
        ] do
      assert {:unavailable, :context} =
               CheckedCommand.execute(
                 handle,
                 context(facts: facts),
                 request(operation_id: operation_id, expected_revision: 6)
               )
    end

    assert {:refused, :invalid_request} =
             CheckedCommand.execute(
               handle,
               context(),
               request(
                 operation_id: "json-depth-17",
                 expected_revision: 6,
                 payload: Map.put(base_payload, "nested", json_too_deep)
               )
             )

    assert {:ok, ^stream_head} =
             Elzoo.DurableLog.Store.read(store, :head, [CheckedCommand.Codec.stream("tenant-1")])
  end

  test "ASK release accepts only fresh command-purpose once evidence" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)
    ctx = context(policy: policy(:ask))
    assert {:approval_pending, %{key: key}} = CheckedCommand.execute(handle, ctx, request())

    stream = CheckedCommand.Codec.stream("tenant-1")
    assert {:ok, [row], _head} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 1])
    assert {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
    assert record.decision.verdict == :ask
    assert record.canonical_digest == :crypto.hash(:sha256, record.canonical)
    assert record.decision.reason == {:ask, record.decision.requirement}
    assert record.decision.policy == %{id: "policy", version: 1, content_hash: @hash}
    [{:requested, approval_request}] = record.approval_events

    assert approval_request.binding ==
             Map.take(record.decision, [:action, :escrowed, :policy, :requirement])

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "evidence-1",
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    envelope = %{purpose: :command, tenant: "tenant-1", evidence: evidence}

    release_ctx =
      Map.merge(ctx, %{
        approver: %{identity: "human", authority: ctx.own},
        now: 150,
        revoked: []
      })

    identity = {"tenant-1", "actor-1", "operation-1"}

    self_evidence = %{envelope.evidence | reviewer: "actor-1"}
    self_context = Map.put(release_ctx, :approver, %{identity: "actor-1", authority: ctx.own})
    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    {:ok, outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    assert match?(
             {:release_refused, _},
             CheckedCommand.release(
               handle,
               self_context,
               identity,
               %{purpose: :command, tenant: "tenant-1", evidence: self_evidence}
             )
           )

    assert {:ok, ^history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    assert {:ok, ^outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    for revision <- [0, 2_147_483_648] do
      invalid_evidence = %{evidence | request: put_elem(key, 4, revision)}

      assert {:release_refused, :invalid_request} =
               CheckedCommand.release(
                 handle,
                 release_ctx,
                 identity,
                 %{envelope | evidence: invalid_evidence}
               )
    end

    boundary_evidence = %{evidence | request: put_elem(key, 4, 2_147_483_647)}

    assert {:release_refused, :evidence} =
             CheckedCommand.release(
               handle,
               release_ctx,
               identity,
               %{envelope | evidence: boundary_evidence}
             )

    assert {:unavailable, :context} =
             CheckedCommand.release(handle, Map.put(release_ctx, :extra, true), identity, envelope)

    assert {:release_refused, :invalid_request} =
             CheckedCommand.release(handle, release_ctx, identity, %{
               purpose: :run,
               tenant: "tenant-1",
               evidence: evidence
             })

    assert {:release_refused, :invalid_request} =
             CheckedCommand.release(handle, release_ctx, identity, %{
               purpose: :command,
               tenant: "other",
               evidence: evidence
             })

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(handle, release_ctx, identity, envelope)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(handle, release_ctx, identity, envelope)
  end

  test "resource write-field bounds are enforced before ASK is retained" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    field = String.duplicate("f", 129)

    prepare = fn _snapshot, request, _facts ->
      {:ok, [%{target: request.resource, field: field, value: {:text, "ready"}}],
       {:record, [{"accepted", true}]}}
    end

    {handle, _} = new_handle(store, prepare: prepare)
    identity = {"tenant-1", "actor-1", "operation-1"}

    assert {:refused, :domain_failure} =
             CheckedCommand.execute(handle, context(policy: policy(:ask)), request())

    assert {:refused, :domain_failure} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    assert {:ok, %{revision: 0, fields: %{}}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  test "ASK release refusals preserve pending state and do not persist fresh revocations" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)
    ctx = context(policy: policy(:ask))
    identity = {"tenant-1", "actor-1", "operation-1"}
    assert {:approval_pending, %{key: key}} = CheckedCommand.execute(handle, ctx, request())

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "evidence-matrix",
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    envelope = %{purpose: :command, tenant: "tenant-1", evidence: evidence}

    release_ctx =
      Map.merge(ctx, %{
        approver: %{identity: "human", authority: ctx.own},
        now: 150,
        revoked: []
      })

    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    {:ok, outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    Enum.each([:approver, :now, :revoked], fn field ->
      assert {:unavailable, :context} =
               CheckedCommand.release(handle, Map.delete(release_ctx, field), identity, envelope)
    end)

    assert {:ok, ^history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    assert {:ok, ^outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    changed_policy = Map.put(policy(:ask), :id, "changed-policy")

    drift_prepare = fn _snapshot, request, _facts ->
      {:ok, [%{target: request.resource, field: "state", value: {:text, "ready"}}],
       {:record, [{"accepted", false}]}}
    end

    deny_gate = fn _frame, _context -> {:deny, "maintenance"} end
    {:ok, changed_schema} = PayloadSchema.build(@port, %{"required" => ["missing"]})

    variants = [
      {handle, Map.put(release_ctx, :own, [])},
      {handle, Map.put(release_ctx, :policy, changed_policy)},
      {new_handle_variant(store, %{prepare: drift_prepare}), release_ctx},
      {new_handle_variant(store, %{gate: %{call: deny_gate}}), release_ctx},
      {new_handle_variant(store, %{schema: changed_schema}), release_ctx},
      {handle, Map.put(release_ctx, :revoked, [{"command-reviewer", "evidence-matrix"}])}
    ]

    Enum.each(variants, fn {variant, current_context} ->
      assert match?(
               {:release_refused, _},
               CheckedCommand.release(variant, current_context, identity, envelope)
             )

      assert {:approval_pending, _} =
               CheckedCommand.result(variant, %{tenant: "tenant-1", actor: "actor-1"}, identity)

      assert {:ok, %{revision: 0, fields: %{}}} =
               CheckedCommand.resource(
                 variant,
                 %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
                 "resource-1"
               )
    end)

    write_drift = fn _snapshot, request, _facts ->
      {:ok, [%{target: request.resource, field: "state", value: {:text, "changed"}}],
       {:record, [{"accepted", true}]}}
    end

    invalid_evidence = [
      %{evidence | verifier: "unlisted-reviewer"},
      %{evidence | reviewer: "actor-1"},
      %{evidence | request: put_elem(key, 1, "other-operation")},
      %{evidence | issued_at: 151},
      %{evidence | expiry: 149}
    ]

    attempts =
      Enum.map(invalid_evidence, fn bad_evidence ->
        {handle, release_ctx, identity, %{envelope | evidence: bad_evidence}}
      end) ++
        [
          {handle, Map.put(release_ctx, :actor, "other-actor"), identity, envelope},
          {handle, Map.put(release_ctx, :now, 201), identity, envelope},
          {handle, Map.put(release_ctx, :approver, %{identity: "human", authority: []}), identity,
           envelope},
          {handle, Map.put(release_ctx, :policy, policy(:deny)), identity, envelope},
          {new_handle_variant(store, %{prepare: write_drift}), release_ctx, identity, envelope}
        ]

    Enum.each(attempts, fn {variant, current_context, current_identity, current_envelope} ->
      assert match?(
               {:release_refused, _},
               CheckedCommand.release(variant, current_context, current_identity, current_envelope)
             )

      assert {:approval_pending, _} =
               CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

      assert {:ok, %{revision: 0, fields: %{}}} =
               CheckedCommand.resource(
                 handle,
                 %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
                 "resource-1"
               )
    end)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(handle, release_ctx, identity, envelope)
  end

  test "a resource changed after ASK becomes terminal stale without consuming evidence" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {handle, _} = new_handle(store)
    ask_context = context(policy: policy(:ask))
    pending_request = request(operation_id: "pending-operation")

    assert {:approval_pending, %{key: key}} =
             CheckedCommand.execute(handle, ask_context, pending_request)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.execute(
               handle,
               context(),
               request(operation_id: "winning-operation", expected_revision: 0)
             )

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "stale-evidence",
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    release_context =
      Map.merge(ask_context, %{
        approver: %{identity: "human", authority: ask_context.own},
        now: 150,
        revoked: []
      })

    assert {:conflict, :stale_revision} =
             CheckedCommand.release(
               handle,
               release_context,
               {"tenant-1", "actor-1", "pending-operation"},
               %{purpose: :command, tenant: "tenant-1", evidence: evidence}
             )
  end

  @tag :postgres
  test "PostgreSQL barriers preserve equal identity and different-request races", %{store: store} do
    exercise_identity_races(store)
  end

  @tag :postgres
  test "PostgreSQL distinct commands racing at one resource revision retain winner and stale receipt",
       %{store: store} do
    exercise_distinct_revision_race(store)
  end

  @tag :postgres
  test "PostgreSQL command preparation retains immutable message duplicate refusal", %{store: store} do
    exercise_immutable_message(store)
  end

  @tag :postgres
  test "PostgreSQL rejects incompatible once approval keys before append", %{store: store} do
    exercise_approval_key_boundaries(store)
  end

  @tag :postgres
  test "PostgreSQL retains DENY and checks both identity scope dimensions", %{store: store} do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})
    identity = {"tenant-1", "actor-1", "postgres-denied"}

    assert {:denied, {:authorization, _}} =
             CheckedCommand.execute(
               handle,
               context(policy: policy(:deny)),
               request(operation_id: "postgres-denied")
             )

    assert :not_found =
             CheckedCommand.result(
               handle,
               %{tenant: "other-tenant", actor: "actor-1"},
               identity
             )

    assert :not_found =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "other-actor"},
               identity
             )

    assert {:denied, {:authorization, _}} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               identity
             )
  end

  @tag :postgres
  test "PostgreSQL rejects a gap in otherwise unpruned history", %{store: store, prefix: prefix} do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})
    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
    stream = CheckedCommand.Codec.stream("tenant-1")
    checkpoint = checkpoint_fixture(store, stream)
    assert {:committed, 1} = Postgres.put_checkpoint(store, checkpoint)

    SQL.query!(
      TestRepo,
      "DELETE FROM #{Postgres.identifier(prefix)}.elzoo_log_records WHERE stream=$1 AND sequence=$2",
      [stream, 1],
      log: false
    )

    assert {:unknown, :unresolved} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  @tag :postgres
  test "PostgreSQL ASK refusal matrix preserves pending state and evidence", %{store: store} do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})
    ask_context = context(policy: policy(:ask))
    identity = {"tenant-1", "actor-1", "operation-1"}

    assert {:approval_pending, %{key: key}} =
             CheckedCommand.execute(handle, ask_context, request())

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "postgres-refusal-matrix",
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    envelope = %{purpose: :command, tenant: "tenant-1", evidence: evidence}

    release_context =
      Map.merge(ask_context, %{
        approver: %{identity: "human", authority: ask_context.own},
        now: 150,
        revoked: []
      })

    self_evidence = %{envelope.evidence | reviewer: "actor-1"}

    self_context =
      Map.put(release_context, :approver, %{identity: "actor-1", authority: ask_context.own})

    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    {:ok, outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    Enum.each([:approver, :now, :revoked], fn field ->
      assert {:unavailable, :context} =
               CheckedCommand.release(
                 handle,
                 Map.delete(release_context, field),
                 identity,
                 envelope
               )
    end)

    assert {:ok, ^history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    assert {:ok, ^outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    assert match?(
             {:release_refused, _},
             CheckedCommand.release(
               handle,
               self_context,
               identity,
               %{purpose: :command, tenant: "tenant-1", evidence: self_evidence}
             )
           )

    assert {:ok, ^history_before, _} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 64])
    assert {:ok, ^outbox_before} = Elzoo.Outbox.pending(store, stream, 64)

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, identity)

    write_drift = fn _snapshot, request, _facts ->
      {:ok, [%{target: request.resource, field: "state", value: {:text, "changed"}}],
       {:record, [{"accepted", true}]}}
    end

    attempts = [
      {handle, release_context,
       %{envelope | evidence: %{evidence | verifier: "unlisted-reviewer"}}},
      {handle, release_context, %{envelope | evidence: %{evidence | reviewer: "actor-1"}}},
      {handle, release_context,
       %{envelope | evidence: %{evidence | request: put_elem(key, 1, "other-operation")}}},
      {handle, release_context, %{envelope | evidence: %{evidence | issued_at: 151}}},
      {handle, release_context, %{envelope | evidence: %{evidence | expiry: 149}}},
      {handle, Map.put(release_context, :actor, "other-actor"), envelope},
      {handle, Map.put(release_context, :now, 201), envelope},
      {handle, Map.put(release_context, :approver, %{identity: "human", authority: []}), envelope},
      {handle, Map.put(release_context, :policy, policy(:deny)), envelope},
      {new_handle_variant(store, %{prepare: write_drift}), release_context, envelope}
    ]

    Enum.each(attempts, fn {variant, current_context, current_envelope} ->
      assert match?(
               {:release_refused, _},
               CheckedCommand.release(variant, current_context, identity, current_envelope)
             )

      assert {:approval_pending, _} =
               CheckedCommand.result(
                 handle,
                 %{tenant: "tenant-1", actor: "actor-1"},
                 identity
               )

      assert {:ok, %{revision: 0, fields: %{}}} =
               CheckedCommand.resource(
                 handle,
                 %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
                 "resource-1"
               )
    end)

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(handle, release_context, identity, envelope)
  end

  @tag :postgres
  test "PostgreSQL rejects an Approval request binding detached from its receipt", %{
    store: store,
    prefix: prefix
  } do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})

    assert {:approval_pending, _} =
             CheckedCommand.execute(handle, context(policy: policy(:ask)), request())

    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, row, _head} = Elzoo.DurableLog.Store.read(store, :read_at, [stream, 1])
    {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
    [{:requested, request_event}] = record.approval_events

    binding =
      Map.update!(
        request_event.binding,
        :action,
        &Map.put(&1, :payload, {:record, [{"value", {:text, "detached"}}]})
      )

    event = Map.put(request_event, :binding, binding)

    {:ok, payload} =
      CheckedCommand.Codec.encode_record(%{record | approval_events: [{:requested, event}]})

    updated = %{row | payload: payload, digest: Elzoo.DurableLog.digest(%{row | payload: payload})}

    SQL.query!(
      TestRepo,
      "UPDATE #{Postgres.identifier(prefix)}.elzoo_log_records SET payload=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
      [updated.payload, updated.digest, stream, 1],
      log: false
    )

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "operation-1"}
             )

    other_context = context(tenant: "tenant-2", policy: policy(:ask))
    other_identity = {"tenant-2", "actor-1", "detached-decision"}

    assert {:approval_pending, _} =
             CheckedCommand.execute(
               handle,
               other_context,
               request(operation_id: "detached-decision")
             )

    other_stream = CheckedCommand.Codec.stream("tenant-2")
    {:ok, other_row, _head} = Elzoo.DurableLog.Store.read(store, :read_at, [other_stream, 1])
    {:ok, other_record} = CheckedCommand.Codec.decode_record(other_row.payload)
    foreign_policy = Map.put(other_record.decision.policy, :id, "foreign-policy")
    foreign_decision = %{other_record.decision | policy: foreign_policy}

    {:ok, other_payload} =
      CheckedCommand.Codec.encode_record(%{other_record | decision: foreign_decision})

    other_row = %{other_row | payload: other_payload}
    other_row = %{other_row | digest: Elzoo.DurableLog.digest(other_row)}

    SQL.query!(
      TestRepo,
      "UPDATE #{Postgres.identifier(prefix)}.elzoo_log_records SET payload=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
      [other_row.payload, other_row.digest, other_stream, 1],
      log: false
    )

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-2", actor: "actor-1"},
               other_identity
             )
  end

  @tag :postgres
  test "PostgreSQL ASK consumption survives reopen and rejects cross-command evidence reuse", %{
    store: store
  } do
    {handle, _} = new_handle(store)

    own = [
      %{target: "resource-1", field: "state", value: {:text, "ready"}},
      %{target: "resource-2", field: "state", value: {:text, "ready"}}
    ]

    ctx = context(policy: policy(:ask), own: own)
    first = request()
    assert {:approval_pending, %{key: first_key}} = CheckedCommand.execute(handle, ctx, first)

    store = PostgresHarness.hook(store, :reopen, [])
    {handle, _} = new_handle(store)
    identity = {"tenant-1", "actor-1", "operation-1"}

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "shared-evidence",
      reviewer: "human",
      request: first_key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    envelope = %{purpose: :command, tenant: "tenant-1", evidence: evidence}

    release_ctx =
      Map.merge(ctx, %{approver: %{identity: "human", authority: own}, now: 150, revoked: []})

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(handle, release_ctx, identity, envelope)

    second = request(operation_id: "operation-2", resource: "resource-2", expected_revision: 0)
    assert {:approval_pending, %{key: second_key}} = CheckedCommand.execute(handle, ctx, second)

    store = PostgresHarness.hook(store, :reopen, [])
    {handle, _} = new_handle(store)
    second_identity = {"tenant-1", "actor-1", "operation-2"}

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, second_identity)

    reused = %{evidence | request: second_key}
    reused_envelope = %{envelope | evidence: reused}

    assert match?(
             {:release_refused, _},
             CheckedCommand.release(handle, release_ctx, second_identity, reused_envelope)
           )

    assert {:approval_pending, _} =
             CheckedCommand.result(handle, %{tenant: "tenant-1", actor: "actor-1"}, second_identity)
  end

  @tag :postgres
  test "PostgreSQL replay rejects a released event detached from its retained request", %{
    store: store,
    prefix: prefix
  } do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})
    ask_context = context(policy: policy(:ask))
    identity = {"tenant-1", "actor-1", "operation-1"}

    assert {:approval_pending, %{key: key}} =
             CheckedCommand.execute(handle, ask_context, request())

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "release-binding",
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    release_context =
      Map.merge(ask_context, %{
        approver: %{identity: "human", authority: ask_context.own},
        now: 150,
        revoked: []
      })

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(
               handle,
               release_context,
               identity,
               %{purpose: :command, tenant: "tenant-1", evidence: evidence}
             )

    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, row, _head} = Elzoo.DurableLog.Store.read(store, :read_at, [stream, 2])
    {:ok, record} = CheckedCommand.Codec.decode_record(row.payload)
    [{:released, release, nil}] = record.approval_events

    binding = Map.put(release.binding, :policy, Map.put(release.binding.policy, :id, "foreign"))
    event = {:released, Map.put(release, :binding, binding), nil}
    {:ok, payload} = CheckedCommand.Codec.encode_record(%{record | approval_events: [event]})
    updated = %{row | payload: payload}
    updated = %{updated | digest: Elzoo.DurableLog.digest(updated)}

    SQL.query!(
      TestRepo,
      "UPDATE #{Postgres.identifier(prefix)}.elzoo_log_records SET payload=$1, digest=$2 WHERE stream=$3 AND sequence=$4",
      [updated.payload, updated.digest, stream, 2],
      log: false
    )

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               identity
             )
  end

  @tag :postgres
  test "PostgreSQL replay rejects a consumed evidence key reused by another command", %{
    store: store
  } do
    {handle, descriptor} = new_handle(store, descriptor: %{outbox: nil})

    own = [
      %{target: "resource-1", field: "state", value: {:text, "ready"}},
      %{target: "resource-2", field: "state", value: {:text, "ready"}}
    ]

    ask_context = context(policy: policy(:ask), own: own)
    first_identity = {"tenant-1", "actor-1", "operation-1"}

    assert {:approval_pending, %{key: first_key}} =
             CheckedCommand.execute(handle, ask_context, request())

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "shared-replay-evidence",
      reviewer: "human",
      request: first_key,
      decision: :approve,
      scope: :once,
      issued_at: 100,
      expiry: 200
    }

    release_context =
      Map.merge(ask_context, %{
        approver: %{identity: "human", authority: own},
        now: 150,
        revoked: []
      })

    assert {:completed, %{revision: 1}} =
             CheckedCommand.release(
               handle,
               release_context,
               first_identity,
               %{purpose: :command, tenant: "tenant-1", evidence: evidence}
             )

    second_request =
      request(operation_id: "operation-2", resource: "resource-2", expected_revision: 0)

    assert {:approval_pending, %{key: second_key}} =
             CheckedCommand.execute(handle, ask_context, second_request)

    stream = CheckedCommand.Codec.stream("tenant-1")
    {:ok, pending_row, _head} = Elzoo.DurableLog.Store.read(store, :read_at, [stream, 3])
    {:ok, pending_record} = CheckedCommand.Codec.decode_record(pending_row.payload)
    owner = elem(second_key, 0)

    {:ok, approval_state, request_event, _requested} =
      Elzoo.Approval.request(Elzoo.Approval.new(), owner, pending_record.decision)

    assert request_event.key == second_key
    second_evidence = %{evidence | request: second_key}

    approval_context = %{
      now: 150,
      max_age: descriptor.approval.max_age,
      verifiers: descriptor.approval.verifiers,
      run: %{id: owner, root: owner, ancestry: []},
      policy: ask_context.policy,
      proposal: pending_record.decision.action,
      authority: %{
        proposer: ask_context.actor,
        effect_class: descriptor.effect_class,
        own: own,
        parent: :none
      },
      approver: %{identity: "human", authority: own}
    }

    assert {:released, _state, writes, release_event} =
             Elzoo.Approval.release(
               approval_state,
               second_key,
               second_evidence,
               approval_context
             )

    {prepared_writes, response} = pending_record.prepared
    assert writes == prepared_writes

    # The forged release keeps every other replay check: it runs at the
    # stream's watermark like a live version 2 release.
    malicious_record = %{
      pending_record
      | outcome: {:completed, %{revision: 1, response: response}},
        delta: {"resource-2", 0, 1, writes},
        approval_events: [release_event],
        watermark: 150
    }

    {:ok, payload} = CheckedCommand.Codec.encode_record(malicious_record)

    row = %Elzoo.DurableLog.Record{
      stream: stream,
      sequence: 4,
      kind: "checked_command",
      schema_version: 2,
      payload: payload,
      nonce: :crypto.strong_rand_bytes(16)
    }

    row = %{row | digest: Elzoo.DurableLog.digest(row)}
    assert {:committed, 4} = Postgres.append(store, stream, 3, [row], [])

    store = PostgresHarness.hook(store, :reopen, [])
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})

    assert {:unknown, :unresolved} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "operation-2"}
             )
  end

  @tag :postgres
  test "PostgreSQL response loss confirms one atomic record and outbox item", %{store: store} do
    {handle, _} = new_handle(store)
    PostgresHarness.hook(store, :inject, [:append, :reply_loss])
    command_result = CheckedCommand.execute(handle, context(), request())

    receipt_result =
      CheckedCommand.result(
        handle,
        %{tenant: "tenant-1", actor: "actor-1"},
        {"tenant-1", "actor-1", "operation-1"}
      )

    projection =
      CheckedCommand.resource(
        handle,
        %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
        "resource-1"
      )

    snapshot = PostgresHarness.hook(store, :snapshot, [])
    stream = Elzoo.CheckedCommand.Codec.stream("tenant-1")

    record_count =
      Enum.count(snapshot.elzoo_log_records, fn [s, sequence | _] ->
        s == stream and sequence == 1
      end)

    outbox_count =
      Enum.count(snapshot.elzoo_outbox, fn [s, sequence | _] ->
        s == stream and sequence == 1
      end)

    assert {:ok, items} = Postgres.pending(store, stream, 16)

    observed =
      {command_result, receipt_result, projection, length(items), record_count, outbox_count}

    expected =
      {{:completed, %{revision: 1, response: {:record, [{"accepted", true}]}}},
       {:completed, %{revision: 1, response: {:record, [{"accepted", true}]}}},
       {:ok,
        %{
          tenant: "tenant-1",
          resource: "resource-1",
          revision: 1,
          fields: %{"state" => {:text, "ready"}}
        }}, 1, 1, 1}

    unless observed == expected do
      decoded_rows =
        Enum.map(snapshot.elzoo_log_records, fn [
                                                  stream,
                                                  sequence,
                                                  kind,
                                                  version,
                                                  payload,
                                                  nonce,
                                                  digest
                                                ] ->
          {:ok, record} = CheckedCommand.Codec.decode_record(payload)

          %{
            stream: stream,
            sequence: sequence,
            kind: kind,
            version: version,
            identity: record.identity,
            outcome: record.outcome,
            delta: record.delta,
            nonce: nonce,
            digest: digest
          }
        end)

      IO.inspect(decoded_rows, label: "decoded durable PostgreSQL rows", limit: :infinity)
      IO.inspect(snapshot.elzoo_log_records, label: "raw durable PostgreSQL rows", limit: :infinity)
      flunk("mutation, result, resource projection and outbox diverged: #{inspect(observed)}")
    end
  end

  @tag :postgres
  test "PostgreSQL ignores unused checkpoint metadata but refuses pruned replay", %{store: store} do
    {handle, _} = new_handle(store, descriptor: %{outbox: nil})

    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
    stream = Elzoo.CheckedCommand.Codec.stream("tenant-1")
    checkpoint = checkpoint_fixture(store, stream)
    assert {:committed, 1} = Postgres.put_checkpoint(store, checkpoint)

    assert {:ok, %{revision: 1}} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )

    assert {:committed, 1} = Postgres.retain(store, stream, 0, 1, :crypto.strong_rand_bytes(16))

    assert {:unknown, :unresolved} =
             CheckedCommand.resource(
               handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["resource-1"]},
               "resource-1"
             )
  end

  @tag :postgres
  test "PostgreSQL paused append remains unknown without automatic reappend", %{
    store: store,
    controller: controller
  } do
    {handle, _} = new_handle(store)
    token = make_ref()
    PostgresHarness.hook(store, :inject, [:append, {:pause, token, :after_head_cas}])
    task = Task.async(fn -> CheckedCommand.execute(handle, context(), request()) end)
    assert {:unknown, :unresolved} = Task.await(task, 15_000)
    assert %{operation: :append} = PostgresHarness.paused(controller, token)

    assert Enum.count(PostgresHarness.history(controller), fn {op, phase} ->
             op == :append and phase == :after_head_cas
           end) == 1

    :ok = PostgresHarness.hook(store, :rollback, [token])
    snapshot = PostgresHarness.hook(store, :snapshot, [])
    assert snapshot.elzoo_log_records == []
    assert snapshot.elzoo_outbox == []
  end

  @tag :postgres
  test "PostgreSQL paused append commit is visible as one record and outbox item", %{
    store: store,
    controller: controller
  } do
    {handle, _} = new_handle(store)
    token = make_ref()
    PostgresHarness.hook(store, :inject, [:append, {:pause, token, :after_head_cas}])
    task = Task.async(fn -> CheckedCommand.execute(handle, context(), request()) end)

    assert {:unknown, :unresolved} = Task.await(task, 15_000)
    assert %{operation: :append} = PostgresHarness.paused(controller, token)

    assert Enum.count(PostgresHarness.history(controller), fn {op, phase} ->
             op == :append and phase == :after_head_cas
           end) == 1

    assert {:committed, 1} = PostgresHarness.hook(store, :release, [token])
    snapshot = PostgresHarness.hook(store, :snapshot, [])
    stream = CheckedCommand.Codec.stream("tenant-1")

    assert Enum.count(snapshot.elzoo_log_records, fn [s, sequence | _] ->
             s == stream and sequence == 1
           end) == 1

    assert Enum.count(snapshot.elzoo_outbox, fn [s, sequence | _] ->
             s == stream and sequence == 1
           end) == 1

    assert {:completed, %{revision: 1}} =
             CheckedCommand.result(
               handle,
               %{tenant: "tenant-1", actor: "actor-1"},
               {"tenant-1", "actor-1", "operation-1"}
             )

    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
  end

  @tag :postgres
  test "the 128-byte field and 8,192-byte response limits include their boundaries", %{
    store: store
  } do
    response_size_a = 4_096

    response_size_b =
      Enum.find(0..4_096, fn size ->
        response =
          {:record,
           [
             {"a", {:text, String.duplicate("x", response_size_a)}},
             {"b", {:text, String.duplicate("y", size)}}
           ]}

        byte_size(CheckedCommand.Codec.encode_term(response)) == 8_192
      end)

    assert is_integer(response_size_b)
    assert response_size_b < 4_096
    field = String.duplicate("f", 128)

    portable_response =
      {:record,
       [
         {"a", {:text, String.duplicate("x", response_size_a)}},
         {"b", {:text, String.duplicate("y", response_size_b)}}
       ]}

    own =
      for resource <- ["response-boundary", "response-over"] do
        %{target: resource, field: field, value: {:text, "ready"}}
      end

    prepare = fn _snapshot, command, _facts ->
      {:ok, [%{target: command.resource, field: field, value: {:text, "ready"}}], portable_response}
    end

    {handle, _} = new_handle(store, prepare: prepare, gate: fn _frame, _context -> :allow end)
    command_context = context(own: own)

    assert {:completed, %{revision: 1, response: ^portable_response}} =
             CheckedCommand.execute(
               handle,
               command_context,
               request(operation_id: "response-boundary", resource: "response-boundary")
             )

    oversized_prepare = fn _snapshot, command, _facts ->
      {:ok, [%{target: command.resource, field: field, value: {:text, "ready"}}],
       {:record,
        [
          {"a", {:text, String.duplicate("x", response_size_a)}},
          {"b", {:text, String.duplicate("y", response_size_b + 1)}}
        ]}}
    end

    {oversized_handle, _} =
      new_handle(store, prepare: oversized_prepare, gate: fn _frame, _context -> :allow end)

    assert {:refused, :domain_failure} =
             CheckedCommand.execute(
               oversized_handle,
               command_context,
               request(operation_id: "response-over", resource: "response-over")
             )

    assert {:ok, %{revision: 0, fields: %{}}} =
             CheckedCommand.resource(
               oversized_handle,
               %{tenant: "tenant-1", actor: "actor-1", resources: ["response-over"]},
               "response-over"
             )
  end

  # ------------------------------------------------------------------ lifetime, time and retention

  @scenario %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 64, outbox: nil}
  @large_limits %{@limits | max_checkpoint_bytes: 134_217_728}

  defp probe_memory(limits \\ @limits) do
    {:ok, pid} = Memory.start_link(fold: fold(), limits: limits, append_visibility: :atomic)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    Probe.wrap(Memory.store(pid, %{fold: fold()}))
  end

  defp probe_postgres(%{prefix: prefix, controller: controller}, limits \\ @limits),
    do: Probe.wrap(PostgresHarness.attach(TestRepo, prefix, fold(), limits, controller))

  defp stream(tenant \\ "tenant-1"), do: CheckedCommand.Codec.stream(tenant)

  defp store_head(store, tenant \\ "tenant-1") do
    {:ok, head} = Elzoo.DurableLog.Store.read(store, :head, [stream(tenant)])
    Map.take(head, [:revision, :low_water])
  end

  defp stream_rows(store, tenant) do
    %{revision: revision, low_water: low_water} = store_head(store, tenant)

    if revision == low_water do
      []
    else
      {:ok, rows, _head} =
        Elzoo.DurableLog.Store.read(store, :read, [
          stream(tenant),
          low_water + 1,
          revision - low_water
        ])

      rows
    end
  end

  defp projection!(store, tenant \\ "tenant-1") do
    assert {:ok, projection} = Projection.load(store, tenant)
    projection
  end

  defp latest_checkpoint(store, tenant \\ "tenant-1") do
    {:ok, checkpoint} =
      Elzoo.DurableLog.Store.read(store, :latest_checkpoint, [stream(tenant), 2])

    checkpoint
  end

  defp checkpoint_at(store, sequence, tenant \\ "tenant-1") do
    {:ok, checkpoint} =
      Elzoo.DurableLog.Store.read(store, :read_checkpoint, [stream(tenant), sequence, 2])

    checkpoint
  end

  defp put_checkpoint!(store, projection, fold_version \\ 2) do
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

  defp scenario_writes(resource, %{"remove" => true}), do: [Values.removal_write(resource)]

  defp scenario_writes(resource, %{"fill" => letter} = payload) do
    for n <- 1..16 do
      %{
        target: resource,
        field: "f-" <> String.pad_leading(Integer.to_string(n), 2, "0"),
        value: {:text, String.duplicate(letter, Map.get(payload, "width", 4_000))}
      }
    end
  end

  defp scenario_writes(resource, %{"value" => value}),
    do: [%{target: resource, field: "state", value: {:text, value}}]

  defp scenario_response(%{"pad" => true}),
    do:
      {:record,
       [
         {"a", {:text, String.duplicate("a", 4_000)}},
         {"b", {:text, String.duplicate("b", 4_000)}}
       ]}

  defp scenario_response(_payload), do: {:record, [{"accepted", true}]}

  # Writes field "state" (`"value"`), removes the resource (`"remove"`), or
  # writes 16 large fields (`"fill"`); `"pad"` answers with an 8 KB response.
  defp scenario_prepare do
    fn _snapshot, request, _facts ->
      case request.payload do
        %{"remove" => true} ->
          {:ok, [{:remove, request.resource}], {:record, [{"removed", true}]}}

        payload ->
          {:ok, scenario_writes(request.resource, payload), scenario_response(payload)}
      end
    end
  end

  defp scenario_handle(store, descriptor, prepare \\ nil) do
    {handle, _descriptor} =
      new_handle(store,
        prepare: prepare || scenario_prepare(),
        gate: fn _frame, _context -> :allow end,
        descriptor: Map.merge(@scenario, Map.new(descriptor))
      )

    handle
  end

  defp run(handle, operation_id, resource, expected, payload, now, opts \\ []) do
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

  defp ask(handle, operation_id, resource, expected, now, opts \\ []) do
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

  defp approve(handle, operation_id, key, resource, now, opts \\ []) do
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

  defp result(handle, operation_id, tenant \\ "tenant-1"),
    do:
      CheckedCommand.result(
        handle,
        %{tenant: tenant, actor: "actor-1"},
        {tenant, "actor-1", operation_id}
      )

  defp read_resource(handle, resource, tenant \\ "tenant-1"),
    do:
      CheckedCommand.resource(
        handle,
        %{tenant: tenant, actor: "actor-1", resources: [resource]},
        resource
      )

  defp ack_all(store, tenant \\ "tenant-1") do
    {:ok, items} = Elzoo.Outbox.pending(store, stream(tenant), 1_000)

    for item <- items,
        do: assert({:committed, _} = Elzoo.Outbox.ack(store, item.idempotency_key, item.nonce))

    items
  end

  defp ask_line?(%{outcome: {:approval_pending, _}}), do: true
  defp ask_line?(%{ask: ask}), do: ask != nil

  defp barrier(store, operation, parent) do
    Probe.hook(store, operation, fn _args ->
      send(parent, {:at, operation, self()})

      receive do
        :go -> :ok
      after
        10_000 -> :ok
      end
    end)
  end

  defp arrivals(operation, count) do
    for _ <- 1..count do
      assert_receive {:at, ^operation, pid}, 10_000
      pid
    end
  end

  # A schema version 1 record built exactly as the version 1 writer built it.
  defp v1_record(tenant, operation_id, resource, expected, kind, writes \\ nil) do
    actor = "actor-1"
    identity = {tenant, actor, operation_id}
    portable_payload = {:record, [{"value", {:text, "ready"}}]}
    facts = {:record, [{"region", {:text, "west"}}]}
    descriptor = {"checked/write", 1, @hash}
    writes = writes || [%{target: resource, field: "state", value: {:text, "ready"}}]
    response = {:record, [{"accepted", true}]}

    {:ok, canonical} =
      CheckedCommand.Codec.canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        expected,
        portable_payload,
        facts
      )

    proposal = %{
      tenant: tenant,
      resource: resource,
      action_id: operation_id,
      payload: portable_payload,
      writes: writes,
      proposer: actor,
      effect_class: "publish"
    }

    authority = %{proposer: actor, effect_class: "publish", own: writes, parent: :none}

    base = %{
      identity: identity,
      descriptor: descriptor,
      canonical: canonical,
      canonical_digest: :crypto.hash(:sha256, canonical),
      resource: resource,
      expected_revision: expected,
      payload: %{"value" => "ready"},
      portable_payload: portable_payload,
      facts: facts,
      prepared: {writes, response},
      mutation_binding: CheckedCommand.Codec.mutation_binding(canonical, writes, response),
      delta: :none,
      approval_events: []
    }

    case kind do
      :gate ->
        Map.merge(base, %{
          prepared: :none,
          mutation_binding: nil,
          decision: :none,
          outcome: {:denied, {:gate, "maintenance"}}
        })

      :deny ->
        {:ok, decision} = Authorization.decide(policy(:deny), proposal, authority)

        Map.merge(base, %{
          decision: decision,
          outcome: {:denied, {:authorization, decision.reason}}
        })

      :write ->
        {:ok, decision} = Authorization.decide(policy(), proposal, authority)

        Map.merge(base, %{
          decision: decision,
          outcome: {:completed, %{revision: expected + 1, response: response}},
          delta: {resource, expected, expected + 1, writes}
        })

      :ask ->
        {:ok, decision} = Authorization.decide(policy(:ask), proposal, authority)

        {:ok, _state, request, event} =
          Approval.request(Approval.new(), Values.approval_owner(identity), decision)

        Map.merge(base, %{
          decision: decision,
          outcome: {:approval_pending, %{key: request.key, requirement: decision.requirement}},
          approval_events: [event]
        })
    end
  end

  defp v1_release_record(ask_record, resource, expected, now, opts \\ []) do
    [request_event] = ask_record.approval_events
    {:ok, state} = Approval.apply_event(Approval.new(), request_event)
    {:approval_pending, %{key: key}} = ask_record.outcome
    {writes, response} = ask_record.prepared
    {_tenant, actor, operation_id} = ask_record.identity
    owner = Values.approval_owner(ask_record.identity)

    authority = %{proposer: actor, effect_class: "publish", own: writes, parent: :none}

    proposal = %{
      tenant: elem(ask_record.identity, 0),
      resource: resource,
      action_id: operation_id,
      payload: ask_record.portable_payload,
      writes: writes,
      proposer: actor,
      effect_class: "publish"
    }

    evidence = %{
      verifier: "command-reviewer",
      evidence_id: "v1-evidence-" <> operation_id,
      reviewer: "human",
      request: key,
      decision: :approve,
      scope: :once,
      issued_at: now,
      expiry: Keyword.get(opts, :expiry, now + 100_000)
    }

    approval_context = %{
      now: now,
      max_age: 60_000,
      verifiers: ["command-reviewer"],
      run: %{id: owner, root: owner, ancestry: []},
      policy: policy(:ask),
      proposal: proposal,
      authority: authority,
      approver: %{identity: "human", authority: writes}
    }

    {:released, _next, ^writes, release_event} =
      Approval.release(state, key, evidence, approval_context)

    Map.merge(ask_record, %{
      outcome: {:completed, %{revision: expected + 1, response: response}},
      delta: {resource, expected, expected + 1, writes},
      approval_events: [release_event]
    })
  end

  # Appends version 1 rows (and the version 1 notification of a write when
  # asked) through the Store, as the version 1 writer did.
  defp append_v1!(store, tenant, records) do
    Enum.reduce(records, store_head(store, tenant).revision, fn {record, item?}, expected ->
      {:ok, payload} = encode_v1(record)

      row = %Elzoo.DurableLog.Record{
        stream: stream(tenant),
        sequence: expected + 1,
        kind: "checked_command",
        schema_version: 1,
        payload: payload,
        nonce: :crypto.strong_rand_bytes(16)
      }

      row = %{row | digest: Elzoo.DurableLog.digest(row)}
      items = if item?, do: [v1_item(row, record)], else: []

      request = %{
        operation: :append,
        stream: row.stream,
        expected: expected,
        target: row.sequence,
        nonce: row.nonce,
        digest: LogCodec.hash([Elzoo.DurableLog.canonical_bytes(row)])
      }

      assert {:committed, sequence} =
               Elzoo.DurableLog.Store.write(
                 store,
                 :append,
                 [row.stream, expected, [row], items],
                 request
               )

      sequence
    end)
  end

  defp v1_item(row, record) do
    {tenant, actor, operation_id} = record.identity
    {resource, _old_revision, revision, _writes} = record.delta

    payload =
      Jason.encode!(%{
        "type" => "checked_command",
        "version" => 1,
        "tenant" => tenant,
        "actor" => actor,
        "operation_id" => operation_id,
        "resource" => resource,
        "revision" => revision
      })

    item = %{
      stream: row.stream,
      sequence: row.sequence,
      position: 1,
      destination: "notify",
      payload: payload,
      nonce: row.nonce,
      state: :pending,
      ack_nonce: nil,
      ack_digest: nil,
      idempotency_key: LogCodec.item_key(row.stream, row.sequence, 1)
    }

    Map.put(item, :digest, LogCodec.hash(LogCodec.item_bytes(item)))
  end

  defp exercise_ten_thousand(store, outbox) do
    handle =
      scenario_handle(store, %{
        window_ms: 50,
        max_skew_ms: 0,
        checkpoint_rows: 16,
        outbox: outbox
      })

    for n <- 1..10_000 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "op-#{n}", "counter", n - 1, %{"value" => "v"}, 1_000 + n)

      if outbox, do: assert([_item] = ack_all(store))
      if rem(n, 1_000) == 0, do: Probe.reset(store)
    end

    Probe.reset(store)
    assert {:ok, %{revision: 10_000}} = read_resource(handle, "counter")
    calls = Probe.calls(store)
    assert Enum.count(calls, &(&1 == {:latest_checkpoint})) == 1
    assert Enum.count(calls, &match?({:read, _from, _count}, &1)) <= 1
    tail = for {:read, _from, count} <- calls, reduce: 0, do: (total -> total + count)
    assert tail <= 16
    head = store_head(store)
    assert head.revision == 10_000 and head.low_water == 0
    assert map_size(projection!(store).receipts) <= 50 + 16

    assert {:ok, %{checkpoint: 10_000, low_water: 10_000}} =
             CheckedCommand.maintain(handle, "tenant-1", 11_000)
  end

  defp line_binding(operation_id) do
    writes = [%{target: "resource-1", field: "state", value: {:text, "ready"}}]

    %{
      action: %{
        proposer: "actor-1",
        tenant: "tenant-1",
        resource: "resource-1",
        action_id: operation_id,
        effect_class: "publish",
        payload: {:record, [{"value", {:text, "ready"}}]},
        writes: writes
      },
      escrowed: writes,
      policy: %{id: "policy", version: 1, content_hash: @hash},
      requirement: %{name: "human", version: 1, scope: :once}
    }
  end

  defp request_entry({run, action_id, name, version, revision}, binding, status) do
    {:ApprRequest,
     {:ApprKey, :binary.bin_to_list(run), :binary.bin_to_list(action_id), :binary.bin_to_list(name),
      version, revision},
     {:ApprBinding, Authorization.encode_action(binding.action),
      Authorization.encode_writes(binding.escrowed), Authorization.encode_identity(binding.policy),
      Authorization.encode_requirement(binding.requirement)}, status}
  end

  # Terminal version 2 ASK receipts and their request lines, built directly as
  # the Approval tests build full states: even lines released (their release
  # records already pruned at the watermark), odd lines stale and still open.
  defp approval_lines(count, issued) do
    facts_digest = Values.digest(context().facts)

    entries =
      for n <- 1..count do
        operation_id = "line-#{n}"
        identity = {"tenant-1", "actor-1", operation_id}
        binding = line_binding(operation_id)
        key = {Values.approval_owner(identity), operation_id, "human", 1, 1}
        released = rem(n, 2) == 0

        receipt = %{
          origin: 2,
          identity: identity,
          descriptor: {"checked/write", 1, @hash},
          canonical_digest: :crypto.hash(:sha256, operation_id),
          facts_digest: facts_digest,
          outcome:
            if(released,
              do: {:completed, %{revision: 1, response: {:record, [{"accepted", true}]}}},
              else: {:conflict, :stale_revision}
            ),
          issued_at_ms: issued,
          item: nil,
          ask: {binding.requirement, Values.digest(binding)}
        }

        status = if released, do: :ApprReleased, else: :ApprOpen
        {{identity, receipt}, request_entry(key, binding, status)}
      end

    {Map.new(entries, &elem(&1, 0)), Enum.map(entries, &elem(&1, 1))}
  end

  defp exercise_approval_room(store) do
    descriptor = %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)
    w = 100_000

    assert {:completed, %{revision: 1}} =
             run(handle, "setup", "resource-1", 0, %{"value" => "ready"}, w)

    for n <- 1..2 do
      operation_id = "line-#{n}"
      binding = line_binding(operation_id)

      key =
        {Values.approval_owner({"tenant-1", "actor-1", operation_id}), operation_id, "human", 1, 1}

      assert {:ok, state} =
               Approval.apply_event(
                 Approval.new(),
                 {:requested, %{key: key, binding: binding, status: :open}}
               )

      assert state.cure == {:ApprState, [request_entry(key, binding, :ApprOpen)], [], [], [], []}
    end

    {receipts, requests} = approval_lines(65_536, w - 1_000)
    base = projection!(store)

    full = %{
      base
      | receipts: Map.merge(base.receipts, receipts),
        approval: %Approval.State{cure: {:ApprState, requests, [], [], [], []}}
    }

    put_checkpoint!(store, full)
    Probe.reset(store)

    # The next ASK would hit the full Approval state: the call compacts first
    # (a marker gives the compacted checkpoint a new anchor), reloads and admits.
    assert {:approval_pending, %{key: key}} = ask(handle, "ask-new", "resource-1", 1, w)

    assert [{:append, :committed}, {:append, :committed}] =
             for({:append, _} = call <- Probe.calls(store), do: call)

    assert store_head(store) == %{revision: 3, low_water: 0}
    assert %{sequence: 1} = checkpoint_at(store, 1)
    assert %{sequence: 2} = checkpoint_at(store, 2)
    assert {:ok, %{checkpoint: 3, low_water: 3}} = CheckedCommand.maintain(handle, "tenant-1", w)
    assert checkpoint_at(store, 1) == :absent
    assert checkpoint_at(store, 2) == :absent
    assert %{sequence: 3} = checkpoint_at(store, 3)

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert {:approval_pending, %{key: ^key}} = result(handle, "ask-new")
    reopened = projection!(store)
    assert map_size(reopened.receipts) == 2
    assert [%{key: ^key, status: :open}] = Approval.inspect_state(reopened.approval).requests
    assert {:unknown, :not_observed} = result(handle, "line-2")
    assert {:completed, %{revision: 2}} = approve(handle, "ask-new", key, "resource-1", w + 5)
  end

  defp exercise_lines_retired(store) do
    handle = scenario_handle(store, %{window_ms: 100, max_skew_ms: 0, checkpoint_rows: 8})

    for n <- 1..60 do
      now = 1_000 + n * 20
      resource = "r-#{n}"
      assert {:approval_pending, %{key: key}} = ask(handle, "ask-#{n}", resource, 0, now)

      if rem(n, 2) == 0 do
        assert {:completed, %{revision: 1}} = approve(handle, "ask-#{n}", key, resource, now)
      else
        assert {:completed, %{revision: 1}} =
                 run(handle, "write-#{n}", resource, 0, %{"value" => "ready"}, now)

        assert {:conflict, :stale_revision} = approve(handle, "ask-#{n}", key, resource, now)
      end

      projection = projection!(store)
      lines = Approval.inspect_state(projection.approval).requests
      asks = for {identity, receipt} <- projection.receipts, ask_line?(receipt), do: identity
      assert length(lines) == length(asks)
      assert length(asks) <= 12
    end

    assert {:ok, %{checkpoint: checkpoint, low_water: checkpoint}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_000 + 61 * 20 + 100)

    projection = projection!(store)
    assert projection.receipts == %{}

    assert Approval.inspect_state(projection.approval) ==
             %{requests: [], consents: [], releases: [], consumed: [], revoked: []}
  end

  defp exercise_cut(store) do
    descriptor = %{window_ms: 1_000_000, max_skew_ms: 10, checkpoint_rows: 3}
    handle = scenario_handle(store, descriptor)

    for n <- 1..5 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "op-#{n}", "r", n - 1, %{"value" => "v#{n}"}, 1_000 + n)
    end

    assert %{sequence: 3} = latest_checkpoint(store)

    # The cut: the sixth command commits, and its cadence cycle cannot write
    # the checkpoint.
    Probe.fault(store, :put_checkpoint)

    assert {:completed, %{revision: 6}} =
             run(handle, "op-6", "r", 5, %{"value" => "v6"}, 1_006)

    assert %{sequence: 3} = latest_checkpoint(store)
    cut = projection!(store)
    assert cut.anchor == 3 and cut.revision == 6

    decisions = fn handle ->
      [
        read_resource(handle, "r"),
        run(handle, "op-6", "r", 5, %{"value" => "v6"}, 1_006),
        run(handle, "op-6", "r", 5, %{"value" => "changed"}, 1_006),
        run(handle, "ahead", "r", 6, %{"value" => "x"}, 1_006, issued: 1_017)
        | Enum.map(1..6, &result(handle, "op-#{&1}"))
      ]
    end

    before = decisions.(handle)

    assert {:ok, %{checkpoint: 6, low_water: 6}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_006)

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    compacted = projection!(store)
    assert compacted.anchor == 6
    fields = [:resources, :receipts, :approval, :watermark, :removal, :window, :revision, :digest]
    assert Map.take(cut, fields) == Map.take(compacted, fields)
    assert decisions.(handle) == before
  end

  defp exercise_thousand_resources(store) do
    descriptor = %{window_ms: 1_000_000, max_skew_ms: 10, checkpoint_rows: 64}
    handle = scenario_handle(store, descriptor)
    notify = scenario_handle(store, Map.put(descriptor, :outbox, "notify"))

    for n <- 1..1_000 do
      assert {:completed, %{revision: 1}} =
               run(handle, "create-#{n}", "r-#{n}", 0, %{"value" => "v#{n}"}, 1_000 + n)
    end

    assert {:completed, %{revision: 2}} = run(notify, "write-1", "r-1", 1, %{"value" => "w"}, 2_001)

    assert {:completed, %{revision: removal, response: {:record, [{"removed", true}]}}} =
             run(notify, "remove-500", "r-500", 1, %{"remove" => true}, 2_002)

    assert removal == store_head(store).revision
    assert {:ok, %{revision: ^removal, fields: %{}}} = read_resource(notify, "r-500")

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "v499"}}}} =
             read_resource(notify, "r-499")

    projection = projection!(store)
    assert map_size(projection.resources) == 999
    refute Map.has_key?(projection.resources, "r-500")
    assert projection.removal == removal

    assert {:ok, [write_item, removal_item]} = Elzoo.Outbox.pending(store, stream(), 8)

    assert write_item.payload ==
             Jason.encode!(%{
               "type" => "checked_command",
               "version" => 1,
               "tenant" => "tenant-1",
               "actor" => "actor-1",
               "operation_id" => "write-1",
               "resource" => "r-1",
               "revision" => 2
             })

    assert Jason.decode!(removal_item.payload) == %{
             "type" => "checked_command_removal",
             "version" => 1,
             "tenant" => "tenant-1",
             "actor" => "actor-1",
             "operation_id" => "remove-500",
             "resource" => "r-500",
             "revision" => removal
           }

    assert {:ok, %{checkpoint: checkpoint}} = CheckedCommand.maintain(notify, "tenant-1", 2_002)
    assert checkpoint == removal
    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert {:ok, %{revision: ^removal, fields: %{}}} = read_resource(handle, "r-500")
    assert map_size(projection!(store).resources) == 999
  end

  defp exercise_removal_staleness(store) do
    descriptor = %{window_ms: 1_000_000, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)
    now = 1_000
    assert {:completed, %{revision: 1}} = run(handle, "c1", "r1", 0, %{"value" => "a"}, now)
    assert {:completed, %{revision: 2}} = run(handle, "c2", "r1", 1, %{"value" => "b"}, now)
    assert {:ok, %{revision: read_before}} = read_resource(handle, "r1")
    assert {:ok, %{revision: absent_before}} = read_resource(handle, "r2")

    assert {:completed, %{revision: 3}} =
             run(handle, "rm1", "r1", read_before, %{"remove" => true}, now)

    assert {:ok, %{revision: 3, fields: %{}}} = read_resource(handle, "r1")

    # Revisions read before the removal are stale against the absent resource,
    # the recreated one and a create of another resource.
    assert {:conflict, :stale_revision} =
             run(handle, "s1", "r1", read_before, %{"value" => "x"}, now)

    assert {:completed, %{revision: 4}} = run(handle, "c3", "r1", 3, %{"value" => "c"}, now)

    assert {:conflict, :stale_revision} =
             run(handle, "s2", "r1", read_before, %{"value" => "y"}, now)

    assert {:conflict, :stale_revision} =
             run(handle, "s3", "r2", absent_before, %{"value" => "z"}, now)

    assert {:ok, %{revision: 4, fields: %{"state" => {:text, "c"}}}} = read_resource(handle, "r1")
    assert {:ok, %{revision: 3, fields: %{}}} = read_resource(handle, "r2")

    # A new version 2 identity cannot write the reserved field as an ordinary
    # field, and a removal names only the requested resource.
    reserved = fn _snapshot, request, _facts ->
      {:ok, [Values.removal_write(request.resource)], {:record, [{"accepted", true}]}}
    end

    elsewhere = fn _snapshot, _request, _facts ->
      {:ok, [{:remove, "elsewhere"}], {:record, [{"accepted", true}]}}
    end

    for {name, prepare} <- [{"reserved", reserved}, {"elsewhere", elsewhere}] do
      variant = scenario_handle(store, descriptor, prepare)

      assert {:refused, :domain_failure} =
               run(variant, name, "r3", 3, %{"remove" => true}, now)

      assert {:refused, :domain_failure} = result(handle, name)
    end

    assert {:ok, %{revision: 3, fields: %{}}} = read_resource(handle, "r3")

    # A pending ASK of version 1 origin with that write releases it as a field
    # write, and replay keeps it a field write.
    legacy_tenant = "tenant-legacy"
    writes = [Values.removal_write("doc")]
    record = v1_record(legacy_tenant, "legacy-ask", "doc", 0, :ask, writes)
    assert 1 == append_v1!(store, legacy_tenant, [{record, false}])
    {:approval_pending, %{key: key}} = record.outcome
    legacy = scenario_handle(store, descriptor, reserved)

    assert {:completed, %{revision: 1}} =
             approve(legacy, "legacy-ask", key, "doc", now, tenant: legacy_tenant, own: writes)

    field_write = %{revision: 1, fields: %{"$checked_command.remove" => true}}
    assert {:ok, read} = read_resource(legacy, "doc", legacy_tenant)
    assert Map.take(read, [:revision, :fields]) == field_write
    [_ask_row, release_row] = stream_rows(store, legacy_tenant)
    assert release_row.schema_version == 2
    {:ok, release} = CheckedCommand.Codec.decode_record(release_row.payload)
    assert release.delta == {"doc", 0, 1, writes} and release.issued_at_ms == nil

    store = Probe.reopen(store)
    legacy = scenario_handle(store, descriptor, reserved)
    assert {:ok, read} = read_resource(legacy, "doc", legacy_tenant)
    assert Map.take(read, [:revision, :fields]) == field_write
    assert {:ok, _} = CheckedCommand.maintain(legacy, legacy_tenant, now)
    assert {:ok, read} = read_resource(legacy, "doc", legacy_tenant)
    assert Map.take(read, [:revision, :fields]) == field_write
  end

  defp exercise_retries(store) do
    descriptor = %{window_ms: 100, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)

    assert {:completed, %{revision: 1}} =
             first = run(handle, "retry", "r", 0, %{"value" => "a"}, 1_000)

    assert {:approval_pending, %{key: old_key}} = ask(handle, "old-ask", "ro", 0, 1_000)
    assert {:completed, %{revision: 1}} = approve(handle, "old-ask", old_key, "ro", 1_005)
    head = store_head(store)

    # Inside the window: the first result, no second effect; changed bytes
    # (the issuance included) are an identity conflict.
    assert first == run(handle, "retry", "r", 0, %{"value" => "a"}, 1_050, issued: 1_000)

    assert {:conflict, :identity} =
             run(handle, "retry", "r", 0, %{"value" => "b"}, 1_050, issued: 1_000)

    assert {:conflict, :identity} =
             run(handle, "retry", "r", 0, %{"value" => "a"}, 1_050, issued: 1_001)

    # Issued more than max_skew_ms ahead of E = 1_050; E + max_skew_ms passes.
    assert {:refused, :issued_in_future} =
             run(handle, "future", "r", 1, %{"value" => "f"}, 1_050, issued: 1_061)

    assert {:unknown, :not_observed} = result(handle, "future")
    assert store_head(store) == head

    assert {:completed, %{revision: 2}} =
             run(handle, "edge", "r", 1, %{"value" => "e"}, 1_050, issued: 1_060)

    assert {:approval_pending, %{key: key}} = ask(handle, "bind", "rb", 0, 1_060)
    assert {:completed, %{revision: 1}} = released = approve(handle, "bind", key, "rb", 1_060)

    # Time passes: a marker advances W to 1_110 and evicts the receipts issued
    # at 1_000; retention passes every row, so "bind" is read from the checkpoint.
    assert {:ok, %{checkpoint: checkpoint, low_water: checkpoint}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_110)

    head = store_head(store)
    assert head.low_water == head.revision
    assert {:unknown, :not_observed} = result(handle, "retry")

    assert {:refused, :expired} =
             run(handle, "retry", "r", 0, %{"value" => "a"}, 1_110, issued: 1_000)

    assert :not_found = approve(handle, "old-ask", old_key, "ro", 1_110)

    assert {:completed, %{revision: 2}} =
             run(handle, "edge", "r", 1, %{"value" => "e"}, 1_110, issued: 1_060)

    assert store_head(store) == head

    other_descriptor = Map.put(descriptor, :content_hash, :binary.copy(<<8>>, 32))
    other = scenario_handle(store, other_descriptor)
    assert {:release_refused, :binding_mismatch} = approve(other, "bind", key, "rb", 1_110)
    east = {:record, [{"region", {:text, "east"}}]}

    assert {:release_refused, :binding_mismatch} =
             approve(handle, "bind", key, "rb", 1_110, context: [facts: east])

    assert released == approve(handle, "bind", key, "rb", 1_110)
    assert store_head(store) == head

    # The skew boundary: W = 200, window_ms = 100, max_skew_ms = 10.
    tenant = "tenant-skew"
    assert {:completed, _} = run(handle, "early", "s", 0, %{"value" => "e"}, 99, tenant: tenant)

    assert {:completed, _} =
             run(handle, "late", "s", 1, %{"value" => "l"}, 200, tenant: tenant, issued: 150)

    assert {:ok, _} = CheckedCommand.maintain(handle, tenant, 200)
    assert {:unknown, :not_observed} = result(handle, "early", tenant)
    skew_head = store_head(store, tenant)

    assert {:refused, :expired} =
             run(handle, "early", "s", 0, %{"value" => "e"}, 190, tenant: tenant, issued: 99)

    assert {:refused, :clock_behind} =
             run(handle, "early", "s", 0, %{"value" => "e"}, 189, tenant: tenant, issued: 99)

    assert {:error, :clock_behind} = CheckedCommand.maintain(handle, tenant, 189)
    assert store_head(store, tenant) == skew_head
  end

  defp exercise_pending_ask_survives(store) do
    compacting = scenario_handle(store, %{window_ms: 100, max_skew_ms: 0, checkpoint_rows: 4})
    control = scenario_handle(store, %{window_ms: 100, max_skew_ms: 0, checkpoint_rows: 1_024})

    [compacted, kept] =
      for {handle, tenant, compact} <- [
            {compacting, "tenant-a", true},
            {control, "tenant-b", false}
          ] do
        assert {:approval_pending, %{key: key}} =
                 ask(handle, "pending", "r-ask", 0, 1_000, tenant: tenant)

        for n <- 1..20 do
          assert {:completed, _} =
                   run(handle, "other-#{n}", "r-other", n - 1, %{"value" => "v"}, 1_000 + n * 20,
                     tenant: tenant
                   )
        end

        if compact do
          assert {:ok, %{low_water: low_water}} = CheckedCommand.maintain(handle, tenant, 1_500)
          assert low_water > 1
          assert {:unknown, :not_observed} = result(handle, "other-1", tenant)
        end

        assert {:approval_pending, %{key: ^key}} = result(handle, "pending", tenant)
        released = approve(handle, "pending", key, "r-ask", 1_500, tenant: tenant)
        {:ok, resource} = read_resource(handle, "r-ask", tenant)
        {released, Map.delete(resource, :tenant)}
      end

    assert {{:completed, %{revision: 1}}, _resource} = compacted
    assert compacted == kept
  end

  defp exercise_pinned_item(store) do
    descriptor = %{window_ms: 100, max_skew_ms: 0, checkpoint_rows: 1_024}
    plain = scenario_handle(store, descriptor)
    notify = scenario_handle(store, Map.put(descriptor, :outbox, "notify"))

    for n <- 1..3 do
      assert {:completed, _} = run(plain, "before-#{n}", "r", n - 1, %{"value" => "v"}, 1_000 + n)
    end

    assert {:completed, %{revision: 4}} = run(notify, "pinned", "r", 3, %{"value" => "v"}, 1_010)

    for n <- 1..2 do
      assert {:completed, _} = run(plain, "after-#{n}", "r", 3 + n, %{"value" => "v"}, 1_020 + n)
    end

    # The pending item at S = 4 stops retention at 3; its expired receipt stays readable.
    assert {:ok, %{checkpoint: checkpoint, low_water: 3}} =
             CheckedCommand.maintain(plain, "tenant-1", 2_000)

    assert {:completed, %{revision: 4}} = result(plain, "pinned")
    assert {:unknown, :not_observed} = result(plain, "before-1")

    # Acknowledged without another command append: the receipt goes and
    # low_water advances.
    assert [%{sequence: 4}] = ack_all(store)

    assert {:ok, %{checkpoint: anchor, low_water: anchor}} =
             CheckedCommand.maintain(plain, "tenant-1", 2_000)

    assert anchor == checkpoint + 1
    store = Probe.reopen(store)
    plain = scenario_handle(store, descriptor)
    assert {:unknown, :not_observed} = result(plain, "pinned")
    assert store_head(store) == %{revision: anchor, low_water: anchor}
  end

  defp exercise_ack_retained_item(store) do
    descriptor = %{window_ms: 100, max_skew_ms: 0, checkpoint_rows: 1_024, outbox: "notify"}
    handle = scenario_handle(store, descriptor)
    assert {:completed, %{revision: 1}} = run(handle, "acked", "r", 0, %{"value" => "v"}, 1_000)
    [item] = ack_all(store)

    # Confirmed retention removes the acknowledged item while its receipt is live.
    assert {:ok, %{checkpoint: 1, low_water: 1}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_000)

    assert {:ok, :absent} = Elzoo.DurableLog.Store.read(store, :read_ack, [item.idempotency_key])
    assert {:completed, %{revision: 1}} = result(handle, "acked")

    # An item whose row reads absent above low_water (a lost row) proves nothing.
    assert {:completed, %{revision: 2}} = run(handle, "lost", "r", 1, %{"value" => "v"}, 1_010)
    {:ok, [lost]} = Elzoo.Outbox.pending(store, stream(), 8)
    Probe.hide_ack(store, lost.idempotency_key)

    assert {:ok, %{low_water: 1}} = CheckedCommand.maintain(handle, "tenant-1", 1_200)
    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert {:unknown, :not_observed} = result(handle, "acked")
    assert {:completed, %{revision: 2}} = result(handle, "lost")

    Probe.unhide_ack(store, lost.idempotency_key)
    assert [_lost] = ack_all(store)

    assert {:ok, %{checkpoint: anchor, low_water: anchor}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_200)

    assert {:unknown, :not_observed} = result(handle, "lost")
  end

  defp exercise_window_changed(store) do
    descriptor = %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)
    assert {:approval_pending, %{key: key}} = ask(handle, "ask", "r", 0, 1_000)
    assert {:completed, _} = run(handle, "write", "w", 0, %{"value" => "v"}, 1_000)
    assert {:ok, _} = CheckedCommand.maintain(handle, "tenant-1", 1_000)
    head = store_head(store)
    checkpoint = latest_checkpoint(store)

    for change <- [%{window_ms: 2_000}, %{max_skew_ms: 11}] do
      other = scenario_handle(store, Map.merge(descriptor, change))
      Probe.reset(store)
      assert {:refused, :window_changed} = run(other, "new", "n", 0, %{"value" => "v"}, 1_000)
      assert {:refused, :window_changed} = run(other, "write", "w", 0, %{"value" => "v"}, 1_000)
      assert {:release_refused, :window_changed} = approve(other, "ask", key, "r", 1_000)
      assert {:error, :window_changed} = CheckedCommand.maintain(other, "tenant-1", 1_000)
      assert store_head(store) == head
      assert latest_checkpoint(store) == checkpoint

      assert [] =
               for(
                 {operation, _} = call <- Probe.calls(store),
                 operation in [:append, :put_checkpoint, :retain, :ack],
                 do: call
               )
    end

    # A new stream takes the other values.
    other = scenario_handle(store, Map.put(descriptor, :window_ms, 2_000))
    assert {:completed, _} = run(other, "new", "n", 0, %{"value" => "v"}, 1_000, tenant: "tenant-2")
  end

  defp exercise_races(store) do
    parent = self()
    descriptor = %{window_ms: 1_000_000, max_skew_ms: 10, checkpoint_rows: 1_024}

    prepare = fn _snapshot, request, _facts ->
      if Process.get(:checked_command_barrier) == nil do
        Process.put(:checked_command_barrier, true)
        send(parent, {:prepared, request.operation_id, self()})

        receive do
          :continue -> :ok
        after
          10_000 -> :ok
        end
      end

      {:ok, scenario_writes(request.resource, request.payload), {:record, [{"accepted", true}]}}
    end

    racing = scenario_handle(store, descriptor, prepare)
    handle = scenario_handle(store, descriptor)

    # At the same expected head exactly one append wins; the loser reloads and
    # commits a later, separately valid row.
    tasks =
      for name <- ["race-a", "race-b"] do
        Task.async(fn -> run(racing, name, "r-" <> name, 0, %{"value" => "v"}, 1_000) end)
      end

    pids =
      for _ <- 1..2 do
        assert_receive {:prepared, _operation, pid}, 10_000
        pid
      end

    Probe.reset(store)
    Enum.each(pids, &send(&1, :continue))

    assert [{:completed, %{revision: 1}}, {:completed, %{revision: 1}}] =
             Enum.map(tasks, &Task.await(&1, 20_000))

    assert [:committed, :committed, :conflict] =
             Enum.sort(for {:append, outcome} <- Probe.calls(store), do: outcome)

    assert store_head(store) == %{revision: 2, low_water: 0}

    # At the same checkpoint key only one insert wins; at the same expected
    # low_water only one advancing retain wins; the losing cycle is contended.
    barrier(store, :put_checkpoint, parent)

    tasks =
      for _ <- 1..2, do: Task.async(fn -> CheckedCommand.maintain(handle, "tenant-1", 1_000) end)

    pids = arrivals(:put_checkpoint, 2)
    Probe.unhook(store, :put_checkpoint)
    Probe.reset(store)
    Enum.each(pids, &send(&1, :go))
    results = Enum.map(tasks, &Task.await(&1, 20_000))

    assert Enum.sort(results) ==
             Enum.sort([{:ok, %{checkpoint: 2, low_water: 2}}, {:error, :contended}])

    calls = Probe.calls(store)

    assert Enum.sort(for {:put_checkpoint, outcome} <- calls, do: outcome) == [
             :committed,
             :conflict
           ]

    assert Enum.sort(for {:retain, outcome} <- calls, do: outcome) == [:committed, :conflict]

    # Both cycles reuse one committed checkpoint and race on retention alone.
    assert {:completed, %{revision: 2}} =
             run(handle, "after-race", "r-race-a", 1, %{"value" => "w"}, 1_000)

    Probe.fault(store, :retain)
    assert {:error, :storage} = CheckedCommand.maintain(handle, "tenant-1", 1_000)
    assert %{sequence: 3} = checkpoint_at(store, 3)
    assert store_head(store) == %{revision: 3, low_water: 2}
    barrier(store, :retain, parent)

    tasks =
      for _ <- 1..2, do: Task.async(fn -> CheckedCommand.maintain(handle, "tenant-1", 1_000) end)

    pids = arrivals(:retain, 2)
    Probe.unhook(store, :retain)
    Probe.reset(store)
    Enum.each(pids, &send(&1, :go))
    results = Enum.map(tasks, &Task.await(&1, 20_000))

    assert Enum.sort(results) ==
             Enum.sort([{:ok, %{checkpoint: 3, low_water: 3}}, {:error, :contended}])

    calls = Probe.calls(store)
    assert [] = for({:put_checkpoint, _} = call <- calls, do: call)
    assert Enum.sort(for {:retain, outcome} <- calls, do: outcome) == [:committed, :conflict]

    # An append and maintenance on an earlier confirmed anchor both succeed.
    assert {:completed, %{revision: 3}} =
             run(handle, "before-anchor", "r-race-a", 2, %{"value" => "x"}, 1_000)

    barrier(store, :put_checkpoint, parent)
    task = Task.async(fn -> CheckedCommand.maintain(handle, "tenant-1", 1_000) end)
    [pid] = arrivals(:put_checkpoint, 1)
    Probe.unhook(store, :put_checkpoint)

    assert {:completed, %{revision: 4}} =
             run(handle, "beside-anchor", "r-race-a", 3, %{"value" => "y"}, 1_000)

    send(pid, :go)
    assert {:ok, %{checkpoint: 4, low_water: 4}} = Task.await(task, 20_000)

    # Reopened: every mutation once, none lost.
    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert store_head(store) == %{revision: 5, low_water: 4}

    assert {:ok, %{revision: 4, fields: %{"state" => {:text, "y"}}}} =
             read_resource(handle, "r-race-a")

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "v"}}}} =
             read_resource(handle, "r-race-b")

    for {operation, revision} <- [
          {"race-a", 1},
          {"race-b", 1},
          {"after-race", 2},
          {"before-anchor", 3},
          {"beside-anchor", 4}
        ] do
      assert {:completed, %{revision: ^revision}} = result(handle, operation)
    end

    assert %{anchor: 4, revision: 5} = projection!(store)
  end

  defp exercise_budget_after_ack(store) do
    descriptor = %{window_ms: 100, max_skew_ms: 0, checkpoint_rows: 1_024, outbox: "notify"}
    handle = scenario_handle(store, descriptor)

    fill = fn name, n, width, now ->
      run(handle, name, "big-" <> name, 0, %{"fill" => <<?a + rem(n, 26)>>, "width" => width}, now)
    end

    # Large resources fill the live-state budget; every receipt keeps a pending item.
    refused_at =
      Enum.find(1..64, fn n ->
        case fill.("fill-#{n}", n, 4_000, 1_000 + 50 * n) do
          {:completed, %{revision: 1}} -> false
          {:refused, :capacity} -> true
        end
      end)

    assert is_integer(refused_at) and refused_at > 4
    w = 1_000 + 50 * (refused_at - 1)
    head = store_head(store)
    assert %{sequence: anchor} = checkpoint_at(store, head.revision)
    assert anchor == head.revision

    # The ack makes fill-1's expired receipt evictable at the occupied anchor;
    # the projection changes but still cannot hold a wider resource.
    {:ok, [first | rest]} = Elzoo.Outbox.pending(store, stream(), 100)
    assert {:committed, _} = Elzoo.Outbox.ack(store, first.idempotency_key, first.nonce)
    Probe.reset(store)
    assert {:refused, :capacity} = fill.("final", 0, 4_060, w)
    assert [:committed] = for({:append, outcome} <- Probe.calls(store), do: outcome)
    assert store_head(store).revision == head.revision + 1

    {:ok, marker, _head} =
      Elzoo.DurableLog.Store.read(store, :read_at, [stream(), head.revision + 1])

    assert marker.kind == "checked_command_maintenance"
    assert {:ok, ^rest} = Elzoo.Outbox.pending(store, stream(), 100)
    assert {:ok, %{revision: 0, fields: %{}}} = read_resource(handle, "big-final")
    assert {:unknown, :not_observed} = result(handle, "final")
    assert {:unknown, :not_observed} = result(handle, "fill-1")
    assert {:completed, %{revision: 1}} = result(handle, "fill-2")
  end

  defp exercise_time_frees_room(store, tenant, via) do
    descriptor = %{window_ms: 1_000, max_skew_ms: 0, checkpoint_rows: 32}
    handle = scenario_handle(store, descriptor)

    pad = fn handle, name, revision, now, issued ->
      run(handle, name, "counter", revision, %{"value" => "v", "pad" => true}, now,
        tenant: tenant,
        issued: issued
      )
    end

    # Receipts with 8 KB responses fill the budget; none has expired.
    refused_at =
      Enum.find(1..1_000, fn n ->
        case pad.(handle, "pad-#{n}", n - 1, 10_000 + n, 10_000 + n) do
          {:completed, %{revision: ^n}} -> false
          {:refused, :capacity} -> true
        end
      end)

    assert is_integer(refused_at) and refused_at > 100
    last = refused_at - 1
    head = store_head(store, tenant)
    early = 10_000 + refused_at + 10
    assert {:refused, :capacity} = pad.(handle, "still-early", last, early, early)
    assert store_head(store, tenant) == head

    # Once the clock passes their expiry, one marker advances W and evicts them.
    late = 10_000 + last + 1_000
    Probe.reset(store)

    if via == :maintain do
      assert {:ok, %{checkpoint: checkpoint}} = CheckedCommand.maintain(handle, tenant, late)
      assert checkpoint == head.revision + 1
    end

    assert {:completed, %{revision: ^refused_at}} = pad.(handle, "after", last, late, late)
    assert [:committed, :committed] = for({:append, outcome} <- Probe.calls(store), do: outcome)
    assert store_head(store, tenant).revision == head.revision + 2
    assert projection!(store, tenant).watermark == late

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert {:unknown, :not_observed} = result(handle, "pad-1", tenant)
    assert {:refused, :expired} = pad.(handle, "pad-1", 0, late, 10_001)
    assert {:completed, %{revision: ^refused_at}} = result(handle, "after", tenant)
    assert {:completed, %{revision: ^refused_at}} = pad.(handle, "after", last, late, late)
    assert {:conflict, :stale_revision} = pad.(handle, "stale", last, late, late)
  end

  defp exercise_pinned_checkpoints(store) do
    descriptor = %{window_ms: 1_000_000, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)
    notify = scenario_handle(store, Map.put(descriptor, :outbox, "notify"))
    assert {:completed, %{revision: 1}} = run(handle, "first", "r", 0, %{"value" => "a"}, 1_000)
    assert {:completed, %{revision: 2}} = run(notify, "pinned", "r", 1, %{"value" => "b"}, 1_000)

    # Each cycle at its own anchor: a committed command between cycles.
    anchors =
      for n <- 1..3 do
        assert {:completed, _} =
                 run(handle, "between-#{n}", "r", 1 + n, %{"value" => "c#{n}"}, 1_000)

        assert {:ok, %{checkpoint: checkpoint, low_water: 1}} =
                 CheckedCommand.maintain(handle, "tenant-1", 1_000)

        assert checkpoint == 2 + n
        checkpoint
      end

    for checkpoint <- anchors,
        do: assert(%{sequence: ^checkpoint} = checkpoint_at(store, checkpoint))

    assert [%{sequence: 2}] = ack_all(store)

    assert {:ok, %{checkpoint: 5, low_water: 5}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_000)

    assert checkpoint_at(store, 3) == :absent
    assert checkpoint_at(store, 4) == :absent
    assert %{sequence: 5} = checkpoint_at(store, 5)

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert {:ok, %{revision: 5, fields: %{"state" => {:text, "c3"}}}} = read_resource(handle, "r")

    for {operation, revision} <- [{"first", 1}, {"pinned", 2}, {"between-1", 3}, {"between-3", 5}] do
      assert {:completed, %{revision: ^revision}} = result(handle, operation)
    end

    assert {:completed, %{revision: 6}} = run(handle, "next", "r", 5, %{"value" => "d"}, 1_000)
  end

  defp update_receipt(projection, operation_id, fun) do
    identity = {"tenant-1", "actor-1", operation_id}
    %{projection | receipts: Map.update!(projection.receipts, identity, fun)}
  end

  defp update_cure(projection, fun),
    do: %{projection | approval: %Approval.State{cure: fun.(projection.approval.cure)}}

  defp update_requests(projection, fun),
    do:
      update_cure(projection, fn {:ApprState, requests, consents, releases, consumed, revoked} ->
        {:ApprState, fun.(requests), consents, releases, consumed, revoked}
      end)

  defp exercise_checkpoint_use(store) do
    descriptor = %{window_ms: 1_000_000, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)
    notify = scenario_handle(store, Map.put(descriptor, :outbox, "notify"))

    # The pending item at sequence 1 keeps low_water at 0, so a load without a
    # usable checkpoint replays the whole stream.
    assert {:completed, _} = run(notify, "pin", "pin", 0, %{"value" => "pin"}, 1_000)
    assert {:approval_pending, _} = ask(handle, "ask-open", "r-open", 0, 1_000)
    assert {:approval_pending, %{key: key}} = ask(handle, "ask-done", "r-done", 0, 1_000)
    assert {:completed, _} = approve(handle, "ask-done", key, "r-done", 1_000)
    assert {:completed, _} = run(handle, "write", "r", 0, %{"value" => "true"}, 1_000)
    truth = read_resource(handle, "r")
    assert {:ok, %{fields: %{"state" => {:text, "true"}}}} = truth

    forge = fn projection ->
      forged = %{revision: 1, fields: %{"state" => {:text, "forged"}}}
      %{projection | resources: Map.put(projection.resources, "r", forged)}
    end

    tampers = [
      tenant: &%{&1 | tenant: "tenant-2"},
      witness: &%{&1 | digest: :crypto.hash(:sha256, "another anchor row")},
      resource_beyond_anchor:
        &%{
          &1
          | resources:
              Map.put(&1.resources, "x", %{
                revision: &1.revision + 1,
                fields: %{"state" => {:text, "x"}}
              })
        },
      removal_beyond_anchor: &%{&1 | removal: &1.revision + 1},
      pending_key:
        &update_receipt(&1, "ask-open", fn receipt ->
          {:approval_pending, pending} = receipt.outcome
          %{receipt | outcome: {:approval_pending, %{pending | key: put_elem(pending.key, 4, 2)}}}
        end),
      terminal_digest:
        &update_receipt(&1, "write", fn receipt -> %{receipt | canonical_digest: <<0::248>>} end),
      terminal_ask_digest:
        &update_receipt(&1, "ask-done", fn %{ask: {requirement, _digest}} = receipt ->
          %{receipt | ask: {requirement, <<0::256>>}}
        end),
      watermark_past_evidence: &%{&1 | watermark: 10_000_000},
      consent: &update_cure(&1, fn cure -> put_elem(cure, 2, [:consent]) end),
      revoked:
        &update_cure(&1, fn cure -> put_elem(cure, 5, [{:ApprEvidenceKey, ~c"v", ~c"e"}]) end),
      consumed_dropped: &update_cure(&1, fn cure -> put_elem(cure, 4, []) end),
      release_dropped: &update_cure(&1, fn cure -> put_elem(cure, 3, []) end),
      released_line_open:
        &update_requests(&1, fn rs -> Enum.map(rs, fn r -> put_elem(r, 3, :ApprOpen) end) end),
      open_line_released:
        &update_requests(&1, fn rs -> Enum.map(rs, fn r -> put_elem(r, 3, :ApprReleased) end) end),
      missing_line: &update_requests(&1, fn [_first | rest] -> rest end),
      extra_line:
        &update_requests(&1, fn [{:ApprRequest, {:ApprKey, run, _aid, n, v, r}, b, s} | _] = rs ->
          rs ++ [{:ApprRequest, {:ApprKey, run, ~c"ask-other", n, v, r}, b, s}]
        end),
      binding_changed:
        &update_requests(&1, fn rs ->
          Enum.map(rs, fn {:ApprRequest, k,
                           {:ApprBinding, a, es, {:AuthPolicyIdentity, _id, v, h}, rq}, s} ->
            {:ApprRequest, k, {:ApprBinding, a, es, {:AuthPolicyIdentity, ~c"other", v, h}, rq}, s}
          end)
        end),
      non_canonical_entry:
        &update_requests(&1, fn [{:ApprRequest, {:ApprKey, run, aid, n, v, r}, b, s} | rest] ->
          [{:ApprRequest, {:ApprKey, :binary.list_to_bin(run), aid, n, v, r}, b, s} | rest]
        end)
    ]

    tampers
    |> Enum.with_index(1)
    |> Enum.each(fn {{name, tamper}, n} ->
      assert {:completed, %{revision: ^n}} =
               run(handle, "advance-#{n}", "advance", n - 1, %{"value" => "#{name}"}, 1_000)

      put_checkpoint!(store, tamper.(forge.(projection!(store))))
      assert truth == read_resource(handle, "r"), "the #{name} checkpoint was used"
    end)

    # Another checkpoint version is never read.
    n = length(tampers) + 1

    assert {:completed, _} =
             run(handle, "advance-#{n}", "advance", n - 1, %{"value" => "v3"}, 1_000)

    put_checkpoint!(store, forge.(projection!(store)), 3)
    assert truth == read_resource(handle, "r")

    # Control: the same forgery in a valid checkpoint is used (it is self-contained).
    assert {:completed, _} =
             run(handle, "advance-#{n + 1}", "advance", n, %{"value" => "ok"}, 1_000)

    put_checkpoint!(store, forge.(projection!(store)))
    assert {:ok, %{fields: %{"state" => {:text, "forged"}}}} = read_resource(handle, "r")

    # A pruned stream whose newest checkpoint is not usable fails closed.
    assert [_pin] = ack_all(store)

    assert {:completed, _} =
             run(handle, "advance-#{n + 2}", "advance", n + 1, %{"value" => "end"}, 1_000)

    unusable = put_checkpoint!(store, %{projection!(store) | tenant: "tenant-2"})
    nonce = :crypto.strong_rand_bytes(16)
    through = unusable.sequence

    assert {:committed, ^through} =
             Elzoo.DurableLog.Store.write(
               store,
               :retain,
               [stream(), 0, through, nonce],
               LogCodec.receipt(:retain, stream(), 0, through, nonce)
             )

    assert {:unknown, :unresolved} = read_resource(handle, "r")
    assert {:unknown, :unresolved} = result(handle, "write")
    assert {:unknown, :unresolved} = run(handle, "after-prune", "r", 1, %{"value" => "x"}, 1_000)
    assert {:error, :unresolved} = CheckedCommand.maintain(handle, "tenant-1", 1_000)
  end

  defp exercise_v1_migration(store) do
    records = [
      {v1_record("tenant-1", "legacy-write", "resource-1", 0, :write), true},
      {v1_record("tenant-1", "legacy-gate", "resource-1", 1, :gate), false},
      {v1_record("tenant-1", "legacy-deny", "resource-1", 1, :deny), false},
      {v1_record("tenant-1", "legacy-ask", "resource-2", 0, :ask), false}
    ]

    assert 4 == append_v1!(store, "tenant-1", records)
    [{write, _}, {gate, _}, {deny, _}, {ask_record, _}] = records
    descriptor = %{window_ms: 100, max_skew_ms: 10, checkpoint_rows: 1_024}
    handle = scenario_handle(store, descriptor)

    # Exact retries return the version 1 results whatever the issuance: a
    # version 1 identity compares its version 1 canonical bytes.
    legacy = fn name, resource, expected, issued ->
      run(handle, name, resource, expected, %{"value" => "ready"}, 1_000, issued: issued)
    end

    assert legacy.("legacy-write", "resource-1", 0, 5) == write.outcome
    assert legacy.("legacy-gate", "resource-1", 1, 900) == gate.outcome
    assert legacy.("legacy-deny", "resource-1", 1, 1_000) == deny.outcome

    assert {:conflict, :identity} =
             run(handle, "legacy-write", "resource-1", 0, %{"value" => "changed"}, 1_000)

    # The pending ASK releases with a version 2 row; the item acknowledges;
    # version 2 commands follow.
    {:approval_pending, %{key: key}} = ask_record.outcome
    assert {:approval_pending, %{key: ^key}} = result(handle, "legacy-ask")

    assert {:completed, %{revision: 1}} =
             released = approve(handle, "legacy-ask", key, "resource-2", 1_000)

    assert [%{sequence: 1}] = ack_all(store)

    assert {:completed, %{revision: 2}} =
             run(handle, "v2-write", "resource-1", 1, %{"value" => "next"}, 1_000)

    # Long after the window: version 1 receipts (the ASK released by a
    # version 2 row included) are never evicted.
    assert {:ok, _} = CheckedCommand.maintain(handle, "tenant-1", 1_000_000)
    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert result(handle, "legacy-write") == write.outcome
    assert result(handle, "legacy-gate") == gate.outcome
    assert result(handle, "legacy-deny") == deny.outcome
    assert result(handle, "legacy-ask") == released
    assert {:unknown, :not_observed} = result(handle, "v2-write")

    assert released ==
             run(handle, "legacy-ask", "resource-2", 0, %{"value" => "ready"}, 1_000_000,
               issued: 1,
               context: [policy: policy(:ask)]
             )

    assert {:conflict, :identity} =
             run(handle, "legacy-ask", "resource-2", 1, %{"value" => "ready"}, 1_000_000)

    assert {:ok, %{revision: 2}} = read_resource(handle, "resource-1")

    # A version 1 ASK released by version 1 code has released_at = context.now
    # while version 1 rows keep W = 0. Maintaining before any version 2 row
    # (W = 0 < released_at) writes a valid checkpoint and retains through head 2.
    v1_rel_tenant = "tenant-v1-released"
    v1_ask = v1_record(v1_rel_tenant, "legacy-released-ask", "resource-1", 0, :ask)
    v1_rel = v1_release_record(v1_ask, "resource-1", 0, 5_000)
    assert 2 == append_v1!(store, v1_rel_tenant, [{v1_ask, false}, {v1_rel, true}])
    assert [%{sequence: 2}] = ack_all(store, v1_rel_tenant)

    assert {:ok, %{checkpoint: 2, low_water: 2}} =
             CheckedCommand.maintain(handle, v1_rel_tenant, 100)

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert result(handle, "legacy-released-ask", v1_rel_tenant) == v1_rel.outcome

    assert {:ok, %{revision: 1, fields: %{"state" => {:text, "ready"}}}} =
             read_resource(handle, "resource-1", v1_rel_tenant)

    # Mixed stream: a version 1 ASK released at 5_000 followed by a version 2
    # write whose now (1_000) is below the version 1 released_at keeps a valid
    # checkpoint across maintenance, retention, and reopen.
    mixed_tenant = "tenant-v1-mixed"
    mixed_ask = v1_record(mixed_tenant, "legacy-mixed-ask", "resource-1", 0, :ask)
    mixed_rel = v1_release_record(mixed_ask, "resource-1", 0, 5_000)
    assert 2 == append_v1!(store, mixed_tenant, [{mixed_ask, false}, {mixed_rel, true}])
    assert [%{sequence: 2}] = ack_all(store, mixed_tenant)

    assert {:completed, %{revision: 2}} =
             mixed_v2 =
             run(handle, "mixed-v2-write", "resource-1", 1, %{"value" => "next"}, 1_000,
               tenant: mixed_tenant
             )

    assert {:ok, %{checkpoint: 3, low_water: 3}} =
             CheckedCommand.maintain(handle, mixed_tenant, 1_000)

    store = Probe.reopen(store)
    handle = scenario_handle(store, descriptor)
    assert result(handle, "legacy-mixed-ask", mixed_tenant) == mixed_rel.outcome
    assert result(handle, "mixed-v2-write", mixed_tenant) == mixed_v2

    assert {:ok, %{revision: 2, fields: %{"state" => {:text, "next"}}}} =
             read_resource(handle, "resource-1", mixed_tenant)

    # Maximum-size legacy retry: v1 canonical bytes fit 65_536 while adding
    # issued_at_ms makes v2 canonical exceed 65_536. Retrying the v1 identity
    # returns its retained outcome, while a new command at that payload refuses.
    max_tenant = "tenant-v1-maxsize"

    base_pairs =
      for i <- 1..16,
          do: {"k#{String.pad_leading(Integer.to_string(i), 2, "0")}", String.duplicate("a", 4_000)}

    base_payload = Map.new([{"value", "ready"} | base_pairs])
    facts = {:record, [{"region", {:text, "west"}}]}
    descriptor_id = {"checked/write", 1, @hash}

    probe_payload = Map.put(base_payload, "pad", String.duplicate("p", 512))
    {:ok, probe_portable} = Values.json_payload(probe_payload)

    {:ok, probe_v1} =
      CheckedCommand.Codec.canonical_request(
        max_tenant,
        "actor-1",
        "legacy-max",
        descriptor_id,
        "resource-1",
        0,
        probe_portable,
        facts
      )

    pad_len = 512 + (65_536 - byte_size(probe_v1))
    assert pad_len > 0 and pad_len <= 4_096
    max_payload = Map.put(base_payload, "pad", String.duplicate("p", pad_len))
    {:ok, max_portable} = Values.json_payload(max_payload)

    {:ok, max_v1_canonical} =
      CheckedCommand.Codec.canonical_request(
        max_tenant,
        "actor-1",
        "legacy-max",
        descriptor_id,
        "resource-1",
        0,
        max_portable,
        facts
      )

    assert byte_size(max_v1_canonical) == 65_536

    assert {:error, :too_large} =
             CheckedCommand.Codec.canonical_request(
               max_tenant,
               "actor-1",
               "legacy-max",
               descriptor_id,
               "resource-1",
               0,
               max_portable,
               facts,
               1_000
             )

    max_writes = scenario_writes("resource-1", %{"value" => "ready"})
    max_response = {:record, [{"accepted", true}]}

    max_proposal = %{
      tenant: max_tenant,
      resource: "resource-1",
      action_id: "legacy-max",
      payload: max_portable,
      writes: max_writes,
      proposer: "actor-1",
      effect_class: "publish"
    }

    max_auth = %{proposer: "actor-1", effect_class: "publish", own: max_writes, parent: :none}
    {:ok, max_decision} = Authorization.decide(policy(), max_proposal, max_auth)

    max_v1_rec = %{
      identity: {max_tenant, "actor-1", "legacy-max"},
      descriptor: descriptor_id,
      canonical: max_v1_canonical,
      canonical_digest: :crypto.hash(:sha256, max_v1_canonical),
      resource: "resource-1",
      expected_revision: 0,
      payload: max_payload,
      portable_payload: max_portable,
      facts: facts,
      prepared: {max_writes, max_response},
      mutation_binding:
        CheckedCommand.Codec.mutation_binding(max_v1_canonical, max_writes, max_response),
      decision: max_decision,
      outcome: {:completed, %{revision: 1, response: max_response}},
      delta: {"resource-1", 0, 1, max_writes},
      approval_events: []
    }

    assert 1 == append_v1!(store, max_tenant, [{max_v1_rec, false}])

    assert max_v1_rec.outcome ==
             run(handle, "legacy-max", "resource-1", 0, max_payload, 1_000, tenant: max_tenant)

    assert {:refused, :invalid_request} =
             run(handle, "fresh-max", "resource-1", 1, max_payload, 1_000, tenant: max_tenant)
  end

  defp exercise_explicit_retention(store) do
    # 1. Direct cadence crossing: steps 1-4 only, low_water stays 0 until maintain/3.
    direct = "tenant-explicit-direct"
    descriptor = %{window_ms: 100, max_skew_ms: 10, checkpoint_rows: 4, outbox: "notify"}
    handle = scenario_handle(store, descriptor)

    for n <- 1..2 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "d-#{n}", "r", n - 1, %{"value" => "v#{n}"}, 99, tenant: direct)

      assert [_] = ack_all(store, direct)
    end

    assert {:completed, %{revision: 3}} =
             run(handle, "d-3", "r", 2, %{"value" => "v3"}, 200, tenant: direct)

    assert [_] = ack_all(store, direct)
    assert store_head(store, direct) == %{revision: 3, low_water: 0}

    assert {:completed, %{revision: 4}} =
             run(handle, "d-4", "r", 3, %{"value" => "v4"}, 200, tenant: direct)

    assert %{sequence: 4} = latest_checkpoint(store, direct)
    assert store_head(store, direct) == %{revision: 4, low_water: 0}
    assert {:unknown, :not_observed} = result(handle, "d-1", direct)
    assert {:unknown, :not_observed} = result(handle, "d-2", direct)
    assert {:completed, %{revision: 3}} = result(handle, "d-3", direct)
    assert {:completed, %{revision: 4}} = result(handle, "d-4", direct)

    assert {:refused, :expired} =
             run(handle, "d-1", "r", 0, %{"value" => "v1"}, 190, tenant: direct, issued: 99)

    assert :not_found =
             approve(
               handle,
               "d-1",
               {Values.approval_owner({direct, "actor-1", "d-1"}), "d-1", "human", 1, 1},
               "r",
               190,
               tenant: direct
             )

    assert {:refused, :clock_behind} =
             run(handle, "d-1", "r", 0, %{"value" => "v1"}, 189, tenant: direct, issued: 99)

    assert [_] = ack_all(store, direct)

    assert {:ok, %{checkpoint: 4, low_water: 4}} =
             CheckedCommand.maintain(handle, direct, 200)

    reopened_direct = scenario_handle(Probe.reopen(store), descriptor)

    assert {:ok, %{revision: 4, fields: %{"state" => {:text, "v4"}}}} =
             read_resource(reopened_direct, "r", direct)

    assert {:completed, %{revision: 4}} = result(reopened_direct, "d-4", direct)

    # 2. Lost first reply -> exact positive confirmation runs the same cadence
    # without retention; unconfirmed/superseded outcomes never trigger cadence.
    confirm_tenant = "tenant-explicit-confirm"

    for n <- 1..2 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "c-#{n}", "r", n - 1, %{"value" => "v#{n}"}, 99, tenant: confirm_tenant)

      assert [_] = ack_all(store, confirm_tenant)
    end

    assert {:completed, %{revision: 3}} =
             run(handle, "c-3", "r", 2, %{"value" => "v3"}, 200, tenant: confirm_tenant)

    assert [_] = ack_all(store, confirm_tenant)
    Probe.reset(store)
    Probe.reply_loss(store, :append)

    assert {:completed, %{revision: 4}} =
             run(handle, "c-4", "r", 3, %{"value" => "v4"}, 200, tenant: confirm_tenant)

    assert [{:append, :indeterminate}] =
             for({:append, _} = call <- Probe.calls(store), do: call)

    assert %{sequence: 4} = latest_checkpoint(store, confirm_tenant)
    assert store_head(store, confirm_tenant) == %{revision: 4, low_water: 0}
    assert {:unknown, :not_observed} = result(handle, "c-1", confirm_tenant)
    assert {:unknown, :not_observed} = result(handle, "c-2", confirm_tenant)
    assert {:completed, %{revision: 3}} = result(handle, "c-3", confirm_tenant)
    assert {:completed, %{revision: 4}} = result(handle, "c-4", confirm_tenant)
    assert [_] = ack_all(store, confirm_tenant)

    assert {:ok, %{checkpoint: 4, low_water: 4}} =
             CheckedCommand.maintain(handle, confirm_tenant, 200)

    reopened_confirm = scenario_handle(Probe.reopen(store), descriptor)
    assert {:ok, %{revision: 4}} = read_resource(reopened_confirm, "r", confirm_tenant)

    # Unconfirmed (:unknown) and :superseded confirmation results do not run cadence.
    unknown_tenant = "tenant-explicit-unknown"
    small_handle = scenario_handle(store, Map.put(descriptor, :checkpoint_rows, 1))
    Probe.reset(store)
    Probe.fault(store, :append)
    Probe.fault(store, :read_at)

    assert {:unknown, :unresolved} =
             run(small_handle, "u-1", "r", 0, %{"value" => "u"}, 100, tenant: unknown_tenant)

    assert [] = for({:put_checkpoint, _} = call <- Probe.calls(store), do: call)

    superseded_tenant = "tenant-explicit-superseded"
    no_cp_handle = scenario_handle(store, Map.put(descriptor, :checkpoint_rows, 1_024))
    Probe.reset(store)

    Probe.hook(store, :append, fn _args ->
      Probe.unhook(store, :append)

      assert {:completed, %{revision: 1}} =
               run(no_cp_handle, "winner", "r", 0, %{"value" => "w"}, 100,
                 tenant: superseded_tenant
               )

      Probe.fault(store, :append)
    end)

    assert {:unknown, :not_observed} =
             run(small_handle, "loser", "r", 0, %{"value" => "l"}, 100, tenant: superseded_tenant)

    assert store_head(store, superseded_tenant) == %{revision: 1, low_water: 0}
    assert latest_checkpoint(store, superseded_tenant) == :none

    # 3. Pre-append room-making (no_room/6) runs steps 1-4 only (no retention).
    room_tenant = "tenant-explicit-room"

    room_handle =
      scenario_handle(store, %{
        window_ms: 100,
        max_skew_ms: 10,
        checkpoint_rows: 1_024,
        outbox: "notify"
      })

    pad = fn name, rev, now, issued ->
      run(room_handle, name, "counter", rev, %{"value" => "v", "pad" => true}, now,
        tenant: room_tenant,
        issued: issued
      )
    end

    refused_at =
      Enum.find(1..1_000, fn n ->
        case pad.("r-#{n}", n - 1, 99, 99) do
          {:completed, %{revision: ^n}} ->
            assert [_] = ack_all(store, room_tenant)
            false

          {:refused, :capacity} ->
            true
        end
      end)

    assert is_integer(refused_at) and refused_at > 100
    last = refused_at - 1
    assert store_head(store, room_tenant) == %{revision: last, low_water: 0}

    assert {:completed, %{revision: ^refused_at}} = pad.("r-after", last, 200, 200)
    assert %{sequence: anchor} = latest_checkpoint(store, room_tenant)
    assert anchor == last + 1
    assert store_head(store, room_tenant) == %{revision: refused_at + 1, low_water: 0}
    assert {:unknown, :not_observed} = result(room_handle, "r-1", room_tenant)
    assert {:completed, %{revision: ^refused_at}} = result(room_handle, "r-after", room_tenant)
    assert [_] = ack_all(store, room_tenant)

    expected_head = refused_at + 1

    assert {:ok, %{checkpoint: ^expected_head, low_water: ^expected_head}} =
             CheckedCommand.maintain(room_handle, room_tenant, 200)

    reopened_room =
      scenario_handle(Probe.reopen(store), %{
        window_ms: 100,
        max_skew_ms: 10,
        checkpoint_rows: 1_024,
        outbox: "notify"
      })

    assert {:ok, %{revision: ^refused_at}} = read_resource(reopened_room, "counter", room_tenant)
  end

  test "issuance, clock and time bounds of the descriptor and Store are enforced at the ingress" do
    {store, pid} = memory_store()
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    base = descriptor()

    for {key, value} <- [
          window_ms: 0,
          window_ms: 9_223_372_036_854_775_808,
          max_skew_ms: -1,
          checkpoint_rows: 0,
          checkpoint_rows: 1_025
        ] do
      assert {:error, :invalid_descriptor} = CheckedCommand.new(store, Map.put(base, key, value))
    end

    assert {:ok, _} =
             CheckedCommand.new(
               store,
               Map.merge(base, %{window_ms: 1, max_skew_ms: 0, checkpoint_rows: 1_024})
             )

    for {bytes, outcome} <- [{2_097_151, :error}, {2_097_152, :ok}] do
      limits = %{@limits | max_checkpoint_bytes: bytes}
      {:ok, small} = Memory.start_link(fold: fold(), limits: limits, append_visibility: :atomic)
      assert {^outcome, _} = CheckedCommand.new(Memory.store(small, %{fold: fold()}), base)
      GenServer.stop(small)
    end

    parent = self()

    prepare = fn _snapshot, request, _facts ->
      send(parent, {:prepare_request, request})

      {:ok, [%{target: request.resource, field: "state", value: {:text, "ready"}}],
       {:record, [{"accepted", true}]}}
    end

    {handle, _} = new_handle(store, prepare: prepare)
    max = 9_223_372_036_854_775_807

    for bad <- [Map.delete(context(), :now), context(now: -1), context(now: max + 1)] do
      assert {:unavailable, :context} = CheckedCommand.execute(handle, bad, request())
    end

    for bad <- [
          Map.delete(request(), :issued_at_ms),
          request(issued_at_ms: -1),
          request(issued_at_ms: max + 1)
        ] do
      assert {:refused, :invalid_request} = CheckedCommand.execute(handle, context(), bad)
    end

    assert {:refused, :issued_in_future} =
             CheckedCommand.execute(handle, context(), request(issued_at_ms: max))

    refute_receive {:prepare_request, _}
    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
    assert_receive {:prepare_request, prepared}

    assert prepared == %{
             operation_id: "operation-1",
             resource: "resource-1",
             expected_revision: 0,
             payload: %{"value" => "ready"}
           }

    assert {:error, :invalid_request} = CheckedCommand.maintain(handle, "", 1)
    assert {:error, :invalid_request} = CheckedCommand.maintain(handle, "tenant-1", -1)
    assert {:error, :invalid_request} = CheckedCommand.maintain(:handle, "tenant-1", 1)
    assert {:ok, %{checkpoint: 0, low_water: 0}} = CheckedCommand.maintain(handle, "tenant-2", 1)
  end

  defp pending_approval_lines(count, issued) do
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

  defp exercise_pending_approval_room(store) do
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

  defp exercise_concurrent_maintain_barrier(store) do
    descriptor = %{window_ms: 100, max_skew_ms: 10, checkpoint_rows: 4, outbox: "notify"}
    handle = scenario_handle(store, descriptor)

    assert {:completed, %{revision: 1}} =
             run(handle, "op-1", "r", 0, %{"value" => "v1"}, 50)

    assert [%{sequence: 1}] = ack_all(store)

    for n <- 2..3 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "op-#{n}", "r", n - 1, %{"value" => "v#{n}"}, 200)

      assert [%{sequence: ^n}] = ack_all(store)
    end

    parent = self()

    Probe.hook(store, :append, fn [_stream, expected, _records, _items] ->
      if expected == 3 do
        Probe.unhook(store, :append)
        send(parent, {:append_paused, self()})

        receive do
          :go -> :ok
        after
          10_000 -> :ok
        end
      end
    end)

    task = Task.async(fn -> run(handle, "op-4", "r", 3, %{"value" => "v4"}, 200) end)
    assert_receive {:append_paused, paused_pid}, 10_000

    # Concurrent maintain/3 evicts op-1 and retains rows 1..3 while op-4 holds
    # its pre-retention projection (low_water == 0, op-1 receipt present).
    assert {:ok, %{checkpoint: 3, low_water: 3}} = CheckedCommand.maintain(handle, "tenant-1", 200)
    assert {:unknown, :not_observed} = result(handle, "op-1")

    send(paused_pid, :go)
    assert {:completed, %{revision: 4}} = Task.await(task, 10_000)

    # op-4's after_commit cycle must never resurrect op-1.
    assert {:unknown, :not_observed} = result(handle, "op-1")
    reopened = scenario_handle(Probe.reopen(store), descriptor)
    assert {:unknown, :not_observed} = result(reopened, "op-1")
    assert {:refused, :expired} = run(reopened, "op-1", "r", 0, %{"value" => "v1"}, 200, issued: 50)
  end

  defp exercise_mid_cycle_maintain_barrier(store) do
    descriptor = %{window_ms: 100, max_skew_ms: 10, checkpoint_rows: 4, outbox: "notify"}
    handle = scenario_handle(store, descriptor)
    tenant_stream = stream()

    assert {:completed, %{revision: 1}} =
             run(handle, "op-1", "r", 0, %{"value" => "v1"}, 50)

    assert [%{sequence: 1, idempotency_key: key, nonce: nonce}] = ack_all(store)

    for n <- 2..3 do
      assert {:completed, %{revision: ^n}} =
               run(handle, "op-#{n}", "r", n - 1, %{"value" => "v#{n}"}, 200)

      assert [%{sequence: ^n}] = ack_all(store)
    end

    parent = self()

    task =
      Task.async(fn ->
        receive do
          :begin -> run(handle, "op-4", "r", 3, %{"value" => "v4"}, 200)
        after
          10_000 -> exit(:start_barrier_timeout)
        end
      end)

    caller = task.pid
    Probe.reset(store)
    Probe.observe(store, caller)

    Probe.hook(store, :read_ack, fn args ->
      if self() == caller and args == [key] do
        send(parent, {:automatic_read_ack, self(), :read_ack, args})

        receive do
          :go -> :ok
        after
          15_000 -> exit(:automatic_barrier_timeout)
        end
      end
    end)

    try do
      send(caller, :begin)
      assert_receive {:automatic_read_ack, ^caller, :read_ack, [^key]}, 10_000
      Probe.unhook(store, :read_ack)

      # Row four is committed, and the automatic cycle has already loaded the
      # projection against floor zero. Its blocked read_ack has not delegated.
      observations = Probe.observations(store)
      assert {:append, :committed} in Probe.calls(store)

      assert Enum.any?(observations, fn
               {^caller, :head, [^tenant_stream], {:ok, %{revision: 4, low_water: 0}}} -> true
               _ -> false
             end)

      refute Enum.any?(observations, fn {_, op, _, _} -> op == :read_ack end)
      assert store_head(store) == %{revision: 4, low_water: 0}
      assert :absent = checkpoint_at(store, 4)

      assert {:ok, %{idempotency_key: ^key, nonce: ^nonce, state: :acked}} =
               Elzoo.DurableLog.Store.read(store, :read_ack, [key])

      assert {:ok, [%{sequence: 4} = pending]} =
               Elzoo.Outbox.pending(store, tenant_stream, 10)

      assert {:ok, %{checkpoint: 4, low_water: 3}} =
               CheckedCommand.maintain(handle, "tenant-1", 200)

      assert Process.alive?(caller)
      assert store_head(store) == %{revision: 4, low_water: 3}
      assert %{sequence: 4} = checkpoint = latest_checkpoint(store)
      assert {:ok, :absent} = Elzoo.DurableLog.Store.read(store, :read_ack, [key])
      assert {:unknown, :not_observed} = result(handle, "op-1")
      assert {:ok, %{revision: 4}} = read_resource(handle, "r")
      assert {:ok, [^pending]} = Elzoo.Outbox.pending(store, tenant_stream, 10)

      # Isolate the stale automatic cycle's observations after the barrier.
      Probe.reset(store)
      Probe.observe(store, caller)
      send(caller, :go)
      assert {:completed, %{revision: 4}} = Task.await(task, 10_000)
      after_release = Probe.observations(store)
      calls = Probe.calls(store)

      refute Enum.any?(calls, fn call ->
               elem(call, 0) in [:read_checkpoint, :put_checkpoint, :append, :retain]
             end)

      assert [
               {^caller, :read_ack, [^key], {:ok, :absent}},
               {^caller, :head, [^tenant_stream], {:ok, %{revision: 4, low_water: 3}}},
               {^caller, :head, [^tenant_stream], {:ok, %{revision: 4, low_water: 3}}}
             ] =
               Enum.filter(after_release, fn {_, op, _, _} -> op in [:read_ack, :head] end)

      assert store_head(store) == %{revision: 4, low_water: 3}
      assert latest_checkpoint(store) == checkpoint
      assert {:completed, %{revision: 4}} = result(handle, "op-4")
      assert {:unknown, :not_observed} = result(handle, "op-1")
      assert {:ok, %{revision: 4}} = read_resource(handle, "r")
      assert {:ok, [^pending]} = Elzoo.Outbox.pending(store, tenant_stream, 10)

      reopened_store = Probe.reopen(store)
      reopened = scenario_handle(reopened_store, descriptor)
      assert {:unknown, :not_observed} = result(reopened, "op-1")

      assert {:refused, :expired} =
               run(reopened, "op-1", "r", 0, %{"value" => "v1"}, 200, issued: 50)

      assert [%{sequence: 4}] = ack_all(reopened_store)

      assert {:ok, %{checkpoint: 4, low_water: 4}} =
               CheckedCommand.maintain(reopened, "tenant-1", 200)

      assert {:completed, %{revision: 4}} = result(reopened, "op-4")
      assert {:unknown, :not_observed} = result(reopened, "op-1")
      assert {:ok, %{revision: 4}} = read_resource(reopened, "r")
    after
      Probe.unhook(store, :read_ack)
      send(caller, :go)
      if Process.alive?(caller), do: Task.shutdown(task, :brutal_kill)
    end
  end

  defp exercise_cold_beam_postgres(ctx) do
    store = probe_postgres(ctx)
    descriptor = %{window_ms: 1_000, max_skew_ms: 10, checkpoint_rows: 1_024, outbox: "notify"}
    handle = scenario_handle(store, descriptor)

    assert {:approval_pending, %{key: pending_key}} = ask(handle, "cold-pending", "r-1", 0, 1_000)
    assert {:approval_pending, %{key: rel_key}} = ask(handle, "cold-released", "r-2", 0, 1_000)
    assert {:completed, %{revision: 1}} = approve(handle, "cold-released", rel_key, "r-2", 1_000)
    assert [_] = ack_all(store)

    assert {:ok, %{checkpoint: 3, low_water: 3}} =
             CheckedCommand.maintain(handle, "tenant-1", 1_000)

    paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.uniq()

    script = """
    Enum.each([:logger, :telemetry, :decimal, :db_connection, :postgrex, :ecto, :ecto_sql, :jason, :cure], fn app ->
      _ = Application.ensure_all_started(app)
    end)

    Code.require_file(#{inspect(@sql_helper)})

    if Code.loaded?(Elzoo.Approval) or Code.loaded?(:"Cure.Elzoo.Approval") do
      raise "Elzoo.Approval was already loaded before cold checkpoint recovery"
    end

    {:ok, _repo} =
      Elzoo.DurableLog.TestRepo.start_link(
        url: Elzoo.DurableLog.PostgresHarness.database_url!(),
        pool_size: 2,
        log: false
      )

    fold = %{
      initial: %{},
      kinds: %{
        "checked_command" => :state_bearing,
        "checked_command_maintenance" => :state_bearing
      },
      versions: [1, 2],
      destinations: ["notify"],
      reduce: fn model, _sequence, _kind, _payload -> model end
    }

    limits = %{max_record_bytes: 1_048_576, max_batch_size: 1, max_checkpoint_bytes: 2_097_152}
    store = Elzoo.DurableLog.Postgres.store(Elzoo.DurableLog.TestRepo, prefix: #{inspect(ctx.prefix)}, fold: fold, limits: limits)

    {:ok, schema} = Elzoo.PayloadSchema.build(#{inspect(@port)}, %{})
    writes = [%{target: "r-2", field: "state", value: {:text, "after"}}]
    prepare = fn _snapshot, _request, _facts -> {:ok, writes, {:record, [{"accepted", true}]}} end
    gate = fn _frame, _ctx -> :allow end

    descriptor = %{
      id: "checked/write",
      version: 1,
      content_hash: #{inspect(@hash)},
      effect_class: "publish",
      port: #{inspect(@port)},
      schema: schema,
      prepare: prepare,
      gate: %{call: gate},
      approval: %{verifiers: ["command-reviewer"], max_age: 60_000},
      outbox: "notify",
      window_ms: 1_000,
      max_skew_ms: 10,
      checkpoint_rows: 1_024
    }

    {:ok, handle} = Elzoo.CheckedCommand.new(store, descriptor)
    scope = %{tenant: "tenant-1", actor: "actor-1"}
    expected_pending = #{inspect(pending_key)}
    {:approval_pending, %{key: ^expected_pending}} = Elzoo.CheckedCommand.result(handle, scope, {"tenant-1", "actor-1", "cold-pending"})
    {:completed, %{revision: 1}} = Elzoo.CheckedCommand.result(handle, scope, {"tenant-1", "actor-1", "cold-released"})
    {:ok, %{revision: 1}} = Elzoo.CheckedCommand.resource(handle, %{tenant: "tenant-1", actor: "actor-1", resources: ["r-2"]}, "r-2")

    {:ok, policy} = Elzoo.Authorization.validate_policy(#{inspect(policy())})

    exec_ctx = %{
      tenant: "tenant-1",
      actor: "actor-1",
      policy: policy,
      own: writes,
      parent: :none,
      facts: {:record, [{"region", {:text, "west"}}]},
      now: 1_000
    }

    exec_req = %{
      operation_id: "cold-after",
      resource: "r-2",
      expected_revision: 1,
      issued_at_ms: 1_000,
      payload: %{"value" => "after"}
    }

    {:completed, %{revision: 2}} = Elzoo.CheckedCommand.execute(handle, exec_ctx, exec_req)
    IO.puts("COLD_RECOVERY_OK=true")
    """

    args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]

    {output, status} =
      System.cmd("elixir", args,
        cd: File.cwd!(),
        stderr_to_stdout: true,
        env: [{"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
      )

    assert status == 0, output
    assert output =~ "COLD_RECOVERY_OK=true"
  end

  @tag timeout: 1_800_000
  test "Memory: 10,000 operations with expiring receipts and acknowledged items, then a bounded load" do
    exercise_ten_thousand(probe_memory(), "notify")
  end

  @tag :postgres
  @tag timeout: 1_800_000
  test "PostgreSQL: 10,000 operations with expiring receipts and no outbox, then a bounded load",
       ctx do
    exercise_ten_thousand(probe_postgres(ctx), nil)
  end

  @tag timeout: 900_000
  test "Memory: a checkpoint of 65,536 evictable ASK lines compacts before the next ASK" do
    exercise_approval_room(probe_memory(@large_limits))
  end

  @tag :postgres
  @tag timeout: 900_000
  test "PostgreSQL: a checkpoint of 65,536 evictable ASK lines compacts before the next ASK",
       ctx do
    exercise_approval_room(probe_postgres(ctx, @large_limits))
  end

  test "Memory: released and stale ASK lines are retired by each cycle" do
    exercise_lines_retired(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: released and stale ASK lines are retired by each cycle", ctx do
    exercise_lines_retired(probe_postgres(ctx))
  end

  test "Memory: a cut before the checkpoint replays to the same projection and decisions" do
    exercise_cut(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: a cut before the checkpoint replays to the same projection and decisions",
       ctx do
    exercise_cut(probe_postgres(ctx))
  end

  @tag timeout: 600_000
  test "Memory: 1,000 resources and a removal that reports the absent revision" do
    exercise_thousand_resources(probe_memory())
  end

  @tag :postgres
  @tag timeout: 600_000
  test "PostgreSQL: 1,000 resources and a removal that reports the absent revision", ctx do
    exercise_thousand_resources(probe_postgres(ctx))
  end

  test "Memory: removal staleness, the reserved field and a version 1 ASK field write" do
    exercise_removal_staleness(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: removal staleness, the reserved field and a version 1 ASK field write", ctx do
    exercise_removal_staleness(probe_postgres(ctx))
  end

  test "Memory: retries, eviction, binding checks from a checkpoint and the skew boundary" do
    exercise_retries(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: retries, eviction, binding checks from a checkpoint and the skew boundary",
       ctx do
    exercise_retries(probe_postgres(ctx))
  end

  test "Memory: a pending ASK survives checkpoints, eviction and retention" do
    exercise_pending_ask_survives(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: a pending ASK survives checkpoints, eviction and retention", ctx do
    exercise_pending_ask_survives(probe_postgres(ctx))
  end

  test "Memory: a pending item pins retention until its acknowledgement" do
    exercise_pinned_item(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: a pending item pins retention until its acknowledgement", ctx do
    exercise_pinned_item(probe_postgres(ctx))
  end

  test "Memory: retention of an acknowledged item while its receipt is live" do
    exercise_ack_retained_item(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: retention of an acknowledged item while its receipt is live", ctx do
    exercise_ack_retained_item(probe_postgres(ctx))
  end

  test "Memory: a changed window or skew is refused before any effect" do
    exercise_window_changed(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: a changed window or skew is refused before any effect", ctx do
    exercise_window_changed(probe_postgres(ctx))
  end

  test "Memory: append, checkpoint and retention races" do
    exercise_races(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: append, checkpoint and retention races", ctx do
    exercise_races(probe_postgres(ctx))
  end

  test "Memory: the live-state budget refuses after an ack at an occupied anchor" do
    exercise_budget_after_ack(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: the live-state budget refuses after an ack at an occupied anchor", ctx do
    exercise_budget_after_ack(probe_postgres(ctx))
  end

  @tag timeout: 600_000
  test "Memory: time alone frees room, through maintain/3 and through the next command" do
    store = probe_memory()
    exercise_time_frees_room(store, "tenant-maintain", :maintain)
    exercise_time_frees_room(store, "tenant-command", :command)
  end

  @tag :postgres
  @tag timeout: 600_000
  test "PostgreSQL: time alone frees room, through maintain/3 and through the next command",
       ctx do
    store = probe_postgres(ctx)
    exercise_time_frees_room(store, "tenant-maintain", :maintain)
    exercise_time_frees_room(store, "tenant-command", :command)
  end

  test "Memory: checkpoints above a pinned floor remain until retention advances" do
    exercise_pinned_checkpoints(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: checkpoints above a pinned floor remain until retention advances", ctx do
    exercise_pinned_checkpoints(probe_postgres(ctx))
  end

  test "Memory: an invalid or other-version checkpoint is never used" do
    exercise_checkpoint_use(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: an invalid or other-version checkpoint is never used", ctx do
    exercise_checkpoint_use(probe_postgres(ctx))
  end

  test "Memory: a version 1 stream loads, retries, releases and continues with version 2" do
    exercise_v1_migration(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: a version 1 stream loads, retries, releases and continues with version 2",
       ctx do
    exercise_v1_migration(probe_postgres(ctx))
  end

  @tag timeout: 600_000
  test "Memory: retention is explicit in maintain/3 across direct, confirmed and room cycles" do
    exercise_explicit_retention(probe_memory())
  end

  @tag :postgres
  @tag timeout: 600_000
  test "PostgreSQL: retention is explicit in maintain/3 across direct, confirmed and room cycles",
       ctx do
    exercise_explicit_retention(probe_postgres(ctx))
  end

  @tag timeout: 600_000
  test "Memory: 65,535 pending ASKs leave room to release and refuse the 65,536th" do
    exercise_pending_approval_room(probe_memory(%{@limits | max_checkpoint_bytes: 536_870_912}))
  end

  @tag :postgres
  @tag timeout: 600_000
  test "PostgreSQL: 65,535 pending ASKs leave room to release and refuse the 65,536th", ctx do
    exercise_pending_approval_room(
      probe_postgres(ctx, %{@limits | max_checkpoint_bytes: 536_870_912})
    )
  end

  test "Memory: automatic checkpoint after concurrent maintain/3 never resurrects an evicted receipt" do
    exercise_concurrent_maintain_barrier(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: automatic checkpoint after concurrent maintain/3 never resurrects an evicted receipt",
       ctx do
    exercise_concurrent_maintain_barrier(probe_postgres(ctx))
  end

  test "Memory: stale automatic checkpoint stops after concurrent mid-cycle retention" do
    exercise_mid_cycle_maintain_barrier(probe_memory())
  end

  @tag :postgres
  test "PostgreSQL: stale automatic checkpoint stops after concurrent mid-cycle retention", ctx do
    exercise_mid_cycle_maintain_barrier(probe_postgres(ctx))
  end

  @tag :postgres
  test "PostgreSQL: cold BEAM recovers a pruned Approval checkpoint without preloading Approval",
       ctx do
    exercise_cold_beam_postgres(ctx)
  end

  test "stream/1 and decode_stream/1 round-trip valid tenants and reject malformed/non-canonical inputs" do
    tenants = [
      "a",
      "tenant-1",
      String.duplicate("t", 128),
      "ténant-αβγ-✓"
    ]

    for tenant <- tenants do
      assert {:ok, stream} = CheckedCommand.stream(tenant)
      assert String.starts_with?(stream, "cc1:")
      assert byte_size(stream) <= 200
      assert {:ok, ^tenant} = CheckedCommand.decode_stream(stream)
    end

    for invalid_tenant <- [
          nil,
          123,
          :tenant,
          "",
          String.duplicate("x", 129),
          "bad\0tenant",
          <<0xFF, 0xFE>>
        ] do
      assert {:error, :invalid_request} = CheckedCommand.stream(invalid_tenant)
    end

    {:ok, valid_stream} = CheckedCommand.stream("tenant-1")
    "cc1:" <> valid_b64 = valid_stream

    # Padded Base64 of the exact same bytes must be rejected
    raw_bytes = Base.url_decode64!(valid_b64, padding: false)
    padded_b64 = Base.url_encode64(raw_bytes, padding: true)
    assert padded_b64 != valid_b64

    # Non-canonical trailing bits in the last Base64 sextet (for a length mod 3 != 0)
    {:ok, s_mod} = CheckedCommand.stream("ab")
    "cc1:" <> b64_mod = s_mod
    raw_mod = Base.url_decode64!(b64_mod, padding: false)
    assert rem(byte_size(raw_mod), 3) != 0
    last_char = binary_part(b64_mod, byte_size(b64_mod) - 1, 1)
    prefix_b64 = binary_part(b64_mod, 0, byte_size(b64_mod) - 1)
    # Flip the lowest unused bit in Base64url alphabet ("A" -> "B", etc.)
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    {idx, 1} = :binary.match(alphabet, last_char)
    tweaked_char = binary_part(alphabet, Bitwise.bxor(idx, 1), 1)
    non_canonical_b64 = "cc1:" <> prefix_b64 <> tweaked_char
    assert non_canonical_b64 != s_mod

    # Wrong tag, version, length mismatch, ETF bytes, oversized, non-canonical base64, invalid tenant
    encode_raw = fn raw ->
      "cc1:" <> Base.url_encode64(raw, padding: false)
    end

    # Legacy ETF stream encoding must now be rejected.
    legacy_etf_stream =
      encode_raw.(:erlang.term_to_binary({:cc, 1, "tenant-1"}, [:deterministic]))

    # Standard Base64 (+ or /) of a valid UTF-8 tenant instead of url-safe (- or _)
    valid_utf8_std_bytes = <<"cc", 1, 4::unsigned-big-16, "???>">>
    std_b64_stream = "cc1:" <> Base.encode64(valid_utf8_std_bytes, padding: false)
    assert String.contains?(std_b64_stream, ["+", "/"])

    # Trailing bytes after a valid deterministic stream frame
    trailing_bytes_stream = "cc1:" <> Base.url_encode64(raw_bytes <> <<0>>, padding: false)

    malformed = [
      nil,
      123,
      :stream,
      "",
      "cc1:",
      "cc2:" <> valid_b64,
      "other-stream",
      "cc1:" <> padded_b64,
      non_canonical_b64,
      std_b64_stream,
      trailing_bytes_stream,
      legacy_etf_stream,
      "cc1:" <> String.duplicate("A", 197),
      encode_raw.(<<"cc", 2, 8::16, "tenant-1">>),
      encode_raw.(<<"xx", 1, 8::16, "tenant-1">>),
      encode_raw.(<<"cc", 1, 9::16, "tenant-1">>),
      encode_raw.(<<"cc", 1, 0::16>>),
      encode_raw.(<<"cc", 1, 129::16, String.duplicate("x", 129)::binary>>),
      encode_raw.(<<"cc", 1, 10::16, "bad\0tenant">>),
      encode_raw.(<<"cc", 1, 2::16, 0xFF, 0xFE>>)
    ]

    for bad <- malformed do
      assert :error = CheckedCommand.decode_stream(bad), "expected :error for #{inspect(bad)}"
    end

    # Wave 2: Codec.encode_term/1 uses OTP-invariant EZC1 framing and Codec.decode_term/2 rejects
    # raw ETF, unknown atoms, non-canonical integers/maps, deep nesting, and trailing bytes.
    term = %{
      tuple: {:checked_command_maintenance, 1, 42},
      ints: [0, -1, 1, 9_007_199_254_740_991],
      bools: [true, false, nil],
      float: 2.5
    }

    encoded = CheckedCommand.Codec.encode_term(term)
    assert <<"EZC1", _::binary>> = encoded
    assert {:ok, ^term} = CheckedCommand.Codec.decode_term(encoded, 4_096)

    assert {:error, :invalid} =
             CheckedCommand.Codec.decode_term(
               :erlang.term_to_binary(term, [:deterministic]),
               4_096
             )

    assert {:error, :invalid} = CheckedCommand.Codec.decode_term(encoded <> <<0>>, 4_096)
    assert {:error, :invalid} = CheckedCommand.Codec.decode_term(<<"EZC1", 3, 0, 1, 42>>, 4_096)
    assert {:error, :invalid} = CheckedCommand.Codec.decode_term(<<"EZC1", 3, 0, 2, 0, 1>>, 4_096)
    assert {:error, :invalid} = CheckedCommand.Codec.decode_term(<<"EZC1", 5, 0x80, 0x00>>, 4_096)

    unknown_atom = "elzoo_cc_never_interned_wave2_atom_99"

    assert {:error, :invalid} =
             CheckedCommand.Codec.decode_term(
               <<"EZC1", 6, byte_size(unknown_atom), unknown_atom::binary>>,
               4_096
             )

    assert {:error, :invalid} =
             CheckedCommand.Codec.decode_term(<<"EZC1", 6, 3, "nil">>, 4_096)

    k_a = <<5, 1, "a">>
    k_b = <<5, 1, "b">>

    assert {:error, :invalid} =
             CheckedCommand.Codec.decode_term(
               <<"EZC1", 9, 2, k_b::binary, 0, k_a::binary, 0>>,
               4_096
             )

    assert {:error, :invalid} =
             CheckedCommand.Codec.decode_term(
               <<"EZC1", 9, 2, k_a::binary, 0, k_a::binary, 1>>,
               4_096
             )

    deep = Enum.reduce(1..70, <<0>>, fn _, acc -> <<8, 1, acc::binary>> end)
    assert {:error, :invalid} = CheckedCommand.Codec.decode_term(<<"EZC1", deep::binary>>, 4_096)

    # Wave 4: non-empty byte lists encode compactly under tag 11; non-canonical tag-8 byte lists
    # and empty tag-11 lists are rejected.
    bytes_list = [65, 66, 67]
    encoded_bytes = CheckedCommand.Codec.encode_term(bytes_list)
    assert encoded_bytes == <<"EZC1", 11, 3, 65, 66, 67>>
    assert {:ok, ^bytes_list} = CheckedCommand.Codec.decode_term(encoded_bytes, 4_096)

    assert {:error, :invalid} =
             CheckedCommand.Codec.decode_term(<<"EZC1", 8, 2, 10, 65, 10, 66>>, 4_096)

    assert {:error, :invalid} = CheckedCommand.Codec.decode_term(<<"EZC1", 11, 0>>, 4_096)
  end

  test "fold/0..1 and limits/0..1 validate options and construct a working Memory Store" do
    default_fold = CheckedCommand.fold()
    assert LogCodec.fold_valid?(default_fold)

    assert default_fold.kinds == %{
             "checked_command" => :state_bearing,
             "checked_command_maintenance" => :state_bearing
           }

    assert default_fold.versions == [1, 2]
    assert default_fold.destinations == []
    assert default_fold.initial == nil
    assert default_fold.reduce.(:state, "checked_command", 2, <<>>) == :state

    custom_fold = CheckedCommand.fold(destinations: ["command-notifications"])
    assert LogCodec.fold_valid?(custom_fold)
    assert custom_fold.destinations == ["command-notifications"]

    default_limits = CheckedCommand.limits()

    assert default_limits == %{
             max_record_bytes: 1_048_576,
             max_batch_size: 1,
             max_checkpoint_bytes: 2_097_152
           }

    custom_limits =
      CheckedCommand.limits(
        max_record_bytes: 2_097_152,
        max_batch_size: 4,
        max_checkpoint_bytes: 4_194_304
      )

    assert custom_limits == %{
             max_record_bytes: 2_097_152,
             max_batch_size: 4,
             max_checkpoint_bytes: 4_194_304
           }

    for bad_fold <- [
          :not_a_list,
          %{destinations: []},
          [unknown: true],
          [destinations: ["a"], destinations: ["b"]],
          [destinations: "not-a-list"],
          [destinations: [""]],
          [destinations: ["bad\0dest"]],
          [destinations: [<<0xFF>>]],
          [destinations: ["a" | "improper"]]
        ] do
      assert_raise ArgumentError, fn -> CheckedCommand.fold(bad_fold) end
    end

    for bad_limits <- [
          :not_a_list,
          %{},
          [unknown: 1],
          [max_batch_size: 1, max_batch_size: 2],
          [max_record_bytes: 1_048_575],
          [max_record_bytes: 9_223_372_036_854_775_808],
          [max_batch_size: 0],
          [max_batch_size: -1],
          [max_checkpoint_bytes: 2_097_151],
          [max_checkpoint_bytes: 9_223_372_036_854_775_808],
          [max_checkpoint_bytes: "2097152"]
        ] do
      assert_raise ArgumentError, fn -> CheckedCommand.limits(bad_limits) end
    end

    {:ok, pid} =
      Memory.start_link(
        fold: CheckedCommand.fold(destinations: ["notify"]),
        limits: CheckedCommand.limits(max_checkpoint_bytes: 2_097_152),
        append_visibility: :atomic
      )

    store = Memory.store(pid)
    {:ok, handle} = CheckedCommand.new(store, descriptor())

    assert {:ok, stream} = CheckedCommand.stream("tenant-1")
    assert {:ok, "tenant-1"} = CheckedCommand.decode_stream(stream)

    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
    assert {:ok, [item]} = Elzoo.Outbox.pending(store, stream, 10)
    assert item.stream == stream
    assert {:ok, [row], %{revision: 1}} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 10])
    assert row.stream == stream
    assert {:ok, %{checkpoint: 1, low_water: 0}} = CheckedCommand.maintain(handle, "tenant-1", 100)
  end

  @tag :postgres
  test "PostgreSQL: fold/1, limits/0, stream/1, and decode_stream/1 work end-to-end", ctx do
    store =
      Postgres.store(TestRepo,
        prefix: ctx.prefix,
        fold: CheckedCommand.fold(destinations: ["notify"]),
        limits: CheckedCommand.limits()
      )

    {:ok, handle} = CheckedCommand.new(store, descriptor())
    assert {:ok, stream} = CheckedCommand.stream("tenant-1")
    assert {:ok, "tenant-1"} = CheckedCommand.decode_stream(stream)

    assert {:completed, %{revision: 1}} = CheckedCommand.execute(handle, context(), request())
    assert {:ok, [item]} = Elzoo.Outbox.pending(store, stream, 10)
    assert item.stream == stream
    assert {:ok, [row], %{revision: 1}} = Elzoo.DurableLog.Store.read(store, :read, [stream, 1, 10])
    assert row.stream == stream
    assert {:ok, %{checkpoint: 1, low_water: 0}} = CheckedCommand.maintain(handle, "tenant-1", 100)
  end
end
