# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.Result do
  @moduledoc """
  Request validation, the Adapter result schema and its mapping to the core/envelope
  delivery result. The shared delivery-result map gains no key; the Adapter result is
  returned alongside it as the paired sidecar.
  """
  import Bitwise

  @spec_keys ~w(executable args cwd env)a
  @opt_keys ~w(deadline_unix_ms max_run_ms request await_ms)a
  @max_args_count 256
  @max_args_bytes 65_536
  @max_env_inherit_count 128
  @max_env_set_count 128
  @max_env_bytes 65_536

  @doc "Validate spec and options; returns `{:ok, request}` or `{:error, {:invalid_spec, field}}`."
  def validate_request(spec, opts) do
    with true <- (is_map(spec) and not is_struct(spec)) || {:error, {:invalid_spec, :spec}},
         true <- Map.keys(spec) -- @spec_keys == [] || {:error, {:invalid_spec, :spec}},
         true <- (is_list(opts) and Keyword.keyword?(opts)) || {:error, {:invalid_spec, :options}},
         true <- allowed_unique_keys?(opts, @opt_keys) || {:error, {:invalid_spec, :options}},
         {:ok, exe} <- absolute(Map.get(spec, :executable), :executable),
         {:ok, args} <- binaries(Map.get(spec, :args, []), :args),
         {:ok, cwd} <- optional_absolute(Map.get(spec, :cwd), :cwd),
         {:ok, env} <- env(Map.get(spec, :env, %{})),
         {:ok, deadline} <-
           optional_non_neg(Keyword.get(opts, :deadline_unix_ms), :deadline_unix_ms),
         {:ok, max_run} <- optional_pos(Keyword.get(opts, :max_run_ms), :max_run_ms),
         true <- (deadline != nil or max_run != nil) || {:error, {:invalid_spec, :deadline}},
         {:ok, request} <- request_fields(Keyword.get(opts, :request, %{})) do
      {:ok,
       %{
         executable: exe,
         args: args,
         cwd: cwd,
         env: env,
         deadline_unix_ms: deadline,
         max_run_ms: max_run,
         request: request
       }}
    end
  end

  defp allowed_unique_keys?(opts, allowed) do
    keys = Keyword.keys(opts)
    Enum.uniq(keys) == keys and Enum.all?(keys, &(&1 in allowed))
  end

  defp absolute(v, field) when is_binary(v) do
    if Path.type(v) == :absolute and String.valid?(v) and not String.contains?(v, "\0"),
      do: {:ok, v},
      else: {:error, {:invalid_spec, field}}
  end

  defp absolute(_, field), do: {:error, {:invalid_spec, field}}
  defp optional_absolute(nil, _), do: {:ok, nil}
  defp optional_absolute(v, field), do: absolute(v, field)

  defp binaries(list, field) when is_list(list) do
    if valid_args?(list, 0, 0),
      do: {:ok, list},
      else: {:error, {:invalid_spec, field}}
  end

  defp binaries(_, field), do: {:error, {:invalid_spec, field}}

  defp valid_args?([], _count, _bytes), do: true

  defp valid_args?([arg | rest], count, bytes)
       when is_binary(arg) and count < @max_args_count do
    next_bytes = bytes + byte_size(arg)

    if next_bytes <= @max_args_bytes and String.valid?(arg) and not String.contains?(arg, "\0"),
      do: valid_args?(rest, count + 1, next_bytes),
      else: false
  end

  defp valid_args?(_other, _count, _bytes), do: false

  defp env(%{} = env) when not is_struct(env) do
    inherit = Map.get(env, :inherit, [])
    set = Map.get(env, :set, [])
    extra = Map.keys(env) -- [:inherit, :set]

    with true <- extra == [] || {:error, {:invalid_spec, :env}},
         {:ok, inherit_bytes} <- check_inherit(inherit, 0, 0),
         :ok <- check_set(set, 0, inherit_bytes) do
      {:ok, %{inherit: inherit, set: set}}
    end
  end

  defp env(_), do: {:error, {:invalid_spec, :env}}

  defp check_inherit([], _count, bytes), do: {:ok, bytes}

  defp check_inherit([n | rest], count, bytes) when count < @max_env_inherit_count do
    if env_name?(n) and bytes + byte_size(n) <= @max_env_bytes,
      do: check_inherit(rest, count + 1, bytes + byte_size(n)),
      else: {:error, {:invalid_spec, :env}}
  end

  defp check_inherit(_other, _count, _bytes), do: {:error, {:invalid_spec, :env}}

  defp check_set([], _count, _bytes), do: :ok

  defp check_set([{n, v} = pair | rest], count, bytes) when count < @max_env_set_count do
    if name_value?(pair) and bytes + byte_size(n) + byte_size(v) <= @max_env_bytes,
      do: check_set(rest, count + 1, bytes + byte_size(n) + byte_size(v)),
      else: {:error, {:invalid_spec, :env}}
  end

  defp check_set(_other, _count, _bytes), do: {:error, {:invalid_spec, :env}}

  # One rule for the names of env.inherit and env.set: a non-empty UTF-8 name without "="
  # or NUL, so the Owner never asks the VM environment for a name it cannot hold.
  defp env_name?(n),
    do: is_binary(n) and n != "" and String.valid?(n) and not String.contains?(n, ["=", "\0"])

  defp name_value?({n, v}),
    do: env_name?(n) and is_binary(v) and String.valid?(v) and not String.contains?(v, "\0")

  defp name_value?(_), do: false

  defp optional_non_neg(nil, _), do: {:ok, nil}
  defp optional_non_neg(v, _) when is_integer(v) and v >= 0, do: {:ok, v}
  defp optional_non_neg(_, field), do: {:error, {:invalid_spec, field}}
  defp optional_pos(nil, _), do: {:ok, nil}
  defp optional_pos(v, _) when is_integer(v) and v > 0 and v <= 4_294_967_295, do: {:ok, v}
  defp optional_pos(_, field), do: {:error, {:invalid_spec, field}}

  defp request_fields(%{} = request) when not is_struct(request) do
    allowed = ~w(message_id correlation_id attempt_id)

    if Enum.all?(request, fn {k, v} -> k in allowed and is_binary(v) and v != "" end),
      do: {:ok, request},
      else: {:error, {:invalid_spec, :request}}
  end

  defp request_fields(_), do: {:error, {:invalid_spec, :request}}

  # ---- result constructors (atom-keyed maps)

  def rejected(reason) when reason in [:queue_full, :queue_timeout, :spawn_failed, :cancelled],
    do: %{status: :rejected, reason: reason}

  def expired(request), do: %{status: :expired, deadline_unix_ms: request.deadline_unix_ms}

  def completed(exit_code, output, truncated, leftovers, os_pid),
    do: %{
      status: :completed,
      exit_code: exit_code,
      output: output,
      truncated: truncated,
      leftovers: leftovers,
      os_pid: os_pid
    }

  def terminated(stage, signal, output, truncated, os_pid),
    do: %{
      status: :terminated,
      cause: :deadline,
      stage: stage,
      signal: signal,
      exit_code: nil,
      output: output,
      truncated: truncated,
      os_pid: os_pid
    }

  def unknown(reason, fields) when is_map(fields),
    do:
      Map.merge(
        %{
          status: :unknown,
          reason: reason,
          cause: nil,
          os_pid: nil,
          members: [],
          output: "",
          truncated: false,
          exit_code: nil
        },
        fields
      )

  @doc "Decode a wait(2) status as erlexec reports it: `{:exit, code}` or `{:signal, number}`."
  def decode_wait_status(status) when is_integer(status) do
    termsig = band(status, 0x7F)

    if termsig != 0 and termsig != 0x7F,
      do: {:signal, termsig},
      else: {:exit, bsr(band(status, 0xFF00), 8)}
  end

  # ---- delivery mapping

  @doc """
  `{:ok, delivery_result_map, adapter_result}` or `{:error, reason}`. `request` is a
  string-keyed map with `message_id` and optional `correlation_id`, `attempt_id`,
  `deadline_unix_ms` (the request Envelope's deadline, echoed).
  """
  def to_delivery_result(%{status: status} = result, request)
      when is_map(result) and not is_struct(result) and is_map(request) and not is_struct(request) do
    with {:ok, base} <- base(request),
         {:ok, map} <- build_delivery_map(status, result, base) do
      case Elzoo.Envelope.validate_result(map) do
        {:ok, checked} -> {:ok, checked, result}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def to_delivery_result(_result, request) when not is_map(request) or is_struct(request),
    do: {:error, :missing_message_id}

  def to_delivery_result(_result, _request), do: {:error, :invalid_result}

  defp build_delivery_map(
         :completed,
         %{exit_code: exit_code, output: output, truncated: truncated},
         base
       ) do
    {:ok,
     Map.merge(base, %{
       "outcome" => "completed",
       "dispatch" => "dispatched",
       "value" => %{
         "exit_code" => exit_code,
         "output" => output,
         "truncated" => truncated
       },
       "value_schema_id" => "elzoo/os-process-completed",
       "value_schema_version" => 1
     })}
  end

  defp build_delivery_map(:rejected, %{reason: reason}, base) do
    class =
      if reason in [:queue_full, :queue_timeout],
        do: "unavailable",
        else: "permanent"

    {:ok, failure(base, "rejected", "not_dispatched", class)}
  end

  defp build_delivery_map(:expired, _result, base),
    do: {:ok, failure(base, "timed_out", "not_dispatched", "unclassified")}

  defp build_delivery_map(:terminated, _result, base),
    do: {:ok, failure(base, "timed_out", "dispatched", "unclassified")}

  defp build_delivery_map(:unknown, _result, base),
    do: {:ok, failure(base, "unknown", "dispatched", "unclassified")}

  defp build_delivery_map(_, _, _), do: {:error, :invalid_result}

  defp base(%{} = request) when not is_struct(request) do
    case request["message_id"] do
      id when is_binary(id) and id != "" ->
        base = %{
          "version" => 1,
          "message_id" => id,
          "correlation_id" => request["correlation_id"] || id
        }

        base =
          Enum.reduce(~w(attempt_id deadline_unix_ms), base, fn key, acc ->
            case request[key] do
              nil -> acc
              v -> Map.put(acc, key, v)
            end
          end)

        {:ok, base}

      _ ->
        {:error, :missing_message_id}
    end
  end

  defp failure(base, outcome, dispatch, class),
    do: Map.merge(base, %{"outcome" => outcome, "dispatch" => dispatch, "error_class" => class})
end
