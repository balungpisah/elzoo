# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.AiAudio.OpenAI do
  @moduledoc """
  OpenAI Audio Transcriptions provider. Supply a trusted HTTPS origin and
  model at construction. Only JSON transcript responses are supported.
  Call through Elzoo.AiAudio to enforce staging and the total deadline.
  """

  @behaviour Elzoo.AiAudio.Provider
  @path "/v1/audio/transcriptions"
  @limit 1_048_576
  @files %{
    "audio/ogg" => "audio.ogg",
    "audio/wav" => "audio.wav",
    "audio/x-wav" => "audio.wav",
    "audio/mp4" => "audio.mp4",
    "audio/m4a" => "audio.m4a",
    "audio/webm" => "audio.webm"
  }

  defmodule Wire do
    @moduledoc false
    @derive {Inspect, only: []}
    defstruct [:url, :fields, :plug]
  end

  defmodule Exchange do
    @moduledoc false
    @derive {Inspect, only: [:status]}
    defstruct [:status, :body]
  end

  @impl true
  def capabilities, do: %{mime_types: Map.keys(@files), provider: :openai, operation: :transcribe}

  @impl true
  def translate(%{raw_bytes: bytes, mime_type: mime}, %{base_url: origin, model: model} = config)
      when is_binary(bytes) and byte_size(bytes) > 0 and is_binary(origin) and is_binary(model) do
    language = config[:language]
    format = config[:response_format]

    with true <- Map.keys(config) -- [:base_url, :model, :language, :response_format, :plug] == [],
         {:ok, url} <- endpoint(origin),
         true <-
           nil == config[:plug] or is_function(config[:plug], 1) or
             match?({Req.Test, _}, config[:plug]),
         true <- model =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/,
         true <- is_nil(language) or (is_binary(language) and language =~ ~r/\A[a-z]{2}\z/),
         {:ok, name} <- Map.fetch(@files, mime),
         true <- format in [nil, "json", "verbose_json"] do
      fields = [
        file: {bytes, [filename: name, content_type: mime]},
        model: model,
        language: language,
        response_format: format
      ]

      {:ok,
       %Wire{url: url, fields: Enum.reject(fields, fn {_, v} -> is_nil(v) end), plug: config[:plug]}}
    else
      :error -> {:error, :unsupported_feature}
      _ -> {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  def translate(_, _), do: {:error, :invalid_request}

  # The authority is trusted host configuration, never an intent argument.
  defp endpoint(origin) do
    with {:ok,
          %URI{
            scheme: "https",
            host: host,
            port: port,
            userinfo: nil,
            path: path,
            query: nil,
            fragment: nil
          } = uri}
         when is_binary(host) and host != "" and port in 1..65535 and path in [nil, "/"] <-
           URI.new(origin) do
      {:ok, %{uri | path: @path}}
    else
      _ -> {:error, :origin}
    end
  end

  @impl true
  def call(%Wire{} = wire, %{credential: token, receive_timeout_ms: timeout})
      when is_binary(token) and byte_size(token) in 1..1024 and timeout in 1..3_600_000 do
    true = token =~ ~r/\A[!-~]+\z/
    # Start with the pinned built-in steps, isolated from ambient plugins,
    # logging hooks, caches and default request options.
    req =
      Req.Request.new()
      |> Req.Steps.attach()
      |> Req.merge(
        method: :post,
        url: wire.url,
        form_multipart: wire.fields,
        headers: [{"authorization", "Bearer " <> token}, {"accept", "application/json"}],
        # The parent deadline also bounds pool checkout. Finch raises a
        # generic exception on its own checkout timeout, losing the cause.
        finch: [pool_timeout: :infinity],
        receive_timeout: timeout,
        retry: false,
        max_retries: 0,
        redirect: false,
        compressed: false,
        raw: true,
        decode_body: false,
        into: &collect/2,
        plug: wire.plug
      )

    case Req.request(req) do
      {:ok, %Req.Response{status: status} = response} ->
        body =
          case Req.Response.get_private(response, :audio_body) do
            {_, chunks} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
            :oversize -> :oversize
            _ -> nil
          end

        {:ok, %Exchange{status: status, body: body}}

      {:error, %Req.HTTPError{reason: :timeout}} ->
        {:transport, :timeout}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:transport, :timeout}

      _ ->
        {:transport, :other}
    end
  catch
    :exit, {:timeout, _} -> {:transport, :timeout}
    _, _ -> {:transport, :other}
  end

  def call(_, _), do: {:transport, :other}

  defp collect({:data, ""}, acc), do: {:cont, acc}

  defp collect({:data, chunk}, {req, resp}) do
    {size, chunks} = Req.Response.get_private(resp, :audio_body, {0, []})
    total = size + byte_size(chunk)

    if total > @limit do
      {:halt, {req, Req.Response.put_private(resp, :audio_body, :oversize)}}
    else
      {:cont, {req, Req.Response.put_private(resp, :audio_body, {total, [chunk | chunks]})}}
    end
  end

  @impl true
  def decode(%Exchange{body: :oversize}, _), do: {:failure, :malformed_response}

  def decode(%Exchange{status: 200, body: bytes}, _)
      when is_binary(bytes) and byte_size(bytes) <= @limit do
    with {:ok, %Jason.OrderedObject{values: fields}} <-
           Jason.decode(bytes, objects: :ordered_objects),
         {:ok, data} <- unique(fields),
         %{"text" => text} when is_binary(text) <- data,
         true <- String.valid?(text),
         {:ok, seconds} <- usage(data) do
      {:ok, text, seconds}
    else
      _ -> {:failure, :malformed_response}
    end
  catch
    _, _ -> {:failure, :malformed_response}
  end

  def decode(%Exchange{status: status}, _) when status in 200..299,
    do: {:failure, :malformed_response}

  def decode(%Exchange{} = exchange, _), do: {:failure, classify_failure(exchange)}
  def decode(_, _), do: {:failure, :malformed_response}

  defp unique(fields) do
    map = Map.new(fields)
    if map_size(map) == length(fields), do: {:ok, map}, else: :error
  end

  # Usage is provider-reported. Never substitute a local reservation or
  # assume the vendor billed whole audio seconds for token-based models.
  defp usage(%{"usage" => %Jason.OrderedObject{values: fields}}) do
    case unique(fields) do
      {:ok, %{"type" => "duration", "seconds" => seconds}}
      when is_integer(seconds) and seconds >= 0 ->
        {:ok, seconds}

      {:ok, %{"type" => "duration", "seconds" => seconds}}
      when is_float(seconds) and seconds >= 0 ->
        if trunc(seconds) == seconds, do: {:ok, trunc(seconds)}, else: {:ok, :unknown}

      {:ok, %{"type" => "tokens"}} ->
        {:ok, :unknown}

      _ ->
        :error
    end
  end

  defp usage(%{"usage" => _}), do: :error
  defp usage(_), do: {:ok, :unknown}

  @impl true
  def classify_failure({:transport, :timeout}), do: :timeout
  def classify_failure({:transport, _}), do: :transport
  def classify_failure(%{status: status}) when status in [400, 422], do: :provider_invalid_request
  def classify_failure(%{status: 401}), do: :authentication_failed
  def classify_failure(%{status: 403}), do: :permission_denied
  def classify_failure(%{status: 404}), do: :not_found
  def classify_failure(%{status: 413}), do: :provider_too_large
  def classify_failure(%{status: 429}), do: :throttled
  def classify_failure(%{status: 503}), do: :overloaded
  def classify_failure(%{status: status}) when status in [408, 504], do: :provider_timeout
  def classify_failure(_), do: :provider_error
end
