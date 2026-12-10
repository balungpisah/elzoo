# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CheckedCommand.Codec do
  @moduledoc false
  @record_tag :checked_command_record
  @request_tag :checked_command_request
  @mutation_tag :checked_command_mutation
  @marker_tag :checked_command_maintenance
  @checkpoint_tag :checked_command_checkpoint
  @codec_magic "EZC1"
  @max_codec_depth 64
  @stream_prefix "cc1:"
  @max_request_bytes 65_536
  @max_record_bytes 1_048_576

  @doc "The checkpoint fold version of this Piece (Store key and model tag)."
  def checkpoint_version, do: 2

  def stream(tenant) when is_binary(tenant) do
    encoded = <<"cc", 1, byte_size(tenant)::unsigned-big-16, tenant::binary>>
    @stream_prefix <> Base.url_encode64(encoded, padding: false)
  end

  def stream(tenant, resource) when is_binary(tenant) and is_binary(resource) do
    digest =
      :crypto.hash(
        :sha256,
        <<"cc2", byte_size(tenant)::unsigned-big-32, tenant::binary,
          byte_size(resource)::unsigned-big-32, resource::binary>>
      )

    "cc2:" <> Base.encode16(digest, case: :lower)
  end

  def decode_stream(<<@stream_prefix, encoded::binary>> = stream_name)
      when byte_size(stream_name) <= 200 do
    with {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         true <- Base.url_encode64(bytes, padding: false) == encoded,
         <<"cc", 1, len::unsigned-big-16, tenant::binary-size(len)>> <- bytes,
         true <- stream(tenant) == stream_name do
      {:ok, tenant}
    else
      _ -> :error
    end
  end

  def decode_stream(_), do: :error

  @doc "Version 1 canonical request bytes (no issuance)."
  def canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        revision,
        payload,
        facts
      ),
      do:
        canonical_request(
          tenant,
          actor,
          operation_id,
          descriptor,
          resource,
          revision,
          payload,
          facts,
          nil
        )

  @doc "Canonical request bytes: version 1 without issuance, version 2 with it."
  def canonical_request(
        tenant,
        actor,
        operation_id,
        descriptor,
        resource,
        revision,
        payload,
        facts,
        issued_at_ms
      ) do
    term =
      if issued_at_ms == nil,
        do:
          {@request_tag, 1, tenant, actor, operation_id, descriptor, resource, revision, payload,
           facts},
        else:
          {@request_tag, 2, tenant, actor, operation_id, descriptor, resource, revision, payload,
           facts, issued_at_ms}

    bytes = encode_term(term)
    if byte_size(bytes) <= @max_request_bytes, do: {:ok, bytes}, else: {:error, :too_large}
  rescue
    _ -> {:error, :invalid}
  end

  def mutation_binding(canonical, writes, response) do
    :crypto.hash(
      :sha256,
      encode_term({@mutation_tag, 1, canonical, writes, response})
    )
  rescue
    _ -> nil
  end

  @doc "Encode a schema version 2 command record (every new command row)."
  def encode_record(record) when is_map(record) do
    tuple =
      {@record_tag, 2, record.identity, record.descriptor, record.canonical,
       record.canonical_digest, record.resource, record.expected_revision, record.payload,
       record.portable_payload, record.facts, record.prepared, record.mutation_binding,
       record.decision, record.outcome, record.delta, record.approval_events, record.issued_at_ms,
       record.watermark, record.window, record.outbox}

    bytes = encode_term(tuple)
    if byte_size(bytes) <= @max_record_bytes, do: {:ok, bytes}, else: {:error, :too_large}
  rescue
    _ -> {:error, :invalid}
  end

  @doc """
  Decode a command record of schema version 1 or 2. Version 1 records read
  with `issued_at_ms`, `watermark`, `window` and `outbox` set to nil.
  """
  def decode_record(bytes) do
    case decode_term(bytes, @max_record_bytes) do
      {:ok,
       {@record_tag, 1, identity, descriptor, canonical, canonical_digest, resource,
        expected_revision, payload, portable_payload, facts, prepared, binding, decision, outcome,
        delta, approval_events}} ->
        {:ok,
         record(
           1,
           [
             identity,
             descriptor,
             canonical,
             canonical_digest,
             resource,
             expected_revision,
             payload,
             portable_payload,
             facts,
             prepared,
             binding,
             decision,
             outcome,
             delta,
             approval_events
           ],
           [nil, nil, nil, nil]
         )}

      {:ok,
       {@record_tag, 2, identity, descriptor, canonical, canonical_digest, resource,
        expected_revision, payload, portable_payload, facts, prepared, binding, decision, outcome,
        delta, approval_events, issued_at_ms, watermark, window, outbox}} ->
        {:ok,
         record(
           2,
           [
             identity,
             descriptor,
             canonical,
             canonical_digest,
             resource,
             expected_revision,
             payload,
             portable_payload,
             facts,
             prepared,
             binding,
             decision,
             outcome,
             delta,
             approval_events
           ],
           [issued_at_ms, watermark, window, outbox]
         )}

      _ ->
        {:error, :invalid}
    end
  end

  defp record(version, common, [issued_at_ms, watermark, window, outbox]) do
    [
      identity,
      descriptor,
      canonical,
      canonical_digest,
      resource,
      expected_revision,
      payload,
      portable_payload,
      facts,
      prepared,
      binding,
      decision,
      outcome,
      delta,
      approval_events
    ] = common

    %{
      version: version,
      identity: identity,
      descriptor: descriptor,
      canonical: canonical,
      canonical_digest: canonical_digest,
      resource: resource,
      expected_revision: expected_revision,
      payload: payload,
      portable_payload: portable_payload,
      facts: facts,
      prepared: prepared,
      mutation_binding: binding,
      decision: decision,
      outcome: outcome,
      delta: delta,
      approval_events: approval_events,
      issued_at_ms: issued_at_ms,
      watermark: watermark,
      window: window,
      outbox: outbox
    }
  end

  @doc "Maintenance marker (row kind `checked_command_maintenance`, version 1)."
  def encode_marker(watermark), do: encode_term({@marker_tag, 1, watermark})

  def decode_marker(bytes) do
    case decode_term(bytes, 256) do
      {:ok, {@marker_tag, 1, watermark}} -> {:ok, watermark}
      _ -> {:error, :invalid}
    end
  end

  @doc "Deterministic checkpoint model bytes."
  def encode_model(tenant, removal, watermark, window, resources, receipts, approval) do
    encode_term(
      {@checkpoint_tag, checkpoint_version(), tenant, removal, watermark, window, resources,
       receipts, approval}
    )
  end

  def decode_model(bytes) do
    version = checkpoint_version()

    case decode_term(bytes, :infinity) do
      {:ok,
       {@checkpoint_tag, ^version, tenant, removal, watermark, window, resources, receipts,
        approval}} ->
        {:ok,
         %{
           tenant: tenant,
           removal: removal,
           watermark: watermark,
           window: window,
           resources: resources,
           receipts: receipts,
           approval: approval
         }}

      _ ->
        {:error, :invalid}
    end
  end

  # Safe decode of one canonical OTP-invariant EZC1 term: preload persisted atom
  # vocabularies (Approval/Authorization/Cure modules) and intern this Piece's
  # own persisted atoms directly in Codec bytecode, forbid arbitrary new atoms,
  # and enforce strict canonical binary framing.
  @vocabulary_modules [
    Elzoo.Approval,
    Elzoo.Approval.State,
    :"Cure.Elzoo.Approval",
    Elzoo.Authorization,
    :"Cure.Elzoo.Authorization",
    Elzoo.PayloadSchema,
    Elzoo.PatternStep,
    Elzoo.CheckedCommand.Values
  ]

  @persisted_atoms [
    :absent,
    :action,
    :allow,
    :allowed,
    :approval_pending,
    :approve,
    :ask,
    :authority_exceeded,
    :authorization,
    :bound_exceeded,
    :canonical,
    :canonical_digest,
    :completed,
    :conflict,
    :control_field,
    :decision,
    :delta,
    :denied,
    :deny,
    :descriptor,
    :digest,
    :domain,
    :domain_failure,
    :escrowed,
    :evidence,
    :evidence_id,
    :expected_revision,
    :expiry,
    :facts,
    :facts_digest,
    :fields,
    :gate,
    :identity,
    :invalid,
    :invalid_input,
    :issued_at,
    :issued_at_ms,
    :item,
    :key,
    :kind,
    :leave,
    :malformed,
    :mutation_binding,
    :no_matching_rule,
    :nonce,
    :none,
    :ok,
    :once,
    :open,
    :origin,
    :outcome,
    :payload,
    :permitted,
    :policy,
    :portable_payload,
    :prepared,
    :read,
    :reason,
    :receipts,
    :refused,
    :released,
    :released_at,
    :removal,
    :remove,
    :request,
    :requested,
    :requirement,
    :resource,
    :resources,
    :response,
    :reviewer,
    :revision,
    :root,
    :rule,
    :rule_id,
    :rules,
    :run,
    :scope,
    :stale_revision,
    :state,
    :status,
    :tenant,
    :verdict,
    :verifier,
    :version,
    :watermark,
    :window,
    :writes
  ]

  @doc false
  def persisted_atoms, do: @persisted_atoms

  @doc false
  def encode_term(term), do: IO.iodata_to_binary([@codec_magic, encode_value(term)])

  defp ensure_vocabularies_loaded do
    _ = persisted_atoms()
    Enum.each(@vocabulary_modules, &Code.ensure_loaded/1)
  end

  @doc false
  def decode_term(bytes, max)
      when is_binary(bytes) and byte_size(bytes) >= 5 and
             (max == :infinity or byte_size(bytes) <= max) do
    case bytes do
      <<@codec_magic, rest::binary>> ->
        ensure_vocabularies_loaded()

        case decode_value(rest, 0) do
          {:ok, term, <<>>} -> {:ok, term}
          _ -> {:error, :invalid}
        end

      _ ->
        {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  catch
    _, _ -> {:error, :invalid}
  end

  def decode_term(_, _), do: {:error, :invalid}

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

  defp encode_value([h | _] = l) when is_integer(h) and h >= 0 and h <= 255 do
    if all_bytes?(l) do
      bin = :erlang.list_to_binary(l)
      len = byte_size(bin)
      if len < 128, do: <<11, len, bin::binary>>, else: [<<11>>, encode_varint(len), bin]
    else
      {len, encoded} = encode_list_counted(l, 0, [])
      [<<8>>, encode_varint(len) | encoded]
    end
  end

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

  defp all_bytes?([]), do: true
  defp all_bytes?([b | rest]) when is_integer(b) and b >= 0 and b <= 255, do: all_bytes?(rest)
  defp all_bytes?(_), do: false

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
         true <- count <= byte_size(rest),
         {:ok, list, rest2} <- decode_seq(count, rest, depth + 1, []),
         false <- count > 0 and all_bytes?(list) do
      {:ok, list, rest2}
    else
      _ -> :error
    end
  end

  defp decode_value(<<11, rest0::binary>>, _depth) do
    with {:ok, len, rest1} <- decode_varint(rest0),
         true <- len > 0,
         <<bin::binary-size(^len), rest::binary>> <- rest1 do
      {:ok, :binary.bin_to_list(bin), rest}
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
end
