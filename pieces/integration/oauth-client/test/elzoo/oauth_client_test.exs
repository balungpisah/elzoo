# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/oauth_client_test_helper.exs", __DIR__)

defmodule Elzoo.OauthClientTest do
  # The cases share one database server and hold row locks across connections: not async.
  use ExUnit.Case, async: false
  alias Elzoo.EgressPolicy
  alias Elzoo.Encryption
  alias Elzoo.OauthClient, as: OC

  alias Elzoo.OauthClientTest.{
    AppRepo,
    Harness,
    OwnerRepo,
    RepeatableRepo,
    Server,
    ShadowRepo,
    ShortRepo
  }

  alias Elzoo.Secrets.Credential
  alias Elzoo.TenantIsolation, as: TI

  @moduletag :capture_log
  @secret "client-secret-QpX7"
  @secret_ref %{ref: "vault/oauth-client-ref", scope: "oauth-scope-ref"}
  @key :binary.copy(<<7>>, 32)
  @far 9_000_000_000_000
  @t0 1_000_000_000
  @hour 3_600_000
  @denied :insufficient_privilege
  @errors [
    :invalid,
    :in_transaction,
    :isolation,
    :unknown_provider,
    :unknown_connection,
    :conflict,
    :scope,
    :invalid_state,
    :not_active,
    :reauthorization_required,
    :revoked,
    :egress,
    :secret_unavailable,
    :seal,
    :exchange_refused,
    :exchange_unknown,
    :malformed_response,
    :unavailable
  ]

  setup_all do
    if Enum.any?([OwnerRepo, AppRepo, RepeatableRepo], &Process.whereis/1),
      do: raise("the oauth client test Repos are already running")

    role = Harness.start_repos!()
    on_exit(fn -> Enum.each([OwnerRepo, AppRepo, RepeatableRepo], &Harness.stop!/1) end)
    {:ok, role: role}
  end

  setup %{role: role} do
    p = Harness.install!(role)
    on_exit(fn -> Harness.drop!(p) end)
    {:ok, clock} = Agent.start_link(fn -> @t0 end)
    ctx = %{p: p, server: Server.start(), clock: clock, me: self(), role: role}
    {:ok, Map.put(ctx, :b, binding!(ctx))}
  end

  # ------------------------------------------------------------ fixtures

  defp provider(id, overrides \\ %{}) do
    Map.merge(
      %{
        provider_id: id,
        authorization_endpoint: "https://auth.example.com/authorize?audience=tools",
        token_endpoint: "https://auth.example.com/token",
        revocation_endpoint: "https://auth.example.com/revoke",
        redirect_uri: "https://app.example.org/oauth/callback",
        client_id: "client-1",
        client_secret_ref: @secret_ref,
        client_auth: :client_secret_basic,
        scopes_allowed: ["read", "write", "tools:call"],
        refresh_rotation: false,
        default_lifetime_s: nil
      },
      overrides
    )
  end

  defp providers do
    [
      provider("acme"),
      provider("post", %{client_auth: :client_secret_post}),
      provider("public", %{client_auth: :none, client_secret_ref: nil}),
      provider("rotating", %{refresh_rotation: true}),
      provider("norevoke", %{revocation_endpoint: nil}),
      provider("lifetime", %{default_lifetime_s: 120}),
      provider("private", %{
        token_endpoint: "https://private.example.com/token",
        revocation_endpoint: "https://private.example.com/revoke"
      }),
      provider("down", %{token_endpoint: "https://down.example.com/token"})
    ]
  end

  defp policy,
    do:
      EgressPolicy.policy(
        hosts: ["auth.example.com", "private.example.com", "down.example.com"],
        ports: [443]
      )

  defp opts(ctx) do
    test = ctx.me
    plug = Server.plug(ctx.server, test)
    clock = ctx.clock

    [
      repo: AppRepo,
      prefix: ctx.p,
      providers: providers(),
      policy: policy(),
      resolver: &resolve/1,
      transport: fn target ->
        send(test, {:transport, target})
        {:ok, [plug: plug]}
      end,
      secrets: fn request -> %{grant: request, resolver: &secret/2} end,
      sealing: %{key_id: "k1", key: fn -> {:ok, key()} end, keys: &keys/2},
      clock: fn -> Agent.get(clock, & &1) end
    ]
  end

  defp binding!(ctx, overrides \\ []) do
    {:ok, b} = OC.new(Keyword.merge(opts(ctx), overrides))
    b
  end

  # The resolver double: a public address for the allowlisted name, a private one, a failure.
  defp resolve("auth.example.com"), do: {:ok, [{93, 184, 216, 34}]}
  defp resolve("private.example.com"), do: {:ok, [{10, 0, 0, 7}]}
  defp resolve(_host), do: {:error, :unavailable}

  defp secret(ref, scope),
    do: {:ok, %{ref: ref, scope: scope, value: @secret, version: 1, expires_at_unix_ms: @far}}

  defp key, do: %Credential{value: @key, version: 1, expires_at_unix_ms: @far}
  defp keys("k1", 1), do: {:ok, key()}
  defp keys(_key_id, _version), do: {:error, :not_found}

  defp set_clock(ctx, t), do: Agent.update(ctx.clock, fn _ -> t end)

  # The test server's tokens are RFC 6750 b64tokens of more than 24 bytes.
  defp tok(prefix), do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp body(overrides \\ []) do
    base = %{
      "access_token" => tok("at-"),
      "token_type" => "Bearer",
      "expires_in" => 3_600,
      "refresh_token" => tok("rt-")
    }

    Enum.reduce(overrides, base, fn
      {k, :drop}, acc -> Map.delete(acc, to_string(k))
      {k, v}, acc -> Map.put(acc, to_string(k), v)
    end)
  end

  # A valid token response of exactly n bytes (JSON allows trailing whitespace).
  defp padded(n) do
    json = Jason.encode!(body())
    json <> String.duplicate(" ", n - byte_size(json))
  end

  defp respond(ctx, reply), do: Server.respond(ctx.server, fn _req, _n -> reply end)

  defp begin!(b, id, opts \\ []) do
    assert {:ok, %{authorization_url: url} = result} =
             OC.begin_authorization(b, Keyword.get(opts, :tenant, "T1"), %{
               connection_id: id,
               provider_id: Keyword.get(opts, :provider, "acme"),
               scopes: Keyword.get(opts, :scopes, ["read", "tools:call"])
             })

    assert Map.keys(result) == [:authorization_url]
    url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.put("url", url)
  end

  defp complete(b, state, tenant \\ "T1"),
    do: OC.complete_authorization(b, tenant, %{state: state, code: "code-1"})

  # The code exchange of the test server: the verifier must match the URL's S256 challenge and
  # the client must authenticate as its provider declares; anything else is invalid_grant.
  defp code_server(ctx, query, provider_id, reply) do
    p = Enum.find(providers(), &(&1.provider_id == provider_id))

    Server.respond(ctx.server, fn req, _n ->
      f = req.form

      if req.method == "POST" and req.path == "/token" and
           f["grant_type"] == "authorization_code" and f["code"] == "code-1" and
           f["redirect_uri"] == p.redirect_uri and pkce?(f["code_verifier"], query) and
           client?(req, p),
         do: reply,
         else: {400, %{"error" => "invalid_grant"}}
    end)
  end

  defp pkce?(verifier, query) do
    is_binary(verifier) and verifier =~ ~r/\A[A-Za-z0-9_-]{43}\z/ and
      query["code_challenge_method"] == "S256" and
      Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) ==
        query["code_challenge"]
  end

  defp client?(req, %{client_auth: :client_secret_basic}) do
    req.headers["authorization"] == "Basic " <> Base.encode64("client-1:" <> @secret) and
      not Map.has_key?(req.form, "client_secret") and not Map.has_key?(req.form, "client_id")
  end

  defp client?(req, %{client_auth: :client_secret_post}) do
    req.form["client_id"] == "client-1" and req.form["client_secret"] == @secret and
      not Map.has_key?(req.headers, "authorization")
  end

  defp client?(req, %{client_auth: :none}) do
    req.form["client_id"] == "client-1" and not Map.has_key?(req.form, "client_secret") and
      not Map.has_key?(req.headers, "authorization")
  end

  # begin, the consent, complete: the connection is active with the returned tokens.
  defp authorize!(ctx, id, opts \\ []) do
    b = Keyword.get(opts, :b, ctx.b)
    provider = Keyword.get(opts, :provider, "acme")
    tenant = Keyword.get(opts, :tenant, "T1")
    query = begin!(b, id, provider: provider, tenant: tenant)
    tokens = Keyword.get_lazy(opts, :body, fn -> body() end)
    code_server(ctx, query, provider, {200, tokens})
    assert {:ok, %{state: :active} = c} = complete(b, query["state"], tenant)
    %{query: query, body: tokens, connection: c}
  end

  # Every access_token/3 result in this file passes here: {:ok, binary} or {:error, listed atom}.
  defp token(b, id, tenant \\ "T1") do
    result = OC.access_token(b, tenant, %{connection_id: id})

    assert match?({:ok, t} when is_binary(t), result) or
             match?({:error, r} when r in @errors, result)

    result
  end

  defp get(b, id, tenant \\ "T1"), do: OC.get(b, tenant, %{connection_id: id})
  defp revoke(b, id, tenant \\ "T1"), do: OC.revoke(b, tenant, %{connection_id: id})

  defp connect(b, id, provider, scopes \\ ["read", "write"], tenant \\ "T1"),
    do: OC.connect_client(b, tenant, %{connection_id: id, provider_id: provider, scopes: scopes})

  defp since(ctx, n), do: Enum.drop(Server.requests(ctx.server), n)

  defp flush_transport do
    receive do
      {:transport, _} -> flush_transport()
    after
      0 -> :ok
    end
  end

  # ------------------------------------------------------------ 1

  test "1 the code flow with PKCE under each client authentication", ctx do
    for provider <- ["acme", "post", "public"] do
      id = "c-" <> provider
      %{query: q, body: tokens, connection: c} = authorize!(ctx, id, provider: provider)

      assert String.starts_with?(q["url"], "https://auth.example.com/authorize?audience=tools&")
      assert q["response_type"] == "code" and q["client_id"] == "client-1"
      assert q["redirect_uri"] == "https://app.example.org/oauth/callback"
      assert q["scope"] == "read tools:call" and q["code_challenge_method"] == "S256"
      assert byte_size(q["state"]) == 43 and byte_size(q["code_challenge"]) == 43

      assert c == %{
               connection_id: id,
               provider_id: provider,
               grant: :authorization_code,
               scopes: ["read", "tools:call"],
               state: :active,
               expires_at_ms: @t0 + @hour,
               revision: 2
             }

      n = Server.count(ctx.server)
      assert token(ctx.b, id) == {:ok, tokens["access_token"]}
      assert Server.count(ctx.server) == n
    end

    assert Server.count(ctx.server) == 3

    assert Enum.all?(
             Server.requests(ctx.server),
             &(&1.host == "auth.example.com" and
                 &1.headers["content-type"] == "application/x-www-form-urlencoded")
           )

    assert_received {:transport,
                     %{host: "auth.example.com", port: 443, addresses: [{93, 184, 216, 34}]}}
  end

  # ------------------------------------------------------------ 2

  test "2 a state is used once, by its own tenant, before it expires", ctx do
    %{query: q1} = authorize!(ctx, "s1")
    n = Server.count(ctx.server)
    # replayed after success
    assert complete(ctx.b, q1["state"]) == {:error, :invalid_state}

    # replayed after a refused exchange
    q2 = begin!(ctx.b, "s2")
    respond(ctx, {400, %{"error" => "invalid_request"}})
    assert complete(ctx.b, q2["state"]) == {:error, :exchange_refused}
    assert complete(ctx.b, q2["state"]) == {:error, :invalid_state}

    # of another tenant, expired at 600,000 ms, unknown
    q3 = begin!(ctx.b, "s3", tenant: "T2")
    assert complete(ctx.b, q3["state"]) == {:error, :invalid_state}
    q4 = begin!(ctx.b, "s4")
    q5 = begin!(ctx.b, "s5")
    set_clock(ctx, @t0 + 600_000)
    assert complete(ctx.b, q4["state"]) == {:error, :invalid_state}
    unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    assert complete(ctx.b, unknown) == {:error, :invalid_state}
    assert Server.count(ctx.server) == n + 1

    # accepted at 599,999 ms; the T2 state is still unused for T2
    set_clock(ctx, @t0 + 599_999)
    code_server(ctx, q5, "acme", {200, body()})
    assert {:ok, %{state: :active}} = complete(ctx.b, q5["state"])
    code_server(ctx, q3, "acme", {200, body()})
    assert {:ok, %{state: :active}} = complete(ctx.b, q3["state"], "T2")
    assert Server.count(ctx.server) == n + 3
  end

  # ------------------------------------------------------------ 3

  test "3 refused, malformed, redirected and failed exchanges leave the connection as it was",
       ctx do
    malformed = {:error, :malformed_response}
    unknown = {:error, :exchange_unknown}

    cases = [
      {{400, %{"error" => "invalid_request"}}, {:error, :exchange_refused}},
      {{200, body(access_token: String.duplicate("a", 4_096))}, :ok},
      {{200, body(access_token: String.duplicate("a", 4_097))}, malformed},
      {{200, body(access_token: "")}, malformed},
      {{200, body(access_token: :drop)}, malformed},
      {{200, padded(65_536)}, :ok},
      {{200, padded(65_537)}, malformed},
      {{200, body(token_type: "Bearer")}, :ok},
      {{200, body(token_type: "bEaReR")}, :ok},
      {{200, body(token_type: "mac")}, malformed},
      {{200, body(token_type: :drop)}, malformed},
      {{200, body(expires_in: 1)}, :ok},
      {{200, body(expires_in: 31_536_000)}, :ok},
      {{200, body(expires_in: 0)}, malformed},
      {{200, body(expires_in: 31_536_001)}, malformed},
      {{200, body(expires_in: "3600")}, malformed},
      {{200, body(refresh_token: String.duplicate("r", 4_096))}, :ok},
      {{200, body(refresh_token: String.duplicate("r", 4_097))}, malformed},
      {{200, body(refresh_token: "")}, malformed},
      {{200, body(scope: "read")}, :ok},
      {{200, body(scope: 7)}, malformed},
      {{200, "[]"}, malformed},
      {{200, "not json"}, malformed},
      {{302, %{}, [{"location", "https://auth.example.com/elsewhere"}]}, unknown},
      {{503, %{"error" => "temporarily_unavailable"}}, unknown},
      {{:transport_error, :closed}, unknown}
    ]

    for {{reply, expected}, i} <- Enum.with_index(cases) do
      id = "x#{i}"
      q = begin!(ctx.b, id)
      respond(ctx, reply)

      case expected do
        :ok ->
          assert {:ok, %{state: :active, revision: 2}} = complete(ctx.b, q["state"]), "#{i}"

        error ->
          assert complete(ctx.b, q["state"]) == error, "#{i}"
          assert {:ok, %{state: :pending, revision: 1, expires_at_ms: nil}} = get(ctx.b, id)
      end
    end

    # One request per case; the redirect was not followed.
    assert Server.count(ctx.server) == length(cases)
    assert Enum.all?(Server.requests(ctx.server), &(&1.path == "/token"))
  end

  test "3 an exchange stopped at exchange_timeout_ms is unknown", ctx do
    b = binding!(ctx, exchange_timeout_ms: 300)
    q = begin!(b, "slow")
    respond(ctx, :never)
    {us, result} = :timer.tc(fn -> complete(b, q["state"]) end)
    assert result == {:error, :exchange_unknown}
    assert us >= 300_000 and us < 3_000_000
    assert_received {:holding, _}
    assert {:ok, %{state: :pending, revision: 1}} = get(b, "slow")
    assert complete(b, q["state"]) == {:error, :invalid_state}
  end

  # ------------------------------------------------------------ ELZ-508: runtime/bounded-call

  # Runs `call` in a spawned caller (trapping exits when asked); `await_caller/1` returns its
  # result and the messages it holds 100 ms after the return, and fails the test if the caller
  # died first.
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

  test "exchange_leaves_no_message", ctx do
    # 2,000 ms, so that the :never case reaches the provider's hold before its deadline.
    b = binding!(ctx, exchange_timeout_ms: 2_000)

    cases = [
      {{200, body()}, :active},
      {{400, %{"error" => "invalid_request"}}, {:error, :exchange_refused}},
      {:never, {:error, :exchange_unknown}}
    ]

    for {{reply, expected}, i} <- Enum.with_index(cases) do
      id = "nm#{i}"
      q = begin!(b, id)
      respond(ctx, reply)
      {result, messages} = await_caller(in_caller(fn -> complete(b, q["state"]) end, true))

      case expected do
        :active -> assert {:ok, %{state: :active}} = result, "#{i}"
        error -> assert result == error, "#{i}"
      end

      # The timed-out exchange was held by the provider, not stopped before it was sent.
      if reply == :never, do: assert_received({:holding, _}, "#{i}")

      refute Enum.any?(messages, fn
               {:EXIT, _, _} -> true
               {:DOWN, _, _, _, _} -> true
               {ref, _} when is_reference(ref) -> true
               _ -> false
             end),
             "#{i}: #{inspect(messages)}"
    end
  end

  test "killed_exchange", ctx do
    # The deadline (30,000 ms) cannot pass first: the kill, not a timeout, ends the exchange.
    b = binding!(ctx, exchange_timeout_ms: 30_000)
    q = begin!(b, "killed")
    respond(ctx, {:hold, {200, body()}})
    {caller_pid, _} = caller = in_caller(fn -> complete(b, q["state"]) end, false)
    assert_receive {:holding, request}, 10_000
    # The hold is this live exchange's: its request is alive and the caller has not returned.
    assert Process.alive?(request)
    refute_received {:caller_done, ^caller_pid, _, _}
    Process.exit(request, :kill)
    # As scenario 3 "an exchange stopped at exchange_timeout_ms is unknown" leaves it.
    assert {{:error, :exchange_unknown}, []} = await_caller(caller)
    assert {:ok, %{state: :pending, revision: 1}} = get(b, "killed")
    assert complete(b, q["state"]) == {:error, :invalid_state}
  end

  test "caller_death_stops_exchange", ctx do
    # The deadline (30,000 ms) lies past the 5,000 ms window below, so only the caller's death
    # can end the held request within it.
    b = binding!(ctx, exchange_timeout_ms: 30_000)
    q = begin!(b, "orphan")
    respond(ctx, {:hold, {200, body()}})
    {caller, caller_ref} = in_caller(fn -> complete(b, q["state"]) end, false)
    assert_receive {:holding, request}, 10_000
    ref = Process.monitor(request)
    killed_at = System.monotonic_time(:millisecond)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^request, _}, 5_000
    assert System.monotonic_time(:millisecond) - killed_at < 5_000
  end

  # ------------------------------------------------------------ 4

  test "4 freshness at the skew edge and at half a short lifetime", ctx do
    %{body: first} = authorize!(ctx, "k")
    expires = @t0 + @hour
    second = body(expires_in: 40, refresh_token: :drop)
    respond(ctx, {200, second})
    n = Server.count(ctx.server)

    # valid until now + skew_ms: no exchange; until now + skew_ms - 1: refreshed
    set_clock(ctx, expires - 60_000)
    assert token(ctx.b, "k") == {:ok, first["access_token"]}
    assert Server.count(ctx.server) == n
    t1 = expires - 59_999
    set_clock(ctx, t1)
    assert token(ctx.b, "k") == {:ok, second["access_token"]}

    assert [%{path: "/token", form: form}] = since(ctx, n)
    assert form == %{"grant_type" => "refresh_token", "refresh_token" => first["refresh_token"]}
    assert {:ok, %{expires_at_ms: e, revision: 3}} = get(ctx.b, "k")
    assert e == t1 + 40_000

    # expires_in 40 below skew_ms 60,000: fresh with 20,000 ms left, refreshed with 19,999
    third = body()
    respond(ctx, {200, third})
    set_clock(ctx, t1 + 20_000)
    assert token(ctx.b, "k") == {:ok, second["access_token"]}
    assert Server.count(ctx.server) == n + 1
    set_clock(ctx, t1 + 20_001)
    assert token(ctx.b, "k") == {:ok, third["access_token"]}

    # the refresh without refresh_token kept the old one
    assert [_, %{form: %{"refresh_token" => kept}}] = since(ctx, n)
    assert kept == first["refresh_token"]
  end

  test "4 without expires_in: default_lifetime_s, or with it nil an exchange at each call", ctx do
    assert connect(ctx.b, "life", "lifetime") == {:ok, :applied}
    one = body(expires_in: :drop)
    respond(ctx, {200, one})
    assert token(ctx.b, "life") == {:ok, one["access_token"]}
    assert {:ok, %{expires_at_ms: e}} = get(ctx.b, "life")
    assert e == @t0 + 120_000
    set_clock(ctx, @t0 + 60_000)
    assert token(ctx.b, "life") == {:ok, one["access_token"]}
    assert Server.count(ctx.server) == 1

    assert connect(ctx.b, "none", "acme") == {:ok, :applied}
    respond(ctx, {200, two = body(expires_in: :drop)})
    assert token(ctx.b, "none") == {:ok, two["access_token"]}
    assert {:ok, %{expires_at_ms: e}} = get(ctx.b, "none")
    assert e == @t0 + 60_000
    respond(ctx, {200, three = body(expires_in: :drop)})
    assert token(ctx.b, "none") == {:ok, three["access_token"]}
    assert Server.count(ctx.server) == 3
  end

  # ------------------------------------------------------------ 5

  @tag :refresh_deadline
  test "5 two concurrent callers make one refresh, also below skew_ms", ctx do
    deadline =
      binding!(ctx,
        refresh_deadline: %{lock_wait_ms: 5_000, overhead_ms: 500, persistence_reserve_ms: 400}
      )

    for {id, reply, b} <- [
          {"one", body(), ctx.b},
          {"short", body(expires_in: 40), ctx.b},
          {"deadline", body(), deadline}
        ] do
      set_clock(ctx, @t0)
      authorize!(ctx, id)
      set_clock(ctx, @t0 + @hour)
      n = Server.count(ctx.server)
      # The plug holds the first refresh only; any later request is answered at once.
      Server.respond(ctx.server, fn _req, k ->
        if k == n + 1, do: {:hold, {200, reply}}, else: {200, reply}
      end)

      callers = for _ <- 1..2, do: Task.async(fn -> token(b, id) end)
      assert_receive {:holding, holder}, 5_000
      # The second caller is seen waiting on the connection row lock, or (without the lock)
      # reaches the server itself.
      barrier!(ctx, n)
      send(holder, :go)
      token = reply["access_token"]
      assert Task.await_many(callers, 10_000) == [{:ok, token}, {:ok, token}]
      assert Server.count(ctx.server) == n + 1
    end
  end

  @tag :refresh_deadline
  test "slow rotation under short and suitable Repo timeouts", ctx do
    start_supervised!(
      {ShortRepo,
       url: Harness.url!(),
       log: false,
       pool_size: 2,
       timeout: 200,
       after_connect: {Harness, :connect, [ctx.role, nil]}}
    )

    declaration = %{lock_wait_ms: 500, overhead_ms: 1_000, persistence_reserve_ms: 300}

    for {id, repo, opts} <- [
          {"explicit", ShortRepo, [refresh_deadline: declaration]},
          {"too-short", ShortRepo, []},
          {"suitable", AppRepo, []}
        ] do
      b = binding!(ctx, [repo: repo, exchange_timeout_ms: 2_000] ++ opts)
      set_clock(ctx, @t0)
      old = authorize!(ctx, id, provider: "rotating")
      set_clock(ctx, @t0 + @hour)
      n = Server.count(ctx.server)
      rotated = body()

      Server.respond(ctx.server, fn req, k ->
        if req.form["refresh_token"] == old.body["refresh_token"] and k == n + 1 do
          {:hold, {200, rotated}}
        else
          {400, %{"error" => "invalid_grant"}}
        end
      end)

      caller = Task.async(fn -> token(b, id) end)
      assert_receive {:holding, holder}, 2_000
      Process.sleep(500)
      send(holder, :go)
      result = Task.await(caller)
      assert Server.count(ctx.server) == n + 1

      if id == "too-short" do
        assert result == {:error, :unavailable}
        assert get(ctx.b, id) == {:ok, old.connection}
        assert token(ctx.b, id) == {:error, :reauthorization_required}
        assert [%{form: %{"refresh_token" => spent}}] = since(ctx, n + 1)
        assert spent == old.body["refresh_token"]
      else
        assert result == {:ok, rotated["access_token"]}
        assert {:ok, %{revision: rev}} = get(ctx.b, id)
        assert rev == old.connection.revision + 1
        assert token(ctx.b, id) == result
        assert Server.count(ctx.server) == n + 1
        set_clock(ctx, @t0 + 2 * @hour)
        next = body()
        respond(ctx, {200, next})
        assert token(ctx.b, id) == {:ok, next["access_token"]}
        assert [%{form: %{"refresh_token" => saved}}] = since(ctx, n + 1)
        assert saved == rotated["refresh_token"]
      end
    end
  end

  @tag :refresh_deadline
  test "lock wait and transport preparation spend the same pre-dispatch budget", ctx do
    for {id, reserve} <- [{"not-enough", 1_600}, {"enough", 600}] do
      set_clock(ctx, @t0)
      old = authorize!(ctx, id, provider: "rotating")
      set_clock(ctx, @t0 + @hour)
      before = Harness.truth(ctx.p)
      n = Server.count(ctx.server)
      rotated = body()
      respond(ctx, {200, rotated})
      transport = ctx.b.transport

      b =
        binding!(ctx,
          exchange_timeout_ms: 1_000,
          refresh_deadline: %{
            lock_wait_ms: 400,
            overhead_ms: 1_800,
            persistence_reserve_ms: reserve
          },
          transport: fn target ->
            send(ctx.me, {:preparing, self()})
            receive do: (:prepared -> transport.(target))
          end
        )

      # Observe the caller waiting on the row before starting the lock delay.
      {:ok, caller} =
        TI.transact(AppRepo, %{tenant: "T1"}, fn ->
          Harness.q!(
            AppRepo,
            "SELECT 1 FROM #{Harness.table(ctx.p, :connections)} WHERE connection_id = $1 FOR UPDATE",
            [id]
          )

          task = Task.async(fn -> token(b, id) end)
          Harness.await_waiting!(1)
          Process.sleep(400)
          {:ok, task}
        end)

      assert_receive {:preparing, worker}, 1_000
      Process.sleep(400)
      send(worker, :prepared)
      result = Task.await(caller)

      if id == "not-enough" do
        # 800 ms exceeds the 600 ms dispatch window, but the exchange alone fits.
        assert since(ctx, n) == []
        assert result == {:error, :unavailable}
        assert Harness.truth(ctx.p) == before
        set_clock(ctx, @t0)
        assert token(ctx.b, id) == {:ok, old.body["access_token"]}
      else
        assert result == {:ok, rotated["access_token"]}
        assert length(since(ctx, n)) == 1
      end
    end
  end

  @tag :refresh_deadline
  test "an exchange task only spends a rotating token after admission", ctx do
    id = "starved"
    old = authorize!(ctx, id, provider: "rotating")
    set_clock(ctx, @t0 + @hour)
    n = Server.count(ctx.server)

    opts = [
      exchange_timeout_ms: 120,
      refresh_deadline: %{lock_wait_ms: 150, overhead_ms: 1_000, persistence_reserve_ms: 1_000}
    ]

    # One normal scheduler: the high-priority caller can prepare the request, but the
    # normal-priority worker cannot run until the 350 ms spinner yields.
    starve = fn target ->
      reply = ctx.b.transport.(target)
      Process.flag(:priority, :high)

      :erlang.spawn_opt(fn -> spin_until(System.monotonic_time(:millisecond) + 350) end, [
        :link,
        priority: :high
      ])

      reply
    end

    # 120 ms: killed before it runs. 1,000 ms: starts after the 150 ms cutoff,
    # while still alive; the worker itself must refuse dispatch.
    for timeout <- [120, 1_000] do
      b = binding!(ctx, Keyword.merge(opts, transport: starve, exchange_timeout_ms: timeout))

      caller =
        Task.async(fn ->
          :erlang.system_flag(:multi_scheduling, :block_normal)

          try do
            token(b, id)
          after
            :erlang.system_flag(:multi_scheduling, :unblock_normal)
          end
        end)

      result = Task.await(caller)
      assert since(ctx, n) == []
      assert result == {:error, :unavailable}
      assert get(ctx.b, id) == {:ok, old.connection}
    end

    respond(ctx, :never)
    assert token(binding!(ctx, opts), id) == {:error, :reauthorization_required}
    assert length(since(ctx, n)) == 1
    assert {:ok, %{state: :reauthorization_required, revision: rev}} = get(ctx.b, id)
    assert rev == old.connection.revision + 1
  end

  defp spin_until(deadline) do
    if System.monotonic_time(:millisecond) < deadline, do: spin_until(deadline)
  end

  test "opt-in client credentials refuse a checkout, dispatch once, then read fresh", ctx do
    b =
      binding!(ctx,
        refresh_deadline: %{lock_wait_ms: 1_000, overhead_ms: 200, persistence_reserve_ms: 200}
      )

    assert {:ok, :applied} = AppRepo.checkout(fn -> connect(b, "cc", "acme") end)
    assert {:error, :unavailable} = AppRepo.checkout(fn -> token(b, "cc") end)
    assert {:ok, {:error, :in_transaction}} = AppRepo.transaction(fn -> token(b, "cc") end)
    assert Server.count(ctx.server) == 0
    reply = body()
    respond(ctx, {200, reply})
    assert token(b, "cc") == {:ok, reply["access_token"]}
    assert token(b, "cc") == {:ok, reply["access_token"]}
    assert [%{form: %{"grant_type" => "client_credentials"}}] = Server.requests(ctx.server)
  end

  defp barrier!(ctx, n, tries \\ 500) do
    cond do
      Harness.waiting() == 1 or Server.count(ctx.server) > n + 1 ->
        :ok

      tries == 0 ->
        flunk("the second caller neither waited nor reached the server")

      true ->
        Process.sleep(10)
        barrier!(ctx, n, tries - 1)
    end
  end

  # ------------------------------------------------------------ 6

  test "6 a refresh refused invalid_grant requires reauthorization", ctx do
    authorize!(ctx, "g")
    set_clock(ctx, @t0 + @hour)
    respond(ctx, {400, %{"error" => "invalid_grant"}})
    assert token(ctx.b, "g") == {:error, :reauthorization_required}
    assert {:ok, %{state: :reauthorization_required, expires_at_ms: nil}} = get(ctx.b, "g")
    n = Server.count(ctx.server)
    assert token(ctx.b, "g") == {:error, :reauthorization_required}
    assert Server.count(ctx.server) == n

    # a new consent takes the same connection
    %{body: again} = authorize!(ctx, "g")
    assert token(ctx.b, "g") == {:ok, again["access_token"]}
  end

  test "6 a timed-out refresh: rotation spends the refresh token, no rotation keeps it", ctx do
    b = binding!(ctx, exchange_timeout_ms: 250)
    %{body: rot} = authorize!(ctx, "rot", provider: "rotating", b: b)
    %{body: keep} = authorize!(ctx, "keep", b: b)
    set_clock(ctx, @t0 + @hour)
    respond(ctx, :never)

    assert token(b, "rot") == {:error, :reauthorization_required}
    n = Server.count(ctx.server)
    assert token(b, "rot") == {:error, :reauthorization_required}
    assert Server.count(ctx.server) == n

    assert Enum.count(
             Server.requests(ctx.server),
             &(&1.form["refresh_token"] == rot["refresh_token"])
           ) ==
             1

    assert token(b, "keep") == {:error, :exchange_unknown}
    assert {:ok, %{state: :active, revision: 2}} = get(b, "keep")
    fresh = body()
    respond(ctx, {200, fresh})
    assert token(b, "keep") == {:ok, fresh["access_token"]}

    assert Enum.count(
             Server.requests(ctx.server),
             &(&1.form["refresh_token"] == keep["refresh_token"])
           ) ==
             2
  end

  test "6 the other outcomes: pending, no refresh token, another refusal, a malformed refresh",
       ctx do
    begin!(ctx.b, "pend")
    assert token(ctx.b, "pend") == {:error, :not_active}

    # an authorization code connection without a stored refresh token
    authorize!(ctx, "nort", body: body(refresh_token: :drop))
    set_clock(ctx, @t0 + @hour)
    n = Server.count(ctx.server)
    assert token(ctx.b, "nort") == {:error, :reauthorization_required}
    assert {:ok, %{state: :reauthorization_required}} = get(ctx.b, "nort")
    assert Server.count(ctx.server) == n

    set_clock(ctx, @t0)
    %{body: keep} = authorize!(ctx, "keep")
    %{body: rot} = authorize!(ctx, "rot", provider: "rotating")
    set_clock(ctx, @t0 + @hour)
    {:ok, before} = get(ctx.b, "keep")

    # a refusal other than invalid_grant changes nothing
    respond(ctx, {401, %{"error" => "invalid_client"}})
    assert token(ctx.b, "keep") == {:error, :exchange_refused}
    assert get(ctx.b, "keep") == {:ok, before}

    # a malformed refresh: nothing changes without rotation, the token is spent with it
    respond(ctx, {200, body(token_type: "mac")})
    assert token(ctx.b, "keep") == {:error, :malformed_response}
    assert get(ctx.b, "keep") == {:ok, before}
    assert token(ctx.b, "rot") == {:error, :reauthorization_required}
    m = Server.count(ctx.server)
    assert token(ctx.b, "rot") == {:error, :reauthorization_required}
    assert Server.count(ctx.server) == m

    fresh = body()
    respond(ctx, {200, fresh})
    assert token(ctx.b, "keep") == {:ok, fresh["access_token"]}
    sent = Enum.map(Server.requests(ctx.server), & &1.form["refresh_token"])
    assert Enum.count(sent, &(&1 == keep["refresh_token"])) == 3
    assert Enum.count(sent, &(&1 == rot["refresh_token"])) == 1
  end

  # ------------------------------------------------------------ 7

  test "7 client credentials: a token on first use, a new one after expiry, unknown changes nothing",
       ctx do
    assert connect(ctx.b, "svc", "post") == {:ok, :applied}
    assert connect(ctx.b, "svc", "post") == {:ok, :duplicate}
    assert connect(ctx.b, "svc", "post", ["write", "read"]) == {:error, :conflict}
    assert connect(ctx.b, "svc", "acme") == {:error, :conflict}

    assert OC.begin_authorization(ctx.b, "T1", %{
             connection_id: "svc",
             provider_id: "post",
             scopes: ["read"]
           }) == {:error, :conflict}

    assert get(ctx.b, "svc") ==
             {:ok,
              %{
                connection_id: "svc",
                provider_id: "post",
                grant: :client_credentials,
                scopes: ["read", "write"],
                state: :active,
                expires_at_ms: nil,
                revision: 1
              }}

    one = body(refresh_token: :drop)
    respond(ctx, {200, one})
    assert token(ctx.b, "svc") == {:ok, one["access_token"]}
    assert token(ctx.b, "svc") == {:ok, one["access_token"]}

    assert [%{path: "/token", form: form}] = Server.requests(ctx.server)

    assert form == %{
             "grant_type" => "client_credentials",
             "scope" => "read write",
             "client_id" => "client-1",
             "client_secret" => @secret
           }

    set_clock(ctx, @t0 + @hour)
    two = body(refresh_token: :drop)
    respond(ctx, {200, two})
    assert token(ctx.b, "svc") == {:ok, two["access_token"]}
    assert Server.count(ctx.server) == 2

    set_clock(ctx, @t0 + 2 * @hour)
    {:ok, before} = get(ctx.b, "svc")
    respond(ctx, {500, %{}})
    assert token(ctx.b, "svc") == {:error, :exchange_unknown}
    assert get(ctx.b, "svc") == {:ok, before}
    respond(ctx, {400, %{"error" => "invalid_client"}})
    assert token(ctx.b, "svc") == {:error, :exchange_refused}
    assert get(ctx.b, "svc") == {:ok, before}
    respond(ctx, {200, three = body()})
    assert token(ctx.b, "svc") == {:ok, three["access_token"]}
    assert Server.count(ctx.server) == 5

    # a revoked client credentials connection is not taken again
    respond(ctx, {200, ""})
    assert revoke(ctx.b, "svc") == {:ok, :applied}
    assert connect(ctx.b, "svc", "post") == {:error, :revoked}
    assert connect(ctx.b, "svc", "acme") == {:error, :conflict}
  end

  # ------------------------------------------------------------ 8

  test "8 revocation with an endpoint, without one, refused and repeated", ctx do
    %{body: tokens} = authorize!(ctx, "r1")
    respond(ctx, {200, ""})
    n = Server.count(ctx.server)
    assert revoke(ctx.b, "r1") == {:ok, :applied}
    assert [call] = since(ctx, n)
    assert call.path == "/revoke"
    assert call.form == %{"token" => tokens["refresh_token"], "token_type_hint" => "refresh_token"}
    assert call.headers["authorization"] == "Basic " <> Base.encode64("client-1:" <> @secret)
    assert {:ok, %{state: :revoked, expires_at_ms: nil, revision: 3}} = get(ctx.b, "r1")
    assert revoke(ctx.b, "r1") == {:ok, :duplicate}
    assert Server.count(ctx.server) == n + 1
    assert token(ctx.b, "r1") == {:error, :revoked}

    assert OC.begin_authorization(ctx.b, "T1", %{
             connection_id: "r1",
             provider_id: "acme",
             scopes: ["read"]
           }) == {:error, :revoked}

    # without an endpoint: no call
    authorize!(ctx, "r2", provider: "norevoke")
    m = Server.count(ctx.server)
    assert revoke(ctx.b, "r2") == {:ok, :applied}
    assert Server.count(ctx.server) == m
    assert token(ctx.b, "r2") == {:error, :revoked}

    # a refused call: still revoked
    authorize!(ctx, "r3")
    respond(ctx, {400, %{"error" => "unsupported_token_type"}})
    assert revoke(ctx.b, "r3") == {:ok, :applied}
    assert Server.count(ctx.server) == m + 2
    assert {:ok, %{state: :revoked}} = get(ctx.b, "r3")
    assert token(ctx.b, "r3") == {:error, :revoked}

    # only an access token: it is the one revoked; a pending connection has none to send
    assert connect(ctx.b, "r4", "acme") == {:ok, :applied}
    respond(ctx, {200, cc = body(refresh_token: :drop)})
    assert {:ok, _} = token(ctx.b, "r4")
    respond(ctx, {200, ""})
    assert revoke(ctx.b, "r4") == {:ok, :applied}

    assert List.last(Server.requests(ctx.server)).form == %{
             "token" => cc["access_token"],
             "token_type_hint" => "access_token"
           }

    begin!(ctx.b, "r5")
    k = Server.count(ctx.server)
    assert revoke(ctx.b, "r5") == {:ok, :applied}
    assert Server.count(ctx.server) == k
  end

  # ------------------------------------------------------------ 9

  test "9 egress: a private address and a resolver failure send nothing; http is refused at new/1",
       ctx do
    flush_transport()

    for provider <- ["private", "down"] do
      id = "e-" <> provider
      assert connect(ctx.b, id, provider) == {:ok, :applied}
      assert token(ctx.b, id) == {:error, :egress}
      assert {:ok, %{state: :active, revision: 1}} = get(ctx.b, id)
    end

    # a code exchange refused before any byte commits nothing: the state stays usable
    q = begin!(ctx.b, "e-code", provider: "private")
    assert complete(ctx.b, q["state"]) == {:error, :egress}
    assert complete(ctx.b, q["state"]) == {:error, :egress}
    assert Server.count(ctx.server) == 0
    refute_received {:transport, _}

    for key <- [:authorization_endpoint, :token_endpoint, :revocation_endpoint] do
      http = provider("acme", %{key => "http://auth.example.com/x"})
      assert OC.new(Keyword.put(opts(ctx), :providers, [http])) == {:error, :invalid}
    end
  end

  # ------------------------------------------------------------ 10

  test "10 a refresh held past exchange_timeout_ms releases the row lock at the bound", ctx do
    b = binding!(ctx, exchange_timeout_ms: 300)
    %{body: first} = authorize!(ctx, "bound", b: b)
    set_clock(ctx, @t0 + @hour)
    fresh = body()
    Server.respond(ctx.server, fn _req, n -> if n == 2, do: :never, else: {200, fresh} end)

    held = Task.async(fn -> :timer.tc(fn -> token(b, "bound") end) end)
    assert_receive {:holding, _}, 5_000
    waiting = Task.async(fn -> token(b, "bound") end)
    Harness.await_waiting!(1)
    {us, result} = Task.await(held, 5_000)
    assert result == {:error, :exchange_unknown}
    assert us >= 300_000 and us < 3_000_000
    assert Task.await(waiting, 5_000) == {:ok, fresh["access_token"]}

    assert [%{form: %{"refresh_token" => r1}}, %{form: %{"refresh_token" => r2}}] =
             since(ctx, 1)

    assert r1 == first["refresh_token"] and r2 == first["refresh_token"]
  end

  test "10 a 502 on a refresh under rotation is unknown and spends the refresh token", ctx do
    authorize!(ctx, "r502", provider: "rotating")
    set_clock(ctx, @t0 + @hour)
    respond(ctx, {502, "bad gateway"})
    assert token(ctx.b, "r502") == {:error, :reauthorization_required}
    n = Server.count(ctx.server)
    assert token(ctx.b, "r502") == {:error, :reauthorization_required}
    assert Server.count(ctx.server) == n
  end

  # ------------------------------------------------------------ 11

  test "11 a refused client secret or sealing key sends nothing and writes nothing", ctx do
    authorize!(ctx, "a")
    assert connect(ctx.b, "s", "acme") == {:ok, :applied}
    set_clock(ctx, @t0 + @hour)
    q = begin!(ctx.b, "c")
    respond(ctx, {200, body()})

    denied = binding!(ctx, secrets: fn _r -> %{grant: :deny, resolver: &secret/2} end)
    raising = binding!(ctx, secrets: fn _r -> raise "secrets down" end)
    no_key = fn key -> binding!(ctx, sealing: %{key_id: "k1", key: key, keys: &keys/2}) end
    refused = no_key.(fn -> {:error, :unavailable} end)

    short =
      no_key.(fn ->
        {:ok, %Credential{value: :binary.copy(<<1>>, 31), version: 1, expires_at_unix_ms: @far}}
      end)

    before = Harness.truth(ctx.p)
    n = Server.count(ctx.server)
    flush_transport()

    for b <- [denied, raising] do
      assert token(b, "s") == {:error, :secret_unavailable}
      assert token(b, "a") == {:error, :secret_unavailable}
      assert complete(b, q["state"]) == {:error, :secret_unavailable}
    end

    for b <- [refused, short] do
      assert token(b, "s") == {:error, :seal}
      assert token(b, "a") == {:error, :seal}
      assert complete(b, q["state"]) == {:error, :seal}

      assert OC.begin_authorization(b, "T1", %{
               connection_id: "new",
               provider_id: "acme",
               scopes: ["read"]
             }) == {:error, :seal}
    end

    assert Harness.truth(ctx.p) == before
    assert Server.count(ctx.server) == n
    refute_received {:transport, _}
  end

  # ------------------------------------------------------------ 12

  test "12 no token, verifier or state in plain bytes, in inspect or in get", ctx do
    q = begin!(ctx.b, "p")
    first = body()
    code_server(ctx, q, "acme", {200, first})
    assert {:ok, completed} = complete(ctx.b, q["state"])
    verifier = List.last(Server.requests(ctx.server)).form["code_verifier"]
    set_clock(ctx, @t0 + @hour)
    second = body()
    respond(ctx, {200, second})
    assert token(ctx.b, "p") == {:ok, second["access_token"]}
    pending = begin!(ctx.b, "p")
    assert connect(ctx.b, "pc", "post") == {:ok, :applied}
    third = body()
    respond(ctx, {200, third})
    assert {:ok, _} = token(ctx.b, "pc")

    secrets =
      [first, second, third]
      |> Enum.flat_map(&[&1["access_token"], &1["refresh_token"]])
      |> Kernel.++([verifier, q["state"], pending["state"], @secret, @key])

    {:error, {:rows, rows}} =
      TI.transact(AppRepo, %{tenant: "T1"}, fn ->
        {:error,
         {:rows,
          [
            Harness.q!(AppRepo, "SELECT * FROM #{Harness.table(ctx.p, :connections)}"),
            Harness.q!(AppRepo, "SELECT * FROM #{Harness.table(ctx.p, :attempts)}")
          ]}}
      end)

    assert [[_, _], [_, _]] = rows
    bytes = :erlang.term_to_binary(rows)
    for s <- secrets, do: assert(:binary.match(bytes, s) == :nomatch)

    # the stored access token opens only with the README AAD
    [[envelope]] =
      TI.transact(AppRepo, %{tenant: "T1"}, fn ->
        {:error,
         Harness.q!(
           AppRepo,
           "SELECT access_token FROM #{Harness.table(ctx.p, :connections)} WHERE connection_id = 'p'"
         )}
      end)
      |> elem(1)

    aad =
      IO.iodata_to_binary([
        "elzoo-oauth-client/1",
        <<2::32>>,
        "T1",
        <<1::32>>,
        "p",
        <<12::32>>,
        "access_token"
      ])

    assert Encryption.open(envelope, aad, &keys/2) == {:ok, second["access_token"]}
    assert Encryption.open(envelope, aad <> "x", &keys/2) == {:error, :invalid}

    # inspect of the binding, every result and every error
    assert inspect(ctx.b) == "#Elzoo.OauthClient<redacted>"
    {:ok, got} = get(ctx.b, "p")

    assert Enum.sort(Map.keys(got)) ==
             Enum.sort([
               :connection_id,
               :provider_id,
               :grant,
               :scopes,
               :state,
               :expires_at_ms,
               :revision
             ])

    results = [
      completed,
      got,
      connect(ctx.b, "pc", "post"),
      complete(ctx.b, q["state"]),
      token(ctx.b, "missing"),
      revoke(ctx.b, "pc"),
      revoke(ctx.b, "pc"),
      token(ctx.b, "pc"),
      get(ctx.b, "pc"),
      OC.new([]),
      OC.verify(ctx.b)
    ]

    for r <- results,
        s <- secrets ++ [verifier, @secret_ref.ref, @secret_ref.scope],
        do: refute(inspect(r) =~ s)
  end

  # ------------------------------------------------------------ 13

  test "13 row security as the application role with only the README grants", ctx do
    Harness.role_guard!(ctx.role)
    assert OC.verify(ctx.b) == :ok

    authorize!(ctx, "shared", tenant: "T2")
    assert connect(ctx.b, "shared-cc", "acme", ["read"], "T2") == {:ok, :applied}
    q2 = begin!(ctx.b, "shared", tenant: "T2")

    t2 = fn ->
      Harness.truth(ctx.p) |> Map.new(fn {k, rows} -> {k, Enum.filter(rows, &(hd(&1) == "T2"))} end)
    end

    before = t2.()

    for f <- [&token(&1, "shared"), &revoke(&1, "shared"), &get(&1, "shared")],
        do: assert(f.(ctx.b) == {:error, :unknown_connection})

    assert complete(ctx.b, q2["state"]) == {:error, :invalid_state}
    begin!(ctx.b, "shared")
    assert connect(ctx.b, "shared-cc", "post", ["write"]) == {:ok, :applied}
    assert {:ok, %{state: :pending, provider_id: "acme"}} = get(ctx.b, "shared")
    assert {:ok, %{grant: :client_credentials, provider_id: "post"}} = get(ctx.b, "shared-cc")
    assert t2.() == before

    probe = fn sql ->
      {:error, {:probe, result}} =
        TI.transact(AppRepo, %{tenant: "T1"}, fn -> {:error, {:probe, Harness.q(AppRepo, sql)}} end)

      result
    end

    for sql <- [
          "INSERT INTO #{Harness.table(ctx.p, :connections)} (tenant, connection_id, provider_id, grant_type, scopes, state, revision) VALUES ('T2', 'direct', 'acme', 'client_credentials', '{read}', 'active', 1)",
          "INSERT INTO #{Harness.table(ctx.p, :attempts)} (tenant, state_digest, connection_id, scopes, verifier, expires_at_ms) VALUES ('T2', decode(repeat('00', 32), 'hex'), 'direct', '{read}', decode('00', 'hex'), 1)",
          "DELETE FROM #{Harness.table(ctx.p, :connections)}",
          "DELETE FROM #{Harness.table(ctx.p, :attempts)}"
        ],
        do: assert({:error, %Postgrex.Error{postgres: %{code: @denied}}} = probe.(sql))

    missing = binding!(ctx, prefix: "elz361_missing")
    assert {:error, {"elzoo_oauth_connections", reason}} = OC.verify(missing)
    assert is_atom(reason)
  end

  # ------------------------------------------------------------ 14

  defp calls(b, state) do
    [
      OC.begin_authorization(b, "T1", %{connection_id: "i2", provider_id: "acme", scopes: ["read"]}),
      complete(b, state),
      connect(b, "ic2", "acme"),
      token(b, "ic"),
      revoke(b, "ic"),
      get(b, "ic")
    ]
  end

  test "14 a caller transaction, a repeatable read Repo and a missing schema", ctx do
    q = begin!(ctx.b, "i")
    assert connect(ctx.b, "ic", "acme") == {:ok, :applied}
    me = self()
    handler = "elz361-#{System.unique_integer()}"

    {:ok, results} =
      AppRepo.transaction(fn ->
        :telemetry.attach(
          handler,
          [:elzoo, :oauth_client_test, :app_repo, :query],
          fn _, _, meta, _ -> send(me, {:query, meta.query}) end,
          nil
        )

        results = calls(ctx.b, q["state"])
        :telemetry.detach(handler)
        results
      end)

    assert results == List.duplicate({:error, :in_transaction}, 6)
    refute_received {:query, _}

    before = Harness.truth(ctx.p)
    rr = binding!(ctx, repo: RepeatableRepo)
    assert calls(rr, q["state"]) == List.duplicate({:error, :isolation}, 6)
    missing = binding!(ctx, prefix: "elz361_missing")
    assert calls(missing, q["state"]) == List.duplicate({:error, :unavailable}, 6)
    assert Harness.truth(ctx.p) == before
    assert Server.count(ctx.server) == 0
  end

  test "14c M5b: a shadow current_setting ahead of pg_catalog does not open the isolation gate",
       ctx do
    # The rows that calls/2 reaches: the pending state, and the live connection "ic".
    q = begin!(ctx.b, "i")
    assert connect(ctx.b, "ic", "acme") == {:ok, :applied}
    shadow = Harness.start_shadow!(ctx.role)

    on_exit(fn ->
      Harness.stop!(ShadowRepo)
      Harness.drop!(shadow)
    end)

    # Control: on this connection a transaction is repeatable read, and an unqualified call
    # resolves to the shadow and reads read committed.
    {:ok, read} =
      ShadowRepo.transaction(fn ->
        {Harness.q!(ShadowRepo, "SELECT current_setting('transaction_isolation')"),
         Harness.q!(ShadowRepo, "SELECT pg_catalog.current_setting('transaction_isolation')")}
      end)

    assert read == {[["read committed"]], [["repeatable read"]]}

    before = Harness.truth(ctx.p)
    served = Server.count(ctx.server)
    sb = binding!(ctx, repo: ShadowRepo)
    assert calls(sb, q["state"]) == List.duplicate({:error, :isolation}, 6)
    assert Harness.truth(ctx.p) == before
    assert Server.count(ctx.server) == served
  end

  test "14b a binding whose repo or prefix did not come from new/1 is :invalid before any query",
       ctx do
    q = begin!(ctx.b, "f")
    assert connect(ctx.b, "fc", "acme") == {:ok, :applied}
    before = Harness.truth(ctx.p)
    served = Server.count(ctx.server)
    me = self()
    handler = "elz361-forged-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:elzoo, :oauth_client_test, :app_repo, :query],
      fn _, _, meta, _ -> if self() == me, do: send(me, {:query, meta.query}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    p = ctx.p

    forged =
      for(
        prefix <- [~s|"#{p}"|, ~s|#{p}"; DROP SCHEMA "#{p}" CASCADE; --|, "Bad", "", nil, :atom],
        do: %{ctx.b | prefix: prefix}
      ) ++ for(repo <- [nil, true, false, "AppRepo"], do: %{ctx.b | repo: repo})

    for f <- forged do
      assert calls(f, q["state"]) == List.duplicate({:error, :invalid}, 6)
      assert OC.verify(f) == {:error, :invalid}
    end

    refute_received {:query, _}
    assert Harness.truth(ctx.p) == before
    assert Server.count(ctx.server) == served
    # The observer sees the queries of a valid call.
    assert {:ok, %{connection_id: "fc"}} = get(ctx.b, "fc")
    assert_received {:query, _}
  end

  # ------------------------------------------------------------ 15

  test "15 the credential Need: {:ok, b64token} or {:error, atom}", ctx do
    authorize!(ctx, "need")
    need = fn -> OC.access_token(ctx.b, "T1", %{connection_id: "need"}) end
    assert {:ok, t} = need.()
    assert t =~ ~r/\A[A-Za-z0-9\-._~+\/]+=*\z/ and byte_size(t) in 24..4_096
    assert revoke(ctx.b, "need") == {:ok, :applied}
    assert need.() == {:error, :revoked}
    assert OC.access_token(ctx.b, "T1", %{connection_id: "absent"}) == {:error, :unknown_connection}
  end

  # ------------------------------------------------------------ bounds

  describe "bounds" do
    test "new/1 takes the inner edges, refuses the outer ones and calls no Need", ctx do
      me = self()
      need = fn name -> fn _ -> send(me, {:need, name}) end end

      quiet =
        Keyword.merge(opts(ctx),
          resolver: need.(:resolver),
          transport: need.(:transport),
          secrets: need.(:secrets),
          clock: fn -> send(me, {:need, :clock}) end,
          sealing: %{
            key_id: String.duplicate("k", 128),
            key: fn -> send(me, {:need, :key}) end,
            keys: fn _, _ -> send(me, {:need, :keys}) end
          }
        )

      many = for i <- 1..64, do: provider("p#{i}")
      scopes = for i <- 1..64, do: "s#{i}"
      wide = String.duplicate("x", 128)
      max_budget = %{lock_wait_ms: 1, overhead_ms: 589_999, persistence_reserve_ms: 589_999}

      inner = [
        [refresh_deadline: max_budget],
        [providers: many],
        [providers: [provider(String.duplicate("a.b-_9", 10) <> "abcd")]],
        [providers: [provider("acme", %{scopes_allowed: scopes})]],
        [providers: [provider("acme", %{scopes_allowed: [wide, "!#[]~"]})]],
        [providers: [provider("acme", %{client_id: String.duplicate("c", 256)})]],
        [
          providers: [
            provider("acme", %{
              redirect_uri: "https://app.example.org/" <> String.duplicate("r", 2_024)
            })
          ]
        ],
        [providers: [provider("acme", %{default_lifetime_s: 1})]],
        [providers: [provider("acme", %{default_lifetime_s: 31_536_000})]],
        [providers: [provider("acme", %{revocation_endpoint: nil})]],
        [exchange_timeout_ms: 1, skew_ms: 0],
        [exchange_timeout_ms: 30_000, skew_ms: 3_600_000]
      ]

      for overrides <- inner,
          do: assert({:ok, %OC{}} = OC.new(Keyword.merge(quiet, overrides)), inspect(overrides))

      p = &[providers: [provider("acme", &1)]]

      outer = [
        [refresh_deadline: nil],
        [refresh_deadline: Map.to_list(max_budget)],
        [refresh_deadline: Map.put(max_budget, :extra, 1)],
        [refresh_deadline: Map.delete(max_budget, :persistence_reserve_ms)],
        [refresh_deadline: %{max_budget | lock_wait_ms: 2}],
        [refresh_deadline: %{max_budget | lock_wait_ms: 0}],
        [refresh_deadline: %{max_budget | overhead_ms: 0}],
        [refresh_deadline: %{max_budget | persistence_reserve_ms: 0}],
        [refresh_deadline: %{max_budget | persistence_reserve_ms: 590_000}],
        [refresh_deadline: %{max_budget | lock_wait_ms: 1.0}],
        [refresh_deadline: %{max_budget | overhead_ms: 589_999.0}],
        [refresh_deadline: %{max_budget | persistence_reserve_ms: 1.5}],
        [providers: []],
        [providers: many ++ [provider("p65")]],
        [providers: [provider("acme"), provider("acme")]],
        p.(%{provider_id: ""}),
        p.(%{provider_id: String.duplicate("a", 65)}),
        p.(%{provider_id: "Acme"}),
        p.(%{authorization_endpoint: "https://evil.example.com/a"}),
        p.(%{token_endpoint: "https://auth.example.com:8443/token"}),
        p.(%{token_endpoint: nil}),
        p.(%{redirect_uri: "http://app.example.org/cb"}),
        p.(%{redirect_uri: "https://app.example.org/cb#frag"}),
        p.(%{redirect_uri: "https://app.example.org/" <> String.duplicate("r", 2_025)}),
        p.(%{client_id: ""}),
        p.(%{client_id: String.duplicate("c", 257)}),
        p.(%{client_auth: :none}),
        p.(%{client_secret_ref: nil}),
        p.(%{client_auth: :private_key_jwt}),
        p.(%{client_secret_ref: %{ref: "", scope: "s"}}),
        p.(%{scopes_allowed: []}),
        p.(%{scopes_allowed: scopes ++ ["s65"]}),
        p.(%{scopes_allowed: ["read", "read"]}),
        p.(%{scopes_allowed: ["a b"]}),
        p.(%{scopes_allowed: [~s(a"b)]}),
        p.(%{scopes_allowed: [wide <> "x"]}),
        p.(%{refresh_rotation: nil}),
        p.(%{default_lifetime_s: 0}),
        p.(%{default_lifetime_s: 31_536_001}),
        p.(%{extra: 1}),
        [providers: [Map.delete(provider("acme"), :default_lifetime_s)]],
        [exchange_timeout_ms: 0],
        [exchange_timeout_ms: 30_001],
        [skew_ms: -1],
        [skew_ms: 3_600_001],
        [
          sealing: %{
            key_id: String.duplicate("k", 129),
            key: fn -> :ok end,
            keys: fn _, _ -> :ok end
          }
        ],
        [sealing: %{key_id: "k1", key: fn -> :ok end}],
        [policy: %{hosts: [], ports: []}],
        [resolver: fn _, _ -> :ok end],
        [prefix: "Bad"],
        [repo: nil],
        [unknown: 1]
      ]

      for overrides <- outer,
          do:
            assert(
              OC.new(Keyword.merge(quiet, overrides)) == {:error, :invalid},
              inspect(overrides)
            )

      assert OC.new(Keyword.delete(quiet, :clock)) == {:error, :invalid}
      assert OC.new(quiet ++ [skew_ms: 1, skew_ms: 2]) == {:error, :invalid}
      refute_received {:need, _}
    end

    test "requests: shapes, providers and scopes are checked before any query", ctx do
      c128 = String.duplicate("c", 128)
      assert connect(ctx.b, c128, "acme") == {:ok, :applied}
      assert {:ok, %{connection_id: ^c128}} = get(ctx.b, c128)
      assert connect(ctx.b, c128 <> "c", "acme") == {:error, :invalid}
      assert connect(ctx.b, "x", "acme", ["read"], String.duplicate("t", 129)) == {:error, :invalid}
      assert connect(ctx.b, "x", "acme", []) == {:error, :invalid}
      assert connect(ctx.b, "x", "acme", ["read", "read"]) == {:error, :invalid}
      assert connect(ctx.b, "x", "acme", ["admin"]) == {:error, :scope}
      assert connect(ctx.b, "x", "nobody") == {:error, :unknown_provider}
      assert connect(ctx.b, "x", "No body") == {:error, :invalid}
      assert get(ctx.b, "x\n") == {:error, :invalid}
      assert OC.get(ctx.b, "T1", %{connection_id: "x", extra: 1}) == {:error, :invalid}
      assert OC.get(:not_a_binding, "T1", %{connection_id: "x"}) == {:error, :invalid}
      assert OC.verify(:not_a_binding) == {:error, :invalid}
      assert complete(ctx.b, String.duplicate("s", 2_049)) == {:error, :invalid}
      assert complete(ctx.b, String.duplicate("s", 2_048)) == {:error, :invalid_state}
      assert complete(ctx.b, "") == {:error, :invalid}

      assert OC.begin_authorization(ctx.b, "T1", %{connection_id: "x", provider_id: "acme"}) ==
               {:error, :invalid}

      assert Server.count(ctx.server) == 0
    end

    test "the migration refuses a bad prefix before any DDL" do
      for bad <- [
            "Bad",
            "",
            "a-b",
            String.duplicate("a", 64),
            :atom,
            nil,
            ~s(a"; DROP SCHEMA x; --)
          ] do
        assert_raise(ArgumentError, "invalid oauth client prefix", fn ->
          Elzoo.OauthClient.Migration.install(bad)
        end)

        assert_raise(ArgumentError, "invalid oauth client prefix", fn ->
          Elzoo.OauthClient.Migration.prefix!(bad)
        end)
      end

      assert Elzoo.OauthClient.Migration.prefix!("valid_schema_1") == ~s("valid_schema_1")
    end

    test "R12-8: stopped/unstarted Repo returns {:error, :unavailable} while unrelated errors raise",
         ctx do
      defmodule UnstartedOauthClientRepo do
        use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
      end

      defmodule MidStopOauthClientRepo do
        def in_transaction?, do: false
        def transact(fun), do: UnstartedOauthClientRepo.transact(fun)
      end

      defmodule FaultOauthClientRepo do
        def in_transaction?, do: false
        def transact(_fun), do: raise(ArgumentError, "bad configuration")
      end

      defmodule PrefixSpoofOauthClientRepo do
        def in_transaction?, do: false
        def transact(_fun), do: raise(RuntimeError, "could not lookup Ecto repo unrelated failure")
      end

      stopped = %{ctx.b | repo: UnstartedOauthClientRepo}

      assert {:error, :unavailable} = OC.get(stopped, "T1", %{connection_id: "c1"})
      assert {:error, :unavailable} = OC.revoke(stopped, "T1", %{connection_id: "c1"})

      assert {:error, :unavailable} =
               OC.get(%{ctx.b | repo: MidStopOauthClientRepo}, "T1", %{connection_id: "c1"})

      assert_raise ArgumentError, "bad configuration", fn ->
        OC.get(%{ctx.b | repo: FaultOauthClientRepo}, "T1", %{connection_id: "c1"})
      end

      assert_raise RuntimeError, "could not lookup Ecto repo unrelated failure", fn ->
        OC.get(%{ctx.b | repo: PrefixSpoofOauthClientRepo}, "T1", %{connection_id: "c1"})
      end

      assert_raise UndefinedFunctionError, fn ->
        OC.get(%{ctx.b | repo: String}, "T1", %{connection_id: "c1"})
      end
    end
  end

  # ------------------------------------------------------------ #1744 hardening

  describe "#1744 token, JSON, transport, and auth URL hardening" do
    defmodule CaptureAdapter do
      def run(req) do
        handler = :persistent_term.get({__MODULE__, :handler})
        handler.(req)
      end
    end

    test "access_token enforces RFC 6750 b64token and refresh_token rejects control/NUL/non-UTF-8",
         ctx do
      # Valid edge cases: full b64token alphabet with trailing padding and opaque printable refresh.
      valid_access = "Az09-._~+/=="
      valid_refresh = "rt:opaque;with+symbols=and spaces/v1"
      q_ok = begin!(ctx.b, "tok-ok")
      respond(ctx, {200, body(access_token: valid_access, refresh_token: valid_refresh)})
      assert {:ok, %{state: :active}} = complete(ctx.b, q_ok["state"])
      assert token(ctx.b, "tok-ok") == {:ok, valid_access}

      bad_access = [
        "tok\r\nX-Injected: 1",
        "tok\nnext",
        "tok\rnext",
        "tok\0rest",
        "tok with space",
        "tok\t1",
        "tok\x1f",
        "tok\x7f",
        "tok\u0085",
        "tok:val",
        "tok\"val",
        "tok;val",
        "=",
        "==",
        "a=b",
        "tok-é"
      ]

      for {bad, i} <- Enum.with_index(bad_access) do
        id = "ba#{i}"
        q = begin!(ctx.b, id)
        respond(ctx, {200, body(access_token: bad)})
        assert complete(ctx.b, q["state"]) == {:error, :malformed_response}, inspect(bad)
        assert {:ok, %{state: :pending, revision: 1}} = get(ctx.b, id)
      end

      # Raw non-UTF-8 bytes in JSON body for access_token and refresh_token.
      raw_non_utf8 = [
        ~s({"access_token":"tok) <> <<0xFF>> <> ~s(","token_type":"Bearer","expires_in":3600}),
        ~s({"access_token":"at-valid","token_type":"Bearer","expires_in":3600,"refresh_token":"rt) <>
          <<0xFF>> <> ~s("})
      ]

      for {raw, i} <- Enum.with_index(raw_non_utf8) do
        id = "utf#{i}"
        q = begin!(ctx.b, id)
        respond(ctx, {200, raw})
        assert complete(ctx.b, q["state"]) == {:error, :malformed_response}
        assert {:ok, %{state: :pending, revision: 1}} = get(ctx.b, id)
      end

      bad_refresh = [
        "rt\r\nX-Injected: 1",
        "rt\nnext",
        "rt\rnext",
        "rt\0rest",
        "rt\t1",
        "rt\x01",
        "rt\x7f",
        "rt\u0085"
      ]

      for {bad, i} <- Enum.with_index(bad_refresh) do
        id = "br#{i}"
        q = begin!(ctx.b, id)
        respond(ctx, {200, body(refresh_token: bad)})
        assert complete(ctx.b, q["state"]) == {:error, :malformed_response}, inspect(bad)
        assert {:ok, %{state: :pending, revision: 1}} = get(ctx.b, id)
      end

      # Refresh path: non-rotating returns :malformed_response unchanged; rotating spends token once.
      authorize!(ctx, "ref-keep")
      authorize!(ctx, "ref-rot", provider: "rotating")
      set_clock(ctx, @t0 + @hour)
      {:ok, keep_before} = get(ctx.b, "ref-keep")

      respond(ctx, {200, body(access_token: "tok\r\nX-Injected: 1")})
      assert token(ctx.b, "ref-keep") == {:error, :malformed_response}
      assert get(ctx.b, "ref-keep") == {:ok, keep_before}

      respond(ctx, {200, body(refresh_token: "rt\r\nX-Injected: 1")})
      assert token(ctx.b, "ref-keep") == {:error, :malformed_response}
      assert get(ctx.b, "ref-keep") == {:ok, keep_before}

      assert token(ctx.b, "ref-rot") == {:error, :reauthorization_required}
      n = Server.count(ctx.server)
      assert token(ctx.b, "ref-rot") == {:error, :reauthorization_required}
      assert Server.count(ctx.server) == n
    end

    test "token and error JSON reject duplicate keys recursively", ctx do
      valid_nested =
        ~s({"access_token":"at-clean-1234567890","token_type":"Bearer","expires_in":3600,"meta":{"a":1,"b":[{"x":1,"y":2}]}})

      q_clean = begin!(ctx.b, "dup-clean")
      respond(ctx, {200, valid_nested})
      assert {:ok, %{state: :active}} = complete(ctx.b, q_clean["state"])

      duplicate_2xx = [
        ~s({"access_token":"at-first","access_token":"at-second","token_type":"Bearer","expires_in":3600}),
        ~s({"access_token":"at-valid","token_type":"mac","token_type":"Bearer","expires_in":3600}),
        ~s({"access_token":"at-valid","token_type":"Bearer","expires_in":0,"expires_in":3600}),
        ~s({"access_token":"at-valid","token_type":"Bearer","refresh_token":"rt-1","refresh_token":"rt-2"}),
        ~s({"access_token":"at-valid","token_type":"Bearer","meta":{"a":1,"a":2}}),
        ~s({"access_token":"at-valid","token_type":"Bearer","items":[{"k":1,"k":2}]}),
        ~s({"access_token":"at-valid","token_type":"Bearer","items":[{"nested":[{"z":1,"z":2}]}]})
      ]

      for {raw, i} <- Enum.with_index(duplicate_2xx) do
        id = "dup2xx-#{i}"
        q = begin!(ctx.b, id)
        respond(ctx, {200, raw})
        assert complete(ctx.b, q["state"]) == {:error, :malformed_response}, raw
        assert {:ok, %{state: :pending, revision: 1}} = get(ctx.b, id)
      end

      # 4xx error responses with duplicate keys must never trigger :invalid_grant reauthorization.
      authorize!(ctx, "dup-err")
      set_clock(ctx, @t0 + @hour)
      {:ok, before} = get(ctx.b, "dup-err")

      duplicate_4xx = [
        ~s({"error":"invalid_request","error":"invalid_grant"}),
        ~s({"error":"invalid_grant","error":"invalid_grant"}),
        ~s({"error":"invalid_grant","meta":{"k":1,"k":2}}),
        ~s({"error":"invalid_grant","details":[{"x":1,"x":2}]})
      ]

      for raw <- duplicate_4xx do
        respond(ctx, {400, raw})
        assert token(ctx.b, "dup-err") == {:error, :exchange_refused}, raw
        assert get(ctx.b, "dup-err") == {:ok, before}
      end

      # Clean nested invalid_grant JSON still triggers :reauthorization_required.
      respond(ctx, {400, ~s({"error":"invalid_grant","details":[{"x":1,"y":2}]})})
      assert token(ctx.b, "dup-err") == {:error, :reauthorization_required}
    end

    test "non-plug exchanges pin resolved IPs without clobbering transport URLs and enforce Host/SNI",
         ctx do
      me = self()
      ipv4_1 = {93, 184, 216, 34}
      ipv4_2 = {93, 184, 216, 35}
      ipv6 = {0x2606, 0x2800, 0x220, 1, 0x248, 0x1893, 0x25C8, 0x1946}
      ipv6_str = ipv6 |> :inet.ntoa() |> to_string()

      tokens = body()
      raw_ok = Jason.encode!(tokens)

      :persistent_term.put({CaptureAdapter, :handler}, fn req ->
        send(me, {:captured_req, req})
        {req, Req.Response.new(status: 200, body: raw_ok)}
      end)

      on_exit(fn -> :persistent_term.erase({CaptureAdapter, :handler}) end)

      policy8443 = EgressPolicy.policy(hosts: ["auth.example.com"], ports: [443, 8443])

      provider_q =
        provider("acme", %{token_endpoint: "https://auth.example.com/oauth/token?tenant=acme"})

      provider_8443 =
        provider("altport", %{
          token_endpoint: "https://auth.example.com:8443/oauth/token?tenant=acme"
        })

      base_opts = fn transport, resolver ->
        [
          providers: [provider_q, provider_8443],
          policy: policy8443,
          resolver: resolver,
          transport: transport
        ]
      end

      # 1. Consumer following connect_options-only pattern still gets IP-pinned URL + Host + SNI.
      b_auto =
        binding!(
          ctx,
          base_opts.(
            fn %{host: h} ->
              {:ok, [adapter: CaptureAdapter, connect_options: [hostname: h, timeout: 4_000]]}
            end,
            fn "auth.example.com" -> {:ok, [ipv4_1, ipv4_2]} end
          )
        )

      assert connect(b_auto, "pin-auto", "acme") == {:ok, :applied}
      assert token(b_auto, "pin-auto") == {:ok, tokens["access_token"]}
      assert_received {:captured_req, req_auto}
      assert req_auto.url.scheme == "https"
      assert req_auto.url.host == "93.184.216.34"
      assert req_auto.url.port == 443
      assert req_auto.url.path == "/oauth/token"
      assert req_auto.url.query == "tenant=acme"
      assert Req.Request.get_header(req_auto, "host") == ["auth.example.com"]
      assert req_auto.options[:connect_options][:hostname] == "auth.example.com"
      assert req_auto.options[:connect_options][:timeout] == 4_000

      # 2. Explicit transport base_url and url choosing the 2nd resolved IP are preserved (not clobbered),
      #    and a forged Host header from transport is overwritten with target.host.
      for supplied <- [
            [base_url: "https://93.184.216.35:443"],
            [url: "https://93.184.216.35:443"],
            [url: %URI{scheme: "https", host: "93.184.216.35", port: 443}],
            [url: "https://93.184.216.35/oauth/token?tenant=acme"]
          ] do
        b_pick =
          binding!(
            ctx,
            base_opts.(
              fn _target ->
                {:ok,
                 [adapter: CaptureAdapter, headers: [{"host", "evil.example.com"}]] ++ supplied}
              end,
              fn "auth.example.com" -> {:ok, [ipv4_1, ipv4_2]} end
            )
          )

        id = "pin-pick-#{System.unique_integer([:positive])}"
        assert connect(b_pick, id, "acme") == {:ok, :applied}
        assert token(b_pick, id) == {:ok, tokens["access_token"]}
        assert_received {:captured_req, req}
        assert req.url.host == "93.184.216.35"
        assert req.url.port == 443
        assert req.url.path == "/oauth/token"
        assert req.url.query == "tenant=acme"
        refute Map.has_key?(req.options, :base_url)
        assert Req.Request.get_header(req, "host") == ["auth.example.com"]

        assert req.options[:finch] == [
                 conn_opts: [hostname: "auth.example.com"],
                 pool_max_idle_time: 60_000
               ]

        refute Map.has_key?(req.options, :connect_options)
      end

      # 3. IPv6 pinned base_url on non-default port 8443 preserves IPv6 literal, sets Host: host:8443, and SNI.
      b_v6 =
        binding!(
          ctx,
          base_opts.(
            fn %{port: port} ->
              {:ok, [adapter: CaptureAdapter, base_url: "https://[#{ipv6_str}]:#{port}"]}
            end,
            fn "auth.example.com" -> {:ok, [ipv6]} end
          )
        )

      assert connect(b_v6, "pin-v6", "altport") == {:ok, :applied}
      assert token(b_v6, "pin-v6") == {:ok, tokens["access_token"]}
      assert_received {:captured_req, req_v6}
      assert req_v6.url.host == ipv6_str
      assert req_v6.url.port == 8443
      assert req_v6.url.path == "/oauth/token"
      assert req_v6.url.query == "tenant=acme"
      assert Req.Request.get_header(req_v6, "host") == ["auth.example.com:8443"]

      assert req_v6.options[:finch] == [
               conn_opts: [hostname: "auth.example.com"],
               pool_max_idle_time: 60_000
             ]

      refute Map.has_key?(req_v6.options, :connect_options)

      # 4. Named :finch pool gets IP-pinned URL and Host header without :connect_options or override.
      b_finch =
        binding!(
          ctx,
          base_opts.(
            fn _target ->
              {:ok,
               [adapter: CaptureAdapter, finch: [name: :custom_oauth_pool, pool_timeout: 2_000]]}
            end,
            fn "auth.example.com" -> {:ok, [ipv4_1]} end
          )
        )

      assert connect(b_finch, "pin-finch", "acme") == {:ok, :applied}
      assert token(b_finch, "pin-finch") == {:ok, tokens["access_token"]}
      assert_received {:captured_req, req_finch}
      assert req_finch.url.host == "93.184.216.34"
      assert Req.Request.get_header(req_finch, "host") == ["auth.example.com"]
      assert req_finch.options[:finch] == [name: :custom_oauth_pool, pool_timeout: 2_000]
      refute Map.has_key?(req_finch.options, :connect_options)
      refute Map.has_key?(req_finch.options, :pool_max_idle_time)

      # 4b. Global Req.default_options(:connect_options, :base_url) do not conflict with automatic :finch.
      prev_defaults = Req.default_options()

      try do
        Req.default_options(
          connect_options: [timeout: 5_000],
          base_url: "https://global.example.com"
        )

        b_global =
          binding!(
            ctx,
            base_opts.(
              fn _target -> {:ok, [adapter: CaptureAdapter]} end,
              fn "auth.example.com" -> {:ok, [ipv4_1]} end
            )
          )

        assert connect(b_global, "pin-global-defaults", "acme") == {:ok, :applied}
        assert token(b_global, "pin-global-defaults") == {:ok, tokens["access_token"]}
        assert_received {:captured_req, req_global}
        assert req_global.url.host == "93.184.216.34"
        assert req_global.url.path == "/oauth/token"
        assert Req.Request.get_header(req_global, "host") == ["auth.example.com"]

        assert req_global.options[:finch] == [
                 conn_opts: [hostname: "auth.example.com"],
                 pool_max_idle_time: 60_000
               ]

        refute Map.has_key?(req_global.options, :connect_options)
        refute Map.has_key?(req_global.options, :base_url)
      after
        Req.default_options(prev_defaults)
      end

      # 5. Plug transport with explicit pinned base_url preserves the pinned IP and Host header.
      plug = Server.plug(ctx.server, me)
      respond(ctx, {200, tokens})

      b_plug_pin =
        binding!(
          ctx,
          base_opts.(
            fn _target -> {:ok, [plug: plug, base_url: "https://93.184.216.35:443"]} end,
            fn "auth.example.com" -> {:ok, [ipv4_1, ipv4_2]} end
          )
        )

      n_plug = Server.count(ctx.server)
      assert connect(b_plug_pin, "pin-plug", "acme") == {:ok, :applied}
      assert token(b_plug_pin, "pin-plug") == {:ok, tokens["access_token"]}
      assert [plug_req] = since(ctx, n_plug)
      assert plug_req.host == "93.184.216.35"
      assert plug_req.path == "/oauth/token"
      assert plug_req.headers["host"] == "auth.example.com"

      # 6. Unpinned, non-resolved, mismatched, duplicate, unnamed :finch, or conflicting transport options are :egress.
      bad_transports = [
        [adapter: CaptureAdapter, url: "https://auth.example.com/oauth/token"],
        [adapter: CaptureAdapter, base_url: "https://auth.example.com"],
        [adapter: CaptureAdapter, base_url: "https://10.0.0.1:443"],
        [adapter: CaptureAdapter, base_url: "https://1.1.1.1:443"],
        [adapter: CaptureAdapter, base_url: "http://93.184.216.34:443"],
        [adapter: CaptureAdapter, base_url: "https://93.184.216.34:8443"],
        [adapter: CaptureAdapter, url: "https://93.184.216.34:443/wrong"],
        [adapter: CaptureAdapter, url: "https://93.184.216.34:443/oauth/token?tenant=other"],
        [adapter: CaptureAdapter, base_url: "https://user@93.184.216.34:443"],
        [adapter: CaptureAdapter, base_url: "https://93.184.216.34:443#frag"],
        [
          adapter: CaptureAdapter,
          url: "https://93.184.216.34:443",
          base_url: "https://93.184.216.34:443"
        ],
        [
          adapter: CaptureAdapter,
          url: "https://93.184.216.34:443",
          url: "https://93.184.216.35:443"
        ],
        [adapter: CaptureAdapter, url: %URI{scheme: "https", host: "93.184.216.34", port: false}],
        [
          adapter: CaptureAdapter,
          finch: [name: :pool],
          connect_options: [hostname: "auth.example.com"]
        ],
        [adapter: CaptureAdapter, finch: false],
        [adapter: CaptureAdapter, finch: []],
        [adapter: CaptureAdapter, finch: [pool_timeout: 2_000]],
        [adapter: CaptureAdapter, finch: [conn_max_idle_time: 10_000]],
        [adapter: CaptureAdapter, finch: [name: nil]],
        [adapter: CaptureAdapter, finch: [name: true]],
        [adapter: CaptureAdapter, finch: [name: :pool_a, name: :pool_b]],
        [adapter: CaptureAdapter, finch: [name: "not_an_atom"]],
        [adapter: CaptureAdapter, connect_options: [hostname: "evil.example.com"]],
        [
          adapter: CaptureAdapter,
          connect_options: [hostname: "auth.example.com", hostname: "evil.example.com"]
        ],
        [adapter: CaptureAdapter, connect_options: :not_a_keyword]
      ]

      q_unused = begin!(ctx.b, "pin-bad-state")

      for {bad_opts, i} <- Enum.with_index(bad_transports) do
        b_bad =
          binding!(
            ctx,
            base_opts.(
              fn _target -> {:ok, bad_opts} end,
              fn "auth.example.com" -> {:ok, [ipv4_1, ipv4_2]} end
            )
          )

        assert complete(b_bad, q_unused["state"]) == {:error, :egress}, "#{i}: #{inspect(bad_opts)}"
        refute_received {:captured_req, _}
      end
    end

    test "new/1 rejects reserved OAuth query parameters on authorization_endpoint", ctx do
      reserved_urls = [
        "https://auth.example.com/authorize?response_type=token",
        "https://auth.example.com/authorize?client_id=other",
        "https://auth.example.com/authorize?redirect_uri=https://evil.example.org/cb",
        "https://auth.example.com/authorize?scope=admin",
        "https://auth.example.com/authorize?state=fixed",
        "https://auth.example.com/authorize?code_challenge=abc",
        "https://auth.example.com/authorize?code_challenge_method=plain",
        "https://auth.example.com/authorize?audience=tools&state=fixed",
        "https://auth.example.com/authorize?STATE=fixed",
        "https://auth.example.com/authorize?Redirect_Uri=https://evil.example.org/cb",
        "https://auth.example.com/authorize?%73tate=fixed",
        "https://auth.example.com/authorize?code%5fchallenge=abc",
        "https://auth.example.com/authorize?state",
        "https://auth.example.com/authorize?audience=tools;state=fixed",
        "https://auth.example.com/authorize?%ZZ=1"
      ]

      for url <- reserved_urls do
        p = provider("acme", %{authorization_endpoint: url})
        assert OC.new(Keyword.put(opts(ctx), :providers, [p])) == {:error, :invalid}, url
      end

      allowed_urls = [
        "https://auth.example.com/authorize",
        "https://auth.example.com/authorize?",
        "https://auth.example.com/authorize?audience=tools&prompt=consent"
      ]

      for url <- allowed_urls do
        p = provider("acme", %{authorization_endpoint: url})
        assert {:ok, %OC{}} = OC.new(Keyword.put(opts(ctx), :providers, [p])), url
      end
    end
  end
end
