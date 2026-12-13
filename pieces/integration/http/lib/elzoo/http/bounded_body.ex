# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Http.BoundedBody do
  @moduledoc """
  A Req `into:` collector that keeps at most a byte cap of a response body.

  Req gives each wire chunk (after HTTP framing, before any decompression) to the
  collector. The collector keeps the chunks in an iodata list with a byte count.
  When a chunk takes the count over the cap, the collector halts the transfer, so
  Req reads no more of the body, and marks the response oversize. The count then
  includes that last chunk; the kept bytes never exceed the cap.

  `on_overflow: :discard` (the default) drops the kept chunks on overflow.
  `on_overflow: :keep_prefix` keeps the chunks received before the overflowing
  one, for a caller that reads an error code from the start of a large error body.

  The state lives in the response private fields `:elzoo_chunks`, `:elzoo_bytes`
  and `:elzoo_oversize`; read it with `body/1`, `oversize?/1` and `bytes/1`.
  The response `body` field is set to `""` while the collector runs. Status
  and headers stay on the response, so the caller decides what an oversize body
  means for each status.
  """

  @type acc :: {Req.Request.t(), Req.Response.t()}
  @type on_overflow :: :discard | :keep_prefix

  @opts_message "opts must be a keyword list with only on_overflow: :discard or :keep_prefix"

  @doc """
  Returns a Req `into:` function that keeps at most `cap` body bytes.

  Options: `on_overflow: :discard | :keep_prefix` (default `:discard`). Any
  other option or value raises `ArgumentError`.
  """
  @spec collector(non_neg_integer(), keyword()) :: ({:data, binary()}, acc() ->
                                                      {:cont | :halt, acc()})
  def collector(cap, opts \\ [])

  def collector(cap, opts) when is_integer(cap) and cap >= 0 and is_list(opts) do
    mode = on_overflow!(opts)
    fn event, acc -> collect(event, acc, cap, mode) end
  end

  def collector(cap, _opts) when is_integer(cap) and cap >= 0,
    do: raise(ArgumentError, @opts_message)

  def collector(_cap, _opts), do: raise(ArgumentError, "cap must be a non-negative integer")

  @doc """
  One collector step: the `into:` function body, for a caller that names its own
  collector function.
  """
  @spec collect({:data, binary()}, acc(), non_neg_integer(), on_overflow()) ::
          {:cont | :halt, acc()}
  def collect({:data, data}, {request, response}, cap, mode \\ :discard)
      when is_binary(data) and is_integer(cap) and cap >= 0 and
             mode in [:discard, :keep_prefix] do
    size = bytes(response) + byte_size(data)

    if size > cap do
      resp =
        %{response | body: ""}
        |> Req.Response.put_private(:elzoo_oversize, true)
        |> Req.Response.put_private(:elzoo_bytes, size)

      resp = if mode == :discard, do: Req.Response.put_private(resp, :elzoo_chunks, nil), else: resp
      {:halt, {request, resp}}
    else
      chunks = [data | response.private[:elzoo_chunks] || []]

      resp =
        %{response | body: ""}
        |> Req.Response.put_private(:elzoo_chunks, chunks)
        |> Req.Response.put_private(:elzoo_bytes, size)

      {:cont, {request, resp}}
    end
  end

  @doc """
  The kept body bytes, or `nil` when the collector kept no chunk (it never ran,
  or it discarded the chunks on overflow). Under `:keep_prefix` an oversize
  response gives the prefix received before the overflowing chunk.
  """
  @spec body(Req.Response.t()) :: binary() | nil
  def body(%Req.Response{private: private}) do
    case private[:elzoo_chunks] do
      chunks when is_list(chunks) -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
      _ -> nil
    end
  end

  @doc "True when the body went over the cap and the transfer was halted."
  @spec oversize?(Req.Response.t()) :: boolean()
  def oversize?(%Req.Response{private: private}), do: private[:elzoo_oversize] == true

  @doc "The body bytes received, including the chunk that went over the cap."
  @spec bytes(Req.Response.t()) :: non_neg_integer()
  def bytes(%Req.Response{private: private}), do: private[:elzoo_bytes] || 0

  defp on_overflow!(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, [on_overflow: mode]} when mode in [:discard, :keep_prefix] <-
           Keyword.validate(opts, on_overflow: :discard) do
      mode
    else
      _ -> raise ArgumentError, @opts_message
    end
  end
end
