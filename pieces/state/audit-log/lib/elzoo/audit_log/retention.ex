# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AuditLog.Retention do
  @moduledoc """
  Explicit, dated retention rule. `%{keep_days: 1..36_500, effective_from: Date}`: from
  `effective_from` (UTC date, inclusive) on, an audit transaction whose `inserted_at` lies more
  than `keep_days` days before `now` is past the rule; before `effective_from` nothing is.

  `expired?/3` is the pure decision; `expired/5` is the caller-invoked query that **selects**
  transaction IDs past the rule. Nothing here deletes, schedules or runs a job; deletion is the
  consumer's, under the audit owner role.
  """
  alias Ecto.Adapters.SQL

  @max_days 36_500

  def validate(%{keep_days: days, effective_from: %Date{calendar: Calendar.ISO} = from} = rule)
      when map_size(rule) == 2 and is_integer(days) and days >= 1 and days <= @max_days do
    if valid_date?(from),
      do: {:ok, %{keep_days: days, effective_from: from}},
      else: {:error, :invalid_rule}
  end

  def validate(_), do: {:error, :invalid_rule}

  @doc "Cutoff instant (naive UTC) or `:not_in_force` before the rule's date."
  def cutoff(rule, %DateTime{calendar: Calendar.ISO} = now) do
    with {:ok, rule} <- validate(rule),
         true <- valid_datetime?(now) do
      compute_cutoff(rule, now)
    else
      _ -> {:error, :invalid_rule}
    end
  end

  def cutoff(_, _), do: {:error, :invalid_rule}

  defp valid_date?(%Date{year: y, month: m, day: d, calendar: Calendar.ISO})
       when is_integer(y) and is_integer(m) and is_integer(d) do
    match?({:ok, _}, Date.new(y, m, d))
  end

  defp valid_date?(_), do: false

  defp valid_datetime?(%DateTime{
         year: y,
         month: m,
         day: d,
         hour: h,
         minute: min,
         second: s,
         microsecond: {us, prec},
         utc_offset: utc_off,
         std_offset: std_off,
         time_zone: tz,
         zone_abbr: abbr,
         calendar: Calendar.ISO
       })
       when is_integer(y) and is_integer(m) and is_integer(d) and
              is_integer(h) and is_integer(min) and is_integer(s) and
              is_integer(us) and us >= 0 and us <= 999_999 and
              is_integer(prec) and prec in 0..6 and
              is_integer(utc_off) and utc_off in -43_200..50_400 and
              is_integer(std_off) and std_off in -43_200..43_200 and
              is_binary(tz) and byte_size(tz) > 0 and
              is_binary(abbr) and byte_size(abbr) > 0 and
              (tz != "Etc/UTC" or (utc_off == 0 and std_off == 0)) do
    match?({:ok, _}, Date.new(y, m, d)) and
      match?({:ok, _}, Time.new(h, min, s, {us, prec}))
  end

  defp valid_datetime?(_), do: false

  defp compute_cutoff(rule, %DateTime{calendar: Calendar.ISO} = now) do
    case DateTime.shift_zone(now, "Etc/UTC") do
      {:ok, utc} ->
        if Date.compare(DateTime.to_date(utc), rule.effective_from) == :lt,
          do: {:ok, :not_in_force},
          else: {:ok, utc |> DateTime.add(-rule.keep_days * 86_400, :second) |> DateTime.to_naive()}

      _ ->
        {:error, :invalid_rule}
    end
  rescue
    _ -> {:error, :invalid_rule}
  end

  @doc "Pure: is an audit transaction inserted at `inserted_at` (naive UTC) past the rule at `now`?"
  def expired?(rule, %NaiveDateTime{} = inserted_at, now) do
    if valid_naive_datetime?(inserted_at) do
      case cutoff(rule, now) do
        {:ok, :not_in_force} -> {:ok, false}
        {:ok, cutoff} -> {:ok, NaiveDateTime.compare(inserted_at, cutoff) == :lt}
        error -> error
      end
    else
      {:error, :invalid_option}
    end
  end

  def expired?(_, _, _), do: {:error, :invalid_option}

  defp valid_naive_datetime?(%NaiveDateTime{
         calendar: Calendar.ISO,
         year: y,
         month: m,
         day: d,
         hour: h,
         minute: min,
         second: s,
         microsecond: {us, p}
       })
       when is_integer(y) and is_integer(m) and is_integer(d) and is_integer(h) and
              is_integer(min) and is_integer(s) and is_integer(us) and is_integer(p) and
              p in 0..6 do
    NaiveDateTime.new(y, m, d, h, min, s, {us, p}) ==
      {:ok,
       %NaiveDateTime{
         calendar: Calendar.ISO,
         year: y,
         month: m,
         day: d,
         hour: h,
         minute: min,
         second: s,
         microsecond: {us, p}
       }}
  end

  defp valid_naive_datetime?(_), do: false

  @doc """
  Selects up to `limit` (1..10_000) audit transaction IDs past the rule, oldest first. Needs the
  same reader privileges as `Elzoo.AuditLog.read/3`.
  """
  def expired(repo, carbonite_prefix, rule, %DateTime{} = now, limit)
      when is_integer(limit) and limit in 1..10_000 do
    with :ok <- Elzoo.AuditLog.identifier(carbonite_prefix),
         {:ok, cutoff} <- cutoff(rule, now) do
      if cutoff == :not_in_force do
        {:ok, []}
      else
        rows =
          SQL.query!(
            repo,
            "SELECT id FROM #{carbonite_prefix}.transactions WHERE inserted_at < $1 ORDER BY id LIMIT $2",
            [cutoff, limit],
            log: false
          ).rows

        {:ok, Enum.map(rows, &hd/1)}
      end
    end
  rescue
    error in Postgrex.Error ->
      Elzoo.AuditLog.privilege_or_unavailable(error)

    _ in DBConnection.ConnectionError ->
      {:error, :unavailable}

    e in [RuntimeError, ArgumentError] ->
      if Elzoo.AuditLog.repo_unavailable_error?(repo, e, __STACKTRACE__),
        do: {:error, :unavailable},
        else: reraise(e, __STACKTRACE__)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def expired(_, _, _, _, _), do: {:error, :invalid_option}
end
