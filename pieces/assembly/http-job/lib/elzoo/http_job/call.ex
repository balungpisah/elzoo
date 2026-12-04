# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.HttpJob.Call do
  @moduledoc false
  # A separate bounded Task.Supervisor per owner/runner. The call runs through
  # runtime/bounded-call under the given supervisor: it leaves no reply, :DOWN
  # or :EXIT message in the caller, a killed call is :call_failed, the caller's
  # death stops the call, and the child's slot is free when run/3 returns (once
  # the supervisor answers within bounded-call's cleanup bound) (ELZ-274). A
  # timeout cannot undo an already queued owner operation.
  def run(supervisor, timeout, fun) do
    wrapped = fn ->
      try do
        {:value, fun.()}
      rescue
        _ -> :fault
      catch
        _, _ -> :fault
      end
    end

    case Elzoo.BoundedCall.run(wrapped, timeout, supervisor: pool(supervisor)) do
      {:ok, {:value, value}} -> {:ok, value}
      {:ok, :fault} -> {:error, :call_failed}
      {:error, :crashed} -> {:error, :call_failed}
      {:error, :timeout} -> {:error, :call_timeout}
      {:error, :not_started} -> {:error, :call_unavailable}
    end
  rescue
    _ -> {:error, :call_unavailable}
  catch
    _, _ -> {:error, :call_unavailable}
  end

  # The configured supervisor as given. The name :owner goes as {:owner, node()}, which
  # bounded-call resolves on this node to the process registered as :owner and refuses as
  # not started when none is, so it never selects bounded-call's :owner mode (which could run
  # the call outside this pool) and never looks up any other name.
  defp pool(:owner), do: {:owner, node()}
  defp pool(supervisor), do: supervisor
end
