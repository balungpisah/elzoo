# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RateLimit do
  @moduledoc """
  Pure all-or-nothing admission over a caller-held state: one token from a
  per-tenant and from a per-principal bucket, and one in-flight slot from a
  global and from a per-tenant `Elzoo.Backpressure` bound, or nothing.
  """
  alias Elzoo.Backpressure

  @max_ms 9_223_372_036_854_775_807
  @enforce_keys [:tenant_rate, :principal_rate, :max_in_flight, :tenant_in_flight, :max_keys]
  @required_options Enum.sort(@enforce_keys)
  @optional_options [:tenant_max_principals]
  defstruct @enforce_keys ++
              [
                tenant_max_principals: nil,
                global: nil,
                tenants: %{},
                slots: %{},
                principals: %{},
                live: %{},
                live_total: 0,
                next: 0,
                tenant_order: nil,
                principal_order: nil,
                tenant_principal_orders: %{}
              ]

  @struct_size 17

  def new(opts) when is_list(opts) do
    raw_keys = if Keyword.keyword?(opts), do: Keyword.keys(opts), else: nil

    if raw_keys != nil and length(raw_keys) == length(Enum.uniq(raw_keys)) and
         Enum.sort(raw_keys -- @optional_options) == @required_options do
      o = Map.new(opts)
      tmp = Map.get(o, :tenant_max_principals, o.max_keys)

      if config?(
           o.tenant_rate,
           o.principal_rate,
           o.max_in_flight,
           o.tenant_in_flight,
           o.max_keys,
           tmp
         ) do
        {:ok, global} = Backpressure.new(o.max_in_flight)

        {:ok,
         struct!(
           __MODULE__,
           Map.merge(o, %{
             tenant_max_principals: tmp,
             global: global,
             tenant_order: :gb_sets.empty(),
             principal_order: :gb_sets.empty(),
             tenant_principal_orders: %{},
             live_total: 0
           })
         )}
      else
        {:error, :config}
      end
    else
      {:error, :config}
    end
  end

  def new(_), do: {:error, :config}

  def admit(s, %{tenant: t, principal: p} = key, cost, now)
      when map_size(key) == 2 and is_integer(cost) and cost >= 1 and is_integer(now) and
             now >= 0 and now <= @max_ms do
    pk = {t, p}

    if text?(t) and text?(p) and state_for_admit?(s, t, pk) and
         cost <= min(s.tenant_rate.capacity, s.principal_rate.capacity),
       do: decide(s, t, pk, cost, now),
       else: {:error, :malformed}
  end

  def admit(_, _, _, _), do: {:error, :malformed}

  def release(s, {:ticket, id, t}) when is_integer(id) and is_binary(t) do
    with true <- text?(t) and state_for_release?(s, t),
         %{^id => true} = ids <- Map.get(s.live, t) do
      {:ok, global} = Backpressure.release(s.global)
      {:ok, own} = Backpressure.release(Map.fetch!(s.slots, t))

      live =
        if map_size(ids) == 1,
          do: Map.delete(s.live, t),
          else: Map.put(s.live, t, Map.delete(ids, id))

      {:ok,
       %{
         s
         | global: global,
           slots: Map.put(s.slots, t, own),
           live: live,
           live_total: s.live_total - 1
       }}
    else
      _ -> {:error, :unknown_ticket}
    end
  end

  def release(_, _), do: {:error, :unknown_ticket}

  # Every check reads the input state; only a full pass builds the next state.
  defp decide(s, t, pk, cost, now) do
    with {:ok, drop_t} <- room_tenant(s, t, now),
         {:ok, drop_p} <- room_principal(s, t, pk, now),
         {:ok, global} <- slot(s.global, :slots),
         {:ok, own} <- slot(Map.get_lazy(s.slots, t, fn -> fresh(s) end), :tenant_slots),
         {:ok, tb} <- take(Map.get(s.tenants, t), s.tenant_rate, cost, now, :tenant_rate),
         {:ok, pb} <- take(Map.get(s.principals, pk), s.principal_rate, cost, now, :principal_rate) do
      id = s.next

      {tenants, tenant_order} =
        update_ordered(s.tenants, s.tenant_order, drop_t, t, tb)

      {principals, principal_order, tpo} =
        update_principal_ordered(
          s.principals,
          s.principal_order,
          s.tenant_principal_orders,
          drop_p,
          pk,
          pb
        )

      {:ok, {:ticket, id, t},
       %{
         s
         | global: global,
           tenants: tenants,
           slots: s.slots |> Map.delete(drop_t) |> Map.put(t, own),
           principals: principals,
           live: Map.update(s.live, t, %{id => true}, &Map.put(&1, id, true)),
           live_total: s.live_total + 1,
           next: id + 1,
           tenant_order: tenant_order,
           principal_order: principal_order,
           tenant_principal_orders: tpo
       }}
    else
      {:refused, reason} -> {:refused, reason, nil, s}
      {:refused, reason, retry} -> {:refused, reason, retry, s}
      {:error, :malformed} -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp room_tenant(s, t, now) do
    if Map.has_key?(s.tenants, t) or map_size(s.tenants) < s.max_keys do
      {:ok, nil}
    else
      find_idle(:gb_sets.iterator(s.tenant_order), s.tenants, & &1, s.tenant_rate, s, now)
    end
  end

  defp room_principal(s, t, pk, now) do
    cond do
      Map.has_key?(s.principals, pk) ->
        {:ok, nil}

      tenant_principal_full?(s, t) ->
        case Map.get(s.tenant_principal_orders, t) do
          t_order when is_tuple(t_order) and tuple_size(t_order) == 2 ->
            find_idle(
              :gb_sets.iterator(t_order),
              s.principals,
              &elem(&1, 0),
              s.principal_rate,
              s,
              now
            )

          _ ->
            {:error, :malformed}
        end

      map_size(s.principals) < s.max_keys ->
        {:ok, nil}

      true ->
        find_idle(
          :gb_sets.iterator(s.principal_order),
          s.principals,
          &elem(&1, 0),
          s.principal_rate,
          s,
          now
        )
    end
  end

  defp tenant_principal_full?(s, t) do
    case Map.get(s.tenant_principal_orders, t) do
      nil -> false
      t_order -> :gb_sets.size(t_order) >= s.tenant_max_principals
    end
  end

  # Walks the :gb_sets ordered index ascending by {last_ms, key}, yielding the
  # oldest idle bucket (full at now, tenant has no live ticket).
  defp find_idle(iter, buckets, tenant_of, rate, s, now) do
    case :gb_sets.next(iter) do
      :none ->
        {:refused, :keys}

      {{last, k}, next_iter} when is_integer(last) ->
        case Map.fetch(buckets, k) do
          {:ok, b} ->
            if bucket?(b, rate) do
              if not Map.has_key?(s.live, tenant_of.(k)) and
                   elem(refill(b, rate, now), 0) == rate.capacity do
                {:ok, k}
              else
                find_idle(next_iter, buckets, tenant_of, rate, s, now)
              end
            else
              {:error, :malformed}
            end

          :error ->
            {:error, :malformed}
        end

      _ ->
        {:error, :malformed}
    end
  end

  defp update_ordered(buckets, order, drop_key, key, {_tokens, new_last} = new_bucket) do
    {buckets, order} =
      if drop_key != nil do
        {_, drop_last} = Map.fetch!(buckets, drop_key)
        {Map.delete(buckets, drop_key), :gb_sets.delete({drop_last, drop_key}, order)}
      else
        {buckets, order}
      end

    order =
      case Map.get(buckets, key) do
        nil ->
          :gb_sets.add({new_last, key}, order)

        {_, ^new_last} ->
          order

        {_, old_last} ->
          order = :gb_sets.delete({old_last, key}, order)
          :gb_sets.add({new_last, key}, order)
      end

    {Map.put(buckets, key, new_bucket), order}
  end

  defp update_principal_ordered(principals, order, tpo, drop_pk, {t, _} = pk, {_, new_last} = pb) do
    {principals, order, tpo} =
      if drop_pk != nil do
        {drop_t, _} = drop_pk
        {_, drop_last} = Map.fetch!(principals, drop_pk)
        order = :gb_sets.delete({drop_last, drop_pk}, order)
        tpo = delete_tenant_principal_order(tpo, drop_t, {drop_last, drop_pk})
        {Map.delete(principals, drop_pk), order, tpo}
      else
        {principals, order, tpo}
      end

    {order, tpo} =
      case Map.get(principals, pk) do
        nil ->
          entry = {new_last, pk}
          {:gb_sets.add(entry, order), add_tenant_principal_order(tpo, t, entry)}

        {_, ^new_last} ->
          {order, tpo}

        {_, old_last} ->
          old_entry = {old_last, pk}
          new_entry = {new_last, pk}

          order = :gb_sets.delete(old_entry, order)
          order = :gb_sets.add(new_entry, order)

          tpo =
            tpo
            |> delete_tenant_principal_order(t, old_entry)
            |> add_tenant_principal_order(t, new_entry)

          {order, tpo}
      end

    {Map.put(principals, pk, pb), order, tpo}
  end

  defp add_tenant_principal_order(tpo, t, entry) do
    Map.update(tpo, t, :gb_sets.singleton(entry), &:gb_sets.add(entry, &1))
  end

  defp delete_tenant_principal_order(tpo, t, entry) do
    set = Map.fetch!(tpo, t)
    updated = :gb_sets.delete(entry, set)
    if :gb_sets.is_empty(updated), do: Map.delete(tpo, t), else: Map.put(tpo, t, updated)
  end

  defp slot(bp, reason) do
    case Backpressure.admit(bp) do
      {:ok, next, :admitted} -> {:ok, next}
      {:ok, _, :saturated} -> {:refused, reason}
    end
  end

  defp fresh(s) do
    {:ok, bp} = Backpressure.new(s.tenant_in_flight)
    bp
  end

  defp take(nil, rate, cost, now, reason), do: take({rate.capacity, now}, rate, cost, now, reason)

  defp take(bucket, rate, cost, now, reason) do
    {tokens, last} = refill(bucket, rate, now)

    if tokens >= cost,
      do: {:ok, {tokens - cost, last}},
      else: {:refused, reason, last + ceil_div(cost - tokens, rate.refill) * rate.interval_ms - now}
  end

  # Whole intervals only; a clock that went back adds nothing and keeps last_ms.
  defp refill({tokens, last}, %{capacity: c, refill: r, interval_ms: i}, now) when now >= last do
    k = div(now - last, i)
    {min(c, tokens + r * k), last + k * i}
  end

  defp refill(bucket, _rate, _now), do: bucket

  defp ceil_div(a, b), do: div(a + b - 1, b)

  # O(1) structural header + touched-entry validation (no full-map scan on hot path).
  defp state_for_admit?(s, t, pk) do
    header_valid?(s) and tenant_entry_valid?(s, t) and principal_entry_valid?(s, pk)
  end

  defp state_for_release?(s, t) do
    header_valid?(s) and tenant_entry_valid?(s, t)
  end

  defp header_valid?(
         %__MODULE__{
           tenant_rate: tr,
           principal_rate: pr,
           max_in_flight: m,
           tenant_in_flight: n,
           max_keys: k,
           tenant_max_principals: tmp,
           tenants: tenants,
           principals: principals,
           slots: slots,
           live: live,
           live_total: live_total,
           global: global,
           next: next,
           tenant_order: tenant_order,
           principal_order: principal_order,
           tenant_principal_orders: tpo
         } = s
       ) do
    map_size(s) == @struct_size and config?(tr, pr, m, n, k, tmp) and
      is_integer(next) and next >= 0 and
      is_integer(live_total) and live_total >= 0 and live_total <= m and
      is_map(tenants) and not is_struct(tenants) and is_map(principals) and
        not is_struct(principals) and is_map(slots) and not is_struct(slots) and is_map(live) and
        not is_struct(live) and is_map(tpo) and not is_struct(tpo) and
      map_size(tenants) <= k and map_size(principals) <= k and
      map_size(slots) == map_size(tenants) and map_size(live) <= map_size(slots) and
      gb_set_size?(tenant_order, map_size(tenants)) and
      gb_set_size?(principal_order, map_size(principals)) and
      capacity?(global, m, live_total) and
      live_total == 0 == (map_size(live) == 0)
  end

  defp header_valid?(_), do: false

  defp tenant_entry_valid?(s, t) do
    tpo_ok? =
      case Map.fetch(s.tenant_principal_orders, t) do
        :error -> true
        {:ok, t_order} -> gb_set_bounded?(t_order, 1, map_size(s.principals))
      end

    tpo_ok? and
      case {Map.fetch(s.tenants, t), Map.fetch(s.slots, t)} do
        {{:ok, tb}, {:ok, bp}} ->
          bucket?(tb, s.tenant_rate) and
            capacity?(bp, s.tenant_in_flight, held(s.live, t, s.next, s.live_total))

        {:error, :error} ->
          not Map.has_key?(s.live, t)

        _ ->
          false
      end
  end

  defp principal_entry_valid?(s, pk) do
    case Map.fetch(s.principals, pk) do
      {:ok, pb} -> bucket?(pb, s.principal_rate)
      :error -> true
    end
  end

  defp gb_set_size?({0, nil}, 0), do: true

  defp gb_set_size?({n, {{last, _key}, left, right}}, expected)
       when n === expected and n > 0 and is_integer(last) and
              (left == nil or (is_tuple(left) and tuple_size(left) == 3)) and
              (right == nil or (is_tuple(right) and tuple_size(right) == 3)),
       do: true

  defp gb_set_size?(_, _), do: false

  defp gb_set_bounded?({n, {{last, _key}, left, right}}, min_size, max_size)
       when is_integer(n) and n >= min_size and n <= max_size and is_integer(last) and
              (left == nil or (is_tuple(left) and tuple_size(left) == 3)) and
              (right == nil or (is_tuple(right) and tuple_size(right) == 3)),
       do: true

  defp gb_set_bounded?(_, _, _), do: false

  defp held(live, t, next, live_total) do
    case Map.fetch(live, t) do
      :error ->
        0

      {:ok, ids}
      when is_map(ids) and not is_struct(ids) and map_size(ids) > 0 and map_size(ids) <= live_total ->
        if Enum.all?(ids, &match?({id, true} when is_integer(id) and id >= 0 and id < next, &1)),
          do: map_size(ids)

      {:ok, _} ->
        nil
    end
  end

  # Elzoo.Backpressure documents its erased state as {:CapacityState, capacity, in_flight}.
  defp capacity?(bp, capacity, held),
    do: is_integer(held) and held <= capacity and bp === {:CapacityState, capacity, held}

  defp bucket?({tokens, last}, rate),
    do:
      is_integer(tokens) and tokens >= 0 and tokens <= rate.capacity and is_integer(last) and
        last >= 0 and last <= @max_ms

  defp bucket?(_, _), do: false

  defp config?(tr, pr, m, n, k, tmp),
    do:
      rate?(tr) and rate?(pr) and int?(m, 1, 1_000_000) and int?(n, 1, m) and
        int?(k, 1, 65_536) and int?(tmp, 1, k)

  defp rate?(%{capacity: c, refill: r, interval_ms: i} = rate),
    do:
      map_size(rate) == 3 and int?(c, 1, 1_000_000) and int?(r, 1, c) and
        int?(i, 1, 86_400_000)

  defp rate?(_), do: false

  defp int?(x, lo, hi), do: is_integer(x) and x >= lo and x <= hi

  defp text?(t),
    do: is_binary(t) and byte_size(t) in 1..128 and String.valid?(t) and printable?(t)

  # No C0 or C1 control character (U+0000-U+001F, U+007F-U+009F).
  defp printable?(<<>>), do: true

  defp printable?(<<c::utf8, rest::binary>>) when c > 0x1F and (c < 0x7F or c > 0x9F),
    do: printable?(rest)

  defp printable?(_), do: false
end
