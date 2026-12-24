# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ProviderStream.Refusal do
  @moduledoc """
  What the provider answered to a refused call, handed once to `on_refusal`.

  `headers` is the list of `{name, value}` in the order received, names in
  lowercase and duplicates kept, without trailers. `body` is the raw bytes
  received, at most `max_error_body_bytes`. `body_state` is `:complete` (the
  end of the response was received within the limit, and its framing shows that
  the body is whole), `:cut` (this Piece stopped at the limit, or did not read a
  body with a content encoding) or `:interrupted` (anything else: a timeout, a
  transport failure, or an end that does not show a whole body). `attempt_id` is the
  caller's own value. Headers, body and `attempt_id` are left out of `inspect/1`.
  """
  @derive {Inspect, only: [:status, :body_state]}
  defstruct [:attempt_id, :status, :headers, :body, :body_state]
end
