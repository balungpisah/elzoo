# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.EffectIntent.Model do
  @moduledoc false
  alias Elzoo.EffectIntent.{Binding, Policy}
  alias Elzoo.DurableLog.Codec
  @max 9_223_372_036_854_775_807
  @priority [:settlement, :contradiction, :refused]
  @routine [:Pending, :Lost, :TimedOut, :Failed, :Resume]
  @routine_budget 1024
  @max_optional_evidence 256
  def routine_budget, do: @routine_budget

  @codec_magic "EZC1"
  @max_codec_depth 64
  @model_keys ~w(version key identity binding arguments schema deadline policy attempts evidence events anchor pending unavailable)a
  def limits, do: %{max_record_bytes: 131_072, max_batch_size: 1, max_checkpoint_bytes: 1_048_576}
  def binary(term), do: IO.iodata_to_binary([@codec_magic, encode_value(term)])
  def hash(bytes), do: :crypto.hash(:sha256, bytes)

  def key(identity),
    do:
      hash(IO.iodata_to_binary([<<1>> | Enum.map(identity, &Codec.field/1)]))
      |> Base.encode16(case: :lower)

  def stream(key), do: "intent/" <> key
  def attempt_id(model, n), do: model.key <> "/attempt/" <> Integer.to_string(n)

  def valid_identity?([_, _, _, _, _] = identity),
    do: Enum.all?(identity, &Binding.text?/1)

  def valid_identity?(_), do: false

  def fold(binding) do
    %{
      initial: nil,
      kinds: %{"intent" => :state_bearing},
      versions: [1],
      reduce: fn model, "intent", 1, bytes ->
        with {:ok, delta} <- decode_term(bytes, 131_072),
             {:ok, next, _} <- apply_delta(model, delta, binding, :replay) do
          next
        else
          _ -> raise ArgumentError, "invalid intent event"
        end
      end,
      limits: limits()
    }
  end

  def encode(model) do
    if valid?(model), do: binary(model), else: raise(ArgumentError, "invalid intent snapshot")
  end

  def decode(bytes, binding) do
    with {:ok, m} <- decode_term(bytes, 1_048_576),
         true <- valid?(m),
         true <- m.binding == binding.digest do
      {:ok, m}
    else
      _ -> {:error, :invalid_snapshot}
    end
  end

  def decode_term(bytes, max) when is_binary(bytes) do
    # Canonical OTP-invariant length-prefixed framing (EZC1); rejects ETF, compressed blobs,
    # unknown atoms, non-canonical integers/maps, oversized containers, and trailing bytes.
    with true <- byte_size(bytes) <= max,
         <<@codec_magic, rest::binary>> <- bytes,
         {:ok, term, <<>>} <- decode_value(rest, 0) do
      {:ok, term}
    else
      _ -> {:error, :encoding}
    end
  rescue
    _ -> {:error, :encoding}
  end

  def decode_term(_, _), do: {:error, :encoding}

  defp encode_value(nil), do: <<0>>
  defp encode_value(false), do: <<1>>
  defp encode_value(true), do: <<2>>
  defp encode_value(n) when is_integer(n) and n >= 0 and n <= 255, do: <<10, n>>

  defp encode_value(n) when is_integer(n) and n > 255 do
    mag = :binary.encode_unsigned(n, :big)
    [<<3, 0>>, encode_varint(byte_size(mag)), mag]
  end

  defp encode_value(n) when is_integer(n) and n < 0 do
    mag = :binary.encode_unsigned(-n, :big)
    [<<3, 1>>, encode_varint(byte_size(mag)), mag]
  end

  defp encode_value(f) when is_float(f), do: <<4, f::float-big-64>>

  defp encode_value(b) when is_binary(b) and byte_size(b) < 128,
    do: <<5, byte_size(b), b::binary>>

  defp encode_value(b) when is_binary(b), do: [<<5>>, encode_varint(byte_size(b)), b]

  defp encode_value(a) when is_atom(a) do
    s = Atom.to_string(a)

    if byte_size(s) < 128,
      do: <<6, byte_size(s), s::binary>>,
      else: [<<6>>, encode_varint(byte_size(s)), s]
  end

  defp encode_value(t) when is_tuple(t) do
    size = tuple_size(t)
    [<<7>>, encode_varint(size) | encode_list(Tuple.to_list(t))]
  end

  defp encode_value([]), do: <<8, 0>>

  defp encode_value(l) when is_list(l) do
    {len, encoded} = encode_list_counted(l, 0, [])
    [<<8>>, encode_varint(len) | encoded]
  end

  defp encode_value(m) when is_map(m) do
    case map_size(m) do
      0 ->
        <<9, 0>>

      size ->
        sorted = :lists.keysort(1, encode_map_pairs(:maps.to_list(m), []))
        [<<9>>, encode_varint(size) | flatten_pairs(sorted)]
    end
  end

  defp encode_list([]), do: []
  defp encode_list([h | t]), do: [encode_value(h) | encode_list(t)]

  defp encode_list_counted([], count, acc), do: {count, :lists.reverse(acc)}

  defp encode_list_counted([h | t], count, acc),
    do: encode_list_counted(t, count + 1, [encode_value(h) | acc])

  defp encode_map_pairs([], acc), do: acc

  defp encode_map_pairs([{k, v} | rest], acc) do
    k_bin =
      case encode_value(k) do
        bin when is_binary(bin) -> bin
        io -> IO.iodata_to_binary(io)
      end

    encode_map_pairs(rest, [{k_bin, encode_value(v)} | acc])
  end

  defp flatten_pairs([]), do: []
  defp flatten_pairs([{k, v} | rest]), do: [k, v | flatten_pairs(rest)]

  defp encode_varint(n) when n < 128, do: <<n>>
  defp encode_varint(n), do: IO.iodata_to_binary(encode_varint_io(n))

  defp encode_varint_io(n) when n < 128, do: [n]

  defp encode_varint_io(n),
    do: [Bitwise.bor(Bitwise.band(n, 0x7F), 0x80) | encode_varint_io(Bitwise.bsr(n, 7))]

  defp decode_varint(<<b, rest::binary>>) when b < 128, do: {:ok, b, rest}
  defp decode_varint(bin), do: decode_varint(bin, 0, 0)

  defp decode_varint(<<0, _::binary>>, _acc, shift) when shift > 0, do: :error

  defp decode_varint(<<b, rest::binary>>, acc, shift) when b < 128 and shift <= 28 do
    val = Bitwise.bor(acc, Bitwise.bsl(b, shift))
    if val <= 0xFFFFFFFF, do: {:ok, val, rest}, else: :error
  end

  defp decode_varint(<<b, rest::binary>>, acc, shift) when b >= 128 and shift < 28 do
    decode_varint(rest, Bitwise.bor(acc, Bitwise.bsl(Bitwise.band(b, 0x7F), shift)), shift + 7)
  end

  defp decode_varint(_, _, _), do: :error

  defp decode_value(_bin, depth) when depth > @max_codec_depth, do: :error
  defp decode_value(<<0, rest::binary>>, _depth), do: {:ok, nil, rest}
  defp decode_value(<<1, rest::binary>>, _depth), do: {:ok, false, rest}
  defp decode_value(<<2, rest::binary>>, _depth), do: {:ok, true, rest}
  defp decode_value(<<10, n, rest::binary>>, _depth), do: {:ok, n, rest}

  defp decode_value(<<3, sign, rest0::binary>>, _depth) when sign in [0, 1] do
    with {:ok, len, rest1} <- decode_varint(rest0),
         true <- len in 1..1024,
         <<mag::binary-size(^len), rest::binary>> <- rest1,
         <<first, _::binary>> when first != 0 <- mag,
         n = :binary.decode_unsigned(mag, :big),
         true <- sign == 1 or n > 255 do
      {:ok, if(sign == 0, do: n, else: -n), rest}
    else
      _ -> :error
    end
  end

  defp decode_value(<<4, f::float-big-64, rest::binary>>, _depth), do: {:ok, f, rest}

  defp decode_value(<<5, rest0::binary>>, _depth) do
    with {:ok, len, rest1} <- decode_varint(rest0),
         <<bin::binary-size(^len), rest::binary>> <- rest1 do
      {:ok, bin, rest}
    else
      _ -> :error
    end
  end

  defp decode_value(<<6, rest0::binary>>, _depth) do
    with {:ok, len, rest1} <- decode_varint(rest0),
         true <- len <= 65_535,
         <<raw::binary-size(^len), rest::binary>> <- rest1 do
      atom = String.to_existing_atom(raw)
      if atom in [nil, false, true], do: :error, else: {:ok, atom, rest}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp decode_value(<<7, rest0::binary>>, depth) do
    with {:ok, count, rest} <- decode_varint(rest0),
         true <- count <= byte_size(rest),
         {:ok, elems, rest2} <- decode_seq(count, rest, depth + 1, []) do
      {:ok, List.to_tuple(elems), rest2}
    else
      _ -> :error
    end
  end

  defp decode_value(<<8, rest0::binary>>, depth) do
    with {:ok, count, rest} <- decode_varint(rest0),
         true <- count <= byte_size(rest) do
      decode_seq(count, rest, depth + 1, [])
    else
      _ -> :error
    end
  end

  defp decode_value(<<9, rest0::binary>>, depth) do
    with {:ok, count, rest} <- decode_varint(rest0),
         true <- count * 2 <= byte_size(rest) do
      decode_map(count, rest, depth + 1, nil, [])
    else
      _ -> :error
    end
  end

  defp decode_value(_, _), do: :error

  defp decode_seq(0, rest, _depth, acc), do: {:ok, :lists.reverse(acc), rest}

  defp decode_seq(n, bin, depth, acc) do
    case decode_value(bin, depth) do
      {:ok, v, rest} -> decode_seq(n - 1, rest, depth, [v | acc])
      :error -> :error
    end
  end

  defp decode_map(0, rest, _depth, _prev, acc), do: {:ok, Map.new(acc), rest}

  defp decode_map(n, bin, depth, prev_k, acc) do
    with {:ok, k, after_k} <- decode_value(bin, depth),
         k_bin = binary_part(bin, 0, byte_size(bin) - byte_size(after_k)),
         true <- prev_k == nil or k_bin > prev_k,
         {:ok, v, rest} <- decode_value(after_k, depth) do
      decode_map(n - 1, rest, depth, k_bin, [{k, v} | acc])
    else
      _ -> :error
    end
  end

  def admission(identity, args, schema, deadline, now),
    do: {:admit, 1, identity, args, schema, deadline, now}

  def transition(event, attempt, now, options \\ %{}), do: {:step, 1, event, attempt, now, options}

  def apply_delta(model, delta, binding, mode \\ :admit)

  def apply_delta(nil, {:admit, 1, identity, args, schema, deadline, now}, binding, _mode) do
    with true <- valid_identity?(identity),
         [_, account, adapter, operation, _] <- identity,
         true <-
           account == binding.provider_account and adapter == binding.id and
             operation == binding.operation,
         true <- is_binary(args) and byte_size(args) <= 65_536 and Binding.text?(schema),
         {:ok, config} <- Policy.config(binding, deadline, nil, now),
         {:Decision, policy, :Stop} <- Policy.decide(Policy.initial(), :Admit, 0, config) do
      m = %{
        version: 1,
        key: key(identity),
        identity: identity,
        binding: binding.digest,
        arguments: args,
        schema: schema,
        deadline: deadline,
        policy: policy,
        attempts: [],
        evidence: %{},
        events: 1,
        anchor: nil,
        pending: 0,
        unavailable: 0
      }

      finish(m, :Stop)
    else
      _ -> {:error, :admission}
    end
  end

  def apply_delta(m, {:step, 1, event, attempt, now, opts}, binding, mode)
      when is_map(m) and is_map(opts) and mode in [:admit, :replay] do
    with true <- m.binding == binding.digest and Policy.event?(event),
         true <- is_integer(attempt) and attempt in 0..length(m.attempts),
         true <- Enum.all?(Map.keys(opts), &(&1 in [:arguments, :schema, :evidence])),
         {:ok, config} <- Policy.config(binding, m.deadline, m.anchor, now),
         :ok <- validate_revision(m, event, opts, config),
         :ok <- routine_capacity(m, event),
         normalized <- Policy.classify(m.policy, event, attempt),
         {:Decision, policy, action} <- Policy.decide(m.policy, event, attempt, config),
         {:ok, next} <-
           decorate(%{m | policy: policy, events: m.events + 1}, m, event, opts, action, now),
         {:ok, next} <- retain(next, opts, normalized, attempt, mode) do
      finish(next, action)
    else
      false -> {:error, :event}
      {:error, _} = e -> e
      _ -> {:error, :event}
    end
  rescue
    _ -> {:error, :event}
  end

  def apply_delta(_, _, _, _), do: {:error, :event}

  defp routine_capacity(m, event) do
    if event in @routine and m.pending + m.unavailable >= @routine_budget,
      do: {:error, :routine_budget},
      else: :ok
  end

  defp validate_revision(m, :Revise, opts, config) do
    if Policy.permitted?(m.policy, :Revise, config) and
         is_binary(opts[:arguments]) and byte_size(opts.arguments) <= 65_536 and
         Binding.text?(opts[:schema]), do: :ok, else: {:error, :revision_refused}
  end

  defp validate_revision(_, _, opts, _) do
    if Map.has_key?(opts, :arguments) or Map.has_key?(opts, :schema),
      do: {:error, :unexpected_revision},
      else: :ok
  end

  defp decorate(next, old, :Revise, opts, _, _) do
    if Policy.revisions(next.policy) == Policy.revisions(old.policy) + 1,
      do: {:ok, %{next | arguments: opts.arguments, schema: opts.schema}},
      else: {:error, :revision_refused}
  end

  defp decorate(next, old, :Arm, _, :Dispatch, now) do
    n = Policy.count(next.policy)
    entry = {n, old.schema, hash(old.arguments), old.binding, now}
    {:ok, %{next | attempts: old.attempts ++ [entry], anchor: old.anchor || now}}
  end

  defp decorate(next, _, event, _, _, _)
       when event in [:Pending, :Lost, :TimedOut, :Failed, :Resume] do
    key = if event == :Pending, do: :pending, else: :unavailable
    {:ok, Map.update!(next, key, &min(&1 + 1, @max))}
  end

  defp decorate(next, _, _, _, _, _), do: {:ok, next}

  defp retain(next, opts, event, attempt, mode) do
    case Map.fetch(opts, :evidence) do
      :error ->
        {:ok, next}

      {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= 512 ->
        category =
          case event do
            e
            when e in [:Completed, :NoSend, :PermanentNoSend, :NoEffect, :ProviderUnknown, :Expired] ->
              :settlement

            :Contradiction ->
              :contradiction

            :Refused ->
              :refused

            _ ->
              :optional
          end

        reserved = attempt > 0 and category in @priority
        slot = if reserved, do: {attempt, category}, else: {:optional, next.events}
        # A second result never replaces the first priority record.
        slot = if Map.has_key?(next.evidence, slot), do: {:optional, next.events}, else: slot

        if mode == :admit and match?({:optional, _}, slot) and
             optional_used(next) >= @max_optional_evidence do
          {:error, :capacity}
        else
          {:ok, %{next | evidence: Map.put(next.evidence, slot, bytes)}}
        end

      _ ->
        {:error, :evidence_limit}
    end
  end

  def planned?(m),
    do:
      match?({:Intended, _, _}, Policy.phase(m.policy)) and
        Policy.count(m.policy) + Policy.revisions(m.policy) < 256

  def max_optional_evidence, do: @max_optional_evidence

  def optional_used(m),
    do: Enum.count(m.evidence, fn {slot, _} -> match?({:optional, _}, slot) end)

  def priority_used(m),
    do:
      Enum.count(m.evidence, fn {slot, _} ->
        match?({n, k} when is_integer(n) and n > 0 and k in @priority, slot)
      end)

  def held(m), do: 3 * length(m.attempts) - priority_used(m) + if(planned?(m), do: 3, else: 0)

  # Historical replay and checkpoint recovery accept stored intents up to the
  # 1,024-entry evidence bound (including pre-cap histories with >256 optional
  # entries); live admission enforces @max_optional_evidence in retain/5.
  def capacity?(m) do
    map_size(m.evidence) + held(m) <= 1024 and
      m.events + held(m) + if(planned?(m), do: 1, else: 0) <= 4096 and
      Policy.count(m.policy) + Policy.revisions(m.policy) <= 256
  end

  defp finish(m, action) do
    cond do
      not capacity?(m) -> {:error, :capacity}
      not valid?(m) -> {:error, :model}
      true -> {:ok, m, action}
    end
  end

  def evidence(event, attempt, now, raw) do
    # Only bounded summary/digest is retained; raw provider values are never
    # copied to checkpoints or status. Positive evidence is authenticated first;
    # refused input is only an untrusted digest and never settlement authority.
    # Use a total canonical fingerprinter so opaque adapter details (references,
    # PIDs, ports, functions, improper lists, bitstrings) never crash the owner.
    binary({1, event, attempt, now, hash(fingerprint(raw))})
  end

  defp fingerprint(term), do: IO.iodata_to_binary(["EZF1", fingerprint_value(term)])

  defp fingerprint_value(nil), do: <<0>>
  defp fingerprint_value(false), do: <<1>>
  defp fingerprint_value(true), do: <<2>>
  defp fingerprint_value(n) when is_integer(n) and n >= 0 and n <= 255, do: <<10, n>>

  defp fingerprint_value(n) when is_integer(n) and n > 255 do
    mag = :binary.encode_unsigned(n, :big)
    [<<3, 0>>, encode_varint(byte_size(mag)), mag]
  end

  defp fingerprint_value(n) when is_integer(n) and n < 0 do
    mag = :binary.encode_unsigned(-n, :big)
    [<<3, 1>>, encode_varint(byte_size(mag)), mag]
  end

  defp fingerprint_value(f) when is_float(f), do: <<4, f::float-big-64>>

  defp fingerprint_value(b) when is_binary(b) and byte_size(b) < 128,
    do: <<5, byte_size(b), b::binary>>

  defp fingerprint_value(b) when is_binary(b), do: [<<5>>, encode_varint(byte_size(b)), b]

  defp fingerprint_value(a) when is_atom(a) do
    s = Atom.to_string(a)

    if byte_size(s) < 128,
      do: <<6, byte_size(s), s::binary>>,
      else: [<<6>>, encode_varint(byte_size(s)), s]
  end

  defp fingerprint_value(t) when is_tuple(t) do
    [<<7>>, encode_varint(tuple_size(t)) | Enum.map(Tuple.to_list(t), &fingerprint_value/1)]
  end

  defp fingerprint_value([]), do: <<8, 0>>
  defp fingerprint_value(l) when is_list(l), do: fingerprint_list(l, 0, [])

  defp fingerprint_value(m) when is_map(m) do
    case map_size(m) do
      0 ->
        <<9, 0>>

      size ->
        sorted =
          :lists.keysort(
            1,
            Enum.map(:maps.to_list(m), fn {k, v} ->
              {IO.iodata_to_binary(fingerprint_value(k)), fingerprint_value(v)}
            end)
          )

        [<<9>>, encode_varint(size) | flatten_pairs(sorted)]
    end
  end

  defp fingerprint_value(b) when is_bitstring(b) do
    bits = bit_size(b)
    pad = rem(8 - rem(bits, 8), 8)
    [<<12>>, encode_varint(bits), <<b::bitstring, 0::size(pad)>>]
  end

  defp fingerprint_value(r) when is_reference(r) do
    bin = IO.iodata_to_binary(:erlang.ref_to_list(r))
    [<<13>>, encode_varint(byte_size(bin)), bin]
  end

  defp fingerprint_value(p) when is_pid(p) do
    bin = IO.iodata_to_binary(:erlang.pid_to_list(p))
    [<<14>>, encode_varint(byte_size(bin)), bin]
  end

  defp fingerprint_value(p) when is_port(p) do
    bin = IO.iodata_to_binary(:erlang.port_to_list(p))
    [<<15>>, encode_varint(byte_size(bin)), bin]
  end

  defp fingerprint_value(f) when is_function(f) do
    info =
      for key <- [:type, :module, :name, :arity, :uniq], do: :erlang.fun_info(f, key)

    [<<16>>, fingerprint_value(info)]
  end

  defp fingerprint_list([], count, acc), do: [<<8>>, encode_varint(count) | :lists.reverse(acc)]

  defp fingerprint_list([h | t], count, acc),
    do: fingerprint_list(t, count + 1, [fingerprint_value(h) | acc])

  defp fingerprint_list(tail, count, acc),
    do: [<<11>>, encode_varint(count), :lists.reverse(acc), fingerprint_value(tail)]

  # Size-only envelope for all outstanding priority commitments and one planned
  # attempt: full 512-byte evidence, maximum scalar encodings, complete witnesses.
  # This is not a fabricated accepted model and is never written to the Store.
  def reserved_checkpoint_size(m) do
    n = length(m.attempts)
    planned = if planned?(m), do: 1, else: 0
    total = n + planned

    evidence =
      if total == 0,
        do: m.evidence,
        else:
          Enum.reduce(1..total, m.evidence, fn i, acc ->
            Enum.reduce(@priority, acc, fn kind, acc ->
              Map.put_new(acc, {i, kind}, :binary.copy(<<0>>, 512))
            end)
          end)

    attempts =
      if planned == 0,
        do: m.attempts,
        else: m.attempts ++ [{total, String.duplicate("s", 256), <<0::256>>, m.binding, @max}]

    policy =
      {:State, {:Intended, {:After, :ProviderReplaySafe}, 256}, false, false, false, false, 256,
       List.duplicate(:EffectCompleted, total)}

    worst = %{
      m
      | policy: policy,
        attempts: attempts,
        evidence: evidence,
        events: 4096,
        schema: String.duplicate("s", 256),
        anchor: @max,
        pending: @max,
        unavailable: @max
    }

    events = m.events + held(m) + planned
    seen = if events == 0, do: %{}, else: %{events => <<0::256>>}

    c = %Elzoo.Checkpoint{
      stream: stream(m.key),
      sequence: events,
      fold_version: 1,
      model: binary(worst),
      cursor: {events, false, []},
      seen: seen,
      nonce: <<0::128>>
    }

    byte_size(Codec.checkpoint_bytes(c)) + 32
  end

  def valid?(m) when is_map(m) and not is_struct(m) do
    MapSet.new(Map.keys(m)) == MapSet.new(@model_keys) and
      m.version === 1 and valid_identity?(m.identity) and m.key == key(m.identity) and
      is_binary(m.binding) and byte_size(m.binding) == 32 and
      is_binary(m.arguments) and byte_size(m.arguments) <= 65_536 and Binding.text?(m.schema) and
      Binding.uint?(m.deadline) and Policy.valid?(m.policy) and
      is_list(m.attempts) and not List.improper?(m.attempts) and
      length(m.attempts) == Policy.count(m.policy) and
      Enum.all?(Enum.with_index(m.attempts, 1), fn
        {{n, s, a, b, t}, i} ->
          n === i and Binding.text?(s) and is_binary(a) and byte_size(a) == 32 and
            b == m.binding and Binding.uint?(t)

        _ ->
          false
      end) and is_map(m.evidence) and not is_struct(m.evidence) and map_size(m.evidence) <= 1024 and
      Enum.all?(m.evidence, fn {slot, b} ->
        valid_slot?(slot, m) and is_binary(b) and byte_size(b) <= 512
      end) and
      is_integer(m.events) and m.events in 1..4096 and
      (m.anchor == nil or Binding.uint?(m.anchor)) and
      if(m.attempts == [], do: m.anchor == nil, else: elem(hd(m.attempts), 4) === m.anchor) and
      Binding.uint?(m.pending) and Binding.uint?(m.unavailable) and capacity?(m)
  rescue
    _ -> false
  end

  def valid?(_), do: false
  defp valid_slot?({:optional, n}, m), do: is_integer(n) and n in 1..m.events

  defp valid_slot?({n, k}, m),
    do: is_integer(n) and n > 0 and n <= length(m.attempts) and k in @priority

  defp valid_slot?(_, _), do: false
end
