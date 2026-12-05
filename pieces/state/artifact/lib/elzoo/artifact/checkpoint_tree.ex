# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Artifact.CheckpointTree do
  @moduledoc false

  alias Elzoo.Artifact.Record
  alias Elzoo.Checkpoint
  alias Elzoo.DurableLog.{Codec, Store}

  @checkpoint_version 0x41000000
  @membership_version 0x42000000
  @anchor_offset 0xFFFFFF
  @first_anchor_child 0x800000
  @header_bytes 33
  @entry_bytes 100
  @u64_max 0xFFFFFFFFFFFFFFFF
  @format 1

  def checkpoint_version, do: @checkpoint_version
  def membership_version, do: @membership_version
  def root_version(kind, :incremental), do: base_version(kind)
  def root_version(kind, :anchor), do: base_version(kind) + @anchor_offset
  def child_version(kind, index), do: base_version(kind) + index

  defp base_version(:membership), do: @membership_version
  defp base_version(kind) when kind in [:artifact, :position], do: @checkpoint_version

  defp kind_byte(:artifact), do: 1
  defp kind_byte(:position), do: 2
  defp kind_byte(:membership), do: 3

  defp byte_kind(1), do: :artifact
  defp byte_kind(2), do: :position
  defp byte_kind(3), do: :membership
  defp byte_kind(_), do: nil

  # Store framing for the clean cursor, one witness and a 16-byte nonce,
  # including the Store's 32-byte digest.
  defp model_budget(stream, limits) do
    case Map.get(limits, :max_checkpoint_bytes) do
      bytes when is_integer(bytes) -> bytes - byte_size(stream) - 131
      _ -> 0
    end
  end

  defp encode_node(%{level: level} = node) when level in 0..255 do
    %{
      kind: kind,
      sequence: sequence,
      count: count,
      head_version: head_version,
      chunk_records: chunk_records,
      fanout: fanout,
      entries: entries
    } = node

    header =
      <<@format, kind_byte(kind), level, sequence::64, count::64, head_version::64,
        chunk_records::16, fanout::16, length(entries)::16>>

    {:ok, IO.iodata_to_binary([header | Enum.map(entries, &encode_entry/1)])}
  end

  defp encode_node(_), do: {:error, :tree_too_deep}

  defp encode_entry(entry) do
    %{
      first: first,
      last: last,
      highest_committed: highest,
      sequence: sequence,
      index: index,
      digest: digest,
      pending_cleanup: pending,
      live_count: live,
      min_staging_at: staging,
      min_expiry: expiry
    } = entry

    <<first::64, last::64, highest::64, sequence::64, index::32, digest::binary-size(32),
      pending::64, live::64, staging::64, expiry::64>>
  end

  defp decode_node(
         <<@format, kind_byte, level, sequence::64, count::64, head_version::64, chunk_records::16,
           fanout::16, length::16, entries::binary>> = model
       )
       when chunk_records in 1..4_096 and fanout in 2..256 and length >= 1 and
              length <= fanout and byte_size(model) == @header_bytes + @entry_bytes * length do
    kind = byte_kind(kind_byte)
    entries = decode_entries(entries, [])

    if kind && Enum.all?(entries, &valid_entry?(&1, sequence)) do
      {:ok,
       %{
         kind: kind,
         level: level,
         sequence: sequence,
         count: count,
         head_version: head_version,
         chunk_records: chunk_records,
         fanout: fanout,
         entries: entries
       }}
    else
      :invalid
    end
  end

  defp decode_node(_), do: :invalid

  defp decode_entries(<<>>, entries), do: Enum.reverse(entries)

  defp decode_entries(
         <<first::64, last::64, highest::64, sequence::64, index::32, digest::binary-size(32),
           pending::64, live::64, staging::64, expiry::64, rest::binary>>,
         entries
       ) do
    entry = %{
      first: first,
      last: last,
      highest_committed: highest,
      sequence: sequence,
      index: index,
      digest: digest,
      pending_cleanup: pending,
      live_count: live,
      min_staging_at: staging,
      min_expiry: expiry
    }

    decode_entries(rest, [entry | entries])
  end

  defp valid_entry?(entry, sequence) do
    entry.first <= entry.last and entry.sequence in 1..sequence//1 and
      entry.index in 1..(@anchor_offset - 1) and
      (entry.highest_committed == 0 or
         entry.highest_committed in entry.first..entry.last)
  end

  defp partitions?(entries, first, last) do
    Enum.reduce_while(entries, first, fn
      %{first: start, last: finish}, next when start == next -> {:cont, finish + 1}
      _, _ -> {:halt, :invalid}
    end) == last + 1
  end

  defp range(:membership, _count), do: {0, @u64_max}
  defp range(kind, count) when kind in [:artifact, :position], do: {1, count}

  def member?(tree, id, key_for \\ &bucket_key/1),
    do: member_in?(tree.children, key_for.(id), id)

  defp member_in?(children, key, id) do
    case Enum.find(children, &(&1.entry.first <= key and key <= &1.entry.last)) do
      %{children: nested} -> member_in?(nested, key, id)
      %{values: ids} -> id in ids
      nil -> false
    end
  end

  defp bucket_key(id) do
    <<key::64, _::binary>> = Codec.hash(id)
    key
  end

  defp encode_model(:artifact, scope, first, last, versions) do
    rows =
      Enum.map(versions, fn %{record: record, committed: committed, absent_at: absent_at} ->
        %{"r" => Record.payload_map(record), "c" => committed, "x" => absent_at}
      end)

    Jason.encode!(%{
      "v" => @format,
      "tenant" => scope.tenant,
      "artifact_id" => scope.artifact_id,
      "first" => first,
      "last" => last,
      "versions" => rows
    })
  end

  defp encode_model(kind, scope, first, last, ids) when kind in [:position, :membership] do
    Jason.encode!(%{
      "v" => @format,
      "tenant" => scope.tenant,
      "first" => first,
      "last" => last,
      "ids" => ids
    })
  end

  def load(store, stream, scope, kind, checkpoint, head) do
    with {:ok, tree} <- open(store, stream, scope, kind, checkpoint, head), do: complete(tree)
  end

  def complete(tree, limit \\ :unlimited) do
    with {:ok, children, _remaining} <-
           read_children(tree.children, tree.node.level, tree.context, limit),
         values = Enum.flat_map(children, &values/1),
         true <- length(values) == tree.node.count and unique_values?(tree.node.kind, values) do
      {:ok, %{tree | children: children, values: values}}
    else
      error when error in [:retained, :limit] -> error
      _ -> :invalid
    end
  end

  def open(store, stream, scope, kind, %{sequence: sequence} = checkpoint, head) do
    with {:ok, witness} <- valid_checkpoint(checkpoint, stream, sequence),
         true <-
           checkpoint.fold_version in [
             root_version(kind, :incremental),
             root_version(kind, :anchor)
           ] and sequence in head.low_water..head.revision,
         {:ok, %{kind: ^kind, sequence: ^sequence, count: count} = node} <-
           decode_node(checkpoint.model),
         true <- count in 1..sequence//1,
         {first, last} = range(kind, count),
         true <- partitions?(node.entries, first, last),
         true <- node.head_version == summarize(kind, node.entries).highest_committed do
      context = %{
        store: store,
        stream: stream,
        scope: scope,
        kind: kind,
        floor: head.low_water,
        root_sequence: sequence,
        witness: witness,
        fanout: node.fanout,
        chunk_records: node.chunk_records,
        anchor: checkpoint.fold_version == root_version(kind, :anchor)
      }

      if Enum.all?(node.entries, &eligible_reference?(&1, context)) do
        {:ok,
         %{
           node: node,
           checkpoint: checkpoint,
           children: pending_children(node.entries),
           values: [],
           sequence: sequence,
           witness: witness,
           context: context
         }}
      else
        :invalid
      end
    else
      _ -> :invalid
    end
  end

  def open(_store, _stream, _scope, _kind, _checkpoint, _head), do: :invalid

  def select(tree, positions) do
    select_keys(tree, Enum.filter(positions, &(&1 in 1..tree.node.count)))
  end

  def select_members(tree, ids), do: select_keys(tree, Enum.map(ids, &bucket_key/1))

  def positions(tree, first, last) do
    Enum.flat_map(tree.children, &position_values(&1, first, last))
  end

  defp position_values(%{entry: entry}, first, last) when entry.last < first or entry.first > last,
    do: []

  defp position_values(%{children: children}, first, last),
    do: Enum.flat_map(children, &position_values(&1, first, last))

  defp position_values(%{entry: entry, values: values}, first, last) do
    offset = max(first, entry.first) - entry.first
    count = min(last, entry.last) - entry.first - offset + 1
    Enum.slice(values, offset, count)
  end

  defp position_values(%{entry: _entry}, _first, _last), do: []

  defp select_keys(tree, keys) do
    keys = keys |> Enum.uniq() |> Enum.sort()

    with {:ok, children} <- select_children(tree.children, tree.node.level, tree.context, keys) do
      values = Enum.flat_map(children, &values/1)

      if unique_values?(tree.node.kind, values),
        do: {:ok, %{tree | children: children, values: values}},
        else: :invalid
    end
  end

  def select_matching(tree, predicate) do
    with {:ok, children} <-
           matching_children(tree.children, tree.node.level, tree.context, predicate) do
      {:ok, %{tree | children: children, values: Enum.flat_map(children, &values/1)}}
    end
  end

  defp matching_children(children, level, context, predicate) do
    case Enum.reduce_while(children, [], fn child, acc ->
           case matching_child(child, level, context, predicate) do
             {:ok, selected} -> {:cont, [selected | acc]}
             error -> {:halt, error}
           end
         end) do
      selected when is_list(selected) -> {:ok, Enum.reverse(selected)}
      error -> error
    end
  end

  # Tail paths have already been read. For their loaded nodes, visit only
  # qualifying unread siblings; the fold handles the loaded leaf values.
  defp matching_child(%{values: _} = child, _level, _context, _predicate),
    do: {:ok, child}

  defp matching_child(%{children: children} = child, level, context, predicate) do
    with {:ok, selected} <- matching_children(children, level - 1, context, predicate),
         do: {:ok, %{child | children: selected}}
  end

  defp matching_child(%{entry: entry} = child, level, context, predicate) do
    if predicate.(entry) do
      with {:ok, loaded} <- read_child(entry, level, context),
           do: matching_child(loaded, level, context, predicate)
    else
      {:ok, child}
    end
  end

  def unread_head(tree), do: Enum.reduce(tree.children, 0, &max(unread_head_of(&1), &2))

  defp unread_head_of(%{children: children}),
    do: Enum.reduce(children, 0, &max(unread_head_of(&1), &2))

  defp unread_head_of(%{values: _values}), do: 0
  defp unread_head_of(%{entry: entry}), do: entry.highest_committed

  defp pending_children(entries), do: Enum.map(entries, &%{entry: &1})

  defp select_children(children, level, context, keys),
    do: select_children(children, level, context, keys, [])

  defp select_children(children, _level, _context, [], acc),
    do: {:ok, Enum.reverse(acc, children)}

  defp select_children([], _level, _context, _keys, acc), do: {:ok, Enum.reverse(acc)}

  defp select_children([child | rest], level, context, keys, acc) do
    {here, later} = Enum.split_while(keys, &(&1 <= child.entry.last))

    case select_child(child, level, context, here) do
      {:ok, selected} -> select_children(rest, level, context, later, [selected | acc])
      error -> error
    end
  end

  defp select_child(child, _level, _context, []), do: {:ok, child}
  defp select_child(%{values: _values} = child, 0, _context, _keys), do: {:ok, child}

  defp select_child(%{children: children} = child, level, context, keys) do
    with {:ok, children} <- select_children(children, level - 1, context, keys) do
      {:ok, %{child | children: children}}
    end
  end

  defp select_child(%{entry: entry}, level, context, keys) do
    with {:ok, child} <- read_child(entry, level, context) do
      select_child(child, level, context, keys)
    end
  end

  defp valid_checkpoint(checkpoint, stream, sequence) do
    with true <- Checkpoint.valid?(checkpoint),
         %{
           stream: ^stream,
           sequence: ^sequence,
           cursor: {^sequence, false, []},
           seen: %{^sequence => witness} = seen
         }
         when map_size(seen) == 1 <- checkpoint do
      {:ok, witness}
    else
      _ -> :invalid
    end
  end

  defp unique_values?(:artifact, _values), do: true
  defp unique_values?(_kind, values), do: MapSet.size(MapSet.new(values)) == length(values)

  defp read_children(entries, level, context, remaining) do
    case Enum.reduce_while(entries, {:ok, [], remaining}, fn %{entry: entry}, {:ok, acc, left} ->
           case read_full_child(entry, level, context, left) do
             {:ok, child, left} -> {:cont, {:ok, [child | acc], left}}
             error -> {:halt, error}
           end
         end) do
      {:ok, children, left} -> {:ok, Enum.reverse(children), left}
      error -> error
    end
  end

  defp read_full_child(_entry, _level, _context, 0), do: :limit

  defp read_full_child(entry, level, context, remaining) do
    left = if remaining == :unlimited, do: remaining, else: remaining - 1

    case read_child(entry, level, context) do
      {:ok, %{children: children} = child} ->
        with {:ok, children, left} <- read_children(children, level - 1, context, left),
             do: {:ok, %{child | children: children}, left}

      {:ok, child} ->
        {:ok, child, left}

      error ->
        error
    end
  end

  defp read_child(entry, level, context) do
    version = child_version(context.kind, entry.index)

    with true <- eligible_reference?(entry, context),
         {:ok, %{fold_version: ^version} = checkpoint} <-
           Store.read(context.store, :read_checkpoint, [context.stream, entry.sequence, version]),
         {:ok, witness} <- valid_checkpoint(checkpoint, context.stream, entry.sequence),
         true <- entry.sequence != context.root_sequence or witness == context.witness,
         true <- Codec.hash(checkpoint.model) == entry.digest do
      if level == 0 do
        read_chunk(checkpoint.model, entry, context)
      else
        read_node(checkpoint.model, entry, level - 1, context)
      end
    else
      {:ok, :absent} ->
        case Store.read(context.store, :head, [context.stream]) do
          {:ok, %{low_water: low}} when low > entry.sequence -> :retained
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

  defp eligible_reference?(entry, context) do
    entry.sequence >= context.floor and
      (not context.anchor or
         (entry.sequence == context.root_sequence and entry.index >= @first_anchor_child))
  end

  defp read_node(model, entry, level, context) do
    with {:ok, node} <- decode_node(model),
         true <-
           node.kind == context.kind and node.level == level and
             node.sequence == entry.sequence and node.count == 0 and node.head_version == 0 and
             node.fanout == context.fanout and node.chunk_records == context.chunk_records,
         true <- partitions?(node.entries, entry.first, entry.last),
         true <- same_summary?(entry, summarize(context.kind, node.entries)) do
      case Enum.find(node.entries, &(not eligible_reference?(&1, context))) do
        nil ->
          {:ok, %{entry: entry, children: pending_children(node.entries), level: level}}

        %{sequence: sequence} when not context.anchor and sequence < context.floor ->
          :pruned_child

        _ ->
          :invalid
      end
    else
      _ -> :invalid
    end
  end

  defp read_chunk(model, entry, context) do
    with {:ok, data} <- Jason.decode(model),
         %{"v" => @format, "tenant" => tenant, "first" => first, "last" => last} <- data,
         true <- tenant == context.scope.tenant and first == entry.first and last == entry.last,
         {:ok, values} <- chunk_values(context, data, first, last),
         true <- same_summary?(entry, summarize_chunk(context.kind, values)) do
      {:ok, %{entry: entry, values: values}}
    else
      _ -> :invalid
    end
  end

  defp chunk_values(%{kind: :artifact} = context, data, first, last) do
    with %{"artifact_id" => id, "versions" => versions} when map_size(data) == 6 <- data,
         true <-
           id == context.scope.artifact_id and is_list(versions) and
             length(versions) == last - first + 1 and length(versions) <= context.chunk_records do
      versions
      |> Enum.with_index(first)
      |> Enum.reduce_while([], fn {value, version}, acc ->
        case decode_version(context.scope, version, value) do
          {:ok, decoded} -> {:cont, [decoded | acc]}
          :invalid -> {:halt, :invalid}
        end
      end)
      |> case do
        decoded when is_list(decoded) -> {:ok, Enum.reverse(decoded)}
        :invalid -> :invalid
      end
    else
      _ -> :invalid
    end
  end

  defp chunk_values(%{kind: :position, chunk_records: limit}, data, first, last) do
    with %{"ids" => ids} when map_size(data) == 5 and is_list(ids) <- data,
         true <-
           length(ids) == last - first + 1 and length(ids) <= limit and
             Enum.all?(ids, &Record.segment?/1) do
      {:ok, ids}
    else
      _ -> :invalid
    end
  end

  defp chunk_values(%{kind: :membership, chunk_records: limit}, data, first, last) do
    with %{"ids" => [_ | _] = ids} when map_size(data) == 5 <- data,
         true <- Enum.all?(ids, &Record.segment?/1) do
      keys = Enum.map(ids, &{bucket_key(&1), &1})

      if keys == Enum.sort(keys) and Enum.all?(keys, fn {key, _} -> key in first..last end) and
           MapSet.size(MapSet.new(keys, &elem(&1, 0))) <= limit,
         do: {:ok, ids},
         else: :invalid
    else
      _ -> :invalid
    end
  end

  defp decode_version(scope, version, %{"r" => data, "c" => committed, "x" => at} = value)
       when map_size(value) == 3 and is_boolean(committed) do
    with {:record, %{version: ^version} = record} <- Record.checkpoint_record(data),
         true <- record.tenant == scope.tenant and record.artifact_id == scope.artifact_id,
         true <- valid_committed_flag?(record.state, committed),
         true <-
           is_nil(at) or
             (record.state == :deleted and Record.stamp?(at) and at >= record.state_at) do
      {:ok, %{record: record, committed: committed, absent_at: at}}
    else
      _ -> :invalid
    end
  end

  defp decode_version(_scope, _version, _value), do: :invalid

  defp valid_committed_flag?(:staging, flag), do: not flag
  defp valid_committed_flag?(:committed, flag), do: flag
  defp valid_committed_flag?(:deleted, _flag), do: true

  defp values(%{values: values}), do: values
  defp values(%{children: children}), do: Enum.flat_map(children, &values/1)
  defp values(%{entry: _entry}), do: []

  @summary_fields [:highest_committed, :pending_cleanup, :live_count, :min_staging_at, :min_expiry]
  defp same_summary?(entry, summary), do: Map.take(entry, @summary_fields) == summary

  defp summarize(:artifact, entries) do
    Enum.reduce(entries, empty_summary(:artifact), fn entry, acc ->
      %{
        highest_committed: max(entry.highest_committed, acc.highest_committed),
        pending_cleanup: entry.pending_cleanup + acc.pending_cleanup,
        live_count: entry.live_count + acc.live_count,
        min_staging_at: min(entry.min_staging_at, acc.min_staging_at),
        min_expiry: min(entry.min_expiry, acc.min_expiry)
      }
    end)
  end

  defp summarize(kind, _entries), do: empty_summary(kind)

  defp summarize_chunk(:artifact, versions) do
    versions
    |> Enum.map(fn %{record: record, absent_at: at} ->
      deleted? = record.state == :deleted

      %{
        highest_committed: if(record.state == :committed, do: record.version, else: 0),
        pending_cleanup: if(deleted? and is_nil(at), do: 1, else: 0),
        live_count: if(deleted?, do: 0, else: 1),
        min_staging_at: if(record.state == :staging, do: record.state_at, else: @u64_max),
        min_expiry:
          if(deleted?,
            do: @u64_max,
            else:
              min(
                stamp(record.access_expires_at_unix_ms),
                stamp(record.retain_until_unix_ms)
              )
          )
      }
    end)
    |> then(&summarize(:artifact, &1))
  end

  defp summarize_chunk(kind, _values), do: empty_summary(kind)
  defp stamp(:never), do: @u64_max
  defp stamp(at), do: at

  defp empty_summary(kind) do
    minimum = if kind == :artifact, do: @u64_max, else: 0

    %{
      highest_committed: 0,
      pending_cleanup: 0,
      live_count: 0,
      min_staging_at: minimum,
      min_expiry: minimum
    }
  end

  def reusable_layout?(art, stream, trees) do
    fanout = effective_fanout(art, model_budget(stream, art.limits))

    Enum.all?(trees, fn
      nil -> true
      %{node: node} -> node.fanout <= fanout and node.chunk_records <= art.checkpoint_chunk_records
    end)
  end

  defp effective_fanout(art, budget),
    do: min(art.checkpoint_fanout, div(budget - @header_bytes, @entry_bytes))

  # Items are in artifact-version, position, or membership-key order.
  # The writer reuses old child entries verbatim when no update reaches them.
  def write(art, stream, scope, kind, sequence, witness, items, previous, updates, count \\ nil) do
    count = count || length(items)
    family = if previous, do: :incremental, else: :anchor
    budget = model_budget(stream, art.limits)

    {fanout, chunk_records} =
      if previous do
        {previous.node.fanout, previous.node.chunk_records}
      else
        {effective_fanout(art, budget), art.checkpoint_chunk_records}
      end

    context = %{
      store: art.store,
      limits: art.limits,
      stream: stream,
      scope: scope,
      kind: kind,
      sequence: sequence,
      witness: witness,
      budget: budget,
      fanout: fanout,
      chunk_records: chunk_records,
      family: family,
      next_index: if(family == :anchor, do: @first_anchor_child, else: 1),
      last_index: if(family == :anchor, do: @anchor_offset - 1, else: @first_anchor_child - 1),
      chunks_written: 0,
      nodes_written: 0
    }

    result =
      cond do
        fanout < 2 or count == 0 ->
          {:error, :checkpoint_too_large, context}

        previous ->
          with {:ok, children, context} <-
                 rewrite(previous.children, previous.node.level, updates, context) do
            write_root(children, previous.node.level, count, context)
          end

        true ->
          {first, last} = range(kind, length(items))

          with {:ok, children, context} <- write_leaves(items, first, last, context) do
            write_root(children, 0, length(items), context)
          end
      end

    case result do
      {:ok, outcome, tree, context} ->
        {:ok, outcome, tree, stats(context, tree.node.level + 1)}

      {:error, reason, context} ->
        depth = if previous, do: previous.node.level + 1, else: 0
        {:error, reason, stats(context, depth)}
    end
  end

  defp stats(context, depth),
    do: %{
      chunks_written: context.chunks_written,
      nodes_written: context.nodes_written,
      depth: depth
    }

  defp write_root(_children, level, _count, context) when level > 255,
    do: {:error, :tree_too_deep, context}

  defp write_root(children, level, count, context) do
    if length(children) <= context.fanout do
      node = node(children, level, count, context)
      version = root_version(context.kind, context.family)

      with {:ok, model} <- encode_node(node) do
        case put_model(context, version, model) do
          {:committed, _} ->
            tree = %{
              node: node,
              children: children,
              sequence: context.sequence,
              witness: context.witness,
              values: Enum.flat_map(children, &values/1)
            }

            {:ok, :written, tree, %{context | nodes_written: context.nodes_written + 1}}

          {:conflict, _} ->
            {:ok, :exists, %{node: node}, context}

          error ->
            {:error, write_error(error), context}
        end
      else
        {:error, reason} -> {:error, reason, context}
      end
    else
      if level == 255 do
        {:error, :tree_too_deep, context}
      else
        with {:ok, parents, context} <- write_nodes(children, level, context) do
          write_root(parents, level + 1, count, context)
        end
      end
    end
  end

  defp node(children, level, count, context) do
    entries = Enum.map(children, & &1.entry)
    highest = if count == 0, do: 0, else: summarize(context.kind, entries).highest_committed

    %{
      kind: context.kind,
      level: level,
      sequence: context.sequence,
      count: count,
      head_version: highest,
      chunk_records: context.chunk_records,
      fanout: context.fanout,
      entries: entries
    }
  end

  defp write_nodes(children, level, context) do
    children
    |> Enum.chunk_every(context.fanout)
    |> map_write(context, fn group, context ->
      node = node(group, level, 0, context)
      first = hd(node.entries).first
      last = List.last(node.entries).last

      with {:ok, model} <- encode_node(node),
           summary = summarize(context.kind, node.entries),
           {:ok, entry, context} <- write_child(model, first, last, summary, :node, context) do
        {:ok, %{entry: entry, level: level, children: group}, context}
      else
        {:error, reason} -> {:error, reason, context}
        error -> error
      end
    end)
  end

  defp write_child(_model, _first, _last, _summary, _type, context)
       when context.next_index > context.last_index,
       do: {:error, :checkpoint_capacity, context}

  defp write_child(model, first, last, summary, type, context) do
    index = context.next_index
    version = child_version(context.kind, index)
    digest = Codec.hash(model)

    entry =
      Map.merge(summary, %{
        first: first,
        last: last,
        sequence: context.sequence,
        index: index,
        digest: digest
      })

    case put_model(context, version, model) do
      {:committed, _} ->
        counter = if type == :chunk, do: :chunks_written, else: :nodes_written
        next = Map.update!(context, counter, &(&1 + 1))
        {:ok, entry, %{next | next_index: index + 1}}

      {:conflict, _} ->
        case Store.read(context.store, :read_checkpoint, [context.stream, context.sequence, version]) do
          {:ok, %{fold_version: ^version} = existing} ->
            if valid_checkpoint(existing, context.stream, context.sequence) ==
                 {:ok, context.witness} and
                 Codec.hash(existing.model) == digest do
              {:ok, entry, %{context | next_index: index + 1}}
            else
              {:error, :checkpoint_conflict, context}
            end

          _ ->
            {:error, :checkpoint_conflict, context}
        end

      error ->
        {:error, write_error(error), context}
    end
  end

  defp put_model(context, version, model) do
    state = %{
      model: model,
      cursor: {context.sequence, false, []},
      seen: %{context.sequence => context.witness}
    }

    Checkpoint.take({context.store, state, context.limits}, context.stream, version, & &1)
  end

  defp write_error({:rejected, reason}), do: reason
  defp write_error({:error, :malformed}), do: :malformed
  defp write_error(_), do: :store_unavailable

  defp map_write(items, context, write) do
    items
    |> Enum.reduce_while({:ok, [], context}, fn item, {:ok, acc, context} ->
      case write.(item, context) do
        {:ok, value, context} -> {:cont, {:ok, [value | acc], context}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, items, context} -> {:ok, Enum.reverse(items), context}
      error -> error
    end
  end

  def artifact_items(folded) do
    folded.versions
    |> Enum.map(fn {version, record} ->
      {version,
       %{
         record: record,
         committed: MapSet.member?(folded.committed, version),
         absent_at: Map.get(folded.absent_at, version)
       }}
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  def position_items(ids, offset \\ 0),
    do: ids |> Enum.with_index(offset + 1) |> Enum.map(fn {id, pos} -> {pos, id} end)

  def membership_items(ids), do: Enum.sort(Enum.map(ids, &{bucket_key(&1), &1}))

  defp rewrite(children, level, updates, context),
    do: rewrite(children, level, updates, context, [])

  defp rewrite([], _level, [], context, acc),
    do: {:ok, acc |> Enum.reverse() |> Enum.concat(), context}

  defp rewrite(children, _level, [], context, acc),
    do: {:ok, Enum.concat(Enum.reverse(acc, [children])), context}

  defp rewrite([child | rest], level, updates, context, acc) do
    {here, later} =
      if rest == [],
        do: {updates, []},
        else: Enum.split_while(updates, fn {key, _} -> key <= child.entry.last end)

    case rewrite_child(child, level, here, context) do
      {:ok, changed, context} -> rewrite(rest, level, later, context, [changed | acc])
      error -> error
    end
  end

  defp rewrite_child(child, _level, [], context), do: {:ok, [child], context}

  defp rewrite_child(child, 0, updates, context) do
    first = child.entry.first

    {items, last} =
      if context.kind == :membership do
        {Enum.sort(Enum.map(child.values, &{bucket_key(&1), &1}) ++ updates), child.entry.last}
      else
        items =
          child.values
          |> Enum.with_index(first)
          |> Map.new(fn {value, pos} -> {pos, value} end)
          |> Map.merge(Map.new(updates))
          |> Enum.sort_by(&elem(&1, 0))

        {items, elem(List.last(items), 0)}
      end

    write_leaves(items, first, last, context)
  end

  defp rewrite_child(child, level, updates, context) do
    with {:ok, changed, context} <- rewrite(child.children, level - 1, updates, context) do
      write_nodes(changed, level - 1, context)
    end
  end

  defp write_leaves(items, first, last, context) do
    groups =
      if context.kind == :membership,
        do: Enum.chunk_by(items, &elem(&1, 0)),
        else: Enum.map(items, &[&1])

    write_leaves(groups, first, last, context, [])
  end

  defp write_leaves([], _first, _last, context, acc), do: {:ok, Enum.reverse(acc), context}

  defp write_leaves(groups, first, limit, context, acc) do
    case fitting_leaf(groups, first, limit, context) do
      nil ->
        {:error, :checkpoint_too_large, context}

      {values, last, model, rest} ->
        summary = summarize_chunk(context.kind, values)

        with {:ok, entry, context} <- write_child(model, first, last, summary, :chunk, context) do
          write_leaves(rest, last + 1, limit, context, [%{entry: entry, values: values} | acc])
        end
    end
  end

  defp fitting_leaf(groups, first, limit, context) do
    {candidates, rest} = take_groups(groups, context.chunk_records, [])

    case candidate_leaf(candidates, rest, first, limit, context) do
      {:ok, fit} ->
        fit

      :too_large ->
        smaller_leaf(candidates, rest, first, limit, context, 1, length(candidates) - 1, nil)
    end
  end

  # A colliding membership group must stay whole, even when it exceeds the
  # configured count. The model byte limit still applies to that group.
  defp take_groups([group | rest], available, groups) do
    size = length(group)

    if size <= available or groups == [],
      do: take_groups(rest, available - size, [group | groups]),
      else: {Enum.reverse(groups), [group | rest]}
  end

  defp take_groups([], _available, groups), do: {Enum.reverse(groups), []}

  defp smaller_leaf(_candidates, _rest, _first, _limit, _context, low, high, fit)
       when low > high, do: fit

  defp smaller_leaf(candidates, rest, first, limit, context, low, high, fit) do
    count = div(low + high, 2)
    {prefix, suffix} = Enum.split(candidates, count)

    case candidate_leaf(prefix, suffix ++ rest, first, limit, context) do
      {:ok, larger} ->
        smaller_leaf(candidates, rest, first, limit, context, count + 1, high, larger)

      :too_large ->
        smaller_leaf(candidates, rest, first, limit, context, low, count - 1, fit)
    end
  end

  defp candidate_leaf(groups, rest, first, limit, context) do
    last =
      case rest do
        [[{next, _} | _] | _] -> next - 1
        [] -> limit
      end

    values = Enum.flat_map(groups, fn group -> Enum.map(group, &elem(&1, 1)) end)
    model = encode_model(context.kind, context.scope, first, last, values)

    if byte_size(model) <= context.budget,
      do: {:ok, {values, last, model, rest}},
      else: :too_large
  end
end
