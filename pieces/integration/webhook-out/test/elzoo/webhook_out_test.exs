# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/webhook_out_test_helper.exs", __DIR__)

defmodule Elzoo.WebhookOutTest.LocalTcpAdapter do
  def run(req) do
    Req.Finch.run(req)
  end
end

defmodule Elzoo.WebhookOutTest do
  # Scenarios 1-13 of the ELZ-362 Contract on the worker's own PostgreSQL 19 database. The
  # receiver is a Req.Test function plug given through the transport Need behind a resolver
  # double or a loopback socket. Effect-intent owners run on the volatile Memory Store.
  use ExUnit.Case, async: false

  alias Elzoo.{DeadLetterStore, EgressPolicy, RetryTimeout, TenantIsolation, WebhookOut}
  alias Elzoo.DurableLog.Memory
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost

  alias Elzoo.WebhookOut.{
    AppRepo,
    CrashRepo,
    DownRepo,
    Harness,
    IsoRepo,
    Migration,
    OwnerRepo,
    RaceRepo,
    ShadowRepo,
    TestBinding
  }

  alias Elzoo.WebhookOut.Adapter

  @t0 1_800_000_000_000
  @public {93, 184, 215, 14}
  @host "hooks.example.com"
  @payload_secret "PAYLOAD-SECRET-q7"

  setup_all do
    %{role: role} = Harness.start_repos!()
    :ok = Harness.role_facts!(AppRepo, role)
    %{role: role, prefix: Harness.install!(role)}
  end

  setup %{prefix: p, role: role} do
    Harness.truncate!(p)
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0)
    env = :ets.new(:env, [:public, :set])
    reqs = :ets.new(:reqs, [:public, :ordered_set])
    secret = Harness.secret()
    :ets.insert(env, [{:secret, secret}, {:requests, 0}])

    ctx = %{
      prefix: p,
      role: role,
      clock: clock,
      env: env,
      reqs: reqs,
      secret: secret,
      owners: :ets.new(:owners, [:public, :set]),
      tasks: start_supervised!({Task.Supervisor, []}, id: :tasks)
    }

    respond(ctx, fn _n, headers, body ->
      if Harness.verify_signature(secret, headers, body), do: 200, else: 401
    end)

    {:ok, b} = hooks(ctx)
    %{ctx: ctx, b: b}
  end

  # ---------------------------------------------------------------- host doubles

  defp hooks(ctx, overrides \\ []) do
    {:ok, retry} = RetryTimeout.policy(max_attempts: 3, base_backoff_ms: 1000, max_backoff_ms: 8000)
    env = ctx.env
    clock = ctx.clock
    policy = EgressPolicy.policy(hosts: [@host], ports: [443])

    plug = fn conn ->
      body = IO.iodata_to_binary(Req.Test.raw_body(conn))
      n = :ets.update_counter(env, :requests, 1)

      :ets.insert(
        ctx.reqs,
        {n,
         %{
           method: conn.method,
           host: conn.host,
           path: conn.request_path,
           headers: conn.req_headers,
           body: body
         }}
      )

      [{_, fun}] = :ets.lookup(env, :respond)

      case fun.(n, conn.req_headers, body) do
        {:sleep, ms} ->
          Process.sleep(ms)
          Plug.Conn.send_resp(conn, 200, "")

        {:redirect, status} ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://#{@host}/moved")
          |> Plug.Conn.send_resp(status, "")

        status ->
          Plug.Conn.send_resp(conn, status, "receiver body")
      end
    end

    opts = [
      repo: AppRepo,
      prefix: ctx.prefix,
      policy: fn _tenant -> {:ok, policy} end,
      resolver: fn host ->
        case :ets.lookup(env, {:dns, host}) do
          [{_, answer}] -> {:ok, answer}
          [] -> {:ok, [@public]}
        end
      end,
      transport: fn target ->
        :ets.insert(env, {:target, target})
        {:ok, [plug: plug]}
      end,
      secrets: fn request ->
        grant = if :ets.member(env, :deny), do: :deny, else: request
        [{_, value}] = :ets.lookup(env, :secret)

        %{
          grant: grant,
          resolver: fn ref, scope ->
            {:ok, %{ref: ref, scope: scope, value: value, version: 1, expires_at_unix_ms: @t0 * 2}}
          end,
          clock: fn -> :atomics.get(clock, 1) end
        }
      end,
      clock: fn -> :atomics.get(clock, 1) end,
      retry: retry,
      max_tries: 3,
      send_timeout_ms: 2000,
      try_deadline_ms: 60_000,
      dead_letters: DeadLetterStore.new(repo: AppRepo, prefix: ctx.prefix),
      effect: %{binding: TestBinding, provider_account: "test:webhooks"}
    ]

    WebhookOut.new(Keyword.merge(opts, overrides))
  end

  # The receiver's answer to request n (counted from now).
  defp respond(ctx, fun), do: :ets.insert(ctx.env, {:respond, fun})

  defp script(ctx, statuses) do
    [{_, base}] = :ets.lookup(ctx.env, :requests)
    respond(ctx, fn n, _, _ -> Enum.at(statuses, n - base - 1, List.last(statuses)) end)
  end

  defp dns(ctx, answer), do: :ets.insert(ctx.env, {{:dns, @host}, answer})
  defp deny(ctx), do: :ets.insert(ctx.env, {:deny, true})
  defp allow(ctx), do: :ets.delete(ctx.env, :deny)
  defp tick(ctx, ms), do: :atomics.add(ctx.clock, 1, ms)
  defp now(ctx), do: :atomics.get(ctx.clock, 1)
  defp requests(ctx), do: ctx.reqs |> :ets.tab2list() |> Enum.map(&elem(&1, 1))

  defp endpoint(id, extra \\ %{}) do
    Map.merge(
      %{
        endpoint_id: id,
        url: "https://#{@host}/hooks/#{id}",
        secret_ref: %{ref: "hook-key", scope: "T1/hooks"},
        events: ["order.paid"],
        dedup: false
      },
      extra
    )
  end

  defp register(b, tenant \\ "T1", e), do: WebhookOut.register(b, tenant, e)

  defp enqueue(b, id, payload), do: enqueue(b, id, "order.paid", payload)
  defp enqueue(b, id, name, payload), do: enqueue_in(b, "T1", id, name, payload)

  defp enqueue_in(b, tenant, id, name, payload),
    do: WebhookOut.enqueue(b, tenant, %{event_id: id, name: name, payload: payload})

  defp claim(b, tenant \\ "T1", limit \\ 256),
    do: WebhookOut.claim_due(b, tenant, %{limit: limit, lease_ms: 1000})

  defp status(b, tenant \\ "T1", t), do: WebhookOut.status(b, tenant, %{delivery_id: id(t)})
  defp id(%{delivery_id: id}), do: id
  defp id(id), do: id

  defp record(b, t, attempt, fallback \\ nil), do: record_in(b, "T1", t, attempt, fallback)

  defp record_in(b, tenant, t, attempt, fallback),
    do:
      WebhookOut.record(b, tenant, %{
        delivery_id: t.delivery_id,
        try: t.try,
        attempt: attempt,
        fallback: fallback
      })

  # The host: the live owner of this intent key, or a new or recovered one over its stores.
  defp owner(ctx, b, admission, context \\ nil) do
    case :ets.lookup(ctx.owners, admission.key) do
      [{_, stores, pid}] ->
        if Process.alive?(pid), do: pid, else: start_owner(ctx, b, admission, stores, context)

      [] ->
        stores =
          for {fold, limits} <- [
                {Intent.fold(TestBinding), Intent.limits()},
                {StoreHost.fold(), StoreHost.limits()}
              ],
              do: start_supervised!({Memory, fold: fold, limits: limits}, id: make_ref())

        start_owner(ctx, b, admission, stores, context)
    end
  end

  defp start_owner(ctx, b, a, [memory, host] = stores, context) do
    {:ok, pid} =
      Intent.start_link(
        binding: TestBinding,
        identity: a.identity,
        arguments: a.arguments,
        deadline: a.deadline,
        clock: fn -> :atomics.get(ctx.clock, 1) end,
        store: Memory.store(memory),
        # :fresh grants only a new intent; a recovered intent stays read-only.
        host: {StoreHost, %{store: Memory.store(host), authorize: fn _, _ -> :fresh end}},
        task_supervisor: ctx.tasks,
        adapter_context: context || b,
        allow_volatile: true
      )

    :ets.insert(ctx.owners, {a.key, stores, pid})
    pid
  end

  # The host process and its in-flight send die.
  defp crash!(ctx, key) do
    [{_, _, pid}] = :ets.lookup(ctx.owners, key)
    for t <- Task.Supervisor.children(ctx.tasks), do: Process.exit(t, :kill)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    Harness.poll(fn -> not Process.alive?(pid) end)
  end

  defp settled(pid) do
    Harness.poll(fn -> :sys.get_state(pid).tasks == %{} end)
    Intent.status(pid)
  end

  # Start or recover the try's intent, :rearm when asked, :dispatch, wait for the task.
  defp send!(ctx, b, t, context \\ nil) do
    pid = owner(ctx, b, t.admission, context)
    if t.rearm, do: assert({:ok, _} = Intent.advance(pid, :rearm))
    assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
    settled(pid)
  end

  # One worker round: claim every due try, send it, record its result.
  defp round!(ctx, b) do
    {:ok, tries} = claim(b)

    Enum.map(tries, fn t ->
      st = send!(ctx, b, t)
      {t, record(b, t, st.attempts)}
    end)
  end

  defp observations(ctx),
    do: Harness.truth(ctx.prefix, "elzoo_webhook_observations", "try, attempt, result, applied")

  defp dead_letters(b, tenant \\ "T1") do
    {:ok, %{entries: entries}} =
      DeadLetterStore.list(b.dead_letters, tenant, %{source: "webhook-out", after: nil, limit: 100})

    entries
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # ---------------------------------------------------------------- 1

  describe "1: a signed delivery" do
    test "the receiver's Standard Webhooks check passes and the delivery is delivered", %{
      ctx: ctx,
      b: b
    } do
      assert {:ok, :applied} = register(b, endpoint("e1"))

      assert {:ok, %{deliveries: 1}} =
               enqueue(b, "evt-1", %{"order" => 7, "amount" => "1.00", "note" => @payload_secret})

      assert {:ok, [t]} = claim(b)
      # The delivery ID from its definition: SHA-256 of the canonical JSON of the two IDs.
      assert t.delivery_id == sha256(~s({"endpoint_id":"e1","event_id":"evt-1"}))
      assert %{endpoint_id: "e1", event_id: "evt-1", try: 1, rearm: false} = t

      assert t.admission.identity ==
               ["T1", "test:webhooks", "webhook-out", "post", t.delivery_id <> "/try/1"]

      assert t.admission.key == Elzoo.EffectIntent.Model.key(t.admission.identity)
      assert t.admission.deadline == @t0 + 60_000
      refute t.admission.arguments =~ @payload_secret
      assert t.admission.arguments =~ "payload_sha256"

      st = send!(ctx, b, t)
      assert {:Confirmed, 1} = st.phase
      assert {:ok, :applied} = record(b, t, 1)
      assert {:ok, %{state: :delivered, try: 1, dead_letter: :none}} = status(b, t)

      body = ~s({"amount":"1.00","note":"#{@payload_secret}","order":7})
      assert [req] = requests(ctx)
      assert %{method: "POST", host: @host, path: "/hooks/e1", body: ^body} = req
      assert Harness.header(req.headers, "webhook-id") == "evt-1"
      assert Harness.header(req.headers, "webhook-timestamp") == Integer.to_string(div(@t0, 1000))
      assert Harness.header(req.headers, "content-type") == "application/json"
      assert Harness.verify_signature(ctx.secret, req.headers, body)
      # A receiver holding another secret refuses the same request, as does a changed body.
      refute Harness.verify_signature(Harness.secret(), req.headers, body)
      refute Harness.verify_signature(ctx.secret, req.headers, body <> " ")
      # The transport Need got the egress-checked addresses to pin.
      assert [{:target, %{host: @host, port: 443, addresses: [@public]}}] =
               :ets.lookup(ctx.env, :target)

      assert [[1, 1, "delivered", true]] = observations(ctx)
    end
  end

  describe "final HTTP status" do
    for {code, outcome} <- [
          {200, "delivered"},
          {400, "failed:permanent"},
          {429, "failed:retryable"}
        ],
        ending <- [:stall, :close] do
      @tag :final_headers
      test "HTTP #{code} survives a #{ending} before the first body byte", %{ctx: ctx} do
        {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        {:ok, port} = :inet.port(listen)

        server =
          Task.async(fn ->
            {:ok, socket} = :gen_tcp.accept(listen, 5_000)
            _ = recv_http_request(socket, "")

            if unquote(ending) == :stall,
              do: :ok = :gen_tcp.send(socket, "HTTP/1.1 103 Early Hints\r\n\r\n")

            :ok =
              :gen_tcp.send(socket, "HTTP/1.1 #{unquote(code)} Test\r\nContent-Length: 5\r\n\r\n")

            case unquote(ending) do
              :close -> :gen_tcp.close(socket)
              :stall -> :gen_tcp.recv(socket, 0, 5_000)
            end
          end)

        {:ok, b} =
          hooks(ctx,
            send_timeout_ms: 1_500,
            transport: fn _ ->
              {:ok, [url: "http://127.0.0.1:#{port}"]}
            end
          )

        assert {:ok, :applied} = register(b, endpoint("headers"))
        assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-headers", %{"ok" => true})
        assert [{_, {:ok, :applied}}] = round!(ctx, b)
        assert [[1, 1, unquote(outcome), true]] = observations(ctx)
        assert Task.await(server) in [:ok, {:error, :closed}]
      end
    end
  end

  # ---------------------------------------------------------------- 2

  describe "2: egress" do
    test "a private address is refused at register/3 with nothing written", %{ctx: ctx, b: b} do
      dns(ctx, [{10, 0, 0, 1}])
      assert {:error, {:egress, :non_public_address}} = register(b, endpoint("e1"))
      dns(ctx, [@public, {127, 0, 0, 1}])
      assert {:error, {:egress, :non_public_address}} = register(b, endpoint("e1"))

      assert {:error, {:egress, :not_allowed}} =
               register(b, endpoint("e1", %{url: "https://other.example.com/x"}))

      assert {:error, {:egress, :scheme}} =
               register(b, endpoint("e1", %{url: "http://#{@host}/x"}))

      assert Harness.truth(ctx.prefix, "elzoo_webhook_endpoints") == []
    end

    test "a name that rebinds to a private address is refused at send, not sent", %{
      ctx: ctx,
      b: b
    } do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      dns(ctx, [{127, 0, 0, 1}])
      assert {:ok, [t]} = claim(b)
      st = send!(ctx, b, t)
      assert st.attempts == 1
      assert requests(ctx) == []
      assert [[1, 1, "not_sent:egress", false]] = observations(ctx)
      assert {:ok, :applied} = record(b, t, 1)
      due = now(ctx) + 1000

      assert {:ok, %{state: :pending, try: 1, due_at_ms: ^due, claimed_until_ms: nil}} =
               status(b, t)

      # Public again: the same try is sent after the delay, with a rearm.
      dns(ctx, [@public])
      tick(ctx, 1000)
      assert {:ok, [%{try: 1, rearm: true} = t2]} = claim(b)
      assert t2.admission == t.admission
      assert {:Confirmed, 2} = send!(ctx, b, t2).phase
      assert {:ok, :applied} = record(b, t2, 2)
      assert length(requests(ctx)) == 1
    end
  end

  # ---------------------------------------------------------------- 3

  describe "3: a crash after enqueue/3" do
    # Killing the Repo logs its pool's exit.
    @tag :capture_log
    test "leaves the deliveries due for the next claim", %{ctx: ctx, b: b} do
      pid = Harness.start!(CrashRepo, Harness.app_opts(ctx.role))
      {:ok, crashing} = hooks(ctx, repo: CrashRepo)
      assert {:ok, :applied} = register(crashing, endpoint("e1"))
      assert {:ok, :applied} = register(crashing, endpoint("e2"))
      assert {:ok, %{deliveries: 2}} = enqueue(crashing, "evt-1", %{"a" => 1})
      # The connection is dropped before any claim.
      Process.exit(pid, :kill)
      Harness.poll(fn -> not Process.alive?(pid) end)
      assert {:error, :unavailable} = claim(crashing)

      assert {:ok, tries} = claim(b)
      assert Enum.sort(Enum.map(tries, & &1.endpoint_id)) == ["e1", "e2"]
      assert Enum.all?(tries, &(&1.try == 1 and &1.event_id == "evt-1"))
    end
  end

  # ---------------------------------------------------------------- 4

  describe "4: leases" do
    test "a committed lease hides the row; after it the claim and the intent are equal and the recovered owner does not send",
         %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1", %{dedup: true}))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      assert {:ok, [t]} = claim(b)
      assert {:ok, []} = claim(b)
      lease = @t0 + 1000
      assert {:ok, %{claimed_until_ms: ^lease}} = status(b, t)

      # The send is in flight when the host dies: the receiver has the request, and no result
      # is stored.
      script(ctx, [{:sleep, 1500}])
      pid = owner(ctx, b, t.admission)
      assert {:ok, :dispatched} = Intent.advance(pid, :dispatch)
      Harness.poll(fn -> length(requests(ctx)) == 1 end)
      crash!(ctx, t.admission.key)
      assert observations(ctx) == []

      tick(ctx, 999)
      assert {:ok, []} = claim(b)
      tick(ctx, 1)
      assert {:ok, [t2]} = claim(b)
      assert t2.admission == t.admission and t2.try == 1 and not t2.rearm

      recovered = owner(ctx, b, t2.admission)
      refute Intent.status(recovered).active
      assert Intent.status(recovered).attempts == 1
      assert {:error, :read_only} = Intent.advance(recovered, :dispatch)
      assert {:error, :read_only} = Intent.advance(recovered, :rearm)
      Process.sleep(100)
      assert length(requests(ctx)) == 1

      # The host reads a dispatched intent with no result: the possibly sent rule.
      assert {:ok, :no_result} = record(b, t2, 1)
      assert {:ok, :applied} = record(b, t2, 1, :unknown)
      due = now(ctx) + 1000

      assert {:ok, %{state: :pending, try: 2, due_at_ms: ^due, claimed_until_ms: nil}} =
               status(b, t)
    end

    test "two concurrent claims take disjoint rows", %{ctx: ctx, b: b} do
      for i <- 1..4, do: assert({:ok, :applied} = register(b, endpoint("e#{i}")))
      assert {:ok, %{deliveries: 4}} = enqueue(b, "evt-1", %{"a" => 1})
      {:ok, race} = hooks(ctx, repo: RaceRepo)
      test = self()
      handler = "elz362-race-#{System.unique_integer()}"

      # The holder stops inside its claim transaction right after its locking statement.
      :telemetry.attach(
        handler,
        [:elzoo_wo_race, :query],
        fn _, _, meta, _ ->
          if Process.get(:hold) && String.contains?(meta.query, "SKIP LOCKED") do
            Process.delete(:hold)
            send(test, {:held, self()})

            receive do
              :release -> :ok
            end
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      holder =
        Task.async(fn ->
          Process.put(:hold, true)
          claim(race, "T1", 2)
        end)

      assert_receive {:held, holder_pid}
      assert {:ok, other} = claim(b)
      send(holder_pid, :release)
      assert {:ok, held} = Task.await(holder)

      held_ids = Enum.map(held, & &1.delivery_id)
      other_ids = Enum.map(other, & &1.delivery_id)
      assert length(held_ids) == 2 and length(other_ids) == 2
      assert MapSet.disjoint?(MapSet.new(held_ids), MapSet.new(other_ids))
      assert {:ok, []} = claim(b)
    end
  end

  # ---------------------------------------------------------------- 5

  describe "5: dedup and non-dedup after a 503" do
    test "dedup: two tries, two intents, one webhook-id and one body", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1", %{dedup: true}))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      script(ctx, [503, 200])

      assert [{t1, {:ok, :applied}}] = round!(ctx, b)
      [{_, _, pid1}] = :ets.lookup(ctx.owners, t1.admission.key)
      # No blind resend of try 1: the owner refuses it.
      assert {:error, _} = Intent.advance(pid1, :rearm)
      assert {:error, _} = Intent.advance(pid1, :dispatch)
      due = now(ctx) + 1000
      assert {:ok, %{state: :pending, try: 2, due_at_ms: ^due}} = status(b, t1)
      # The new try has no last result yet.
      assert [[2, nil, nil, nil]] =
               Harness.truth(
                 ctx.prefix,
                 "elzoo_webhook_deliveries",
                 "try, last_outcome, last_dispatch, last_error_class"
               )

      tick(ctx, 1000)
      assert [{t2, {:ok, :applied}}] = round!(ctx, b)
      assert t2.try == 2 and t2.delivery_id == t1.delivery_id
      refute t2.admission.key == t1.admission.key
      assert List.last(t2.admission.identity) == t1.delivery_id <> "/try/2"
      assert {:ok, %{state: :delivered, try: 2}} = status(b, t1)

      assert [r1, r2] = requests(ctx)
      assert Harness.header(r1.headers, "webhook-id") == "evt-1"
      assert Harness.header(r2.headers, "webhook-id") == "evt-1"
      assert r1.body == r2.body
      assert Harness.verify_signature(ctx.secret, r2.headers, r2.body)
      assert dead_letters(b) == []
    end

    test "non-dedup: one try, dead-lettered dispatched_unresolved in the store", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      script(ctx, [503])
      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      assert {:ok, %{state: :dead_lettered, try: 1, dead_letter: :filed}} = status(b, t)
      tick(ctx, 100_000)
      assert {:ok, []} = claim(b)
      assert length(requests(ctx)) == 1

      assert [entry] = dead_letters(b)
      assert entry.message_id == t.delivery_id
      assert entry.work_ref == t.delivery_id

      assert entry.record == %{
               "version" => 1,
               "message_id" => t.delivery_id,
               "correlation_id" => "evt-1",
               "attempts" => 1,
               "reason" => "dispatched_unresolved",
               "last_outcome" => "failed",
               "last_dispatch" => "dispatched",
               "last_error_class" => "retryable"
             }
    end
  end

  # ---------------------------------------------------------------- 6

  describe "6: max_tries at its edge" do
    test "2 gives two tries and retries_exhausted; 3 makes a third try", %{ctx: ctx} do
      script(ctx, [503])

      for max <- [2, 3] do
        {:ok, b} = hooks(ctx, max_tries: max)
        name = "n#{max}"
        assert {:ok, :applied} = register(b, endpoint("e#{max}", %{dedup: true, events: [name]}))
        assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-#{max}", name, %{"a" => 1})
        before = length(requests(ctx))

        tries =
          Enum.flat_map(1..5, fn _ ->
            done = round!(ctx, b)
            tick(ctx, 10_000)
            done
          end)

        assert Enum.map(tries, fn {t, r} -> {t.try, r} end) ==
                 Enum.map(1..max, &{&1, {:ok, :applied}})

        assert length(requests(ctx)) - before == max
        [{t, _} | _] = tries
        assert {:ok, %{state: :dead_lettered, try: ^max, dead_letter: :filed}} = status(b, t)
        assert [entry] = Enum.filter(dead_letters(b), &(&1.message_id == t.delivery_id))
        assert %{"reason" => "retries_exhausted", "attempts" => ^max} = entry.record
      end
    end
  end

  # ---------------------------------------------------------------- 7

  describe "7: a send held past send_timeout_ms" do
    test "is a timeout, never sent again on the same try", %{ctx: ctx} do
      {:ok, b} = hooks(ctx, send_timeout_ms: 200)
      assert {:ok, :applied} = register(b, endpoint("plain"))
      assert {:ok, :applied} = register(b, endpoint("dedup", %{dedup: true, events: ["d"]}))
      script(ctx, [{:sleep, 1000}])

      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      assert {:ok, [t]} = claim(b)
      started = System.monotonic_time(:millisecond)
      st = send!(ctx, b, t)
      assert System.monotonic_time(:millisecond) - started < 900
      assert st.attempts == 1
      [{_, _, pid}] = :ets.lookup(ctx.owners, t.admission.key)
      assert {:error, _} = Intent.advance(pid, :rearm)
      assert {:error, _} = Intent.advance(pid, :dispatch)
      assert [[1, 1, "unknown:timed_out", false]] = observations(ctx)
      assert {:ok, :applied} = record(b, t, 1)
      assert {:ok, %{state: :dead_lettered}} = status(b, t)

      assert [%{record: %{"reason" => "dispatched_unresolved"} = r}] = dead_letters(b)

      assert {r["last_outcome"], r["last_dispatch"], r["last_error_class"]} ==
               {"timed_out", "unknown", "unclassified"}

      # Dedup: the next send is a new try.
      script(ctx, [{:sleep, 1000}, 200])
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-2", "d", %{"a" => 2})
      assert [{d1, {:ok, :applied}}] = round!(ctx, b)
      tick(ctx, 1000)
      assert [{d2, {:ok, :applied}}] = round!(ctx, b)
      assert d2.try == 2 and d2.admission.key != d1.admission.key
      assert {:ok, %{state: :delivered, try: 2}} = status(b, d1)
      assert length(requests(ctx)) == 3
    end
  end

  # ---------------------------------------------------------------- ELZ-509: runtime/bounded-call

  # The effect-intent request of attempt 1 of a claimed try, as the intent owner builds it.
  defp effect_request(b, t) do
    {:ok, descriptor} = WebhookOut.Binding.load(TestBinding)
    key = t.admission.key

    %{
      key: key,
      attempt: 1,
      attempt_id: key <> "/attempt/1",
      arguments: t.admission.arguments,
      binding: descriptor.digest,
      context: b
    }
  end

  # A claimed try of a fresh event to one plain endpoint.
  defp claimed!(b, event_id) do
    assert {:ok, %{deliveries: 1}} = enqueue(b, event_id, %{"a" => 1})
    assert {:ok, [t]} = claim(b)
    t
  end

  # The receiver holds each request until the test sends :go to the request process.
  defp hold(ctx, status) do
    test = self()

    respond(ctx, fn _n, _headers, _body ->
      send(test, {:holding, self()})

      receive do
        :go -> status
      end
    end)
  end

  # Runs `call` in a spawned caller (trapping exits when asked); returns the caller and its
  # monitor. await_caller/1 gives the result and the messages held 100 ms after the return.
  defp in_caller(call, trap) do
    test = self()

    caller =
      spawn(fn ->
        Process.flag(:trap_exit, trap)
        result = call.()
        Process.sleep(100)
        {:messages, messages} = Process.info(self(), :messages)
        send(test, {:caller_done, self(), result, messages})
      end)

    {caller, Process.monitor(caller)}
  end

  defp await_caller({caller, ref}) do
    receive do
      {:caller_done, ^caller, result, messages} ->
        assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, 30_000
        {result, messages}

      {:DOWN, ^ref, :process, ^caller, reason} ->
        flunk("the caller died: #{inspect(reason)}")
    after
      30_000 -> flunk("the caller did not return")
    end
  end

  describe "ELZ-509: the POST through runtime/bounded-call" do
    test "post_leaves_no_message", %{ctx: ctx} do
      # 2,000 ms, so that the held case reaches the receiver's hold before its deadline.
      {:ok, b} = hooks(ctx, send_timeout_ms: 2_000)
      assert {:ok, :applied} = register(b, endpoint("plain"))

      cases = [
        {fn -> script(ctx, [200]) end, :delivered, nil},
        {fn -> script(ctx, [500]) end, {:error, :retryable, :webhook_out}, "failed:retryable"},
        {fn -> hold(ctx, 200) end, {:error, :timed_out, :webhook_out}, "unknown:timed_out"}
      ]

      for {{reply, expected, observed}, i} <- Enum.with_index(cases) do
        reply.()
        t = claimed!(b, "evt-nm#{i}")
        req = effect_request(b, t)
        {result, messages} = await_caller(in_caller(fn -> Adapter.send_effect(req) end, true))

        case expected do
          :delivered -> assert %{"outcome" => "completed"} = result, "#{i}"
          error -> assert result == error, "#{i}"
        end

        refute Enum.any?(messages, fn
                 {:EXIT, _, _} -> true
                 {:DOWN, _, _, _, _} -> true
                 {ref, _} when is_reference(ref) -> true
                 _ -> false
               end),
               "#{i}: #{inspect(messages)}"

        if observed, do: assert(observed in Enum.map(observations(ctx), &Enum.at(&1, 2)))
        # The timed-out POST was held by the receiver, not stopped before it was sent.
        if i == 2, do: assert_received({:holding, _})
      end
    end

    test "killed_post", %{ctx: ctx} do
      # The deadline (60,000 ms) cannot pass first: the kill, not a timeout, ends the POST.
      {:ok, b} = hooks(ctx, send_timeout_ms: 60_000)
      assert {:ok, :applied} = register(b, endpoint("plain"))
      hold(ctx, 200)
      t = claimed!(b, "evt-killed")
      req = effect_request(b, t)
      caller = in_caller(fn -> Adapter.send_effect(req) end, false)
      assert_receive {:holding, post}, 10_000
      Process.exit(post, :kill)
      assert {{:error, :transport, :webhook_out}, []} = await_caller(caller)
      assert [[1, 1, "unknown:transport", false]] = observations(ctx)
    end

    test "caller_death_stops_post", %{ctx: ctx} do
      # The deadline (60,000 ms) lies past the 5,000 ms window below, so only the caller's
      # death can end the held POST within it.
      {:ok, b} = hooks(ctx, send_timeout_ms: 60_000)
      assert {:ok, :applied} = register(b, endpoint("plain"))
      hold(ctx, 200)
      t = claimed!(b, "evt-orphan")
      req = effect_request(b, t)
      {caller, caller_ref} = in_caller(fn -> Adapter.send_effect(req) end, false)
      assert_receive {:holding, post}, 10_000
      ref = Process.monitor(post)
      killed_at = System.monotonic_time(:millisecond)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 5_000
      assert_receive {:DOWN, ^ref, :process, ^post, _}, 5_000
      assert System.monotonic_time(:millisecond) - killed_at < 5_000
    end
  end

  # ---------------------------------------------------------------- 8

  describe "8: a not-sent refusal" do
    test "is due again after delay/4 with rearm and sent on the same try", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      deny(ctx)
      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      assert requests(ctx) == []
      assert [[1, 1, "not_sent:secret", true]] = observations(ctx)
      # delay(retry, 1, :retryable, %{failure_delay_ms: nil, ...}) with jitter :none is 1000.
      {:ok, ms} = RetryTimeout.delay(b.retry, 1, :retryable, %{failure_delay_ms: nil, random: 0})
      assert ms == 1000
      due = now(ctx) + ms

      assert {:ok, %{state: :pending, try: 1, due_at_ms: ^due, claimed_until_ms: nil}} =
               status(b, t)

      tick(ctx, 999)
      assert {:ok, []} = claim(b)
      tick(ctx, 1)
      allow(ctx)
      assert [{t2, {:ok, :applied}}] = round!(ctx, b)
      assert t2.rearm and t2.try == 1 and t2.admission == t.admission
      assert {:ok, %{state: :delivered, try: 1}} = status(b, t)
      assert [req] = requests(ctx)
      assert Harness.verify_signature(ctx.secret, req.headers, req.body)
    end

    test "at max_attempts it is dead-lettered retries_exhausted", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      deny(ctx)

      for {n, wait} <- [{1, 1000}, {2, 2000}] do
        assert [{t, {:ok, :applied}}] = round!(ctx, b)
        due = now(ctx) + wait
        assert {:ok, %{state: :pending, due_at_ms: ^due}} = status(b, t)
        assert t.rearm == n > 1
        tick(ctx, wait)
      end

      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      assert {:ok, %{state: :dead_lettered, try: 1, dead_letter: :filed}} = status(b, t)
      assert requests(ctx) == []

      assert [%{record: record}] = dead_letters(b)

      assert record == %{
               "version" => 1,
               "message_id" => t.delivery_id,
               "correlation_id" => "evt-1",
               "attempts" => 3,
               "reason" => "retries_exhausted",
               "last_outcome" => "rejected",
               "last_dispatch" => "not_dispatched",
               "last_error_class" => "unavailable"
             }
    end
  end

  # ---------------------------------------------------------------- 9

  describe "9: other answers" do
    test "a 400 is permanent with no new try; a 302 is not followed", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1", %{dedup: true}))
      assert {:ok, :applied} = register(b, endpoint("e2", %{dedup: true, events: ["r"]}))

      script(ctx, [400])
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      assert {:ok, %{state: :dead_lettered, try: 1}} = status(b, t)

      script(ctx, [{:redirect, 302}])
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-2", "r", %{"a" => 2})
      assert [{r, {:ok, :applied}}] = round!(ctx, b)
      assert {:ok, %{state: :dead_lettered, try: 1}} = status(b, r)

      tick(ctx, 100_000)
      assert {:ok, []} = claim(b)
      assert Enum.map(requests(ctx), & &1.path) == ["/hooks/e1", "/hooks/e2"]

      assert Enum.sort(
               Enum.map(
                 dead_letters(b),
                 &{&1.record["correlation_id"], &1.record["reason"], &1.record["last_error_class"]}
               )
             ) ==
               [{"evt-1", "permanent", "permanent"}, {"evt-2", "permanent", "permanent"}]
    end
  end

  # ---------------------------------------------------------------- 10

  describe "10: idempotency and bounds" do
    test "enqueue/3 duplicate, conflict, payload bound and an unlisted name", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      payload = %{"b" => [1, 2.5, nil], "a" => %{"y" => true, "x" => "é"}}
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", payload)
      # An endpoint registered later does not change a repeat: it writes nothing.
      assert {:ok, :applied} = register(b, endpoint("e2"))
      assert {:ok, :duplicate} = enqueue(b, "evt-1", Map.new(Enum.reverse(Map.to_list(payload))))
      assert {:error, :conflict} = enqueue(b, "evt-1", %{"a" => 1})
      assert {:error, :conflict} = enqueue(b, "evt-1", "order.other", payload)
      # 1 and 1.0 have different canonical bytes.
      assert {:ok, %{deliveries: 2}} = enqueue(b, "evt-2", %{"n" => 1})
      assert {:error, :conflict} = enqueue(b, "evt-2", %{"n" => 1.0})

      assert [[_, "evt-1", "order.paid", ~s({"a":{"x":"é","y":true},"b":[1,2.5,null]})], _] =
               Harness.truth(ctx.prefix, "elzoo_webhook_events", "tenant, event_id, name, payload")

      assert length(Harness.truth(ctx.prefix, "elzoo_webhook_deliveries")) == 3

      # A JSON string of n bytes has n + 2 canonical bytes.
      assert {:ok, %{deliveries: 2}} = enqueue(b, "evt-max", String.duplicate("a", 65_534))
      assert {:error, :invalid} = enqueue(b, "evt-over", String.duplicate("a", 65_535))
      assert {:ok, %{deliveries: 0}} = enqueue(b, "evt-none", "nobody.listens", %{"a" => 1})

      for bad <- ["", "evt 1", "evt\n1", "évt", String.duplicate("e", 129)],
          do: assert({:error, :invalid} = enqueue(b, bad, %{"a" => 1}))

      assert {:ok, %{deliveries: 0}} = enqueue(b, String.duplicate("e", 128), "x", 1)

      for bad <- [%{a: 1}, {:tuple}, <<255>>, self(), [1 | 2]],
          do: assert({:error, :invalid} = enqueue(b, "evt-bad", bad))

      for bad <- ["Order.paid", "", "a b", String.duplicate("n", 129)],
          do: assert({:error, :invalid} = enqueue(b, "evt-bad", bad, %{}))
    end

    test "register/3 duplicate, conflict and shape", %{ctx: ctx, b: b} do
      e = endpoint("e1", %{events: ["b.x", "a.y"]})
      assert {:ok, :applied} = register(b, e)
      assert {:ok, :duplicate} = register(b, %{e | events: ["a.y", "b.x"]})
      assert {:error, :conflict} = register(b, %{e | dedup: true})
      assert {:error, :conflict} = register(b, %{e | url: e.url <> "/v2"})

      assert {:error, :conflict} =
               register(b, %{e | secret_ref: %{ref: "other", scope: "T1/hooks"}})

      assert {:error, :conflict} = register(b, %{e | events: ["a.y"]})
      # Another tenant has its own endpoint IDs.
      assert {:ok, :applied} = register(b, "T2", %{e | dedup: true})

      for bad <- [
            %{e | endpoint_id: ""},
            %{e | endpoint_id: String.duplicate("e", 129)},
            %{e | url: "https://#{@host}/" <> String.duplicate("p", 2048)},
            %{e | events: []},
            %{e | events: ["a.y", "a.y"]},
            %{e | events: Enum.map(1..65, &"n#{&1}")},
            %{e | events: ["UPPER"]},
            %{e | dedup: nil},
            %{e | secret_ref: %{ref: "", scope: "s"}},
            Map.put(e, :extra, 1)
          ],
          do: assert({:error, :invalid} = register(b, bad))

      assert length(Harness.truth(ctx.prefix, "elzoo_webhook_endpoints")) == 2
    end

    test "new/1 and Migration.install/1 refuse bad options", %{ctx: ctx} do
      for bad <- [
            [max_tries: 0],
            [max_tries: 17],
            [send_timeout_ms: 60_001],
            [try_deadline_ms: 999],
            [prefix: "Bad"],
            [clock: :clock],
            [effect: %{binding: TestBinding, provider_account: "other"}],
            [effect: %{binding: String, provider_account: "test:webhooks"}],
            [retry: elem(RetryTimeout.policy(max_attempts: 257), 1)],
            [dead_letters: :none],
            [
              retry:
                elem(
                  RetryTimeout.policy(base_backoff_ms: 0, max_backoff_ms: 9_007_199_254_740_992),
                  1
                )
            ]
          ],
          do: assert({:error, :invalid} = hooks(ctx, bad))

      assert {:error, :invalid} = WebhookOut.new([])

      assert_raise ArgumentError, "invalid webhook-out prefix", fn ->
        Migration.install("bad-prefix")
      end
    end
  end

  # ---------------------------------------------------------------- 11

  describe "11: record/3 and dead letters" do
    test "a repeated record counts once and writes one dead letter", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      deny(ctx)

      for n <- 1..2 do
        assert [{t, {:ok, :applied}}] = round!(ctx, b)
        {:ok, before} = status(b, t)
        assert {:ok, :duplicate} = record(b, t, n)
        assert {:ok, ^before} = status(b, t)
        assert before.state == :pending
        tick(ctx, 10_000)
      end

      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      assert {:ok, :duplicate} = record(b, t, 3)
      assert {:ok, %{state: :dead_lettered, dead_letter: :filed}} = status(b, t)
      assert [%{record: %{"attempts" => 3, "reason" => "retries_exhausted"}}] = dead_letters(b)
    end

    test "a failed put leaves the dead letter pending until file_dead_letters/3", %{
      ctx: ctx,
      b: b
    } do
      missing = "elz362_missing_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

      {:ok, broken} =
        hooks(ctx, dead_letters: DeadLetterStore.new(repo: AppRepo, prefix: missing))

      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, :applied} = register(b, endpoint("e2"))
      assert {:ok, %{deliveries: 2}} = enqueue(b, "evt-1", %{"a" => 1})
      script(ctx, [400])
      {:ok, [t1, t2]} = claim(broken)

      for t <- [t1, t2] do
        st = send!(ctx, broken, t)
        assert {:error, :dead_letter} = record(broken, t, st.attempts)
        assert {:ok, %{state: :dead_lettered, dead_letter: :pending}} = status(b, t)
      end

      assert dead_letters(b) == []

      assert {:ok, %{filed: 0, pending: 2}} =
               WebhookOut.file_dead_letters(broken, "T1", %{limit: 10})

      # A repeated record/3 repeats the put while it is pending.
      assert {:ok, :duplicate} = record(b, t1, 1)
      assert {:ok, %{dead_letter: :filed}} = status(b, t1)

      assert {:ok, %{filed: 1, pending: 0}} = WebhookOut.file_dead_letters(b, "T1", %{limit: 10})
      assert {:ok, %{dead_letter: :filed}} = status(b, t2)
      assert {:ok, %{filed: 0, pending: 0}} = WebhookOut.file_dead_letters(b, "T1", %{limit: 10})

      assert Enum.sort(Enum.map(dead_letters(b), & &1.message_id)) ==
               Enum.sort([t1.delivery_id, t2.delivery_id])

      assert Enum.all?(dead_letters(b), &(&1.record["reason"] == "permanent"))
    end

    test "stale_try, no_result and a stored observation over a fallback", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1", %{dedup: true}))
      assert {:ok, :applied} = register(b, endpoint("e2", %{events: ["s"]}))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      script(ctx, [503])
      assert [{t1, {:ok, :applied}}] = round!(ctx, b)
      assert {:error, :stale_try} = record(b, t1, 1)
      assert {:error, :stale_try} = record(b, t1, 1, :unknown)

      tick(ctx, 1000)
      assert {:ok, [t2]} = claim(b)
      {:ok, before} = status(b, t2)
      assert {:ok, :no_result} = record(b, t2, 1)
      assert {:ok, ^before} = status(b, t2)

      script(ctx, [200])
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-2", "s", %{"a" => 2})
      assert {:ok, [s]} = claim(b)
      st = send!(ctx, b, s)
      # The stored :delivered wins over the host's :unknown.
      assert {:ok, :applied} = record(b, s, st.attempts, :unknown)
      assert {:ok, %{state: :delivered}} = status(b, s)

      assert {:error, :unknown_delivery} =
               record(b, %{delivery_id: String.duplicate("0", 64), try: 1}, 1)

      assert {:error, :invalid} = record(b, s, 0)
      assert {:error, :invalid} = record(b, s, 1, :completed)
    end

    test "an Adapter write in flight before the fallback's insert wins over it", %{
      ctx: ctx,
      b: b
    } do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      assert {:ok, [t]} = claim(b)
      test = self()

      # The Adapter's observation write, held uncommitted.
      writer =
        Task.async(fn ->
          TenantIsolation.transact(RaceRepo, %{tenant: "T1"}, fn ->
            Harness.q!(
              RaceRepo,
              ~s|INSERT INTO "#{ctx.prefix}".elzoo_webhook_observations (tenant, delivery_id, try, attempt, result, applied) VALUES ('T1', $1, 1, 1, 'delivered', false)|,
              [t.delivery_id]
            )

            send(test, :inserted)

            receive do
              :commit -> {:ok, :committed}
            end
          end)
        end)

      assert_receive :inserted
      recorder = Task.async(fn -> record(b, t, 1, :unknown) end)
      Harness.poll(fn -> Harness.waiting(ctx.prefix) > 0 end)
      send(writer.pid, :commit)
      assert {:ok, :committed} = Task.await(writer)
      assert {:ok, :applied} = Task.await(recorder)
      assert {:ok, %{state: :delivered}} = status(b, t)
      assert [[1, 1, "delivered", true]] = observations(ctx)
      assert dead_letters(b) == []
    end

    test "the expired and not-sent fallbacks", %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      assert {:ok, :applied} = register(b, endpoint("e2", %{events: ["two"]}))
      assert {:ok, :applied} = register(b, endpoint("e3", %{events: ["three"]}))

      # Never dispatched: the host was down until the deadline.
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", %{"a" => 1})
      assert {:ok, [never]} = claim(b)
      assert {:error, :invalid} = record(b, never, 1, :expired)

      # One applied not-sent result, then the deadline.
      deny(ctx)
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-2", "two", %{"a" => 2})
      assert [{once, {:ok, :applied}}] = round!(ctx, b)

      tick(ctx, 60_000)
      assert {:ok, :applied} = record(b, never, 1, :expired)
      assert {:ok, :duplicate} = record(b, never, 1, :expired)
      assert {:ok, :applied} = record(b, once, 1, :expired)
      assert {:ok, %{state: :dead_lettered, dead_letter: :filed}} = status(b, never)
      assert {:ok, %{state: :dead_lettered, dead_letter: :filed}} = status(b, once)

      reasons = Map.new(dead_letters(b), &{&1.record["correlation_id"], &1.record})
      assert %{"reason" => "deadline_before_dispatch", "attempts" => 0} = reasons["evt-1"]
      refute Map.has_key?(reasons["evt-1"], "last_outcome")
      assert %{"reason" => "deadline_expired", "attempts" => 1} = reasons["evt-2"]
      assert reasons["evt-2"]["last_dispatch"] == "not_dispatched"

      # A not-sent result whose observation write failed (the Adapter's Repo is down).
      allow(ctx)
      {:ok, down} = hooks(ctx, repo: DownRepo)
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-3", "three", %{"a" => 3})
      assert {:ok, [three]} = claim(b)
      st = send!(ctx, b, three, down)
      assert st.attempts == 1
      assert requests(ctx) == []
      assert [] == Enum.filter(observations(ctx), fn [_, _, r, _] -> r =~ "unavailable" end)
      assert {:ok, :no_result} = record(b, three, 1)
      assert {:ok, :applied} = record(b, three, 1, :not_sent)
      due = now(ctx) + 1000
      assert {:ok, %{state: :pending, try: 1, due_at_ms: ^due}} = status(b, three)
      tick(ctx, 1000)
      assert {:ok, [%{rearm: true, try: 1} = again]} = claim(b)
      assert again.admission == three.admission
    end
  end

  # ---------------------------------------------------------------- 12

  describe "12: row security as the application role" do
    test "verify/1 passes and another tenant's rows are invisible", %{ctx: ctx, b: b} do
      assert :ok = WebhookOut.verify(b)

      assert {:ok, :applied} = register(b, "T1", endpoint("e1"))
      assert {:ok, :applied} = register(b, "T2", endpoint("e1"))
      assert {:ok, %{deliveries: 1}} = enqueue_in(b, "T1", "evt-1", "order.paid", %{"a" => 1})
      assert {:ok, %{deliveries: 1}} = enqueue_in(b, "T2", "evt-1", "order.paid", %{"a" => 2})
      # Same event and endpoint IDs: the same delivery ID in each tenant.
      assert {:ok, [t2]} = claim(b, "T2")
      tick(ctx, 5000)
      assert {:ok, [t1]} = claim(b, "T1")
      assert t1.delivery_id == t2.delivery_id
      assert t1.admission.key != t2.admission.key
      assert {:ok, []} = claim(b, "T3")
      assert {:error, :unknown_delivery} = status(b, "T3", t1)
      assert {:error, :unknown_delivery} = record_in(b, "T3", t1, 1, :unknown)

      # T1's record of its own delivery leaves T2's row unchanged.
      assert {:ok, :applied} = record_in(b, "T1", t1, 1, :unknown)
      assert {:ok, %{state: :dead_lettered}} = status(b, "T1", t1)
      assert {:ok, %{state: :pending, claimed_until_ms: lease}} = status(b, "T2", t2)
      assert lease == @t0 + 1000
      assert dead_letters(b, "T2") == []

      for {table, columns, values} <- [
            {"elzoo_webhook_endpoints",
             "tenant, endpoint_id, url, secret_ref, secret_scope, events, dedup",
             "'T2', 'x', 'u', 'r'::bytea, 's'::bytea, '{a}', false"},
            {"elzoo_webhook_events", "tenant, event_id, name, payload, payload_sha256",
             "'T2', 'x', 'n', '1', 'h'"},
            {"elzoo_webhook_deliveries",
             "tenant, delivery_id, event_id, endpoint_id, payload_sha256, state, try, due_at_ms, rearm, not_sent, attempts, dead_letter",
             "'T2', 'x', 'x', 'x', 'h', 'pending', 1, 0, false, 0, 0, 'none'"},
            {"elzoo_webhook_observations", "tenant, delivery_id, try, attempt, result, applied",
             "'T2', 'x', 1, 1, 'delivered', false"}
          ] do
        result =
          TenantIsolation.transact(AppRepo, %{tenant: "T1"}, fn ->
            Harness.q(
              AppRepo,
              ~s|INSERT INTO "#{ctx.prefix}".#{table} (#{columns}) VALUES (#{values})|
            )
          end)

        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} = result
      end
    end

    test "a caller's open transaction is :in_transaction before any query", %{ctx: ctx, b: b} do
      test = self()
      handler = "elz362-app-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:elzoo_wo_app, :query],
        fn _, _, meta, _ ->
          if self() == test, do: send(test, {:query, meta.query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      t = %{delivery_id: String.duplicate("a", 64), try: 1}

      {:ok, results} =
        AppRepo.transact(fn ->
          flush()

          results = [
            register(b, endpoint("e1")),
            enqueue(b, "evt-1", %{"a" => 1}),
            claim(b),
            record(b, t, 1, :unknown),
            WebhookOut.file_dead_letters(b, "T1", %{limit: 1}),
            status(b, t)
          ]

          refute_received {:query, _}
          {:ok, results}
        end)

      assert results == List.duplicate({:error, :in_transaction}, 6)
      assert Harness.truth(ctx.prefix, "elzoo_webhook_endpoints") == []
    end

    # A search_path that names a schema with its own current_setting(text) ahead of pg_catalog:
    # inside a REPEATABLE READ transaction the unqualified call reads that schema's answer. The
    # isolation check reads pg_catalog.current_setting and still refuses the write.
    test "a current_setting ahead of pg_catalog does not pass the isolation check", %{ctx: ctx} do
      shadow = "elzoo_shadow_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      Harness.q!(OwnerRepo, ~s(CREATE SCHEMA "#{shadow}"))
      on_exit(fn -> Harness.q!(OwnerRepo, ~s(DROP SCHEMA "#{shadow}" CASCADE)) end)

      Harness.q!(
        OwnerRepo,
        ~s|CREATE FUNCTION "#{shadow}".current_setting(text) RETURNS text LANGUAGE sql AS $$SELECT 'read committed'::text$$|
      )

      Harness.q!(OwnerRepo, ~s(GRANT USAGE ON SCHEMA "#{shadow}" TO "#{ctx.role}"))

      Harness.start!(
        ShadowRepo,
        Harness.app_opts(ctx.role, [
          "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL REPEATABLE READ"
        ]) ++ [parameters: [search_path: ~s("#{shadow}", pg_catalog)]]
      )

      levels =
        "SELECT current_setting('transaction_isolation'), pg_catalog.current_setting('transaction_isolation')"

      # The control: the shadow answers the unqualified call; the level is REPEATABLE READ.
      assert {:ok, [["read committed", "repeatable read"]]} =
               ShadowRepo.transaction(fn -> Harness.q!(ShadowRepo, levels) end)

      {:ok, sr} = hooks(ctx, repo: ShadowRepo)
      assert {:error, :isolation} = register(sr, endpoint("e1"))
      assert Harness.truth(ctx.prefix, "elzoo_webhook_endpoints") == []
    end

    test "a repeatable read Repo is :isolation", %{ctx: ctx} do
      {:ok, iso} = hooks(ctx, repo: IsoRepo)
      assert {:error, :isolation} = register(iso, endpoint("e1"))
      assert {:error, :isolation} = claim(iso)
      assert {:error, :isolation} = status(iso, String.duplicate("a", 64))
      assert Harness.truth(ctx.prefix, "elzoo_webhook_endpoints") == []
    end

    test "a binding whose repo or prefix did not come from new/1 is :invalid before any query",
         %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("e1"))
      before = Harness.truth(ctx.prefix, "elzoo_webhook_endpoints")
      p = ctx.prefix
      test = self()
      handler = "elz362-forged-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:elzoo_wo_app, :query],
        fn _, _, meta, _ ->
          if self() == test, do: send(test, {:query, meta.query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      t = %{delivery_id: String.duplicate("a", 64), try: 1}

      # The binding keeps the bare schema name that t/2 quotes; a quoted name and an injected
      # statement tail are refused like any other value.
      forged =
        for(
          prefix <- [~s|"#{p}"|, ~s|#{p}"; DROP SCHEMA "#{p}" CASCADE; --|, "Bad", "", nil, :atom],
          do: %{b | prefix: prefix}
        ) ++ for(repo <- [nil, true, false, "AppRepo"], do: %{b | repo: repo})

      for f <- forged do
        assert {:error, :invalid} = register(f, endpoint("e2"))
        assert {:error, :invalid} = enqueue(f, "evt-1", %{"a" => 1})
        assert {:error, :invalid} = claim(f)
        assert {:error, :invalid} = record(f, t, 1, :unknown)
        assert {:error, :invalid} = WebhookOut.file_dead_letters(f, "T1", %{limit: 1})
        assert {:error, :invalid} = status(f, t)
        assert {:error, :invalid} = WebhookOut.verify(f)
        # The Adapter's reads and writes go through run/3.
        assert {:error, :invalid} = WebhookOut.run(f, "T1", fn -> {:ok, :ran} end)
      end

      refute_received {:query, _}
      assert Harness.truth(ctx.prefix, "elzoo_webhook_endpoints") == before

      # The SQL sink quotes by new/1's rule again: an internal call that skipped outside/1
      # raises before any SQL text is built.
      assert WebhookOut.t(b, :deliveries) == ~s("#{p}".elzoo_webhook_deliveries)

      for f <- forged,
          f.prefix != p,
          do: assert_raise(ArgumentError, fn -> WebhookOut.t(f, :deliveries) end)
    end
  end

  defp flush do
    receive do
      {:query, _} -> flush()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------- 13

  describe "13: no payload or secret" do
    test "in errors, inspect of the binding or the dead letter", %{ctx: ctx, b: b} do
      assert inspect(b) == "#Elzoo.WebhookOut<redacted>"
      refute inspect(b, structs: false) =~ ctx.secret
      assert {:ok, :applied} = register(b, endpoint("e1"))
      payload = %{"card" => @payload_secret}
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-1", payload)

      errors = [
        enqueue(b, "evt-1", %{"card" => @payload_secret <> "x"}),
        register(b, endpoint("e1", %{url: "https://#{@host}/#{@payload_secret}"})),
        register(b, endpoint("e9", %{url: "https://evil.example.com/#{@payload_secret}"})),
        enqueue(b, "evt-2", String.duplicate(@payload_secret, 5000))
      ]

      assert errors == [
               {:error, :conflict},
               {:error, :conflict},
               {:error, {:egress, :not_allowed}},
               {:error, :invalid}
             ]

      script(ctx, [400])
      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      [{_, _, pid}] = :ets.lookup(ctx.owners, t.admission.key)
      [entry] = dead_letters(b)

      for text <- [inspect(entry), inspect(Intent.status(pid)), inspect(t), inspect(status(b, t))] do
        refute text =~ @payload_secret
        refute text =~ ctx.secret
      end
    end

    test "Wave 3: halts streaming response body on first chunk without waiting for slow body", %{
      ctx: ctx
    } do
      {:ok, listen} =
        :gen_tcp.listen(0, [
          :binary,
          packet: :raw,
          active: false,
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        ])

      on_exit(fn -> :gen_tcp.close(listen) end)
      {:ok, port} = :inet.port(listen)

      server =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(listen, 5_000)
          {:ok, _req} = :gen_tcp.recv(sock, 0, 5_000)

          :ok =
            :gen_tcp.send(
              sock,
              "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\nConnection: close\r\n\r\nfirst-chunk"
            )

          # Never send the rest of the 1 MB body; keep socket open briefly.
          Process.sleep(1_500)
          :gen_tcp.close(sock)
          :gen_tcp.close(listen)
        end)

      {:ok, b} =
        hooks(ctx,
          send_timeout_ms: 800,
          transport: fn _target ->
            {:ok,
             [
               connect_options: [timeout: 2_000],
               adapter: Elzoo.WebhookOutTest.LocalTcpAdapter,
               base_url: "http://127.0.0.1:#{port}"
             ]}
          end
        )

      assert {:ok, :applied} = register(b, endpoint("slow-body"))

      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-slow-body", %{"ok" => true})
      started = System.monotonic_time(:millisecond)
      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      elapsed = System.monotonic_time(:millisecond) - started
      assert {:ok, %{state: :delivered}} = status(b, t)
      assert elapsed < 700
      Task.shutdown(server, :brutal_kill)
    end

    test "R9-18: register refuses improper events list without raising", %{b: b} do
      assert {:error, :invalid} =
               register(b, endpoint("improper-events", %{events: ["order.paid" | :bad]}))
    end
  end

  defmodule R14StoppedWebhookRepo do
    use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
  end

  describe "issue #1726: stopped Repo" do
    test "outside/1 and run/3 return {:error, :unavailable} on a stopped Repo without raising", %{
      ctx: ctx
    } do
      {:ok, stopped} = hooks(ctx, repo: R14StoppedWebhookRepo)
      did = WebhookOut.delivery_id("evt-stopped", "stopped-ep")

      assert register(stopped, endpoint("stopped-ep")) == {:error, :unavailable}
      assert enqueue(stopped, "evt-stopped", %{"ok" => true}) == {:error, :unavailable}
      assert WebhookOut.status(stopped, "T1", %{delivery_id: did}) == {:error, :unavailable}

      assert WebhookOut.claim_due(stopped, "T1", %{limit: 10, lease_ms: 5_000}) ==
               {:error, :unavailable}

      assert WebhookOut.verify(stopped) == {:error, :unavailable}
    end

    test "a clock Need that raises, throws, exits or answers out of range is {:error, :unavailable} and writes nothing",
         %{ctx: ctx, b: b} do
      assert {:ok, :applied} = register(b, endpoint("clock-ep"))

      for clock <- [
            fn -> raise "clock down" end,
            fn -> throw(:clock_down) end,
            fn -> exit(:clock_down) end,
            fn -> -1 end
          ] do
        {:ok, broken} = hooks(ctx, clock: clock)
        assert enqueue(broken, "evt-clock", %{"ok" => true}) == {:error, :unavailable}
        assert claim(broken) == {:error, :unavailable}
      end

      assert Harness.truth(ctx.prefix, "elzoo_webhook_deliveries") == []
    end
  end

  describe "issue #1743: budgeted JSON walk/encode, raw Req, and IP-pinned transport" do
    test "refuses 25-level shared-subterm list and map DAGs fast with bounded memory", %{
      ctx: ctx,
      b: b
    } do
      assert {:ok, :applied} = register(b, endpoint("e1"))

      builders = [
        {"list-dag", fn -> Enum.reduce(1..25, "a", fn _, acc -> [acc, acc] end) end},
        {"map-dag", fn -> Enum.reduce(1..25, "a", fn _, acc -> %{"l" => acc, "r" => acc} end) end}
      ]

      for {label, build} <- builders do
        test_pid = self()

        {worker, ref} =
          spawn_monitor(fn ->
            payload = build.()
            started = System.monotonic_time(:millisecond)
            res = enqueue(b, "evt-#{label}", payload)
            elapsed = System.monotonic_time(:millisecond) - started
            {:total_heap_size, heap_words} = Process.info(self(), :total_heap_size)
            send(test_pid, {:dag_result, label, res, elapsed, heap_words})
          end)

        assert_receive {:dag_result, ^label, {:error, :invalid}, elapsed, heap_words}, 5_000
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
        assert elapsed < 1_000, "#{label} took #{elapsed}ms"
        # Heap stays bounded well under 2M words (~16 MB) instead of expanding 33.5M leaves.
        assert heap_words < 2_000_000, "#{label} heap #{heap_words} words"
      end

      assert Harness.truth(ctx.prefix, "elzoo_webhook_events") == []
    end

    test "refuses oversized flat list, map, binary, bignum, and escape expansion fast", %{
      ctx: ctx,
      b: b
    } do
      assert {:ok, :applied} = register(b, endpoint("e1"))

      big_int = Integer.pow(10, 10_000)

      oversized = [
        {"flat-list", List.duplicate(1, 100_000)},
        {"flat-map", Map.new(1..20_000, &{Integer.to_string(&1), 1})},
        {"flat-binary", String.duplicate("a", 1_000_000)},
        {"flat-invalid-utf8", String.duplicate(<<255>>, 1_000_000)},
        {"huge-bignum", Bitwise.bsl(1, 300_000)},
        {"shared-bignum-list", List.duplicate(big_int, 1_000)},
        {"escape-over", String.duplicate(<<0>>, 10_923)}
      ]

      for {label, payload} <- oversized do
        started = System.monotonic_time(:millisecond)
        assert {:error, :invalid} = enqueue(b, "evt-#{label}", payload)
        elapsed = System.monotonic_time(:millisecond) - started
        assert elapsed < 1_000, "#{label} took #{elapsed}ms"
      end

      assert Harness.truth(ctx.prefix, "elzoo_webhook_events") == []
    end

    test "enforces exact 65,536-byte and depth-32 bounds and matches canonical Jason", %{
      ctx: ctx,
      b: b
    } do
      assert {:ok, :applied} = register(b, endpoint("e1"))

      # Exact 65,536-byte list: [10,1,1,...] -> 2 + 2 + 32,766 + 32,766 = 65,536 bytes.
      exact_list = [10 | List.duplicate(1, 32_766)]
      over_list = [100 | List.duplicate(1, 32_766)]
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-list-max", exact_list)
      assert {:error, :invalid} = enqueue(b, "evt-list-over", over_list)

      # Exact 65,536-byte map: {"k":"aaa..."} -> 2 + 3 + 1 + 2 + 65,528 = 65,536 bytes.
      exact_map = %{"k" => String.duplicate("a", 65_528)}
      over_map = %{"k" => String.duplicate("a", 65_529)}
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-map-max", exact_map)
      assert {:error, :invalid} = enqueue(b, "evt-map-over", over_map)

      # Exact 65,536-byte positive and negative integers.
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-int-max", Integer.pow(10, 65_535))
      assert {:error, :invalid} = enqueue(b, "evt-int-over", Integer.pow(10, 65_536))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-neg-max", -Integer.pow(10, 65_534))
      assert {:error, :invalid} = enqueue(b, "evt-neg-over", -Integer.pow(10, 65_535))

      # Exact escape-heavy string: 10,922 NULs -> 10,922 * 6 + 2 = 65,534 bytes.
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-esc-max", String.duplicate(<<0>>, 10_922))

      # Empty-key maps at the 6*n minimum bound.
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-empty-key", %{"" => 0, "a" => 0})

      # Depth 32 passes; depth 33 fails (lists and maps).
      depth32_list = Enum.reduce(1..32, 1, fn _, acc -> [acc] end)
      depth33_list = [depth32_list]
      depth32_map = Enum.reduce(1..32, 1, fn _, acc -> %{"a" => acc} end)
      depth33_map = %{"a" => depth32_map}
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-d32-l", depth32_list)
      assert {:error, :invalid} = enqueue(b, "evt-d33-l", depth33_list)
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-d32-m", depth32_map)
      assert {:error, :invalid} = enqueue(b, "evt-d33-m", depth33_map)

      # Canonical parity against Jason ordered encoding across escapes, UTF-8, byte order, numbers.
      tricky = %{
        "é" => [nil, true, false, 0, -42, 1.5, 0.0, %{}, []],
        "a" => "quote\"slash\\ctrl:\0\b\t\n\f\r\x1f/utf8:é€🚀",
        "Z" => Integer.pow(10, 1025),
        "" => "empty-key",
        <<0>> => "nul-key"
      }

      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-parity", tricky)

      [[stored]] =
        Harness.truth(ctx.prefix, "elzoo_webhook_events", "event_id, payload")
        |> Enum.filter(fn [id, _] -> id == "evt-parity" end)
        |> Enum.map(fn [_, payload] -> [payload] end)

      assert stored == WebhookOut.canonical(tricky)
    end

    test "enforces compressed: false and raw: true even when transport sets compressed: true, raw: false",
         %{ctx: ctx} do
      test_pid = self()

      capture_adapter = fn req ->
        send(test_pid, {:captured_req, req})

        {req,
         Req.Response.new(
           status: 200,
           headers: %{"content-encoding" => ["gzip"], "content-type" => ["application/json"]},
           body: "not-valid-gzip-or-json"
         )}
      end

      {:ok, b} =
        hooks(ctx,
          transport: fn _target ->
            {:ok,
             [
               base_url: "https://93.184.215.14:8443/api?ignored=1#frag",
               compressed: true,
               raw: false,
               retry: :transient,
               redirect: true,
               adapter: capture_adapter
             ]}
          end
        )

      assert {:ok, :applied} = register(b, endpoint("raw-ep"))
      assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-raw", %{"ok" => true})
      assert [{t, {:ok, :applied}}] = round!(ctx, b)
      assert {:ok, %{state: :delivered}} = status(b, t)

      assert_receive {:captured_req, req}
      assert req.options[:compressed] == false
      assert req.options[:raw] == true
      assert req.options[:retry] == false
      assert req.options[:redirect] == false
      refute Map.has_key?(req.options, :base_url)
      assert req.url.host == "93.184.215.14"
      assert req.url.port == 8443
      assert req.url.path == "/hooks/raw-ep"
      assert req.url.query == nil
      assert req.url.fragment == nil
      assert Req.Request.get_header(req, "accept-encoding") == []
    end

    test "preserves transport-pinned url and base_url with endpoint path, query, and Host", %{
      ctx: ctx
    } do
      policy = EgressPolicy.policy(hosts: [@host], ports: [443, 8443])
      test_pid = self()

      plug = fn conn ->
        send(
          test_pid,
          {:pinned_plug,
           %{
             host: conn.host,
             port: conn.port,
             path: conn.request_path,
             query: conn.query_string,
             headers: conn.req_headers
           }}
        )

        Plug.Conn.send_resp(conn, 200, "ok")
      end

      for {mode, transport_opts} <- [
            {"url", [url: "https://93.184.215.14:8443/ignored?old=1#frag", plug: plug]},
            {"base_url", [base_url: "https://93.184.215.14:8443", plug: plug]},
            {"base_url_pqf", [base_url: "https://93.184.215.14:8443/api/v1?x=1#frag", plug: plug]},
            {"base_url_uri",
             [
               base_url: %URI{
                 scheme: "https",
                 host: "93.184.215.14",
                 port: 8443,
                 path: "/api",
                 query: "q=1",
                 fragment: "frag"
               },
               plug: plug
             ]},
            {"base_url_fun",
             [base_url: fn -> "https://93.184.215.14:8443/api?x=1#frag" end, plug: plug]},
            {"base_url_mfa",
             [
               base_url: {Function, :identity, ["https://93.184.215.14:8443/api?x=1#frag"]},
               plug: plug
             ]},
            {"custom_host",
             [
               url: "https://93.184.215.14:8443",
               headers: [{"host", "custom.example.com"}],
               plug: plug
             ]}
          ] do
        {:ok, b} =
          hooks(ctx,
            policy: fn _tenant -> {:ok, policy} end,
            transport: fn _target -> {:ok, transport_opts} end
          )

        ep_id = "pin-#{mode}"
        ev_name = "pin.#{mode}"

        assert {:ok, :applied} =
                 register(
                   b,
                   endpoint(ep_id, %{
                     url: "https://#{@host}:8443/hooks/#{ep_id}?k=v&n=2",
                     events: [ev_name]
                   })
                 )

        assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-#{mode}", ev_name, %{"m" => mode})
        assert [{t, {:ok, :applied}}] = round!(ctx, b)
        assert {:ok, %{state: :delivered}} = status(b, t)

        assert_receive {:pinned_plug, seen}
        assert seen.host == "93.184.215.14"
        assert seen.port == 8443
        assert seen.path == "/hooks/#{ep_id}"
        assert seen.query == "k=v&n=2"

        expected_host = if mode == "custom_host", do: "custom.example.com", else: "#{@host}:8443"
        assert Harness.header(seen.headers, "host") == expected_host
      end
    end

    test "refuses malformed, hostless, or invalid-port pinned url and base_url as not_sent unavailable",
         %{ctx: ctx} do
      test_pid = self()

      plug = fn conn ->
        send(test_pid, :unexpected_request)
        Plug.Conn.send_resp(conn, 200, "ok")
      end

      bad_transports = [
        [base_url: ""],
        [base_url: "/relative-only"],
        [base_url: fn -> "/no-host" end],
        [base_url: :bad_base],
        [base_url: "https://93.184.215.14:65536"],
        [base_url: "https://93.184.215.14:0"],
        [base_url: "https://93.184.215.14:abc"],
        [base_url: %URI{scheme: "https", host: "93.184.215.14", port: 65_536}],
        [base_url: fn -> "https://93.184.215.14:65536" end],
        [url: "https://93.184.215.14:65536"],
        [url: "https://93.184.215.14:0"],
        [url: "https://93.184.215.14:abc"],
        [url: "https://93.184.215.14:008443"],
        [base_url: "https://93.184.215.14:008443"],
        [url: %URI{scheme: "https", host: "93.184.215.14", port: 65_536}],
        [url: "/relative-only"],
        [url: nil, url: "https://93.184.215.14:65536"],
        [url: "https://93.184.215.14:8443", url: "https://93.184.215.14:65536"],
        [url: "https://93.184.215.14:8443", url: "https://93.184.215.14:8443"]
      ]

      for {opts, idx} <- Enum.with_index(bad_transports) do
        {:ok, b} =
          hooks(ctx,
            transport: fn _target -> {:ok, opts ++ [plug: plug]} end
          )

        ep_id = "bad-pin-#{idx}"
        ev_name = "bad.pin.#{idx}"

        assert {:ok, :applied} =
                 register(b, endpoint(ep_id, %{events: [ev_name]}))

        assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-bad-pin-#{idx}", ev_name, %{"i" => idx})
        assert [{t, {:ok, :applied}}] = round!(ctx, b)
        assert {:ok, %{state: :pending, try: 1}} = status(b, t)
        refute_received :unexpected_request
        assert Enum.any?(observations(ctx), &(Enum.at(&1, 2) == "not_sent:unavailable"))
      end
    end

    test "sends directly to transport-pinned url and base_url over live TCP via Req.Finch without re-resolving",
         %{ctx: ctx} do
      for mode <- [:base_url, :url] do
        {:ok, listen} =
          :gen_tcp.listen(0, [
            :binary,
            packet: :raw,
            active: false,
            reuseaddr: true,
            ip: {127, 0, 0, 1}
          ])

        on_exit(fn -> :gen_tcp.close(listen) end)
        {:ok, port} = :inet.port(listen)

        server =
          Task.async(fn ->
            {:ok, sock} = :gen_tcp.accept(listen, 5_000)
            raw_req = recv_http_request(sock, "")

            :ok =
              :gen_tcp.send(
                sock,
                "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Type: application/json\r\nContent-Length: 10\r\n\r\nnot-a-gzip"
              )

            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            raw_req
          end)

        {:ok, b} =
          hooks(ctx,
            send_timeout_ms: 2_000,
            transport: fn _target ->
              {:ok,
               [
                 {mode, "http://127.0.0.1:#{port}/api/v1?ignored=1#frag"},
                 connect_options: [timeout: 2_000],
                 compressed: true,
                 raw: false
               ]}
            end
          )

        ev_name = "tcp.#{mode}"

        assert {:ok, :applied} =
                 register(
                   b,
                   endpoint("tcp-#{mode}", %{
                     url: "https://#{@host}/hooks/tcp-#{mode}?token=ok",
                     events: [ev_name]
                   })
                 )

        assert {:ok, %{deliveries: 1}} = enqueue(b, "evt-tcp-#{mode}", ev_name, %{"pin" => true})
        assert [{t, {:ok, :applied}}] = round!(ctx, b)
        assert {:ok, %{state: :delivered}} = status(b, t)

        raw_req = Task.await(server, 5_000)
        [head, body] = String.split(raw_req, "\r\n\r\n", parts: 2)
        [req_line | header_lines] = String.split(head, "\r\n")

        assert req_line == "POST /hooks/tcp-#{mode}?token=ok HTTP/1.1"

        headers =
          Enum.map(header_lines, fn line ->
            [k, v] = String.split(line, ":", parts: 2)
            {String.downcase(k), String.trim(v)}
          end)

        assert Harness.header(headers, "host") == @host
        assert Enum.all?(headers, fn {k, _} -> k != "accept-encoding" end)
        assert body == ~s({"pin":true})
        assert Harness.verify_signature(ctx.secret, headers, body)
      end
    end
  end

  defp recv_http_request(sock, buf) do
    case String.split(buf, "\r\n\r\n", parts: 2) do
      [head, body] ->
        len =
          head
          |> String.split("\r\n")
          |> Enum.drop(1)
          |> Enum.find_value(0, fn line ->
            case String.split(line, ":", parts: 2) do
              [k, v] ->
                if String.downcase(k) == "content-length",
                  do: v |> String.trim() |> String.to_integer()

              _ ->
                nil
            end
          end)

        if byte_size(body) >= len do
          head <> "\r\n\r\n" <> binary_part(body, 0, len)
        else
          {:ok, chunk} = :gen_tcp.recv(sock, 0, 5_000)
          recv_http_request(sock, buf <> chunk)
        end

      [_] ->
        {:ok, chunk} = :gen_tcp.recv(sock, 0, 5_000)
        recv_http_request(sock, buf <> chunk)
    end
  end
end
