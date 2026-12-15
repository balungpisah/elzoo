# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.LuaSandboxProtocolTest do
  @moduledoc """
  Group `plain_data_and_protocol`, plus one smoke test for each other mechanism.

  Outcome chosen for a budget below what initialization needs, per limit:

    * `steps`: initialization runs no Lua instruction, so there is no budget below it;
      the minimum 1 is tested: a chunk needs two counted instructions, `{:refused, :steps}`.
    * `call_depth`: likewise no budget below initialization; the minimum 1 runs a chunk
      plus one function call, and a nested Lua call is `{:refused, :call_depth}`.
    * `value_bytes`: loading any source creates the four-byte name `_ENV`, so a limit
      below 4 is `{:refused, :value_size}` before user code runs; 4 works.
    * `memory_bytes`: below the state baseline the outcome is `{:host_outcome, :memory}`
      and no user code runs.
    * `wall_ms`: the minimum 1 is `{:host_outcome, :wall_time}` when the deadline
      passes before the reply, otherwise an ordinary result; both leave no child.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Elzoo.LuaSandbox

  Code.require_file("lua_sandbox_helper.exs", __DIR__)
  alias Elzoo.LuaSandboxHelper, as: Helper

  @moduletag timeout: 120_000
  @identity "return function(x) return x end"

  setup_all do
    {executable, directory} = Helper.build!("group5")
    %{executable: executable, directory: directory}
  end

  describe "plain data round trips" do
    test "every scalar type", %{executable: exe} do
      scalars = [
        nil,
        true,
        false,
        0,
        -1,
        42,
        Helper.default_limits().steps,
        9_223_372_036_854_775_807,
        -9_223_372_036_854_775_808,
        0.0,
        -0.0,
        1.5,
        -2.25,
        3.0,
        1.0e22,
        1.0e-7,
        5.0e-324,
        1.7976931348623157e308,
        0.1,
        "",
        "plain",
        "héllo ✓ 𝄞",
        "quote \" slash \\ tab \t newline \n nul \0 bell \a",
        "\u007f \u0001"
      ]

      for value <- scalars do
        assert {:ok, %{value: back}} = Helper.identity_function(exe, value)
        assert back === value, "round trip of #{inspect(value)} returned #{inspect(back)}"
      end
    end

    test "empty array and empty object stay distinct, and containers nest", %{executable: exe} do
      assert {:ok, %{value: []}} = Helper.identity_function(exe, [])
      assert {:ok, %{value: %{}}} = Helper.identity_function(exe, %{})

      input = %{
        "empty_list" => [],
        "empty_map" => %{},
        "list" => [1, [2, [3]], %{"k" => nil}],
        "z" => "last"
      }

      assert {:ok, %{value: ^input}} = Helper.identity_function(exe, input)

      assert {:ok, %{value: %{"b" => 2, "a" => 1}}} =
               Helper.run(exe, "return function() return {b = 2, a = 1} end")

      assert {:ok, %{value: [1, 2, 3]}} = Helper.run(exe, "return function() return {1, 2, 3} end")
      assert {:ok, %{value: []}} = Helper.run(exe, "return function() return {} end")
    end

    test "null is one sentinel that compares equal and cannot be printed", %{executable: exe} do
      assert {:ok, %{value: [false, "userdata"]}} =
               Helper.run(exe, "return function(x) return {x == nil, type(x)} end", nil)

      assert {:ok, %{value: true}} =
               Helper.run(exe, "return function(l) return l[1] == l[2] end", [nil, nil])

      assert {:ok, %{value: [nil, 1]}} =
               Helper.run(exe, "return function(l) return {l[1], 1} end", [nil, 2])

      assert {:refused, :lua_error} =
               Helper.run(exe, "return function(x) return tostring(x) end", nil)

      assert {:refused, :lua_error} = Helper.run(exe, "return function(x) return x.field end", nil)
      assert {:ok, %{value: nil}} = Helper.run(exe, "return function() return nil end")
    end

    test "depth 32 passes and depth 33 refuses", %{executable: exe} do
      # `deep.(n)` holds n containers
      deep = fn n -> Enum.reduce(2..n, [], fn _, acc -> [acc] end) end
      assert {:ok, %{value: value}} = Helper.identity_function(exe, deep.(32))
      assert value == deep.(32)
      assert {:refused, :invalid_request} = Helper.identity_function(exe, deep.(33))

      # decoded containers nest as the same bound allows on the Lua side
      assert {:ok, %{value: _}} =
               Helper.run(
                 exe,
                 "return function() local t = {} for _ = 1, 31 do t = {t} end return t end"
               )

      assert {:refused, :invalid_result} =
               Helper.run(
                 exe,
                 "return function() local t = {} for _ = 1, 32 do t = {t} end return t end"
               )

      deep_map = Enum.reduce(2..32, %{}, fn _, acc -> %{"k" => acc} end)
      assert {:ok, %{value: ^deep_map}} = Helper.identity_function(exe, deep_map)
      assert {:refused, :invalid_request} = Helper.identity_function(exe, %{"k" => deep_map})
    end

    test "byte limits at the cap and cap + 1", %{executable: exe} do
      # `"` plus `"` make the encoding two bytes longer than the string
      limits = %{value_bytes: 100}

      assert {:ok, %{value: at_cap}} =
               Helper.identity_function(exe, String.duplicate("a", 98), limits)

      assert byte_size(at_cap) == 98

      assert {:refused, :value_size} =
               Helper.identity_function(exe, String.duplicate("a", 99), limits)

      assert {:refused, :value_size} =
               Helper.identity_function(exe, String.duplicate("a", 1_000), limits)

      # an encoded container at and over the cap: 48 ones and a last member of 2 or 3 digits
      at_cap_list = List.duplicate(1, 48) ++ [10]
      over_list = List.duplicate(1, 48) ++ [100]
      assert byte_size(Jason.encode!(at_cap_list)) == 100
      assert {:ok, %{value: ^at_cap_list}} = Helper.identity_function(exe, at_cap_list, limits)
      assert {:refused, :value_size} = Helper.identity_function(exe, over_list, limits)

      # results use the same measure
      assert {:ok, %{value: ok}} =
               Helper.run(exe, "return function() return string.rep('a', 98) end", nil, limits)

      assert byte_size(ok) == 98

      assert {:refused, :value_size} =
               Helper.run(exe, "return function() return string.rep('a', 99) end", nil, limits)

      assert {:refused, :value_size} =
               Helper.run(exe, "return function() return string.rep('a', 100) end", nil, limits)

      build = "local t = {} for i = 1, 48 do t[i] = 1 end t[49] = "

      assert {:ok, %{value: ^at_cap_list}} =
               Helper.run(exe, "return function() #{build}10 return t end", nil, limits)

      assert {:refused, :value_size} =
               Helper.run(exe, "return function() #{build}100 return t end", nil, limits)

      # the largest configured value
      big = String.duplicate("x", 65_534)
      assert {:ok, %{value: ^big}} = Helper.identity_function(exe, big)
      assert {:refused, :value_size} = Helper.identity_function(exe, big <> "x")
    end

    test "results that are not plain data refuse", %{executable: exe} do
      for body <- [
            "local t = {} t[1] = t return t",
            "local t = {} t.self = t return t",
            "local a, b = {}, {} a.x = b b.x = a return a",
            "return function() end",
            "return type",
            "return {1, nil, 3}",
            "return {[1] = 1, [3] = 3}",
            "return {1, a = 2}",
            "return {[1.5] = 1}",
            "return {[true] = 1}",
            "return {[{}] = 1}",
            "return {[0] = 1}",
            "return {[-1] = 1}",
            "return math.huge",
            "return -math.huge",
            "return 0 / 0",
            "return {math.huge}",
            "return {a = 0 / 0}",
            "return string.char(255)",
            "return \"\\xC3\\x28\"",
            "return {k = string.char(255)}"
          ] do
        assert Helper.run(exe, "return function() #{body} end") == {:refused, :invalid_result}, body
      end
    end

    test "chunks that do not return exactly one function refuse", %{executable: exe} do
      for source <- [
            "",
            "return",
            "return 1",
            "return nil",
            "return 1, function() end",
            "return function() end, 2",
            "local x = 1"
          ] do
        assert Helper.run(exe, source) == {:refused, :invalid_result}, source
      end

      assert {:refused, :invalid_result} = Helper.run(exe, "return function() return end")
      assert {:refused, :invalid_result} = Helper.run(exe, "return function() return 1, 2 end")
      assert {:refused, :lua_error} = Helper.run(exe, "return (")
      assert {:refused, :lua_error} = Helper.run(exe, "error('boom')")
      assert {:refused, :lua_error} = Helper.run(exe, "return function() error({}) end")
      # never bytecode
      assert {:refused, :lua_error} = Helper.run(exe, "\x1bLua")
    end

    test "inputs that are not plain data are an invalid request", %{executable: exe} do
      for input <- [
            :atom,
            {:tuple},
            self(),
            make_ref(),
            fn -> 1 end,
            <<255, 254>>,
            %{atom: 1},
            %{1 => 1},
            %{<<255>> => 1},
            9_223_372_036_854_775_808,
            -9_223_372_036_854_775_809,
            [1 | 2],
            [<<255>>],
            %URI{}
          ] do
        assert Helper.identity_function(exe, input) == {:refused, :invalid_request}, inspect(input)
      end
    end

    test "request shape and policy are checked before any process starts" do
      missing = "/nonexistent/lua-sandbox-executable"
      good = Helper.request(@identity)
      mismatch = %{good | policy: "policy-v1:sha256:" <> String.duplicate("0", 64)}
      assert LuaSandbox.run(missing, mismatch) == {:refused, :policy_mismatch}
      assert LuaSandbox.run(missing, %{good | policy: "other"}) == {:refused, :policy_mismatch}
      assert LuaSandbox.run(missing, %{good | policy: 1}) == {:refused, :invalid_request}

      for bad <- [
            %{},
            Map.delete(good, :input),
            Map.delete(good, :calls),
            Map.put(good, :extra, 1),
            Map.put(good, "source", "x"),
            %{good | source: 1},
            %{good | source: <<255>>},
            %{good | source: String.duplicate("a", 65_537)},
            %{good | limits: Map.delete(good.limits, :steps)},
            %{good | limits: Map.put(good.limits, :extra, 1)},
            %{good | limits: %{good.limits | steps: 0}},
            %{good | limits: %{good.limits | steps: -1}},
            %{good | limits: %{good.limits | steps: 1_000_001}},
            %{good | limits: %{good.limits | call_depth: 65}},
            %{good | limits: %{good.limits | value_bytes: 65_537}},
            %{good | limits: %{good.limits | memory_bytes: 16_777_217}},
            %{good | limits: %{good.limits | wall_ms: 1_001}},
            %{good | limits: %{good.limits | wall_ms: 1.0}},
            %{good | limits: []},
            [],
            nil
          ] do
        assert LuaSandbox.run(missing, bad) == {:refused, :invalid_request}, inspect(bad, limit: 5)
      end

      # an unreachable executable is a host outcome, not a crash
      assert LuaSandbox.run(missing, good) == {:host_outcome, :process_exit}
    end

    test "source and input never appear in a return value", %{executable: exe} do
      secret_source =
        "-- PRIVATE-SOURCE-MARKER\nreturn function(x) error('PRIVATE-ERROR-MARKER') end"

      results = [
        Helper.run(exe, secret_source, "PRIVATE-INPUT-MARKER"),
        Helper.run(exe, "return function(x) return os end", "PRIVATE-INPUT-MARKER"),
        Helper.run(
          exe,
          "return function(x) return 1, 2 end -- PRIVATE-SOURCE-MARKER",
          "PRIVATE-INPUT-MARKER"
        ),
        Helper.run(exe, "return (PRIVATE-SOURCE-MARKER", "PRIVATE-INPUT-MARKER")
      ]

      for result <- results do
        text = inspect(result)
        refute text =~ "PRIVATE-SOURCE-MARKER"
        refute text =~ "PRIVATE-INPUT-MARKER"
        refute text =~ "PRIVATE-ERROR-MARKER"
        refute text =~ exe
      end

      assert {:refused, :lua_error} = hd(results)
    end
  end

  describe "malformed frames from a fake child" do
    setup do
      %{fake: Helper.tmp_dir!("fake")}
    end

    defp reply_frame(value \\ 42), do: Helper.frame(Helper.reply(value))

    defp run_fake(dir, name, body, limits \\ %{}) do
      path = Helper.fake!(dir, name, body)
      LuaSandbox.run(path, Helper.request(@identity, 1, limits))
    end

    test "a well-formed reply passes through, for the fake as for the real host", %{fake: dir} do
      assert {:ok, %{value: 42, runtime: runtime}} =
               run_fake(dir, "good", "head -c 4 >/dev/null\n" <> Helper.printf(reply_frame()))

      assert runtime == LuaSandbox.Build.runtime_identity()

      other = Helper.frame(Jason.encode!(%{"status" => "refused", "reason" => "steps"}))

      assert run_fake(dir, "refused", "head -c 4 >/dev/null\n" <> Helper.printf(other)) ==
               {:refused, :steps}

      memory = Helper.frame(~s({"status":"memory"}))

      assert run_fake(dir, "memory", "head -c 4 >/dev/null\n" <> Helper.printf(memory)) ==
               {:host_outcome, :memory}
    end

    test "zero and overbound lengths are decided before the body", %{fake: dir} do
      zero = "head -c 4 >/dev/null\n" <> Helper.printf(<<0, 0, 0, 0>>) <> "\nexec sleep 5"
      started = System.monotonic_time(:millisecond)
      assert run_fake(dir, "zero", zero) == {:host_outcome, :protocol_error}

      # 1_048_577 = 0x100001, then no body; the caller does not wait for one
      overbound = "head -c 4 >/dev/null\n" <> Helper.printf(<<1, 0, 16, 0>>) <> "\nexec sleep 5"
      assert run_fake(dir, "overbound", overbound) == {:host_outcome, :protocol_error}
      huge = "head -c 4 >/dev/null\n" <> Helper.printf(<<255, 255, 255, 255>>) <> "\nexec sleep 5"
      assert run_fake(dir, "huge", huge) == {:host_outcome, :protocol_error}
      assert System.monotonic_time(:millisecond) - started < 4_000
    end

    test "partial header, partial body and EOF", %{fake: dir} do
      assert run_fake(dir, "partial-header", "head -c 4 >/dev/null\n" <> Helper.printf(<<7, 0>>)) ==
               {:host_outcome, :protocol_error}

      partial_body = "head -c 4 >/dev/null\n" <> Helper.printf(<<10, 0, 0, 0, ?{, ?", ?a>>)
      assert run_fake(dir, "partial-body", partial_body) == {:host_outcome, :protocol_error}

      # exit with nothing written: no reply
      assert run_fake(dir, "eof", "exit 0") == {:host_outcome, :process_exit}
    end

    test "invalid JSON, duplicate keys, wrong shape", %{fake: dir} do
      valid = Helper.reply(1)

      cases = [
        {"not-json", "{not json"},
        {"truncated", String.slice(valid, 0, 20)},
        {"invalid-utf8",
         ~s({"status":"refused","reason":"steps"})
         |> binary_part(0, 14)
         |> Kernel.<>(<<255>>)
         |> Kernel.<>("\"}")},
        {"array", "[1,2]"},
        {"scalar", "42"},
        {"duplicate-keys", ~s({"status":"ok","status":"ok","value":1,"runtime":{}})},
        {"duplicate-nested", String.replace(valid, ~s("value":1), ~s("value":{"a":1,"a":2}))},
        {"missing-status", ~s({"value":1})},
        {"unknown-reason", ~s({"status":"refused","reason":"no_such_reason"})},
        {"extra-key", String.replace(valid, ~s("status":"ok"), ~s("status":"ok","extra":1))},
        {"runtime-missing-key", ~s({"status":"ok","value":1,"runtime":{}})},
        {"value-not-plain-int",
         String.replace(valid, ~s("value":1), ~s("value":9223372036854775808))},
        {"value-over-bound",
         String.replace(valid, ~s("value":1), ~s("value":"#{String.duplicate("a", 70_000)}"))}
      ]

      for {name, body} <- cases do
        assert run_fake(dir, name, "head -c 4 >/dev/null\n" <> Helper.printf(Helper.frame(body))) ==
                 {:host_outcome, :protocol_error},
               name
      end
    end

    test "trailing bytes and a second reply", %{fake: dir} do
      frame = reply_frame()

      assert run_fake(dir, "trailing", "head -c 4 >/dev/null\n" <> Helper.printf(frame <> "x")) ==
               {:host_outcome, :protocol_error}

      assert run_fake(dir, "two-replies", "head -c 4 >/dev/null\n" <> Helper.printf(frame <> frame)) ==
               {:host_outcome, :protocol_error}

      late =
        "head -c 4 >/dev/null\n" <> Helper.printf(frame) <> "\nsleep 0.2\n" <> Helper.printf(frame)

      assert run_fake(dir, "late-second-reply", late) == {:host_outcome, :protocol_error}
    end

    test "oversize output is a protocol error", %{fake: dir} do
      # a full frame of the largest legal length that is not a reply
      body =
        "head -c 4 >/dev/null\n" <>
          Helper.printf(<<0, 0, 16, 0>>) <> "\nhead -c 1048576 /dev/zero | tr '\\000' 'a'"

      assert run_fake(dir, "max-frame", body) == {:host_outcome, :protocol_error}

      # more than the maximum, streamed without a pause
      streamed = "head -c 4 >/dev/null\nhead -c 3000000 /dev/zero"
      assert run_fake(dir, "streamed", streamed) == {:host_outcome, :protocol_error}
    end

    test "a crashing child", %{fake: dir} do
      assert run_fake(dir, "exit3", "exit 3") == {:host_outcome, :process_exit}
      assert run_fake(dir, "killed", "kill -KILL $$") == {:host_outcome, :process_exit}
      assert run_fake(dir, "segv", "kill -SEGV $$") == {:host_outcome, :process_exit}

      assert run_fake(
               dir,
               "reply-then-fail",
               "head -c 4 >/dev/null\n" <> Helper.printf(reply_frame()) <> "\nexit 1"
             ) == {:host_outcome, :process_exit}

      assert run_fake(
               dir,
               "partial-then-fail",
               "head -c 4 >/dev/null\n" <> Helper.printf(<<9, 0, 0, 0, ?{>>) <> "\nexit 2"
             ) == {:host_outcome, :process_exit}
    end

    test "private text on stderr is in no return value and no log", %{fake: dir} do
      marker = "SYNTHETIC-PRIVATE-MARKER-7731"

      log =
        capture_log(fn ->
          results = [
            run_fake(dir, "stderr-only", "head -c 4 >/dev/null\necho #{marker} >&2\nexit 0"),
            run_fake(
              dir,
              "stderr-then-reply",
              "head -c 4 >/dev/null\necho #{marker} >&2\n" <> Helper.printf(reply_frame())
            ),
            run_fake(dir, "stderr-crash", "head -c 4 >/dev/null\necho #{marker} >&2\nexit 9"),
            run_fake(dir, "stdout-text", "head -c 4 >/dev/null\necho #{marker}")
          ]

          # stderr is merged into the byte stream, so any text breaks the framing
          assert results == List.duplicate({:host_outcome, :protocol_error}, 4)

          refute inspect(results) =~ marker
        end)

      refute log =~ marker
      refute log =~ "PRIVATE"
    end
  end

  describe "early_exit_is_a_host_outcome" do
    # A child that ends before the request is written must give a host outcome and must
    # never end the process that called `run/2`. The request is the largest one that the
    # Piece accepts, so the write cannot complete into the pipe buffer.
    @exchanges 200

    setup do
      %{dir: Helper.tmp_dir!("early-exit")}
    end

    test "the largest request is exactly the frame maximum, and one more byte is refused",
         %{executable: exe} do
      request = largest_request(0)
      assert request_body(request) |> byte_size() == Elzoo.LuaSandbox.Json.frame_max()
      assert Elzoo.LuaSandbox.Json.frame_max() == 1_048_576

      assert LuaSandbox.run(exe, largest_request(1)) == {:refused, :invalid_request}
    end

    test "an actual small early exit is classified exactly", %{dir: dir} do
      pidfile = Path.join(dir, "exact.pid")
      fake = Helper.fake!(dir, "exact", "echo $$ > #{pidfile}\nexit 0")
      request = Helper.request(@identity, 1)
      exchange = observed_exchange(fake, request, pidfile)

      assert_settled(exchange, pidfile)
      assert exchange.result == {:host_outcome, :process_exit}
      assert pid_from(pidfile) == exchange.pid
      assert is_integer(exchange.pid)
      # Measure the Port end observation, not the caller's later cleanup.
      assert is_integer(exchange.exit_observed_ms)
      assert exchange.exit_observed_ms >= 0 and exchange.exit_observed_ms < request.limits.wall_ms
    end

    @tag timeout: 300_000
    test "a child that exits at once never ends the caller: 200 exchanges", %{dir: dir} do
      stress_batch(dir, "exit-at-once", "exit 0")
    end

    @tag timeout: 300_000
    test "a child that closes its input never ends the caller and is reaped: 200 exchanges",
         %{dir: dir} do
      stress_batch(dir, "closed-input", "exec 0<&-\nexec sleep 30")
    end

    @tag timeout: 300_000
    test "a child killed from outside while the request is written: 200 exchanges",
         %{dir: dir} do
      stress_batch(dir, "killed-outside", "exec sleep 30")
    end

    defp stress_batch(dir, name, body) do
      request = largest_request(0)

      exchanges =
        for index <- 1..@exchanges do
          pidfile = Path.join(dir, "#{name}-#{index}.pid")
          closed = pidfile <> ".closed"

          body =
            if name == "closed-input",
              do: "exec 0<&-\necho closed > #{closed}\nexec sleep 30",
              else: body

          fake = Helper.fake!(dir, "#{name}-#{index}", "echo $$ > #{pidfile}\n" <> body)

          {exchange, killed} =
            exchange_with_killer(fake, request, pidfile, name == "killed-outside")

          assert_settled(exchange, pidfile)
          assert_stress_outcome(exchange.result, exchange.elapsed, request.limits.wall_ms)
          assert_exit_event(exchange, name, closed, killed)
          assert Process.alive?(self())
          {exchange.result, exchange.elapsed}
        end

      counts = Enum.frequencies_by(exchanges, &elem(&1, 0))
      {minimum, maximum} = exchanges |> Enum.map(&elem(&1, 1)) |> Enum.min_max()
      IO.puts("#{name}: #{inspect(counts)}, caller elapsed #{minimum}..#{maximum} ms")
      assert Map.get(counts, {:host_outcome, :process_exit}, 0) > 0
    end

    # The lower bound includes cleanup; it cannot establish which event won.
    defp assert_stress_outcome(result, elapsed, wall_ms) do
      assert result == {:host_outcome, :process_exit} or
               (result == {:host_outcome, :wall_time} and elapsed >= wall_ms - 1),
             "unexpected #{inspect(result)} at #{elapsed} ms (deadline #{wall_ms} ms)"
    end

    # Scope observation to this caller and its first spawned process (the owner).
    # Observe launch separately from reap, so a missing marker cannot hide a
    # started child. The delivered barrier drains the session before inspection.
    defp observed_exchange(fake, request, pidfile) do
      Code.ensure_loaded!(LuaSandbox.Child)
      caller = self()

      {tracer, monitor} =
        spawn_monitor(fn ->
          receive do
            {:collect, session, ref} ->
              events =
                trace_events(
                  :trace.delivered(session, :all),
                  caller,
                  [],
                  false,
                  System.monotonic_time(:millisecond) + 4_000
                )

              send(caller, {ref, events})
          end
        end)

      session = :trace.session_create(:sandbox_exchange, tracer, [])

      try do
        assert 1 = :trace.function(session, {LuaSandbox.Child, :reap, 2}, true, [:local])

        assert 1 =
                 :trace.recv(
                   session,
                   [
                     {[:_, :_, {:EXIT, :"$1", :_}], [{:is_port, :"$1"}], []},
                     {[:_, :_, {:"$1", {:exit_status, :_}}], [{:is_port, :"$1"}], []}
                   ],
                   []
                 )

        assert 1 =
                 :trace.process(session, caller, true, [
                   :procs,
                   :call,
                   :receive,
                   :monotonic_timestamp,
                   :set_on_first_spawn
                 ])

        started = System.monotonic_time(:millisecond)
        result = LuaSandbox.run(fake, request)
        elapsed = System.monotonic_time(:millisecond) - started
        ref = make_ref()
        send(tracer, {:collect, session, ref})
        assert_receive {^ref, timed_events}, 5_000
        assert_receive {:DOWN, ^monitor, :process, ^tracer, :normal}, 5_000
        events = Enum.map(timed_events, &elem(&1, 0))
        owners = for {:trace, ^caller, :spawn, owner, _} <- events, do: owner
        assert [owner] = owners
        refute Process.alive?(owner)
        assert {:trace, owner, :exit, :normal} in events

        opened = for {:trace, ^owner, :link, port} <- events, is_port(port), do: port

        reaped =
          for {:trace, ^owner, :call, {LuaSandbox.Child, :reap, [port, pid]}} <- events,
              do: {port, pid}

        {port, pid} =
          case {opened, reaped} do
            {[], []} ->
              {nil, nil}

            {[port | _], [{port, pid}]} ->
              {port, pid}

            {[port], []} ->
              # The executable may have exited before the owner reached run/4.
              # Its marker and actual Port end distinguish this from failed launch.
              pid = pid_from(pidfile)
              assert is_integer(pid)

              assert Enum.any?(events, fn
                       {:trace, ^owner, :receive, {^port, {:exit_status, _}}} -> true
                       {:trace, ^owner, :receive, {:EXIT, ^port, _}} -> true
                       _ -> false
                     end)

              {port, pid}

            other ->
              flunk("Port launch/reap mismatch: #{inspect(other)}")
          end

        assert Enum.all?(opened, &(Port.info(&1) == nil))

        exit_observed_ms =
          Enum.find_value(timed_events, fn {event, timestamp} ->
            if early_exit_event?(event, owner, port) do
              System.convert_time_unit(timestamp, :native, :millisecond) - started
            end
          end)

        %{
          result: result,
          elapsed: elapsed,
          owner: owner,
          port: port,
          pid: pid,
          events: events,
          exit_observed_ms: exit_observed_ms
        }
      after
        :trace.session_destroy(session)

        if Process.alive?(tracer) do
          Process.exit(tracer, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^tracer, _}, 5_000
        end

        Process.demonitor(monitor, [:flush])
      end
    end

    defp trace_events(delivered, caller, acc, delivered?, deadline) do
      owner =
        Enum.find_value(acc, fn
          {{:trace, ^caller, :spawn, owner, _}, _} -> owner
          _ -> nil
        end)

      if delivered? and not is_nil(owner) and
           Enum.any?(acc, &match?({{:trace, ^owner, :exit, _}, _}, &1)) do
        Enum.reverse(acc)
      else
        receive do
          {:trace_delivered, :all, ^delivered} ->
            trace_events(delivered, caller, acc, true, deadline)

          event when elem(event, 0) == :trace_ts ->
            index = tuple_size(event) - 1
            normalized = event |> Tuple.delete_at(index) |> put_elem(0, :trace)

            trace_events(
              delivered,
              caller,
              [{normalized, elem(event, index)} | acc],
              delivered?,
              deadline
            )
        after
          max(0, deadline - System.monotonic_time(:millisecond)) ->
            flunk("sandbox trace did not settle")
        end
      end
    end

    defp assert_settled(exchange, pidfile) do
      case exchange.pid do
        nil ->
          assert pid_from(pidfile) == nil
          assert exchange.result == {:host_outcome, :wall_time}

        pid ->
          marker = pid_from(pidfile)
          if exchange.result == {:host_outcome, :process_exit}, do: assert(marker == pid)
          if marker, do: assert(marker == pid)
          assert Port.info(exchange.port) == nil
          assert Helper.gone?(pid)
      end

      assert piece_processes() == []
    end

    defp assert_exit_event(
           %{result: {:host_outcome, :process_exit}} = exchange,
           name,
           closed,
           killed
         ) do
      assert is_integer(exchange.pid)

      case name do
        "closed-input" ->
          # The shell either marked its successful close or the owner's Port
          # observed the pipe error before the shell could write the marker.
          assert File.read(closed) == {:ok, "closed\n"} or
                   {:trace, exchange.owner, :receive, {:EXIT, exchange.port, :epipe}} in exchange.events

        "killed-outside" ->
          assert killed == {:killed, exchange.pid}

        "exit-at-once" ->
          assert is_integer(exchange.exit_observed_ms)
      end
    end

    defp assert_exit_event(%{result: {:host_outcome, :wall_time}}, _, _, _), do: :ok

    defp early_exit_event?({:trace, owner, :receive, {port, {:exit_status, 0}}}, owner, port),
      do: true

    defp early_exit_event?({:trace, owner, :receive, {:EXIT, port, :epipe}}, owner, port),
      do: true

    defp early_exit_event?(_, _, _), do: false

    defp exchange_with_killer(fake, request, pidfile, false),
      do: {observed_exchange(fake, request, pidfile), nil}

    defp exchange_with_killer(fake, request, pidfile, true) do
      {helper, monitor} =
        spawn_monitor(fn ->
          exit(
            {:kill_result, kill_when_started(pidfile, System.monotonic_time(:millisecond) + 5_000)}
          )
        end)

      try do
        exchange = observed_exchange(fake, request, pidfile)
        send(helper, :stop)
        {exchange, settle_killer(helper, monitor)}
      after
        if Process.alive?(helper) do
          send(helper, :stop)
          settle_killer(helper, monitor)
        end

        Process.demonitor(monitor, [:flush])
      end
    end

    defp settle_killer(helper, monitor) do
      receive do
        {:DOWN, ^monitor, :process, ^helper, {:kill_result, result}} -> result
      after
        5_000 ->
          Process.exit(helper, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^helper, _}, 5_000
          flunk("external-kill helper did not settle")
      end
    end

    # The same string-keyed map that `LuaSandbox.run/2` encodes.
    defp request_body(%{source: source, input: input, policy: policy, limits: limits, calls: calls}) do
      Elzoo.LuaSandbox.Json.encode(%{
        "source" => source,
        "input" => input,
        "policy" => policy,
        "limits" => Map.new(limits, fn {key, value} -> {Atom.to_string(key), value} end),
        "calls" => %{
          "mode" => calls.mode,
          "names" => calls.names,
          "recorded" =>
            for record <- calls.recorded do
              %{
                "name" => record.name,
                "arguments" => record.arguments,
                "result" => record.result
              }
            end
        }
      })
    end

    # `extra` bytes are added to the last argument. With 0, the encoded body is exactly the
    # frame maximum: each argument stays within `value_bytes`, and the last one is tuned.
    defp largest_request(extra) do
      per_argument = Helper.default_limits().value_bytes - 2
      frame_max = Elzoo.LuaSandbox.Json.frame_max()

      count =
        Enum.find(1..256, fn count ->
          frame_max - byte_size(request_body(padded_request(List.duplicate(0, count)))) <=
            count * per_argument
        end)

      empty = byte_size(request_body(padded_request(List.duplicate(0, count))))

      {sizes, _} =
        Enum.map_reduce(1..count, frame_max - empty, fn _, rest ->
          size = min(rest, per_argument)
          {size, rest - size}
        end)

      {last, others} = List.pop_at(sizes, -1)
      padded_request(others ++ [last + extra])
    end

    defp padded_request(sizes) do
      recorded =
        for size <- sizes,
            do: %{name: "pad", arguments: String.duplicate("a", size), result: nil}

      Helper.request(@identity, 1, %{}, %{mode: "replay", names: ["pad"], recorded: recorded})
    end

    # Poll for the child's marker until a stop or an absolute helper deadline.
    defp kill_when_started(pidfile, deadline) do
      receive do
        :stop -> :stopped
      after
        0 ->
          cond do
            System.monotonic_time(:millisecond) >= deadline ->
              :gave_up

            pid = pid_from(pidfile) ->
              case System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true) do
                {_, 0} -> {:killed, pid}
                {_, _} -> :not_killed
              end

            true ->
              receive do
                :stop -> :stopped
              after
                2 -> kill_when_started(pidfile, deadline)
              end
          end
      end
    end
  end

  describe "caller_is_unchanged" do
    # After each adverse exchange the caller has the same links, monitors and flag, an empty
    # mailbox and no process of the Piece beside it, and a next valid call succeeds.
    setup do
      %{dir: Helper.tmp_dir!("caller-unchanged")}
    end

    test "links, monitors, flags and mailbox are the same after each adverse case",
         %{executable: exe, dir: dir} do
      largest = largest_request(0)
      short = %{largest | limits: %{largest.limits | wall_ms: 200}}
      small = Helper.request(@identity, 1)

      cases = [
        # {name, body of the fake, request, result, child must be gone, kill from outside}
        {"exit-at-once", "exit 0", largest, {:host_outcome, :process_exit}, false, false},
        {"closed-input", "exec 0<&-\nexec sleep 30", largest, {:host_outcome, :process_exit}, true,
         false},
        {"killed-outside", "exec sleep 30", largest, {:host_outcome, :process_exit}, true, true},
        {"never-reads", "exec sleep 30", short, {:host_outcome, :wall_time}, true, false},
        {"stderr-exit-0", "head -c 4 >/dev/null\necho X >&2\nexit 0", small,
         {:host_outcome, :protocol_error}, false, false},
        {"exit-3", "exit 3", small, {:host_outcome, :process_exit}, false, false}
      ]

      for trapping <- [false, true], {name, body, request, expected, gone?, kill?} <- cases do
        previous = Process.flag(:trap_exit, trapping)

        try do
          pidfile = Path.join(dir, "#{name}-#{trapping}.pid")
          closed = pidfile <> ".closed"

          body =
            if name == "closed-input",
              do: "exec 0<&-\necho closed > #{closed}\nexec sleep 30",
              else: body

          fake = Helper.fake!(dir, "#{name}-#{trapping}", "echo $$ > #{pidfile}\n" <> body)

          # `System.cmd` in the test itself (`Helper.gone?`) leaves its own Port exit behind
          drain_test_ports()
          before = caller_state()
          {exchange, killed} = exchange_with_killer(fake, request, pidfile, kill?)
          result = exchange.result
          elapsed = exchange.elapsed

          label = "#{name}, trap_exit #{trapping}"
          stress? = name in ["exit-at-once", "closed-input", "killed-outside"]

          if stress? do
            assert_stress_outcome(result, elapsed, request.limits.wall_ms)
            assert_exit_event(exchange, name, closed, killed)
          else
            assert result == expected, label
          end

          assert caller_state() == before, label
          assert Process.info(self(), :messages) == {:messages, []}, label
          assert piece_processes() == [], label
          if stress? or gone?, do: assert_settled(exchange, pidfile)

          if name == "never-reads" do
            assert is_integer(exchange.pid) and pid_from(pidfile) == exchange.pid, label
            assert elapsed < 200 + 1_000, label
          end

          assert {:ok, %{value: 1}} = Helper.identity_function(exe, 1)
        after
          Process.flag(:trap_exit, previous)
        end
      end
    end

    defp drain_test_ports do
      receive do
        {:EXIT, port, :normal} when is_port(port) -> drain_test_ports()
      after
        0 -> :ok
      end
    end

    defp caller_state do
      for {key, value} <- Process.info(self(), [:links, :monitors, :monitored_by, :trap_exit]),
          do: {key, if(is_list(value), do: Enum.sort(value), else: value)}
    end
  end

  describe "no_orphan" do
    setup do
      %{dir: Helper.tmp_dir!("no-orphan")}
    end

    @tag timeout: 300_000
    test "a caller killed while the request is written leaves no child and no process of the Piece",
         %{dir: dir} do
      request = largest_request(0)

      for index <- 1..20 do
        pidfile = Path.join(dir, "orphan-#{index}.pid")
        fake = Helper.fake!(dir, "orphan-#{index}", "echo $$ > #{pidfile}\nexec sleep 30")
        caller = spawn(fn -> LuaSandbox.run(fake, request) end)

        pid = wait_until(5_000, fn -> pid_from(pidfile) end)
        assert pid, "the child of exchange #{index} never started"
        assert wait_until(5_000, fn -> piece_processes() != [] end)

        Process.exit(caller, :kill)

        assert wait_until(1_500, fn -> Helper.gone?(pid) and piece_processes() == [] end),
               "exchange #{index}: child gone #{Helper.gone?(pid)}, processes #{inspect(piece_processes())}"

        assert Helper.gone?(pid)
        assert piece_processes() == []
        assert Process.info(self(), :messages) == {:messages, []}
      end
    end

    defp pid_from(pidfile) do
      with {:ok, text} <- File.read(pidfile),
           {pid, ""} <- Integer.parse(String.trim(text)) do
        pid
      else
        _ -> nil
      end
    end

    # The first truthy value of `fun`, polled every 5 ms, or nil after `wait_ms`.
    defp wait_until(wait_ms, fun) do
      cond do
        value = fun.() -> value
        wait_ms <= 0 -> nil
        true -> Process.sleep(5) && wait_until(wait_ms - 5, fun)
      end
    end
  end

  # Processes other than the caller that run code of the Piece's child module.
  defp piece_processes do
    for pid <- Process.list(),
        pid != self(),
        {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)],
        Enum.any?(stack, fn {module, _, _, _} -> module == Elzoo.LuaSandbox.Child end),
        do: pid
  end

  describe "one smoke test for each other mechanism" do
    test "steps: an infinite loop", %{executable: exe} do
      assert {:refused, :steps} = Helper.run(exe, "return function() while true do end end")
      # the minimum budget: a chunk alone needs more than one counted instruction
      assert {:refused, :steps} = Helper.run(exe, "return function(x) return x end", 1, %{steps: 1})
    end

    test "call_depth: ordinary recursion", %{executable: exe} do
      source = "local function f(n) return 1 + f(n + 1) end return function() return f(1) end"
      assert {:refused, :call_depth} = Helper.run(exe, source)
      # tail calls do not accumulate depth
      tail =
        "local function f(n) if n == 0 then return 7 end return f(n - 1) end return function() return f(5000) end"

      assert {:ok, %{value: 7}} = Helper.run(exe, tail, nil, %{steps: 1_000_000, call_depth: 2})
      # the minimum depth runs a plain function; one nested call is over it
      assert {:ok, %{value: 1}} =
               Helper.run(exe, "return function() return 1 end", nil, %{call_depth: 1})

      nested = "local function g() return 1 end return function() return g() + 1 end"
      assert {:refused, :call_depth} = Helper.run(exe, nested, nil, %{call_depth: 1})
    end

    test "value_size: a string bomb ends before a large buffer", %{executable: exe} do
      assert {:refused, :value_size} =
               Helper.run(exe, "return function() return string.rep('x', 100000) end", nil, %{
                 value_bytes: 1_000
               })

      # loading any source needs a four-byte name: below that, nothing runs
      for limit <- 1..3 do
        assert {:refused, :value_size} =
                 Helper.run(exe, "return function(x) return 1 end", 0, %{value_bytes: limit})
      end

      assert {:ok, %{value: 1}} =
               Helper.run(exe, "return function(x) return 1 end", 0, %{value_bytes: 4})
    end

    test "unlisted_name: a name outside the policy", %{executable: exe} do
      assert {:refused, :unlisted_name} = Helper.run(exe, "return function() return os end")

      assert {:refused, :unlisted_name} =
               Helper.run(exe, "return function() return ('x'):nope() end")

      assert {:refused, :unlisted_name} =
               Helper.run(exe, "return function() return string.dump end")
    end

    test "sticky stop: pcall never returns a caught stop", %{executable: exe} do
      source = """
      pcall(function() while true do end end)
      return function() return 1 end
      """

      assert {:refused, :steps} = Helper.run(exe, source)

      inside = "return function() local ok = pcall(function() while true do end end) return 1 end"
      assert {:refused, :steps} = Helper.run(exe, inside)

      # a stop that does not use up the step budget must not be continued either
      assert {:refused, :unlisted_name} =
               Helper.run(exe, "pcall(function() return os end) return function() return 1 end")

      assert {:refused, :call_depth} =
               Helper.run(
                 exe,
                 "local function f() return 1 + f() end pcall(f) return function() return 1 end"
               )

      assert {:refused, :value_size} =
               Helper.run(
                 exe,
                 "pcall(string.rep, 'x', 5000) return function() return 1 end",
                 nil,
                 %{value_bytes: 100}
               )
    end

    test "memory: a table allocation loop under a small budget", %{executable: exe} do
      source = "return function() local t = {} for i = 1, 100000 do t[i] = {} end return 1 end"
      assert {:host_outcome, :memory} = Helper.run(exe, source, nil, %{memory_bytes: 200_000})
      # below the state baseline nothing runs at all
      assert {:host_outcome, :memory} = Helper.run(exe, @identity, 1, %{memory_bytes: 1})
      assert {:host_outcome, :memory} = Helper.run(exe, @identity, 1, %{memory_bytes: 5_000})
    end

    test "wall_time: a child stopped with SIGSTOP is killed and reaped" do
      dir = Helper.tmp_dir!("sigstop")
      path = Helper.fake!(dir, "stopped-child.sh", "kill -STOP $$")

      task =
        Task.async(fn -> LuaSandbox.run(path, Helper.request(@identity, 1, %{wall_ms: 400})) end)

      pid = wait_for_pid(path)
      refute Helper.gone?(pid)

      assert Task.await(task, 10_000) == {:host_outcome, :wall_time}
      assert Helper.pids(path) == []
      assert Helper.gone?(pid)
    end

    test "wall_ms 1 is a wall_time outcome or an ordinary result, with no child left", %{
      executable: exe,
      directory: directory
    } do
      unique = Path.join(directory, "wall-one-host")
      File.cp!(exe, unique)
      File.chmod!(unique, 0o755)
      result = LuaSandbox.run(unique, Helper.request(@identity, 1, %{wall_ms: 1}))

      assert result in [
               {:host_outcome, :wall_time},
               {:ok,
                %{
                  value: 1,
                  identity: LuaSandbox.policy().identity,
                  runtime: LuaSandbox.Build.runtime_identity()
                }}
             ]

      assert Helper.pids(unique) == []
    end
  end

  defp wait_for_pid(path, attempts \\ 200) do
    case Helper.pids(path) do
      [pid | _] ->
        pid

      [] when attempts > 0 ->
        Process.sleep(10)
        wait_for_pid(path, attempts - 1)

      [] ->
        flunk("the stopped child never appeared")
    end
  end

  describe "reap_never_kills_a_reaped_child" do
    # The owner takes the caller's death while the child's exit report is already in its
    # mailbox: the child is reaped and its pid may belong to another process, so the reap
    # sends no kill. The owner is suspended so the two messages queue in this order.
    test "an exit report queued behind the caller's death is drained before any kill" do
      dir = Helper.tmp_dir!("reaped")
      pidfile = Path.join(dir, "child.pid")
      gate = Path.join(dir, "gate")

      fake =
        Helper.fake!(
          dir,
          "reaped",
          "echo $$ > #{pidfile}\nwhile [ ! -e #{gate} ]; do sleep 0.01; done\nexit 0"
        )

      Code.ensure_loaded!(LuaSandbox.Child)
      caller = spawn(fn -> LuaSandbox.run(fake, Helper.request(@identity, 1)) end)
      caller_monitor = Process.monitor(caller)
      owner = await_value(fn -> owner_of(caller) end)
      child = await_value(fn -> pid_from_file(pidfile) end)
      port = await_value(fn -> owner_port(owner) end)

      # The owner has written the request and waits for the reply.
      await_value(fn ->
        Process.info(owner, :current_function) == {:current_function, {LuaSandbox.Child, :await, 4}} ||
          nil
      end)

      session = :trace.session_create(:reap_check, self(), [])

      try do
        assert 1 = :trace.function(session, {LuaSandbox.Child, :kill, 1}, true, [:local])
        assert 1 = :trace.process(session, owner, true, [:call])
        owner_monitor = Process.monitor(owner)
        assert :erlang.suspend_process(owner)

        try do
          Process.exit(caller, :kill)
          assert_receive {:DOWN, ^caller_monitor, :process, ^caller, :killed}, 5_000
          await_value(fn -> queued?(owner, &match?({:DOWN, _, :process, ^caller, _}, &1)) end)
          File.write!(gate, "")
          await_value(fn -> queued?(owner, &match?({^port, {:exit_status, 0}}, &1)) end)
          assert Helper.gone?(child)
        after
          :erlang.resume_process(owner)
        end

        assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}, 5_000
        delivered = :trace.delivered(session, :all)
        assert_receive {:trace_delivered, :all, ^delivered}, 5_000
        refute_received {:trace, ^owner, :call, {LuaSandbox.Child, :kill, _}}
        assert Port.info(port) == nil
      after
        :trace.session_destroy(session)
      end
    end

    test "#1763 Child.exchange/3 handles non-UTF-8 host env and immediate-exit child without crashing" do
      bad_key = [?E, ?L, ?Z, ?_, 0xFF, ?_, ?T, ?E, ?S, ?T]
      :os.putenv(bad_key, ~c"1")

      tmp_dir =
        Path.join(System.tmp_dir!(), "elzoo_lua_child_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      fast_exit = Path.join(tmp_dir, "fast_exit")

      try do
        File.write!(fast_exit, "#!/bin/sh\nexit 0\n")
        File.chmod!(fast_exit, 0o755)
        deadline = System.monotonic_time(:millisecond) + 5_000

        # Non-UTF-8 env var must not raise UnicodeConversionError; immediate exit must not raise MatchError.
        assert {:host_outcome, :process_exit} =
                 LuaSandbox.Child.exchange(fast_exit, <<4::unsigned-little-32, "test">>, deadline)
      after
        :os.unsetenv(bad_key)
        File.rm_rf!(tmp_dir)
      end
    end

    defp owner_of(caller) do
      case Process.info(caller, :monitors) do
        {:monitors, [{:process, owner}]} -> owner
        _ -> nil
      end
    end

    defp owner_port(owner) do
      case Process.info(owner, :links) do
        {:links, links} -> Enum.find(links, &is_port/1)
        _ -> nil
      end
    end

    defp pid_from_file(path) do
      case File.read(path) do
        {:ok, text} ->
          case Integer.parse(String.trim(text)) do
            {pid, ""} -> pid
            _ -> nil
          end

        _ ->
          nil
      end
    end

    defp queued?(pid, wanted) do
      {:messages, messages} = Process.info(pid, :messages)
      Enum.any?(messages, wanted) || nil
    end

    defp await_value(fun, attempts \\ 500) do
      case fun.() do
        nil when attempts > 0 ->
          Process.sleep(10)
          await_value(fun, attempts - 1)

        nil ->
          flunk("the condition did not hold")

        value ->
          value
      end
    end
  end
end
