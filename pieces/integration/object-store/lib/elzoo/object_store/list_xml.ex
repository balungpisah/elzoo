# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ObjectStore.ListXml do
  @moduledoc false
  # Non-atom-creating binary XML 1.0 parser for S3 ListObjectsV2 `ListBucketResult` responses.
  #
  # Replaces `ReqS3`'s `:xmerl`-based `:req_s3_decode_body` step so hostile or unexpected XML
  # element and attribute names cannot allocate BEAM atoms. Refuses DOCTYPE/DTD declarations,
  # invalid UTF-8, forbidden XML 1.0 characters, unknown or malformed entity references,
  # duplicate attributes, mismatched or unclosed tags, trailing content, excessive nesting
  # depth, and unexpected `ListBucketResult` shapes.

  @max_depth 64

  @doc false
  @spec parse(binary(), pos_integer()) ::
          {:ok,
           %{
             keys: [binary()],
             is_truncated: binary() | nil,
             next_continuation_token: binary() | nil
           }}
          | {:error, atom()}
  def parse(xml, max_keys) when is_binary(xml) and is_integer(max_keys) and max_keys >= 1 do
    if String.valid?(xml) do
      xml
      |> strip_bom()
      |> parse_xml_decl()
      |> case do
        {:ok, rest} -> parse_prolog(rest, max_keys)
        {:error, _} = err -> err
      end
    else
      {:error, :invalid_utf8}
    end
  end

  def parse(_, _), do: {:error, :invalid_input}

  # ---- BOM and XML declaration

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(xml), do: xml

  defp parse_xml_decl(<<"<?", a, b, c, next, rest::binary>> = xml)
       when next in [?\s, ?\t, ?\r, ?\n, ??] do
    if ascii_downcase(<<a, b, c>>) == "xml" do
      if <<a, b, c>> == "xml" and next != ?? do
        parse_xml_decl_attrs(skip_ws(rest))
      else
        {:error, :invalid_xml_decl}
      end
    else
      {:ok, xml}
    end
  end

  defp parse_xml_decl(xml), do: {:ok, xml}

  defp parse_xml_decl_attrs("version" <> rest) do
    with {:ok, version, rest} <- parse_pseudo_attr_value(rest),
         true <- valid_xml_version?(version) do
      parse_xml_decl_after_version(rest)
    else
      _ -> {:error, :invalid_xml_decl}
    end
  end

  defp parse_xml_decl_attrs(_), do: {:error, :invalid_xml_decl}

  defp parse_xml_decl_after_version(bin) do
    {rest, had_ws} = skip_ws_flag(bin)

    case rest do
      "?>" <> after_decl ->
        {:ok, after_decl}

      "encoding" <> after_kw when had_ws ->
        with {:ok, enc, rest2} <- parse_pseudo_attr_value(after_kw),
             true <- supported_encoding?(enc) do
          parse_xml_decl_after_encoding(rest2)
        else
          _ -> {:error, :invalid_xml_decl}
        end

      "standalone" <> after_kw when had_ws ->
        parse_xml_decl_standalone(after_kw)

      _ ->
        {:error, :invalid_xml_decl}
    end
  end

  defp parse_xml_decl_after_encoding(bin) do
    {rest, had_ws} = skip_ws_flag(bin)

    case rest do
      "?>" <> after_decl -> {:ok, after_decl}
      "standalone" <> after_kw when had_ws -> parse_xml_decl_standalone(after_kw)
      _ -> {:error, :invalid_xml_decl}
    end
  end

  defp parse_xml_decl_standalone(bin) do
    with {:ok, val, rest} <- parse_pseudo_attr_value(bin),
         true <- val in ["yes", "no"],
         "?>" <> after_decl <- skip_ws(rest) do
      {:ok, after_decl}
    else
      _ -> {:error, :invalid_xml_decl}
    end
  end

  defp parse_pseudo_attr_value(bin) do
    case skip_ws(bin) do
      "=" <> rest ->
        case skip_ws(rest) do
          <<q, after_q::binary>> when q in [?", ?'] ->
            take_until_quote(after_q, q, after_q, 0)

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

  defp take_until_quote(<<q, rest::binary>>, q, start, len),
    do: {:ok, binary_part(start, 0, len), rest}

  defp take_until_quote(<<b, rest::binary>>, q, start, len)
       when b in 0x20..0x7E and b != ?< and b != ?&,
       do: take_until_quote(rest, q, start, len + 1)

  defp take_until_quote(_, _, _, _), do: :error

  defp valid_xml_version?("1." <> digits) when digits != "", do: ascii_digits?(digits)
  defp valid_xml_version?(_), do: false

  defp ascii_digits?(<<b, rest::binary>>) when b in ?0..?9, do: ascii_digits?(rest)
  defp ascii_digits?(<<>>), do: true
  defp ascii_digits?(_), do: false

  defp supported_encoding?(enc), do: ascii_downcase(enc) in ["utf-8", "us-ascii"]

  # ---- prolog and epilog

  defp parse_prolog(bin, max_keys) do
    case skip_ws(bin) do
      "<!--" <> rest ->
        with {:ok, after_comment} <- skip_comment(rest) do
          parse_prolog(after_comment, max_keys)
        end

      "<?" <> rest ->
        with {:ok, after_pi} <- skip_pi(rest) do
          parse_prolog(after_pi, max_keys)
        end

      "<!" <> _ ->
        {:error, :disallowed_markup}

      "</" <> _ ->
        {:error, :unexpected_end_tag}

      "<" <> rest ->
        parse_root(rest, max_keys)

      "" ->
        {:error, :empty_document}

      _ ->
        {:error, :unexpected_prolog_text}
    end
  end

  @xml_ns "http://www.w3.org/XML/1998/namespace"
  @xmlns_ns "http://www.w3.org/2000/xmlns/"
  @initial_ns %{"" => "", "xml" => @xml_ns}

  defp parse_root(bin, max_keys) do
    with {:ok, qname, ns_uri, local, ns_scope, kind, rest} <- parse_start_tag(bin, @initial_ns) do
      if local != "ListBucketResult" do
        {:error, :unexpected_root}
      else
        case kind do
          :self_closing ->
            with :ok <- parse_epilog(rest) do
              {:ok, %{keys: [], is_truncated: nil, next_continuation_token: nil}}
            end

          :open ->
            state = %{
              stack: [{qname, ns_uri, local, ns_scope}],
              root_ns: ns_uri,
              depth: 1,
              keys_rev: [],
              key_count: 0,
              max_keys: max_keys,
              is_truncated: :absent,
              next_continuation_token: :absent,
              contents: :none,
              capture: :none
            }

            parse_content(rest, state)
        end
      end
    end
  end

  defp parse_epilog(bin) do
    case skip_ws(bin) do
      "" ->
        :ok

      "<!--" <> rest ->
        with {:ok, after_comment} <- skip_comment(rest) do
          parse_epilog(after_comment)
        end

      "<?" <> rest ->
        with {:ok, after_pi} <- skip_pi(rest) do
          parse_epilog(after_pi)
        end

      _ ->
        {:error, :trailing_content}
    end
  end

  # ---- element content loop

  defp parse_content("", _state), do: {:error, :unterminated_element}

  defp parse_content("<!--" <> rest, state) do
    with {:ok, after_comment} <- skip_comment(rest) do
      parse_content(after_comment, state)
    end
  end

  defp parse_content("<?" <> rest, state) do
    with {:ok, after_pi} <- skip_pi(rest) do
      parse_content(after_pi, state)
    end
  end

  defp parse_content("<![CDATA[" <> rest, state) do
    with {:ok, after_cdata, state} <- parse_cdata(rest, state) do
      parse_content(after_cdata, state)
    end
  end

  defp parse_content("<!" <> _, _state), do: {:error, :disallowed_markup}

  defp parse_content("</" <> rest, state) do
    with {:ok, qname, after_tag} <- parse_end_tag(rest) do
      case close_element(qname, state) do
        {:done, result} ->
          with :ok <- parse_epilog(after_tag), do: {:ok, result}

        {:ok, next_state} ->
          parse_content(after_tag, next_state)

        {:error, _} = err ->
          err
      end
    end
  end

  defp parse_content("<" <> rest, %{stack: [{_, _, _, parent_ns} | _]} = state) do
    with {:ok, qname, ns_uri, local, ns_scope, kind, after_tag} <-
           parse_start_tag(rest, parent_ns),
         {:ok, opened} <- open_element(qname, ns_uri, local, ns_scope, state) do
      case kind do
        :open ->
          parse_content(after_tag, opened)

        :self_closing ->
          with {:ok, closed} <- close_element(qname, opened) do
            parse_content(after_tag, closed)
          end
      end
    end
  end

  defp parse_content(bin, state) do
    with {:ok, rest, next_state} <- parse_text(bin, state) do
      parse_content(rest, next_state)
    end
  end

  # ---- element state transitions

  defp open_element(_qname, _ns_uri, _local, _ns_scope, %{capture: {:capture, _, _}}),
    do: {:error, :unexpected_child_element}

  defp open_element(_qname, _ns_uri, _local, _ns_scope, %{depth: depth}) when depth >= @max_depth,
    do: {:error, :max_depth_exceeded}

  defp open_element(qname, ns_uri, local, ns_scope, state) do
    next_stack = [{qname, ns_uri, local, ns_scope} | state.stack]
    next_depth = state.depth + 1
    root_ns = state.root_ns

    case state.stack do
      [{_, ^root_ns, "ListBucketResult", _}] when ns_uri == root_ns ->
        open_root_child(local, %{state | stack: next_stack, depth: next_depth})

      [{_, ^root_ns, "Contents", _}, {_, ^root_ns, "ListBucketResult", _}]
      when ns_uri == root_ns ->
        open_contents_child(local, %{state | stack: next_stack, depth: next_depth})

      _ ->
        {:ok, %{state | stack: next_stack, depth: next_depth}}
    end
  end

  defp open_root_child("Contents", %{key_count: count, max_keys: max}) when count >= max,
    do: {:error, :too_many_keys}

  defp open_root_child("Contents", state), do: {:ok, %{state | contents: :awaiting_key}}

  defp open_root_child("IsTruncated", %{is_truncated: :absent} = state),
    do: {:ok, %{state | capture: {:capture, :is_truncated, []}}}

  defp open_root_child("IsTruncated", _state), do: {:error, :duplicate_is_truncated}

  defp open_root_child("NextContinuationToken", %{next_continuation_token: :absent} = state),
    do: {:ok, %{state | capture: {:capture, :next_continuation_token, []}}}

  defp open_root_child("NextContinuationToken", _state),
    do: {:error, :duplicate_continuation_token}

  defp open_root_child(_other, state), do: {:ok, state}

  defp open_contents_child("Key", %{contents: :awaiting_key} = state),
    do: {:ok, %{state | capture: {:capture, :key, []}}}

  defp open_contents_child("Key", _state), do: {:error, :duplicate_key}
  defp open_contents_child(_other, state), do: {:ok, state}

  defp close_element(qname, %{stack: [{expected_qname, _, _, _} | _]})
       when qname != expected_qname,
       do: {:error, :mismatched_tag}

  defp close_element(
         _qname,
         %{stack: [{_, ns_uri, local, _} | rest_stack], depth: depth} = state
       ) do
    next_depth = depth - 1
    state = %{state | stack: rest_stack, depth: next_depth}

    case state.capture do
      {:capture, :key, chunks_rev} ->
        text = finish_capture(chunks_rev)

        if text == "" do
          {:error, :empty_key}
        else
          {:ok, %{state | contents: {:has_key, text}, capture: :none}}
        end

      {:capture, :is_truncated, chunks_rev} ->
        text = finish_capture(chunks_rev)
        {:ok, %{state | is_truncated: {:ok, text}, capture: :none}}

      {:capture, :next_continuation_token, chunks_rev} ->
        text = finish_capture(chunks_rev)
        {:ok, %{state | next_continuation_token: {:ok, text}, capture: :none}}

      :none ->
        cond do
          next_depth == 1 and ns_uri == state.root_ns and local == "Contents" ->
            case state.contents do
              {:has_key, key} ->
                {:ok,
                 %{
                   state
                   | keys_rev: [key | state.keys_rev],
                     key_count: state.key_count + 1,
                     contents: :none
                 }}

              :awaiting_key ->
                {:error, :missing_key}
            end

          next_depth == 0 ->
            {:done,
             %{
               keys: Enum.reverse(state.keys_rev),
               is_truncated: unwrap_field(state.is_truncated),
               next_continuation_token: unwrap_field(state.next_continuation_token)
             }}

          true ->
            {:ok, state}
        end
    end
  end

  defp finish_capture([]), do: ""

  # Copy out of the collected HTTP response buffer so returned keys/tokens do not pin the
  # full XML payload binary in memory.
  defp finish_capture(chunks_rev),
    do: chunks_rev |> Enum.reverse() |> IO.iodata_to_binary() |> :binary.copy()

  defp unwrap_field(:absent), do: nil
  defp unwrap_field({:ok, value}), do: value

  # ---- start and end tags

  defp parse_start_tag(bin, parent_ns) do
    with {:ok, qname, prefix, local, rest} <- parse_qname(bin),
         true <- prefix != "xmlns" or {:error, :invalid_namespace_prefix},
         {:ok, kind, ns_updates, prefixed_attrs, after_tag} <-
           parse_attrs(rest, MapSet.new(), %{}, []),
         ns_scope = Map.merge(parent_ns, ns_updates),
         {:ok, ns_uri} <- resolve_element_ns(prefix, ns_scope),
         :ok <- validate_prefixed_attrs(prefixed_attrs, ns_scope, MapSet.new()) do
      {:ok, qname, ns_uri, local, ns_scope, kind, after_tag}
    end
  end

  defp resolve_element_ns(nil, ns_scope), do: {:ok, Map.fetch!(ns_scope, "")}

  defp resolve_element_ns(prefix, ns_scope) do
    case Map.fetch(ns_scope, prefix) do
      {:ok, uri} -> {:ok, uri}
      :error -> {:error, :undeclared_namespace_prefix}
    end
  end

  defp validate_prefixed_attrs([], _ns_scope, _seen), do: :ok

  defp validate_prefixed_attrs([{prefix, local} | rest], ns_scope, seen) do
    case Map.fetch(ns_scope, prefix) do
      {:ok, uri} ->
        expanded = {uri, local}

        if MapSet.member?(seen, expanded) do
          {:error, :duplicate_attribute}
        else
          validate_prefixed_attrs(rest, ns_scope, MapSet.put(seen, expanded))
        end

      :error ->
        {:error, :undeclared_namespace_prefix}
    end
  end

  defp parse_attrs(bin, seen, ns_updates, prefixed_attrs) do
    {rest, had_ws} = skip_ws_flag(bin)

    case rest do
      "/>" <> after_tag ->
        {:ok, :self_closing, ns_updates, prefixed_attrs, after_tag}

      ">" <> after_tag ->
        {:ok, :open, ns_updates, prefixed_attrs, after_tag}

      "" ->
        {:error, :unterminated_tag}

      _ when not had_ws ->
        {:error, :missing_attribute_whitespace}

      _ ->
        with {:ok, attr_qname, attr_prefix, attr_local, after_name} <- parse_qname(rest),
             false <- MapSet.member?(seen, attr_qname),
             "=" <> after_eq <- skip_ws(after_name),
             <<q, after_q::binary>> when q in [?", ?'] <- skip_ws(after_eq),
             {:ok, ns_updates, prefixed_attrs, after_val} <-
               handle_attr(attr_prefix, attr_local, after_q, q, ns_updates, prefixed_attrs) do
          parse_attrs(after_val, MapSet.put(seen, attr_qname), ns_updates, prefixed_attrs)
        else
          true -> {:error, :duplicate_attribute}
          {:error, _} = err -> err
          _ -> {:error, :invalid_attribute}
        end
    end
  end

  defp handle_attr(nil, "xmlns", after_q, q, ns_updates, prefixed_attrs) do
    with {:ok, uri, after_val} <- read_attr_value(after_q, q, after_q, 0, []) do
      if uri in [@xml_ns, @xmlns_ns] do
        {:error, :invalid_namespace_decl}
      else
        {:ok, Map.put(ns_updates, "", uri), prefixed_attrs, after_val}
      end
    end
  end

  defp handle_attr("xmlns", "xmlns", _after_q, _q, _ns_updates, _prefixed_attrs),
    do: {:error, :invalid_namespace_decl}

  defp handle_attr("xmlns", prefix, after_q, q, ns_updates, prefixed_attrs) do
    with {:ok, uri, after_val} <- read_attr_value(after_q, q, after_q, 0, []) do
      cond do
        uri == "" or uri == @xmlns_ns ->
          {:error, :invalid_namespace_decl}

        prefix == "xml" and uri != @xml_ns ->
          {:error, :invalid_namespace_decl}

        prefix != "xml" and uri == @xml_ns ->
          {:error, :invalid_namespace_decl}

        true ->
          {:ok, Map.put(ns_updates, prefix, uri), prefixed_attrs, after_val}
      end
    end
  end

  defp handle_attr(nil, _local, after_q, q, ns_updates, prefixed_attrs) do
    with {:ok, after_val} <- skip_attr_value(after_q, q) do
      {:ok, ns_updates, prefixed_attrs, after_val}
    end
  end

  defp handle_attr(prefix, local, after_q, q, ns_updates, prefixed_attrs) do
    with {:ok, after_val} <- skip_attr_value(after_q, q) do
      {:ok, ns_updates, [{prefix, local} | prefixed_attrs], after_val}
    end
  end

  defp read_attr_value(<<q, rest::binary>>, q, start, len, chunks) do
    chunks = if len > 0, do: [binary_part(start, 0, len) | chunks], else: chunks
    {:ok, finish_capture(chunks), rest}
  end

  defp read_attr_value(<<?<, _::binary>>, _q, _start, _len, _chunks),
    do: {:error, :invalid_attr_char}

  defp read_attr_value(<<?&, rest::binary>>, q, start, len, chunks) do
    chunks = if len > 0, do: [binary_part(start, 0, len) | chunks], else: chunks

    with {:ok, decoded, after_ent} <- parse_entity(rest) do
      read_attr_value(after_ent, q, after_ent, 0, [decoded | chunks])
    end
  end

  defp read_attr_value(<<?\r, ?\n, rest::binary>>, q, start, len, chunks) do
    chunks = if len > 0, do: [binary_part(start, 0, len) | chunks], else: chunks
    read_attr_value(rest, q, rest, 0, [" " | chunks])
  end

  defp read_attr_value(<<b, rest::binary>>, q, start, len, chunks) when b in [?\t, ?\n, ?\r] do
    chunks = if len > 0, do: [binary_part(start, 0, len) | chunks], else: chunks
    read_attr_value(rest, q, rest, 0, [" " | chunks])
  end

  defp read_attr_value(<<b, rest::binary>>, q, start, len, chunks) when b >= 0x20 and b <= 0x7F,
    do: read_attr_value(rest, q, start, len + 1, chunks)

  defp read_attr_value(<<cp::utf8, rest::binary>> = bin, q, start, len, chunks) when cp >= 0x80 do
    if cp in [0xFFFE, 0xFFFF] do
      {:error, :invalid_xml_char}
    else
      read_attr_value(rest, q, start, len + (byte_size(bin) - byte_size(rest)), chunks)
    end
  end

  defp read_attr_value("", _q, _start, _len, _chunks), do: {:error, :unterminated_attribute}
  defp read_attr_value(_, _q, _start, _len, _chunks), do: {:error, :invalid_xml_char}

  defp skip_attr_value(<<q, rest::binary>>, q), do: {:ok, rest}
  defp skip_attr_value(<<?<, _::binary>>, _q), do: {:error, :invalid_attr_char}

  defp skip_attr_value(<<?&, rest::binary>>, q) do
    with {:ok, _decoded, after_ent} <- parse_entity(rest) do
      skip_attr_value(after_ent, q)
    end
  end

  defp skip_attr_value(<<b, rest::binary>>, q)
       when b in [?\t, ?\n, ?\r] or (b >= 0x20 and b <= 0x7F),
       do: skip_attr_value(rest, q)

  defp skip_attr_value(<<cp::utf8, rest::binary>>, q) when cp >= 0x80 do
    if cp in [0xFFFE, 0xFFFF] do
      {:error, :invalid_xml_char}
    else
      skip_attr_value(rest, q)
    end
  end

  defp skip_attr_value("", _q), do: {:error, :unterminated_attribute}
  defp skip_attr_value(_, _q), do: {:error, :invalid_xml_char}

  defp parse_end_tag(bin) do
    with {:ok, qname, _prefix, _local, rest} <- parse_qname(bin),
         ">" <> after_tag <- skip_ws(rest) do
      {:ok, qname, after_tag}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_end_tag}
    end
  end

  # ---- character data, CDATA, entities

  defp parse_text(bin, state), do: scan_text(bin, bin, 0, state)

  defp scan_text(<<?<, _::binary>> = rest, start, len, state),
    do: {:ok, rest, emit_slice(state, start, len)}

  defp scan_text(<<?&, rest::binary>>, start, len, state) do
    state = emit_slice(state, start, len)

    with {:ok, decoded, after_ent} <- parse_entity(rest) do
      scan_text(after_ent, after_ent, 0, emit_chunk(state, decoded))
    end
  end

  defp scan_text(<<"]]>", _::binary>>, _start, _len, _state),
    do: {:error, :unexpected_cdata_end}

  defp scan_text(<<?\r, ?\n, rest::binary>>, start, len, state) do
    state = state |> emit_slice(start, len) |> emit_chunk("\n")
    scan_text(rest, rest, 0, state)
  end

  defp scan_text(<<?\r, rest::binary>>, start, len, state) do
    state = state |> emit_slice(start, len) |> emit_chunk("\n")
    scan_text(rest, rest, 0, state)
  end

  defp scan_text(<<b, rest::binary>>, start, len, state)
       when b in [?\t, ?\n] or (b >= 0x20 and b <= 0x7F),
       do: scan_text(rest, start, len + 1, state)

  defp scan_text(<<cp::utf8, rest::binary>> = bin, start, len, state) when cp >= 0x80 do
    if cp in [0xFFFE, 0xFFFF] do
      {:error, :invalid_xml_char}
    else
      scan_text(rest, start, len + (byte_size(bin) - byte_size(rest)), state)
    end
  end

  defp scan_text("", _start, _len, _state), do: {:error, :unterminated_element}
  defp scan_text(_, _start, _len, _state), do: {:error, :invalid_xml_char}

  defp parse_cdata(bin, state), do: scan_cdata(bin, bin, 0, state)

  defp scan_cdata(<<"]]>", rest::binary>>, start, len, state),
    do: {:ok, rest, emit_slice(state, start, len)}

  defp scan_cdata(<<?\r, ?\n, rest::binary>>, start, len, state) do
    state = state |> emit_slice(start, len) |> emit_chunk("\n")
    scan_cdata(rest, rest, 0, state)
  end

  defp scan_cdata(<<?\r, rest::binary>>, start, len, state) do
    state = state |> emit_slice(start, len) |> emit_chunk("\n")
    scan_cdata(rest, rest, 0, state)
  end

  defp scan_cdata(<<b, rest::binary>>, start, len, state)
       when b in [?\t, ?\n] or (b >= 0x20 and b <= 0x7F),
       do: scan_cdata(rest, start, len + 1, state)

  defp scan_cdata(<<cp::utf8, rest::binary>> = bin, start, len, state) when cp >= 0x80 do
    if cp in [0xFFFE, 0xFFFF] do
      {:error, :invalid_xml_char}
    else
      scan_cdata(rest, start, len + (byte_size(bin) - byte_size(rest)), state)
    end
  end

  defp scan_cdata("", _start, _len, _state), do: {:error, :unterminated_cdata}
  defp scan_cdata(_, _start, _len, _state), do: {:error, :invalid_xml_char}

  defp emit_slice(%{capture: :none} = state, _start, _len), do: state
  defp emit_slice(state, _start, 0), do: state

  defp emit_slice(%{capture: {:capture, target, chunks}} = state, start, len),
    do: %{state | capture: {:capture, target, [binary_part(start, 0, len) | chunks]}}

  defp emit_chunk(%{capture: :none} = state, _chunk), do: state

  defp emit_chunk(%{capture: {:capture, target, chunks}} = state, chunk),
    do: %{state | capture: {:capture, target, [chunk | chunks]}}

  defp parse_entity("amp;" <> rest), do: {:ok, "&", rest}
  defp parse_entity("lt;" <> rest), do: {:ok, "<", rest}
  defp parse_entity("gt;" <> rest), do: {:ok, ">", rest}
  defp parse_entity("quot;" <> rest), do: {:ok, "\"", rest}
  defp parse_entity("apos;" <> rest), do: {:ok, "'", rest}
  defp parse_entity("#x" <> rest), do: parse_hex_char_ref(rest, 0, false)
  defp parse_entity("#" <> rest), do: parse_dec_char_ref(rest, 0, false)
  defp parse_entity(_), do: {:error, :invalid_entity}

  defp parse_hex_char_ref(<<?;, rest::binary>>, cp, true) do
    if xml_char?(cp), do: {:ok, <<cp::utf8>>, rest}, else: {:error, :invalid_entity}
  end

  defp parse_hex_char_ref(<<b, rest::binary>>, acc, _has) when b in ?0..?9,
    do: next_char_ref(rest, acc * 16 + (b - ?0), :hex)

  defp parse_hex_char_ref(<<b, rest::binary>>, acc, _has) when b in ?a..?f,
    do: next_char_ref(rest, acc * 16 + (b - ?a + 10), :hex)

  defp parse_hex_char_ref(<<b, rest::binary>>, acc, _has) when b in ?A..?F,
    do: next_char_ref(rest, acc * 16 + (b - ?A + 10), :hex)

  defp parse_hex_char_ref(_, _, _), do: {:error, :invalid_entity}

  defp parse_dec_char_ref(<<?;, rest::binary>>, cp, true) do
    if xml_char?(cp), do: {:ok, <<cp::utf8>>, rest}, else: {:error, :invalid_entity}
  end

  defp parse_dec_char_ref(<<b, rest::binary>>, acc, _has) when b in ?0..?9,
    do: next_char_ref(rest, acc * 10 + (b - ?0), :dec)

  defp parse_dec_char_ref(_, _, _), do: {:error, :invalid_entity}

  defp next_char_ref(_rest, next, _base) when next > 0x10FFFF, do: {:error, :invalid_entity}
  defp next_char_ref(rest, next, :hex), do: parse_hex_char_ref(rest, next, true)
  defp next_char_ref(rest, next, :dec), do: parse_dec_char_ref(rest, next, true)

  # ---- comments and processing instructions

  defp skip_comment("-->" <> rest), do: {:ok, rest}
  defp skip_comment("--" <> _), do: {:error, :invalid_comment}

  defp skip_comment(<<b, rest::binary>>)
       when b in [?\t, ?\n, ?\r] or (b >= 0x20 and b <= 0x7F),
       do: skip_comment(rest)

  defp skip_comment(<<cp::utf8, rest::binary>>) when cp >= 0x80 do
    if cp in [0xFFFE, 0xFFFF], do: {:error, :invalid_xml_char}, else: skip_comment(rest)
  end

  defp skip_comment(""), do: {:error, :unterminated_comment}
  defp skip_comment(_), do: {:error, :invalid_xml_char}

  defp skip_pi(bin) do
    with {:ok, target, rest} <- parse_ncname(bin) do
      if ascii_downcase(target) == "xml" do
        {:error, :misplaced_xml_decl}
      else
        case rest do
          "?>" <> after_pi ->
            {:ok, after_pi}

          <<b, after_ws::binary>> when b in [?\s, ?\t, ?\r, ?\n] ->
            scan_pi_body(after_ws)

          _ ->
            {:error, :invalid_pi}
        end
      end
    end
  end

  defp scan_pi_body("?>" <> rest), do: {:ok, rest}

  defp scan_pi_body(<<b, rest::binary>>)
       when b in [?\t, ?\n, ?\r] or (b >= 0x20 and b <= 0x7F),
       do: scan_pi_body(rest)

  defp scan_pi_body(<<cp::utf8, rest::binary>>) when cp >= 0x80 do
    if cp in [0xFFFE, 0xFFFF], do: {:error, :invalid_xml_char}, else: scan_pi_body(rest)
  end

  defp scan_pi_body(""), do: {:error, :unterminated_pi}
  defp scan_pi_body(_), do: {:error, :invalid_xml_char}

  # ---- XML Names (QName / NCName) and character classes

  defp parse_qname(bin) do
    with {:ok, first, rest} <- parse_ncname(bin) do
      case rest do
        <<?:, after_colon::binary>> ->
          with {:ok, local, rest2} <- parse_ncname(after_colon) do
            case rest2 do
              <<?:, _::binary>> -> {:error, :invalid_name}
              _ -> {:ok, first <> ":" <> local, first, local, rest2}
            end
          end

        _ ->
          {:ok, first, nil, first, rest}
      end
    end
  end

  defp parse_ncname(<<cp::utf8, rest::binary>> = bin) do
    if ncname_start_char?(cp) do
      first_len = byte_size(bin) - byte_size(rest)
      scan_ncname(rest, bin, first_len)
    else
      {:error, :invalid_name}
    end
  end

  defp parse_ncname(_), do: {:error, :invalid_name}

  defp scan_ncname(<<b, rest::binary>>, start, len)
       when (b >= ?A and b <= ?Z) or (b >= ?a and b <= ?z) or (b >= ?0 and b <= ?9) or
              b in [?_, ?-, ?.],
       do: scan_ncname(rest, start, len + 1)

  defp scan_ncname(<<cp::utf8, rest::binary>> = bin, start, len) when cp >= 0x80 do
    if ncname_char?(cp) do
      scan_ncname(rest, start, len + (byte_size(bin) - byte_size(rest)))
    else
      {:ok, binary_part(start, 0, len), bin}
    end
  end

  defp scan_ncname(rest, start, len), do: {:ok, binary_part(start, 0, len), rest}

  defp ncname_start_char?(c) do
    (c >= ?A and c <= ?Z) or
      c == ?_ or
      (c >= ?a and c <= ?z) or
      (c >= 0xC0 and c <= 0xD6) or
      (c >= 0xD8 and c <= 0xF6) or
      (c >= 0xF8 and c <= 0x2FF) or
      (c >= 0x370 and c <= 0x37D) or
      (c >= 0x37F and c <= 0x1FFF) or
      (c >= 0x200C and c <= 0x200D) or
      (c >= 0x2070 and c <= 0x218F) or
      (c >= 0x2C00 and c <= 0x2FEF) or
      (c >= 0x3001 and c <= 0xD7FF) or
      (c >= 0xF900 and c <= 0xFDCF) or
      (c >= 0xFDF0 and c <= 0xFFFD) or
      (c >= 0x10000 and c <= 0xEFFFF)
  end

  defp ncname_char?(c) do
    ncname_start_char?(c) or
      c == ?- or
      c == ?. or
      (c >= ?0 and c <= ?9) or
      c == 0xB7 or
      (c >= 0x0300 and c <= 0x036F) or
      (c >= 0x203F and c <= 0x2040)
  end

  defp xml_char?(cp) do
    cp in [0x09, 0x0A, 0x0D] or
      (cp >= 0x20 and cp <= 0xD7FF) or
      (cp >= 0xE000 and cp <= 0xFFFD) or
      (cp >= 0x10000 and cp <= 0x10FFFF)
  end

  defp skip_ws(<<b, rest::binary>>) when b in [?\s, ?\t, ?\r, ?\n], do: skip_ws(rest)
  defp skip_ws(bin), do: bin

  defp skip_ws_flag(<<b, rest::binary>>) when b in [?\s, ?\t, ?\r, ?\n],
    do: {skip_ws(rest), true}

  defp skip_ws_flag(bin), do: {bin, false}

  defp ascii_downcase(bin) do
    for <<b <- bin>>, into: <<>> do
      if b in ?A..?Z, do: <<b + 32>>, else: <<b>>
    end
  end
end
