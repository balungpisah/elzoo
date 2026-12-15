# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcess.Provider do
  @moduledoc """
  Starts the erlexec provider application when it is not running yet.

  erlexec's port program refuses to run as root unless it is given an effective user. When the
  VM's effective user id is 0 (observed with the host `id -u` utility) and the consumer has not
  configured erlexec's `root`/`user` application environment, this module sets `root: true` and
  `user: provider_user` (default `"nobody"`), so the port program and every child run as that
  unprivileged user. erlexec also requires `SHELL` in the environment; when it is unset this
  module sets it to `/bin/sh` for the VM. A consumer that starts erlexec itself (its own
  application tree and configuration) is used as is.
  """

  @id_paths ["/usr/bin/id", "/bin/id"]
  @proc_status_path "/proc/self/status"

  @doc "`:ok` when the provider runs, else `{:error, {:provider_start_failed, reason}}`."
  def ensure_started(provider_user \\ "nobody") when is_binary(provider_user) do
    if is_pid(Process.whereis(:exec)) do
      :ok
    else
      with :ok <- load(),
           :ok <- configure(provider_user) do
        case Application.ensure_all_started(:erlexec) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:provider_start_failed, reason}}
        end
      end
    end
  end

  @doc """
  True when the VM's effective user id is 0 (or when root detection cannot run, failing closed).
  Checks `/proc/self/status` (`Uid:`) first and falls back to fixed `/usr/bin/id` and `/bin/id`.
  """
  def root?(opts \\ []) do
    case detect_root(opts) do
      {:ok, bool} -> bool
      {:error, :root_detection_failed} -> true
    end
  end

  @doc false
  def detect_root(opts \\ []) do
    proc_path = Keyword.get(opts, :proc_status_path, @proc_status_path)
    id_paths = Keyword.get(opts, :id_paths, @id_paths)

    case proc_effective_uid(proc_path) do
      {:ok, euid} -> {:ok, euid == 0}
      :error -> id_effective_uid(id_paths)
    end
  end

  defp proc_effective_uid(path) when is_binary(path) do
    case File.read(path) do
      {:ok, content} -> parse_proc_status_euid(content)
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp proc_effective_uid(_), do: :error

  defp parse_proc_status_euid(content) do
    content
    |> String.split("\n")
    |> Enum.find_value(:error, fn line ->
      case line do
        <<"Uid:", rest::binary>> ->
          case String.split(rest) do
            [_real, effective | _] ->
              case Integer.parse(effective) do
                {uid, ""} when uid >= 0 -> {:ok, uid}
                _ -> :error
              end

            _ ->
              :error
          end

        _ ->
          nil
      end
    end)
  end

  defp id_effective_uid(paths) when is_list(paths) do
    Enum.reduce_while(paths, {:error, :root_detection_failed}, fn path, acc ->
      if is_binary(path) and Path.type(path) == :absolute and executable_file?(path) do
        case run_id(path) do
          {:ok, bool} -> {:halt, {:ok, bool}}
          :error -> {:cont, acc}
        end
      else
        {:cont, acc}
      end
    end)
  end

  defp id_effective_uid(_), do: {:error, :root_detection_failed}

  defp run_id(path) do
    case System.cmd(path, ["-u"], stderr_to_stdout: true) do
      {out, 0} ->
        case Integer.parse(String.trim(out)) do
          {uid, ""} when uid >= 0 -> {:ok, uid == 0}
          _ -> :error
        end

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp load do
    case Application.load(:erlexec) do
      :ok -> :ok
      {:error, {:already_loaded, :erlexec}} -> :ok
      {:error, reason} -> {:error, {:provider_start_failed, reason}}
    end
  end

  defp configure(provider_user) do
    if System.get_env("SHELL") in [nil, ""], do: System.put_env("SHELL", "/bin/sh")

    unconfigured? =
      Application.get_env(:erlexec, :root) in [nil, false] and
        Application.get_env(:erlexec, :user) in [nil, ""]

    if unconfigured? do
      case detect_root() do
        {:ok, true} ->
          Application.put_env(:erlexec, :root, true)
          Application.put_env(:erlexec, :user, String.to_charlist(provider_user))
          :ok

        {:ok, false} ->
          :ok

        {:error, reason} ->
          {:error, {:provider_start_failed, reason}}
      end
    else
      :ok
    end
  end
end
