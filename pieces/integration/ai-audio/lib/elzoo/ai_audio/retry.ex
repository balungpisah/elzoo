# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Retry do
  @moduledoc """
  Bounded retries through the ready `delivery/retry-timeout` policy
  (`Elzoo.RetryTimeout.next/4`), applied by the host between EffectIntent
  commands; this wrapper retains the audio failure mapping while the neutral
  Piece owns the decision, backoff and deadline; the Runner is not used,
  because the intent owner is the dispatch authority.

  `next(policy, attempts_made, result, opts)` takes the outcome of the latest
  attempt (`:completed`, a failure tag or a public refusal reason) and returns:

  - `{:retry, delay_ms}`: only for a retryable **attested no-send** result
    (`credentials_unavailable`, `input_unavailable`); the host then issues `:rearm` and `:dispatch`
    after the delay;
  - `{:stop, decision}` otherwise, with `decision` one of `:settle`,
    `:permanent`, `:exhausted`, `:unresolved` or `:deadline`.

  `throttled` and `overloaded` are `failed/dispatched/retryable`: under the default `:redispatch_forbidden` mode they decide
  `:unresolved` and are never redispatched here. A caller that retries one
  does so explicitly with a ground of its own, for example a new logical
  request reference (a new intent), accepting that the first request may have
  been processed. `unknown` outcomes are never retried. A
  `:redispatch_idempotent` policy does not change this: a dispatched result
  decides `:unresolved` here because no provider supplies a replay-safe ground.
  `opts` takes
  `now_ms` and `deadline_ms`; a delay that would end at or after the deadline
  stops with `:deadline`.
  """
  alias Elzoo.AiAudio.Outcome

  def next(policy, attempts, result, opts \\ []) do
    with {:ok, envelope} <- envelope(result) do
      Elzoo.RetryTimeout.next(policy, attempts, envelope, opts)
    end
  end

  defp envelope(:completed),
    do:
      {:ok,
       Map.merge(base("completed", "dispatched", nil), %{
         "value" => %{},
         "value_schema_id" => "elzoo/ai-audio-completion",
         "value_schema_version" => 1
       })}

  defp envelope(:invalid_request), do: envelope(:provider_invalid_request)
  defp envelope(:too_large), do: envelope(:provider_too_large)

  defp envelope(tag) do
    case Outcome.delivery(tag) do
      {:ok, {outcome, dispatch, class}} -> {:ok, base(outcome, dispatch, class)}
      _ -> {:error, :invalid_result}
    end
  end

  defp base(outcome, dispatch, class) do
    %{
      "version" => 1,
      "message_id" => "retry-decision",
      "correlation_id" => "retry-decision",
      "outcome" => outcome,
      "dispatch" => dispatch
    }
    |> then(&if(class, do: Map.put(&1, "error_class", class), else: &1))
  end
end
