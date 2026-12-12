# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.Provider do
  @moduledoc """
  Transcription port. Translation is pure and may run twice. Only call/2 may
  perform transport, once. Providers must redact wire terms and exchanges.
  Decoders return a transcript and reported audio seconds (or :unknown).
  """
  @callback capabilities() :: %{mime_types: [binary()]}
  @callback translate(%{raw_bytes: binary(), mime_type: binary()}, term()) ::
              {:ok, term()} | {:error, :invalid_request | :unsupported_feature}
  @callback call(term(), %{credential: binary(), receive_timeout_ms: pos_integer()}) ::
              {:ok, term()} | {:transport, atom()}
  @callback decode(term(), term()) ::
              {:ok, binary(), non_neg_integer() | :unknown} | {:failure, atom()}
  @callback classify_failure(term()) :: atom()
end
