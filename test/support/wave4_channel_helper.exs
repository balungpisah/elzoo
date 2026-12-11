Code.require_file(
  Path.expand("../../pieces/assembly/run-engine/test/support/run_engine_test_helper.exs", __DIR__)
)

Code.require_file(Path.expand("../../examples/support/wave4_channel.ex", __DIR__))

defmodule Elzoo.Wave4ChannelTest.EventWaitReader do
  use GenServer

  def start_link(result, limit), do: GenServer.start_link(__MODULE__, {result, limit})

  def init({result, limit}), do: {:ok, %{result: result, limit: limit, calls: 0}}

  def calls(reader), do: :sys.get_state(reader).calls

  def put_result(reader, result) do
    :sys.replace_state(reader, fn state -> %{state | result: result} end)
    :ok
  end

  def handle_call({:event_waits, _scope, _limits}, _from, %{calls: calls, limit: limit} = state)
      when calls < limit do
    {:reply, {:ok, state.result}, %{state | calls: calls + 1}}
  end

  def handle_call({:event_waits, _scope, _limits}, _from, state),
    do: {:reply, {:error, :read_limit}, state}

  def handle_call(_request, _from, state), do: {:reply, {:error, :unsupported}, state}
end

defmodule Elzoo.Wave4ChannelTestHelper do
  alias Ecto.Adapters.SQL
  alias Elzoo.{Conversation, DurableUnit, DynamicUnits, Lease, RunApprovalRelease}
  alias Elzoo.DurableLog.{Postgres, PostgresHarness, TestMigration}
  alias Elzoo.RunEngine.TestRepo

  @tenant "channel-tenant"
  @actor "channel-actor"
  @source "channel-source"
  @reply_source "channel-reply-source"
  @conversation "channel-conversation"
  @signing_key String.duplicate("k", 32)
  @reply_signing_key String.duplicate("r", 32)

  def start_database!, do: Elzoo.RunEngine.TestHelper.database()

  def command_namespace!(fixture) do
    prefix = fixture.prefix <> "_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    SQL.query!(TestRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(TestRepo, 1, TestMigration, prefix: prefix, log: false)

    ExUnit.Callbacks.on_exit(fn ->
      SQL.query!(TestRepo, "DROP SCHEMA #{Postgres.identifier(prefix)} CASCADE", [], log: false)
    end)

    {_, store} = fixture.command_store
    PostgresHarness.attach(TestRepo, prefix, store.fold, store.limits, fixture.controller)
  end

  def cutover_options(fixture, store, profile) do
    alias Elzoo.Wave4ChannelExample.{CommandBindings, NativeBindings}

    reply? = Map.has_key?(profile, :reply_source_id)
    builder = if reply?, do: :build_reply, else: :build

    {:ok, handles} =
      apply(CommandBindings, builder, [store, fixture.gates, fixture.command_options])

    native = %{fixture.native | engine: NativeBindings.build(profile)}

    Keyword.merge(fixture.host_options,
      profile: profile,
      bindings: [trigger_binding(profile)],
      command_store: store,
      handles: handles,
      native: native,
      authority: default_authority(profile, handles, fixture.clock, reply?)
    )
  end

  # Frozen PostgreSQL rows captured at c82906efc19a4313319ad2ef80bf457e2c32b33c
  # (the parent before ELZ-419), using that revision's actual Wave 4 signed
  # listener, checked-command descriptor/preparer, and advances through ack.
  # The source event is old-cutover-event / old-cutover-input (hello wave4);
  # the reply profile also admits old-cutover-event-reply (reply) at its wait.
  # After the final ack, capture Store.read(stream, 1, 32), read_ack at each
  # row's position 1, CheckedCommand.resource and the messages/associations
  # from view. Encode %{rows: [{row, item_or_absent}], head: head,
  # snapshot: snapshot, view: projection} with deterministic compressed ETF.
  # These are archived bytes, not output of today's descriptor or preparer.
  @historical_immediate """
  g1AAADbbeJztW2twE9cVlmTt6uEXhkBIE4jHIc2PIiPJeiANycTvB3bAYDuYSUZc7V5ZK+9qxe7Ka0HSoUOHaQfogzilScgk
  JGmaEhhIwwwFEpiSTkgzKVBKO4WE8GgDlAIzlKQhpITe3ZXtlWyBZcmJh+iXpb3nnHse3zn3nCuvoNFo9KI+CAEpoI860USz
  ok8EAuSARjRysIfiKTYM8kQ9x4o8jWjygjqJ1CiafT5e4KKE4POJ02tpqpfiymvpZSxbXhPlgJ+GzWxX+QJIsBwp4iTVBXmB
  QYylb7/j/6j1bz/v3XFqcttnNaUHL86orzh7Yvu5ig/AEsEXOyLqu6kwKZEWE0FIdEPSR7AMA8KkiIXZMAGlpQlTfnj62qWf
  7iltmNK45Y1p66+LhgiI0SyQGM1TaxdX2wwl+JQkAT5OVsesNeRhRUQQhMOQtggwDMICVtj/HRACy2E2KhyJCl4AWhawIMAs
  traxAU9kabNtWVevJ+DyWG2BhQ3uSsJBVD3SS1rtISuSmS+CHuiYJbOatVjp9Kl7ROdzZ043ftpygvjHzs2b9jTd/d+jq2J/
  7Zt3o3ztkWnY33Wypmb8zqGaLo0ijyEp40LRO/o3JdhwD+R4ICBYmDUGHY4rPjXqDDrMzECeB13QR5FoRS/AXgErYWnSQkQF
  FrFZ5A0Robw0QJIfhDTNlso6JUuUOXwcS8MBcpxnoxwBJTEMSw4+LwCRCESuk1mwUnPDKcv6xT9zUUtee3C1Ab5uO2ravGP3
  mu43Z1z+YOeBbc+ksskUVy9BLbVpw5o0Xv1g0Bm1pjwcC1CQJrECtak41gPoKFTtlIdkFQCeZwlKpuAlmTTFC0YUacwYt2rw
  qVbFq0cUmAzJAUUSkZqWX1IZehN/YQbJMimEWhwXANcFheFDPNpgDZRDKWMeva+LKhSenX+s8pIQrd5qdfgm/fbcNmfbroqH
  15x/+cGNJiOOcVEa8kYtNqlfiwhLU0TMIj3HceQUJMtkQMoqiZ2U6DgucpQgCcjFLyF+eH+pz37W4cYIx0ZYHnJJxuMo+IoV
  KXQyKeGUykP6FRkvgIEARCcpQaPoYRPVkstlFOC4gh0EBR3aoigRUbjKdRJEEIAEXxDwQax0/wOxaxfeXdL33sYvlk9cfePK
  1lfn+FY9tMa295VX9j3wGH5W8iDgJacC5AURkrIskiIEHJOf4EbIE5y0YtTgpgjkGEoQ0JccKpMQkC8d2RQHGeR86WA0oaM8
  QkPkK5NOhk8EmQ6zUHxw1WeDPtUxZtbmQpTkFKNGLOJRo8UAX5wDaEUjL3VaqK1En3HU0ELASA3mdIKweTvtLVWVlc4QqK+L
  +pkOvnnRAtrP1EXJSqkFzhfNgOj2qVrbvu3bFx4uCRQ9dVJz8vvfmf/UL/ezE26YPnpu5fV7yh+aWfqVaJIYbtLE5pNIFBWW
  tZUoJskmWvqNkb2U0EyH19UYdl3j/01pPt/95r2/Lnlh9uU55/IW/E7suctdDNf9WCymSMhEWFQRiJivG8YkrrKb2zbLNss2
  0lZb8/7yMjnIZd6yhKCXzSxjUbEA8aKIltOuikhEf9FVSVcHVKZQUqHMa5tZphycKuL4A7QSiyhCErpstBAHAmJ/UjSiyk8J
  Q2GB8QKaiEQEcsSbBkgynZQKLvD/6iq2PFF87OqmUPHFx5d4q+ZvuPKnEuPBD+seP9O9dGSTkuP317d8ssL0Tl7k6AahpfBz
  dfgKfpH5pORW1Q1vMNYedC5t87fUhRc5W1pZxuZv5Tq7GhtjsWZ3pNdpa6wLxnosNY82dCPJJcoYohIgtVb3Hq5+/y7Twc3u
  Q+QlTfFj2I+2XJj//F8Wnejwvho89JN3z2MXM5+avn6lhy/T6kKqTaNQJhwiie1/Yb9m0MdFUbOL4eiPWt4s9N0brK4O+1ut
  pNjpDy2mQx2MbVmseVm9fVkN8MBH5sUq/fUt9pa57ZV8JVa66/jd+6ravvvitD/cv+WfpzY1Oj3vHbnyG2r6whVz3HsP6z5O
  ZZxJO/K5abxan6UBSpuk9QRloBvpuZi5FbfNKZ7k7lF0ULqsJMWx/edp74rmzU3bT83Y92Vkh33l2iffLuqYutl5h8fznw8P
  jrMJMAfAsZw/R169sjJijvb4+rYOmjnwf3Nj7jdYpHG1uFSTstacO+HHF8ZuMafr0hjBRBz4eYTUTEex42/tLOpz/OD45EN3
  Fm7kZu54umETqDIe/d6JFQtfunRgzc6RjWJlW0LHd1z91aGTa9f35hs+/UI9ik12Zj6K2UGYFyHnDVcv7mTa64G9vtFRa1/A
  BOh5lY2Nvor2Nnqu28ETtdXB+lgzObfTwiOhBfGBRuaVZpkmx7ymWLi5dNHZM6bPTix/Zp1n6z19gTlgdewAKH/4aYi9pM94
  APu6VB0+53UjuIbzKrtY4kveOndNV4WzpjnM0NGojatnXIt6qkPOWgdPtVZT1bPbfDXtTBdV2+ruHJII9XFrnXaX32V3+z1+
  hwe43DaXC/hd0EO4PdaA3U/6XQHSFrC6HNaAyw78ARe0ErYKp91OzLY6PX4rmZTOg7V3FAUneW5SfjRSFM1Kg/zVs+D+vusT
  veVB5vLUNz7+88t7O3ZfeP70a55uS83VL68VpIrNwA9w2fJawhCaUVhzoBlb0NzGw7ZuPB3FA5rgI9AkTe+NQVokWGhCIUcO
  RWdKdkI1Vkk3mgsN/Xhw92DTnJeVc6Bp1x+1654oJgteZ+zulZ9caXuB07zlajvpPbLhfwdXbSvOXZTkikeueIyyeKTzzxDj
  sTnJynXYKIaJ3E1Yrrrlqtu4r25p3zbehh0UrhaX6hZTZ87L1YdcffiW1Ydb3BTnjeKmOIT4wyDCB1lBkN+OwOWM4qUvWklO
  QmoFdWIcD/F3I2QKdWYhChnF0ro2kVynkA8BicQieVRaHIoThSkePTVpugEMhRRRAwmnVlWXqKpeIVXwrt40EfIKlTk9U2SM
  qgnjiRhflZ6qV9XpGErUEk9Hy1G5PYVpGSRpCh8MpmrW4p3Cn9lK2344GQYyMSQO9PDSwrAZnPCSUXy8l4iTJnxR30NBUXlH
  KSG95LRSng8J6PCBFOOuHFXKiAPJIieJUiEUvA3FmWi+pS5y3FWYHx7m0jZ46m1GaniSOhmAdlDvQZxm4tcxQOP/AZcqMT4=
  """
  @historical_immediate_sha "8925b31c53b179d65315fcc7d06e6884d962afc260afd0caa05f3dd9f5b12156"
  @historical_reply """
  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
  s6DHOt6o6RpG24Y1cRTN+gKsBjiNinIB8SiV3qo2IwhmRlG7XW3T6gxWncZqV6uNBoPWmqJDjDqdBrMa9Wqdxm5GrIYUk81q
  MJmtqDZFozdrNa3CH2Jl4OsyGEpcsnrz/GM/1t83LVBrn6PY/83v/rLf8crQosNT0Ppt+PKehyNpovlSPMhQSD+GbxXcXjrn
  6QK+O6ZGcXdKjR3mhH+vikqKJm/jc3yBd1FaikAJlPhKwf/mLRuhXnXPtqPKQ5JDG0bv7vfVzkUrHnwcmXLu8qM7tnWz0Qch
  coTIiX1wpEtyDJ/jJjFUSLdip0ZAAgEJeEQC3oZ1OjPVcnovkoi9F7FSIgSHEBw8BscNmiqSDo9JLX4+7eruvmK517arHL70
  8bj5a4rl9eakcZfsB2cknzY+Fj4m1aoZcoMxKVbgkKbMRHn58bTz48cmVFw5nUyeOtlw/wrv6DknPWN2S9fHD/14bbvGpHSh
  Y1LXa9nEPCYVQzaPcUxK10ljUpKbNib1qWHM6iNxv5iXfXxk0foDDT0e/eI3v1o18I0HpU9tq8/ZOupqdB0396bVWb8MeWTA
  P6eKFi3/bNDTXPPd/RbPY1K4yzExz0zilaWYpjarACHMPvXEStyhc2SXZ2T4nAFnkZH0ZHg1JWWAcn9OO0sVNne0655iSV5d
  wxLvUWpevPmVjStyeh74tOD1cds9pxO+/OXaZWirlN9hqS5kve2EJ4niarTTWlLSLpsUUrA6azcRHU8zW966d6EK3ZwLo60j
  hx6/tn2QdUl13t+Piz7Zt/K9jyZQKyWRjBQ2s9VpBhE8oHM9gKeBs/BWepdXl1G+nfcaTaiLb5u6ONo7VeltBwGdMi/YiSdn
  KS+pr8D39eGp/eufu3Jhr+3dF37eQKeW1ww+FzdV+TsiZ9/ZUj6/4idArACxAsQKENtZo6L82p//MdMYDpW34uWFAO8CvAvw
  LsD7zZkS7uaFNswlF+mWS6KUCigqoKiAogKK8jkgLr0JA+Jm8cKHbclxga9Udx0xze69/kTZqOIHfu57RQv9WrLg1FQ0uuuq
  80+L+j//fvXbyIIl39PWp4Zxr6sGDur4dZUW8ZI0RqR6MyorPGU5iDYnNyVLW+Kxu4vScnMturJSd54xhUSzMpw5gXxbXoWK
  BER7NH43nt3L3PFMSCmaEPDmJ5af+E5x8ejsVSvM9ffU2UcjiwN7keRxT2DQix2/nuoqVtvOTNIwTG8LWVKDb1E1PkrNNmY6
  dPrMfK/H7fdriByPobwmo0qflUK6ijNcGaZSS2aZx+HKKjZWtIKLnEZp9UaT1qoxGUxGzIDaTUiKSWtHdVqb1mbVWzVmg81k
  0mrQFL0JUaNqgxk1IKhdZ9brUlIMmNFq1YcBRUt10Y60GH4fEhx/DjLKSyuu8LW/9TyZPn1BbvWxQbvOah+vT6CP//XAlAM7
  v9Hqn80ccDCSbZrH1vnSWsilVofMKjhN5zoNT3P3QsHIZ8EokQkFI28FYzP/cBT8x+i3nQBIIbIpQLABhwDZnB9X6yy4a8+3
  MqTdQd0th2qIlwycv3PeCEnRHOLtxYOSpqdN+qPn+35D1g5crY2vKdqypi6/rpt96UOAbQG2BdgWYJvPrwR1x4Kcl6u4dhyg
  b8VbOCGvCHlFyCtCXumSvBLz7d1teGqAueQi3exJlZCAzAIyC8gsIHOXIPMNbgShdtwIVoH9XsRHOnGKYn9QCWaxjGR/Uomh
  EwJqTjHd6A/MzylJnMEVXEwDK9goZJ6LQ5eLg8tbOQmzhdEo87C1nwQ3NVqPuzRWA1bFzg2/scefJFVBUs3Qx1W6JFRMaXBp
  MHK5Lw0N3uAqZWxGYaONu7ARTBqfMp9yn3KBsYp/LjvDWDFKGATNMNngWGRrV3BEUEgHoDSC9C2AypsvR9AkX+DaFCqyZrys
  Yl2RM3zSpidyZ0+4fMU4fhIk1jKB0l5SupH8oUeoQriURJoqurn1wnzQZhIK+Wm9xn44szisJU5La1wYHfxlvpAMwYJv8PNW
  3t62l9ONUrdH2uu8iF/A6AiTQO1NUM5CeDATBxGjNVLQyhsqjI1cDl61DcKxvYZndUVmMYiiDHNwZOaidZ0wITqAiS0ct8Bg
  R4zeCWD3f4L4auE=
  """
  @historical_reply_sha "c661b91f65cac0edb05254b81d2fcff5b33ea5cbb029877be4ed8ed28cea3f7e"

  def historical_archive(reply?) do
    {encoded, sha} =
      if reply?,
        do: {@historical_reply, @historical_reply_sha},
        else: {@historical_immediate, @historical_immediate_sha}

    bytes = Base.decode64!(encoded, ignore: :whitespace)
    ^sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    :erlang.binary_to_term(bytes, [:safe])
  end

  # The pre-ELZ-419 writer stored descriptor-v1 commands with this v1
  # canonical request and mutation binding, without v2 timing fields.
  def append_v1_command!(store, profile, command, sequence) do
    alias Elzoo.{Authorization, CheckedCommand.Codec, CheckedCommand.Values}
    alias Elzoo.DurableLog.Codec, as: LogCodec

    identity = {profile.tenant, profile.actor, command.operation_id}
    descriptor = {command.descriptor, 1, :crypto.hash(:sha256, command.descriptor)}
    resource = profile.conversation_id
    expected = command.revision
    {:ok, portable} = Values.json_payload(command.payload)

    {:ok, canonical} =
      Codec.canonical_request(
        profile.tenant,
        profile.actor,
        command.operation_id,
        descriptor,
        resource,
        expected,
        portable,
        command.facts
      )

    {prepared, binding, decision, outcome, delta} =
      case command do
        %{writes: writes, response: response} ->
          proposal = %{
            tenant: profile.tenant,
            resource: resource,
            action_id: command.operation_id,
            payload: portable,
            writes: writes,
            proposer: profile.actor,
            effect_class: "conversation.write"
          }

          authority = %{
            proposer: profile.actor,
            effect_class: "conversation.write",
            own: writes,
            parent: :none
          }

          {:ok, decision} = Authorization.decide(policy(), proposal, authority)
          outcome = {:completed, %{revision: expected + 1, response: response}}

          {{writes, response}, Codec.mutation_binding(canonical, writes, response), decision,
           outcome, {resource, expected, expected + 1, writes}}

        _ ->
          {:none, nil, :none, {:denied, {:gate, "maintenance"}}, :none}
      end

    bytes =
      Codec.encode_term(
        {:checked_command_record, 1, identity, descriptor, canonical, LogCodec.hash(canonical),
         resource, expected, command.payload, portable, command.facts, prepared, binding, decision,
         outcome, delta, []}
      )

    row = command_row(profile.tenant, sequence, "checked_command", 1, bytes)

    items =
      case Map.get(command, :destination) do
        nil ->
          []

        destination ->
          item = %{
            stream: row.stream,
            sequence: sequence,
            position: 1,
            destination: destination,
            payload:
              Jason.encode!(%{
                "type" => "checked_command",
                "version" => 1,
                "tenant" => profile.tenant,
                "actor" => profile.actor,
                "operation_id" => command.operation_id,
                "resource" => resource,
                "revision" => expected + 1
              }),
            nonce: row.nonce,
            state: :pending,
            ack_nonce: nil,
            ack_digest: nil,
            idempotency_key: LogCodec.item_key(row.stream, sequence, 1)
          }

          [Map.put(item, :digest, LogCodec.hash(LogCodec.item_bytes(item)))]
      end

    {:committed, ^sequence} = append_command_row(store, row, items)
    {outcome, items}
  end

  def command_row(tenant, sequence, kind, schema, bytes) do
    row = %Elzoo.DurableLog.Record{
      stream: command_stream(tenant),
      sequence: sequence,
      kind: kind,
      schema_version: schema,
      payload: bytes,
      nonce: :crypto.strong_rand_bytes(16)
    }

    %{row | digest: Elzoo.DurableLog.digest(row)}
  end

  def append_command_row(store, row, items \\ []) do
    alias Elzoo.DurableLog.{Codec, Store}

    expected = row.sequence - 1

    Store.write(store, :append, [row.stream, expected, [row], items], %{
      operation: :append,
      stream: row.stream,
      expected: expected,
      target: row.sequence,
      nonce: row.nonce,
      digest: Codec.hash([Elzoo.DurableLog.canonical_bytes(row)])
    })
  end

  def fixture(options \\ []) do
    ensure_registry!(Elzoo.RunEngine.TestRegistry)
    ensure_registry!(Elzoo.RunEngine.UnitRegistry)

    prefix = "wave4_channel_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    SQL.query!(TestRepo, "CREATE SCHEMA #{Postgres.identifier(prefix)}", [], log: false)
    :ok = Ecto.Migrator.up(TestRepo, 1, TestMigration, prefix: prefix, log: false)
    {:ok, controller} = PostgresHarness.start_link([])
    Process.unlink(controller)
    {:ok, native_controller} = PostgresHarness.start_link([])
    Process.unlink(native_controller)
    reply_profile? = Keyword.get(options, :reply_profile, false)

    command_fold = %{
      initial: %{},
      kinds:
        Map.merge(
          %{
            "checked_command" => :state_bearing,
            "checked_command_maintenance" => :state_bearing
          },
          Map.new(Conversation.Record.kinds(), &{&1, :non_state_bearing})
        ),
      versions: [1, 2],
      destinations:
        if(reply_profile?,
          do: ["wave4-channel-input", "wave4-channel-reply", "wave4-channel-delivery"],
          else: ["wave4-channel-input", "wave4-channel-delivery"]
        ),
      reduce: fn model, _, _, _ -> model end
    }

    command_limits = %{
      max_record_bytes: 1_048_576,
      max_batch_size: 1,
      max_checkpoint_bytes: 33_554_432
    }

    command_store =
      PostgresHarness.attach(TestRepo, prefix, command_fold, command_limits, controller)

    {:ok, conversation_controller} = PostgresHarness.start_link([])
    Process.unlink(conversation_controller)

    conversation_store =
      PostgresHarness.attach(
        TestRepo,
        prefix,
        command_fold,
        command_limits,
        conversation_controller
      )

    default_gates = %{
      input: fn _frame, _context -> :allow end,
      association: fn _frame, _context -> :allow end,
      answer: fn _frame, _context -> :allow end
    }

    default_gates =
      if reply_profile?,
        do: Map.put(default_gates, :reply, fn _frame, _context -> :allow end),
        else: default_gates

    gates = Keyword.get(options, :gates, default_gates)

    gates =
      if reply_profile? and is_map(gates) and not Map.has_key?(gates, :reply),
        do: Map.put(gates, :reply, fn _frame, _context -> :allow end),
        else: gates

    command_options = Keyword.take(options, [:max_skew_ms, :checkpoint_rows])

    {:ok, handles} =
      if reply_profile?,
        do:
          Elzoo.Wave4ChannelExample.CommandBindings.build_reply(
            command_store,
            gates,
            command_options
          ),
        else: Elzoo.Wave4ChannelExample.CommandBindings.build(command_store, gates, command_options)

    run_store =
      PostgresHarness.attach(
        TestRepo,
        prefix,
        RunApprovalRelease.fold(),
        RunApprovalRelease.limits(),
        native_controller
      )

    {:ok, lease} = Lease.new(store: run_store, clock: :store)
    {:held, held} = Lease.claim(lease, "runs", "channel-owner", 3_600_000)

    {:ok, owner} =
      RunApprovalRelease.start_link(store: run_store, lease: lease, held: held, effect_intent: %{})

    Process.unlink(owner)

    unit_supervisor_id = make_ref()

    unit_supervisor =
      ExUnit.Callbacks.start_supervised!(
        {DynamicSupervisor, strategy: :one_for_one, max_children: 4},
        id: unit_supervisor_id
      )

    task_supervisor_id = make_ref()

    task_supervisor =
      ExUnit.Callbacks.start_supervised!({Task.Supervisor, []}, id: task_supervisor_id)

    now = Keyword.get(options, :clock, fn -> System.system_time(:millisecond) end)

    unit_opts = [
      operator:
        {Elzoo.RunEngine, :step,
         %{version: if(reply_profile?, do: 2, else: 1), control: nil, slots: %{}, requests: %{}}},
      retention_count: 1_024,
      max_record_bytes: 16_777_216,
      max_checkpoint_bytes: 33_554_432
    ]

    unit_store =
      PostgresHarness.attach(
        TestRepo,
        prefix,
        DurableUnit.fold(unit_opts),
        DurableUnit.limits(unit_opts),
        native_controller
      )

    directory_id = make_ref()

    directory =
      ExUnit.Callbacks.start_supervised!(
        {DynamicUnits,
         registry: Elzoo.RunEngine.UnitRegistry,
         supervisor: unit_supervisor,
         idle_ms: 60_000,
         unit_options: fn identity ->
           offer = fn item ->
             case Registry.lookup(Elzoo.RunEngine.TestRegistry, identity) do
               [{pid, _}] -> send(pid, item)
               [] -> :ok
             end

             :ok
           end

           Keyword.merge(unit_opts, store: unit_store, offer: offer)
         end},
        id: directory_id
      )

    evidence_fold = %{
      initial: nil,
      kinds: %{"completion" => :state_bearing},
      versions: [1],
      destinations: [],
      reduce: fn _, _, _, bytes -> bytes end
    }

    evidence_limits = %{
      max_record_bytes: 131_072,
      max_batch_size: 1,
      max_checkpoint_bytes: 1_048_576
    }

    evidence_store =
      PostgresHarness.attach(TestRepo, prefix, evidence_fold, evidence_limits, native_controller)

    base_profile =
      Map.merge(
        %{
          tenant: @tenant,
          actor: @actor,
          conversation_id: @conversation,
          source_id: @source,
          deadline_ms: Keyword.get(options, :deadline_ms, now.() + 120_000),
          native_target:
            if(reply_profile?,
              do: Elzoo.Wave4ChannelExample.NativeBindings.reply_target(),
              else: Elzoo.Wave4ChannelExample.NativeBindings.target()
            )
        },
        Keyword.get(options, :profile_overrides, %{})
      )

    profile =
      if reply_profile?,
        do: Map.put_new(base_profile, :reply_source_id, @reply_source),
        else: base_profile

    native = %{
      run_owner: owner,
      held: held,
      lease: lease,
      lease_owner: "channel-owner",
      lease_stream: "runs",
      directory: directory,
      registry: Elzoo.RunEngine.TestRegistry,
      unit_registry: Elzoo.RunEngine.UnitRegistry,
      supervisor: unit_supervisor,
      task_supervisor: task_supervisor,
      unit_store: unit_store,
      evidence_store: evidence_store,
      engine: Elzoo.Wave4ChannelExample.NativeBindings.build(profile)
    }

    policy = Keyword.get(options, :policy, fn _mode, _event, _now -> policy() end)

    default_authority? = not Keyword.has_key?(options, :authority)

    authority =
      Keyword.get(options, :authority, default_authority(profile, handles, now, reply_profile?))

    host_options = [
      profile: profile,
      bindings: Keyword.get(options, :bindings, [trigger_binding(profile)]),
      command_store: command_store,
      conversation_store: conversation_store,
      handles: handles,
      native: native,
      authority: authority,
      policy: policy,
      clock: now
    ]

    {:ok, host} = Elzoo.Wave4ChannelExample.start_link(host_options)

    Process.unlink(host)

    fixture = %{
      prefix: prefix,
      controller: controller,
      native_controller: native_controller,
      conversation_controller: conversation_controller,
      conversation_store: conversation_store,
      owner: owner,
      held: held,
      lease: lease,
      directory: directory,
      command_store: command_store,
      handles: handles,
      profile: profile,
      native: native,
      host: host,
      host_options: host_options,
      default_authority?: default_authority?,
      gates: gates,
      command_options: command_options,
      run_store: run_store,
      unit_supervisor: unit_supervisor,
      unit_supervisor_id: unit_supervisor_id,
      task_supervisor: task_supervisor,
      task_supervisor_id: task_supervisor_id,
      directory_id: directory_id,
      unit_store: unit_store,
      unit_opts: unit_opts,
      evidence_store: evidence_store,
      clock: now
    }

    ExUnit.Callbacks.on_exit(fn -> cleanup(fixture) end)
    fixture
  end

  def reply_fixture(options \\ []), do: fixture(Keyword.put(options, :reply_profile, true))

  def listener!(fixture, options \\ []) do
    ref = make_ref()
    profile = fixture.profile
    host = Keyword.get(options, :host, fixture.host)
    source_id = Keyword.get(options, :source_id, profile.source_id)
    signing_key = Keyword.get(options, :signing_key, @signing_key)

    webhook_principal =
      Keyword.get(options, :webhook_principal, fn _conn -> {:ok, scope(profile)} end)

    router_principal =
      Keyword.get(options, :principal, fn _conn -> {:ok, scope(profile)} end)

    webhook = [
      source_id: source_id,
      key: Keyword.get(options, :key, fn -> {:ok, signing_key} end),
      clock: Keyword.get(options, :webhook_clock, fn -> System.system_time(:second) end),
      principal: webhook_principal,
      admit:
        Keyword.get(options, :admit, fn event, trusted ->
          Elzoo.Wave4ChannelExample.admit(host, event, trusted)
        end)
    ]

    router_options = [
      host: host,
      conversation_id: profile.conversation_id,
      webhook: webhook,
      principal: router_principal
    ]

    {:ok, pid} =
      Plug.Cowboy.http(Elzoo.Wave4ChannelExample.Router, router_options,
        ref: ref,
        port: 0,
        ip: {127, 0, 0, 1}
      )

    Process.unlink(pid)
    port = :ranch.get_port(ref)
    ExUnit.Callbacks.on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    %{
      port: port,
      url: "http://127.0.0.1:#{port}",
      ref: ref,
      source_id: source_id,
      signing_key: signing_key
    }
  end

  # `options` are applied to both listeners, for example a `webhook_principal`
  # whose trusted scope grants more resources than the profile's conversation.
  def reply_listeners!(fixture, options \\ []) do
    primary = listener!(fixture, options)

    reply =
      listener!(
        fixture,
        Keyword.merge(options,
          source_id: fixture.profile.reply_source_id,
          signing_key: @reply_signing_key,
          admit: fn event, trusted ->
            Elzoo.Wave4ChannelExample.admit_reply(fixture.host, event, trusted)
          end
        )
      )

    {primary, reply}
  end

  def post(listener, event, options \\ []) do
    body = Keyword.get(options, :body, Jason.encode!(event))
    timestamp = Keyword.get(options, :timestamp, Integer.to_string(System.system_time(:second)))
    path = Keyword.get(options, :path, "/elzoo/v1/messages")
    method = Keyword.get(options, :method, :post)

    frame =
      "elzoo-webhook-v1\n#{listener.source_id}\nPOST\n/elzoo/v1/messages\n#{timestamp}\n#{body}"

    signature =
      Keyword.get(
        options,
        :signature,
        "v1=" <>
          Base.encode16(
            :crypto.mac(:hmac, :sha256, listener.signing_key, frame),
            case: :lower
          )
      )

    headers = [
      {"content-type", "application/json"},
      {"x-elzoo-timestamp", timestamp},
      {"x-elzoo-signature", signature}
    ]

    extra_headers = Keyword.get(options, :headers, [])
    extra_names = Enum.map(extra_headers, &elem(&1, 0))
    headers = Enum.reject(headers, fn {name, _} -> name in extra_names end) ++ extra_headers

    {:ok, _} = Application.ensure_all_started(:inets)

    http_request(listener, method, path, headers, body)
  end

  def get(listener, conversation, options \\ []) do
    query = Keyword.get(options, :query, "")
    path = "/elzoo/v1/conversations/#{conversation}" <> if(query == "", do: "", else: "?#{query}")
    http_request(listener, :get, path, Keyword.get(options, :headers, []), "")
  end

  def request(listener, method, path, headers \\ [], body \\ "") do
    http_request(listener, method, path, headers, body)
  end

  def start_host!(fixture, overrides \\ []) do
    {:ok, host} =
      Elzoo.Wave4ChannelExample.start_link(Keyword.merge(fixture.host_options, overrides))

    Process.unlink(host)

    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(host), do: GenServer.stop(host, :normal, 5_000)
    end)

    host
  end

  def fence_and_reopen!(fixture, listeners \\ nil) do
    listeners =
      cond do
        is_nil(listeners) -> []
        is_list(listeners) -> listeners
        true -> [listeners]
      end

    listener_pids = Enum.map(listeners, &Map.fetch!(:ranch.info(&1.ref), :pid))
    Enum.each(listeners, fn listener -> :ok = stop_listener!(listener) end)
    true = Enum.all?(listeners, &listener_stopped?(&1.ref))
    true = Enum.all?(listener_pids, &(not Process.alive?(&1)))

    host_state = :sys.get_state(fixture.host)
    latest_reader = Map.get(host_state, :latest_native) || %{}

    native_pids =
      Enum.uniq([
        host_state.engine,
        host_state.async_work,
        host_state.writer,
        latest_reader[:engine]
      ])

    native_task_pids = Task.Supervisor.children(fixture.native.task_supervisor)

    unit_child_pids =
      DynamicSupervisor.which_children(fixture.unit_supervisor)
      |> Enum.map(fn {_id, pid, _type, _modules} -> pid end)
      |> Enum.filter(&is_pid/1)

    native_run_id = (host_state.current && host_state.current.run_id) || latest_reader[:run_id]

    :ok = GenServer.stop(fixture.host, :normal, 5_000)
    true = not Process.alive?(fixture.host)
    true = Enum.all?(native_pids, &(not (is_pid(&1) and Process.alive?(&1))))

    if native_run_id do
      unit_id = unit_id(native_run_id)
      :ok = await_native_cleanup!(fixture, unit_id, System.monotonic_time(:millisecond) + 5_000)
    end

    [] = Task.Supervisor.children(fixture.native.task_supervisor)

    if Process.alive?(fixture.owner) do
      :ok = GenServer.stop(fixture.owner, :normal, 5_000)
    end

    true = not Process.alive?(fixture.owner)
    :ok = ExUnit.Callbacks.stop_supervised!(fixture.directory_id)
    :ok = ExUnit.Callbacks.stop_supervised!(fixture.unit_supervisor_id)
    :ok = ExUnit.Callbacks.stop_supervised!(fixture.task_supervisor_id)
    true = not Process.alive?(fixture.directory)
    true = not Process.alive?(fixture.unit_supervisor)
    true = not Process.alive?(fixture.task_supervisor)
    true = Enum.all?(native_task_pids, &(not Process.alive?(&1)))
    true = Enum.all?(unit_child_pids, &(not Process.alive?(&1)))

    command_store = Elzoo.DurableLog.PostgresHarness.hook(fixture.command_store, :reopen, [])

    conversation_store =
      Elzoo.DurableLog.PostgresHarness.hook(fixture.conversation_store, :reopen, [])

    run_store = Elzoo.DurableLog.PostgresHarness.hook(fixture.run_store, :reopen, [])
    unit_store = Elzoo.DurableLog.PostgresHarness.hook(fixture.native.unit_store, :reopen, [])
    evidence_store = Elzoo.DurableLog.PostgresHarness.hook(fixture.evidence_store, :reopen, [])
    {:ok, lease} = Lease.new(store: run_store, clock: :store)
    {:held, held} = Lease.hold(lease, fixture.native.lease_stream, fixture.native.lease_owner)

    {:ok, owner} =
      RunApprovalRelease.start_link(
        store: run_store,
        lease: lease,
        held: held,
        effect_intent: %{}
      )

    Process.unlink(owner)
    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(owner), do: GenServer.stop(owner) end)

    unit_supervisor_id = make_ref()

    unit_supervisor =
      ExUnit.Callbacks.start_supervised!(
        {DynamicSupervisor, strategy: :one_for_one, max_children: 4},
        id: unit_supervisor_id
      )

    task_supervisor_id = make_ref()

    task_supervisor =
      ExUnit.Callbacks.start_supervised!({Task.Supervisor, []}, id: task_supervisor_id)

    directory_id = make_ref()

    directory =
      ExUnit.Callbacks.start_supervised!(
        {DynamicUnits,
         registry: Elzoo.RunEngine.UnitRegistry,
         supervisor: unit_supervisor,
         idle_ms: 60_000,
         unit_options: fn identity -> unit_options(fixture.unit_opts, unit_store, identity) end},
        id: directory_id
      )

    command_options = Map.get(fixture, :command_options, [])

    handles_result =
      if is_binary(Map.get(fixture.profile, :reply_source_id)) do
        Elzoo.Wave4ChannelExample.CommandBindings.build_reply(
          command_store,
          fixture.gates,
          command_options
        )
      else
        Elzoo.Wave4ChannelExample.CommandBindings.build(
          command_store,
          fixture.gates,
          command_options
        )
      end

    {:ok, handles} = handles_result

    native = %{
      fixture.native
      | run_owner: owner,
        held: held,
        lease: lease,
        directory: directory,
        supervisor: unit_supervisor,
        task_supervisor: task_supervisor,
        unit_store: unit_store,
        evidence_store: evidence_store
    }

    fixture = %{
      fixture
      | owner: owner,
        lease: lease,
        directory: directory,
        command_store: command_store,
        conversation_store: conversation_store,
        run_store: run_store,
        handles: handles,
        native: native,
        unit_supervisor: unit_supervisor,
        unit_supervisor_id: unit_supervisor_id,
        task_supervisor: task_supervisor,
        task_supervisor_id: task_supervisor_id,
        directory_id: directory_id,
        unit_store: unit_store,
        evidence_store: evidence_store
    }

    authority =
      if fixture.default_authority? and
           host_state.authority == Keyword.get(fixture.host_options, :authority) do
        default_authority(
          fixture.profile,
          handles,
          fixture.clock,
          is_binary(Map.get(fixture.profile, :reply_source_id))
        )
      else
        host_state.authority
      end

    host_options =
      Keyword.merge(fixture.host_options,
        command_store: command_store,
        conversation_store: conversation_store,
        handles: handles,
        native: native,
        authority: authority
      )

    fixture = %{fixture | host_options: host_options}
    host = start_host!(fixture)
    {:ok, %{fixture | host: host}}
  end

  def stop_listener!(listener), do: Plug.Cowboy.shutdown(listener.ref)

  defp listener_stopped?(ref) do
    not Map.has_key?(:ranch.info(), ref)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def command_stream(tenant) do
    {:ok, stream} = Elzoo.CheckedCommand.stream(tenant)
    stream
  end

  def command_head(fixture) do
    Elzoo.DurableLog.Store.read(fixture.command_store, :head, [
      command_stream(fixture.profile.tenant)
    ])
  end

  def pending_outbox(fixture) do
    Elzoo.Outbox.pending(fixture.command_store, command_stream(fixture.profile.tenant), 64)
  end

  def conversation_reference(profile),
    do: %{target_tenant: profile.tenant, conversation_id: profile.conversation_id}

  def conversation_entries(fixture) do
    case Conversation.page(
           fixture.conversation_store,
           scope(fixture.profile),
           conversation_reference(fixture.profile),
           1,
           1_000
         ) do
      {:ok, page} -> {:ok, page.entries}
      other -> other
    end
  end

  def conversation_head(fixture) do
    Elzoo.DurableLog.Store.read(fixture.conversation_store, :head, [
      Conversation.Record.stream(fixture.profile.tenant, fixture.profile.conversation_id)
    ])
  end

  # The pid of the host's conversation owner, for direct seeds of inputs that
  # no command will ever reference.
  def conversation_owner(fixture) do
    state = :sys.get_state(fixture.host)
    state.conversation.owner
  end

  # Deliver every pending delivery-only item of this conversation exactly as
  # the host's delivery pass does: the committed intent is appended through
  # the owner and the item is acknowledged with its original key and nonce.
  # Input items stay pending (they are acknowledged at the end of their
  # pipeline); use this only for seeds that no pipeline will claim.
  def deliver_pending!(fixture) do
    {:ok, items} = pending_outbox(fixture)

    Enum.each(items, fn item ->
      notice = Jason.decode!(item.payload)

      completed =
        Elzoo.CheckedCommand.result(
          fixture.handles.input,
          %{tenant: fixture.profile.tenant, actor: fixture.profile.actor},
          {fixture.profile.tenant, fixture.profile.actor, notice["operation_id"]}
        )

      with {:completed, %{response: response}} <- completed,
           {:ok, mode, dto} <- Elzoo.Wave4ChannelExample.Intents.delivery(response) do
        owner = conversation_owner(fixture)

        appended =
          case mode do
            :input -> Conversation.append_input(owner, dto)
            :association -> Conversation.associate_run(owner, dto)
            :answer -> Conversation.append_answer(owner, dto)
          end

        case appended do
          {:ok, %{sequence: _}} -> :ok
          {:ok, :already_present} -> :ok
          other -> raise "seed delivery refused: #{inspect(other)}"
        end

        case Elzoo.Outbox.ack(fixture.command_store, item.idempotency_key, item.nonce) do
          {:committed, _} -> :ok
          other -> raise "seed acknowledgement failed: #{inspect(other)}"
        end
      else
        other -> raise "undeliverable pending seed: #{inspect(other)}"
      end
    end)

    :ok
  end

  def event(overrides \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "event_id" => "event-1",
        "conversation_id" => @conversation,
        "input_id" => "input-1",
        "expected_revision" => 0,
        "text" => "hello wave4"
      },
      overrides
    )
  end

  def scope(profile),
    do: %{tenant: profile.tenant, actor: profile.actor, resources: [profile.conversation_id]}

  def policy(verdict \\ :allow) do
    rule =
      if verdict == :ask do
        %{
          id: "channel-review",
          effect_class: "conversation.write",
          verdict: :ask,
          requirement: %{name: "channel-review", version: 1, scope: :once}
        }
      else
        %{id: "channel-policy-rule", effect_class: "conversation.write", verdict: verdict}
      end

    artifact = %{
      id: "channel-policy",
      version: 1,
      effect_classes: ["conversation.write"],
      rules: [rule]
    }

    Map.put(
      artifact,
      :content_hash,
      :crypto.hash(:sha256, :erlang.term_to_binary(artifact, [:deterministic]))
    )
  end

  def run_id(profile, event_id, input_id) do
    operation = input_operation(profile, event_id)

    stable_id("run", [
      profile.tenant,
      profile.actor,
      operation,
      input_id,
      profile.native_target
    ])
  end

  def input_operation(profile, event_id), do: input_operation_for(profile.source_id, event_id)
  def reply_operation(profile, event_id), do: input_operation_for(profile.reply_source_id, event_id)
  def input_operation_for(source_id, event_id), do: stable_id("input", [source_id, event_id])

  def association_operation(profile, event_id, input_id) do
    operation = input_operation(profile, event_id)
    association_operation_for(profile, operation, input_id)
  end

  def association_operation_for(profile, operation, input_id),
    do: stable_id("association", [profile.tenant, profile.actor, operation, input_id])

  def answer_operation(profile, event_id, input_id) do
    operation = input_operation(profile, event_id)
    stable_id("answer", [profile.tenant, profile.actor, operation, input_id])
  end

  def answer_id(input_id), do: stable_id("answer-message", [input_id])
  def attempt_id(run_id), do: stable_id("attempt", [run_id])

  def native_operation(profile, run_id),
    do: stable_id("native-operation", [run_id, profile.native_target])

  def unit_id(run_id), do: stable_id("unit", [run_id])
  def native_input_id(run_id), do: stable_id("native-input", [run_id])

  def cleanup(fixture) do
    for pid <- [fixture.host, fixture.owner], is_pid(pid) and Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal, 5_000)
      catch
        :exit, _ -> :ok
      end
    end

    PostgresHarness.cleanup(fixture.controller)
    if Process.alive?(fixture.controller), do: GenServer.stop(fixture.controller)
    PostgresHarness.cleanup(fixture.conversation_controller)

    if Process.alive?(fixture.conversation_controller),
      do: GenServer.stop(fixture.conversation_controller)

    PostgresHarness.cleanup(fixture.native_controller)
    if Process.alive?(fixture.native_controller), do: GenServer.stop(fixture.native_controller)

    SQL.query!(TestRepo, "DROP SCHEMA IF EXISTS #{Postgres.identifier(fixture.prefix)} CASCADE", [],
      log: false
    )
  end

  defp trigger_binding(profile) do
    %{
      "version" => 1,
      "id" => "channel-binding",
      "revision" => 1,
      "tenant" => profile.tenant,
      "source" => profile.source_id,
      "schema_id" => "elzoo.message/v1",
      "schema_version" => 1,
      "enabled" => true,
      "target" => profile.native_target
    }
  end

  defp reply_release_authority(profile, handles, now, mode, request, facts) do
    handle = if mode == :reply_release, do: handles.reply_input, else: handles.input
    prepared_facts = %{tenant: profile.tenant, actor: profile.actor, data: facts}

    with {:ok, snapshot} <-
           Elzoo.CheckedCommand.resource(
             handle,
             scope(profile),
             profile.conversation_id
           ),
         {:ok, writes, _} <-
           Elzoo.Wave4ChannelExample.Intents.prepare(
             snapshot,
             request,
             prepared_facts
           ) do
      %{approver: %{identity: "reviewer", authority: writes}, now: now.(), revoked: []}
    else
      _ -> %{}
    end
  end

  defp default_authority(profile, handles, now, reply_profile?) do
    fn mode, _event, request, facts ->
      cond do
        reply_profile? and mode in [:release, :reply_release] ->
          reply_release_authority(profile, handles, now, mode, request, facts)

        mode == :release ->
          %{approver: %{identity: "reviewer", authority: []}, now: now.(), revoked: false}

        true ->
          %{}
      end
    end
  end

  defp unit_options(unit_opts, unit_store, identity) do
    offer = fn item ->
      case Registry.lookup(Elzoo.RunEngine.TestRegistry, identity) do
        [{pid, _}] -> send(pid, item)
        [] -> :ok
      end

      :ok
    end

    Keyword.merge(unit_opts, store: unit_store, offer: offer)
  end

  defp await_native_cleanup!(fixture, identity, deadline) do
    engine = registration_state(fixture.native.registry, identity)
    unit = registration_state(Elzoo.RunEngine.UnitRegistry, identity)
    directory = Elzoo.DynamicUnits.find(fixture.directory, identity)
    children = DynamicSupervisor.which_children(fixture.unit_supervisor)

    live_directory_owner =
      case directory do
        {:ok, pid} when is_pid(pid) -> Process.alive?(pid)
        _ -> false
      end

    cond do
      engine == :live or unit == :live ->
        {:error, :live_native_registration}

      Enum.any?(children, fn {_, pid, _, _} -> is_pid(pid) and Process.alive?(pid) end) ->
        {:error, :live_native_child}

      live_directory_owner ->
        {:error, :live_directory_owner}

      match?({:error, :unavailable}, directory) ->
        {:error, :directory_unavailable}

      engine == :unavailable or unit == :unavailable ->
        {:error, :registry_unavailable}

      engine == :missing and unit == :missing and directory == :not_found and children == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :native_cleanup_timeout}

      true ->
        Process.sleep(1)
        await_native_cleanup!(fixture, identity, deadline)
    end
  end

  defp registration_state(registry, identity) do
    case Registry.lookup(registry, identity) do
      [] -> :missing
      [{pid, _}] when is_pid(pid) -> if(Process.alive?(pid), do: :live, else: :stale)
      _ -> :unavailable
    end
  end

  defp ensure_registry!(name) do
    if is_nil(Process.whereis(name)) do
      ExUnit.Callbacks.start_supervised!({Registry, keys: :unique, name: name}, id: name)
    end
  end

  defp stable_id(domain, terms) do
    digest =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({:wave4_channel, 1, domain, terms}, [:deterministic])
      )

    domain <> ":" <> Base.url_encode64(digest, padding: false)
  end

  defp http_request(listener, method, path, headers, body) do
    url = String.to_charlist(listener.url <> path)

    headers =
      Enum.map(headers, fn {name, value} ->
        {String.to_charlist(name), String.to_charlist(value)}
      end)

    request =
      case method do
        :get -> {url, headers}
        :head -> {url, headers}
        _ -> {url, headers, ~c"application/json", body}
      end

    :httpc.request(method, request, [connect_timeout: 2_000, timeout: 10_000], body_format: :binary)
  end
end
