# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.ProviderStream.Refusal do
  @moduledoc """
  What the provider answered to a refused call, handed once to `on_refusal`.

  `headers` is the list of `{name, value}` in the order received, names in
  lowercase and duplicates kept, without trailers. `body` is the raw bytes
  received, at most `max_error_body_bytes`. `body_state` is `:complete` (the
  HTTP client reported the end of the response within the limit), `:cut` (this
  Piece stopped at the limit, or did not read a body with a content encoding)
  or `:interrupted` (a timeout or a transport failure). `attempt_id` is the
  caller's own value. Headers, body and `attempt_id` are left out of `inspect/1`.
  """
  @derive {Inspect, only: [:status, :body_state]}
  defstruct [:attempt_id, :status, :headers, :body, :body_state]
end
