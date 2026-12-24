# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.WebhookOut.Adapter do
  @moduledoc """
  The `delivery/effect-intent` Adapter of one webhook-out try. Order inside the send task: the
  binding and argument checks and the try that the intent key names; the endpoint, event and
  delivery read under the tenant scope with the payload digest check; the URL resolved again
  under the tenant's current policy; the secret; the transport Need; the trusted clock; then
  exactly one signed POST, stopped at `send_timeout_ms`. Every step before the POST is a
  not-sent failure with a no-send attestation. Before it returns, the Adapter writes the typed
  result as the observation of `(delivery_id, try, attempt)`; a failure of that write does not
  change the envelope. The Adapter never retries, never follows a redirect and keeps no
  response body.
  """
  alias Elzoo.WebhookOut
  alias Elzoo.WebhookOut.Binding

  @schema "elzoo/webhook-out-try-v1"
  @value_schema "elzoo/webhook-out-response"
  @argument_keys ~w(delivery_id endpoint_id event_id payload_sha256 tenant)

  def failure_tags, do: Map.keys(Binding.failures())
  def schema, do: @schema

  def validate(bytes, @schema), do: if(match?({:ok, _}, arguments(bytes)), do: :ok, else: :error)
  def validate(_, _), do: :error

  def send_effect(req) do
    with %{context: %WebhookOut{} = b, key: key, attempt: attempt, attempt_id: aid} <- req,
         {:ok, descriptor} <- Binding.load(b.effect.binding),
         true <- descriptor.digest == req.binding,
         {:ok, a} <- arguments(req.arguments),
         {:ok, try} <- try_of(b, a, key) do
      result = deliver(b, a, try)
      _ = observe(b, a, try, attempt, result)
      envelope(b, key, aid, result)
    else
      _ -> {:error, :unavailable, :webhook_out}
    end
  rescue
    # Only reached outside deliver/3, which returns every result itself; conservative.
    _ -> {:error, :transport, :webhook_out}
  catch
    _, _ -> {:error, :transport, :webhook_out}
  end

  # The canonical arguments of WebhookOut.arguments/5, as a map.
  defp arguments(bytes) when is_binary(bytes) do
    with {:ok, %{} = a} <- Jason.decode(bytes),
         true <- Enum.sort(Map.keys(a)) == @argument_keys,
         true <- Enum.all?(Map.values(a), &is_binary/1),
         ^bytes <- WebhookOut.canonical(a) do
      {:ok, Map.new(a, fn {k, v} -> {String.to_existing_atom(k), v} end)}
    else
      _ -> :error
    end
  end

  defp arguments(_), do: :error

  # The try whose intent identity hashes to the request's key.
  defp try_of(b, a, key) do
    case Enum.find(1..16, fn n ->
           Elzoo.EffectIntent.Model.key(WebhookOut.identity(b, a.tenant, a.delivery_id, n)) == key
         end) do
      nil -> :error
      n -> {:ok, n}
    end
  end

  # The typed result of this attempt; every failure before the POST is {:not_sent, tag}.
  defp deliver(b, a, try) do
    with {:ok, row} <- read(b, a, try),
         {:ok, target} <- egress(b, a.tenant, row.url),
         {:ok, key} <- secret(b, row.secret),
         {:ok, req} <- transport(b, target, row.url),
         {:ok, ts} <- timestamp(b) do
      post(b, req, a.event_id, ts, row.payload, key)
    end
  end

  defp read(b, a, try) do
    result =
      WebhookOut.run(b, a.tenant, fn ->
        case WebhookOut.q!(
               b,
               "SELECT d.endpoint_id, d.event_id, d.payload_sha256, d.state, d.try, e.url, e.secret_ref, e.secret_scope, ev.payload FROM #{WebhookOut.t(b, :deliveries)} d JOIN #{WebhookOut.t(b, :endpoints)} e ON e.tenant = d.tenant AND e.endpoint_id = d.endpoint_id JOIN #{WebhookOut.t(b, :events)} ev ON ev.tenant = d.tenant AND ev.event_id = d.event_id WHERE d.tenant = $1 AND d.delivery_id = $2",
               [a.tenant, a.delivery_id]
             ) do
          [row] -> {:ok, row}
          [] -> {:ok, nil}
        end
      end)

    case result do
      {:ok, [endpoint, event, digest, "pending", ^try, url, ref, scope, payload]}
      when endpoint == a.endpoint_id and event == a.event_id and digest == a.payload_sha256 ->
        if WebhookOut.sha256(payload) == digest,
          do: {:ok, %{url: url, secret: %{ref: ref, scope: scope}, payload: payload}},
          else: {:not_sent, :unavailable}

      _ ->
        {:not_sent, :unavailable}
    end
  end

  defp egress(b, tenant, url) do
    case WebhookOut.egress(b, tenant, url) do
      {:ok, target} -> {:ok, target}
      {:error, {:egress, r}} when r in [:dns_failed, :unavailable] -> {:not_sent, :dns}
      _ -> {:not_sent, :egress}
    end
  end

  # A Standard Webhooks secret: whsec_ and the base64 of 24..64 bytes.
  defp secret(b, request) do
    with {:ok, credential} <- Elzoo.Secrets.resolve(request, b.secrets.(request)),
         "whsec_" <> encoded <- Elzoo.Secrets.reveal(credential),
         {:ok, key} when byte_size(key) in 24..64 <- decode64(encoded) do
      {:ok, key}
    else
      _ -> {:not_sent, :secret}
    end
  rescue
    _ -> {:not_sent, :secret}
  catch
    _, _ -> {:not_sent, :secret}
  end

  defp decode64(encoded) do
    with :error <- Base.decode64(encoded), do: Base.decode64(encoded, padding: false)
  end

  # The host's Req options for the pinned addresses, then the Piece's own. connect_options is
  # never set here: Req.merge/2 would replace the host's as a whole. If the transport sets an
  # IP-pinned url or base_url, keep only its scheme/host/port and attach the endpoint's path and
  # query (dropping :base_url so Req.Steps.put_base_url cannot prefix or absorb the route) so the
  # POST never clobbers the pinned address back to the unpinned hostname.
  defp transport(b, target, url) do
    with {:ok, opts} <- b.transport.(target),
         true <- Keyword.keyword?(opts),
         :ok <- validate_pinned_url_opt(opts),
         {:ok, req} <- opts |> Req.new() |> pin_url(url, target) do
      {:ok,
       Req.merge(req,
         retry: false,
         redirect: false,
         compressed: false,
         raw: true,
         receive_timeout: b.send_timeout_ms,
         # The status is the receipt. A body callback may never run.
         into: :self
       )}
    else
      _ -> {:not_sent, :unavailable}
    end
  rescue
    _ -> {:not_sent, :unavailable}
  catch
    _, _ -> {:not_sent, :unavailable}
  end

  # Req.new/1 parses binary :url with URI.parse/1, which drops out-of-range or non-numeric ports
  # back to nil/default, and applies the last :url entry when duplicate keys exist. Reject duplicate
  # :url entries and validate a single explicit :url strictly before Req.new/1 runs.
  defp validate_pinned_url_opt(opts) do
    case Keyword.get_values(opts, :url) do
      [] -> :ok
      [nil] -> :ok
      [raw] -> with {:ok, _} <- parse_pinned_uri(raw), do: :ok
      [_ | _] -> :error
    end
  end

  defp pin_url(req, url, target) do
    endpoint = URI.parse(url)

    cond do
      is_binary(req.url.host) and req.url.host != "" ->
        with :ok <- validate_port(req.url.port) do
          scheme = req.url.scheme || endpoint.scheme

          pinned = %URI{
            scheme: scheme,
            host: req.url.host,
            port: req.url.port || (scheme && URI.default_port(scheme)),
            path: endpoint.path,
            query: endpoint.query,
            fragment: nil
          }

          {:ok,
           %{req | options: Map.delete(req.options, :base_url)}
           |> Req.Request.put_new_header("host", host_header(target))
           |> Req.merge(url: pinned)}
        end

      Map.has_key?(req.options, :base_url) and not is_nil(req.options[:base_url]) ->
        with {:ok, base_uri} <- resolve_base_url(req.options[:base_url]) do
          scheme = base_uri.scheme || endpoint.scheme

          pinned = %URI{
            scheme: scheme,
            host: base_uri.host,
            port: base_uri.port || (scheme && URI.default_port(scheme)),
            path: endpoint.path,
            query: endpoint.query,
            fragment: nil
          }

          {:ok,
           %{req | options: Map.delete(req.options, :base_url)}
           |> Req.Request.put_new_header("host", host_header(target))
           |> Req.merge(url: pinned)}
        end

      true ->
        {:ok, Req.merge(req, url: url)}
    end
  end

  defp resolve_base_url(fun) when is_function(fun, 0), do: parse_pinned_uri(fun.())

  defp resolve_base_url({mod, fun, args}) when is_atom(mod) and is_atom(fun) and is_list(args),
    do: parse_pinned_uri(apply(mod, fun, args))

  defp resolve_base_url(other), do: parse_pinned_uri(other)

  defp parse_pinned_uri(raw) when is_binary(raw) and raw != "" do
    with {:ok, uri} <- URI.new(raw) do
      validate_pinned_uri(uri)
    end
  end

  defp parse_pinned_uri(%URI{} = uri), do: validate_pinned_uri(uri)
  defp parse_pinned_uri(_), do: :error

  defp validate_pinned_uri(%URI{host: host, port: port} = uri)
       when is_binary(host) and host != "" do
    with :ok <- validate_port(port) do
      {:ok, uri}
    end
  end

  defp validate_pinned_uri(_), do: :error

  defp validate_port(nil), do: :ok
  defp validate_port(port) when is_integer(port) and port in 1..65_535, do: :ok
  defp validate_port(_), do: :error

  defp host_header(%{host: host, port: 443}), do: host
  defp host_header(%{host: host, port: port}), do: "#{host}:#{port}"

  defp timestamp(b) do
    {:ok, div(WebhookOut.now!(b), 1000)}
  rescue
    _ -> {:not_sent, :unavailable}
  catch
    _, _ -> {:not_sent, :unavailable}
  end

  # Exactly one POST through runtime/bounded-call, stopped at send_timeout_ms (which also bounds
  # the connect). It leaves no message in the caller; a POST process that ends before the bound
  # without a reply, a kill included, is an unknown transport outcome.
  defp post(b, req, id, ts, body, key) do
    signature = Base.encode64(:crypto.mac(:hmac, :sha256, key, "#{id}.#{ts}.#{body}"))

    headers = [
      {"webhook-id", id},
      {"webhook-timestamp", Integer.to_string(ts)},
      {"webhook-signature", "v1," <> signature},
      {"content-type", "application/json"}
    ]

    deliver = fn ->
      try do
        classify(Req.request(req, method: :post, headers: headers, body: body))
      catch
        _, _ -> {:unknown, :transport}
      end
    end

    case Elzoo.BoundedCall.run(deliver, b.send_timeout_ms) do
      {:ok, result} -> result
      {:error, :timeout} -> {:unknown, :timed_out}
      {:error, :crashed} -> {:unknown, :transport}
    end
  end

  defp classify({:ok, %Req.Response{body: %Req.Response.Async{ref: ref}} = response}) do
    try do
      final_status(response.status, ref)
    after
      Req.cancel_async_response(response)
    end
  end

  defp classify({:ok, %Req.Response{status: status}}), do: final_status(status, nil)
  defp classify({:error, %Req.TransportError{reason: :timeout}}), do: {:unknown, :timed_out}
  defp classify(_), do: {:unknown, :transport}

  # Req returns on the first header block. After an informational response
  # the pinned Finch sends further status/header pairs under the same ref.
  # The enclosing BoundedCall owns the deadline, including these waits.
  defp final_status(status, ref) when status in 100..199 and status != 101 and not is_nil(ref) do
    receive do
      {^ref, {:status, next}} ->
        receive do
          {^ref, {:headers, _}} -> final_status(next, ref)
          {^ref, _} -> {:unknown, :transport}
        end

      {^ref, _} ->
        {:unknown, :transport}
    end
  end

  defp final_status(status, _) when status in 200..299, do: :delivered

  defp final_status(status, _) when status in [408, 429] or status in 500..599,
    do: {:failed, :retryable}

  defp final_status(status, _) when status in 300..499, do: {:failed, :permanent}
  defp final_status(_, _), do: {:unknown, :transport}

  # The typed result, written in its own transaction; its failure is ignored.
  defp observe(b, a, try, attempt, result) do
    WebhookOut.run(b, a.tenant, fn ->
      WebhookOut.q!(
        b,
        "INSERT INTO #{WebhookOut.t(b, :observations)} (tenant, delivery_id, try, attempt, result, applied) VALUES ($1, $2, $3, $4, $5, false) ON CONFLICT DO NOTHING",
        [a.tenant, a.delivery_id, try, attempt, WebhookOut.encode_result(result)]
      )

      {:ok, :observed}
    end)
  end

  defp envelope(b, key, aid, :delivered) do
    %{
      "version" => 1,
      "message_id" => key,
      "correlation_id" => key,
      "attempt_id" => aid,
      "outcome" => "completed",
      "dispatch" => "dispatched",
      "value" => %{"seal" => seal(b, key, aid)},
      "value_schema_id" => @value_schema,
      "value_schema_version" => 1
    }
  end

  defp envelope(_, _, _, {_, tag}), do: {:error, tag, :webhook_out}

  @doc "A receiver has no status query: an unknown outcome stays unknown."
  def poll(_req), do: {:unavailable, :no_status_query}

  def validate_result(
        %{
          "outcome" => "completed",
          "value_schema_id" => @value_schema,
          "value_schema_version" => 1,
          "value" => %{"seal" => s} = v
        },
        _req
      ) do
    if map_size(v) == 1 and is_binary(s) and byte_size(s) == 64, do: :ok, else: :error
  end

  def validate_result(_, _), do: :error

  def authenticate({:unavailable, :no_status_query}, _), do: :ok

  # Process-local integrity of this Adapter's own completion, not receiver authentication.
  def authenticate(
        %{"attempt_id" => aid, "value" => %{"seal" => s}},
        %{key: key, attempt_id: aid, context: %WebhookOut{} = b}
      )
      when is_binary(s) do
    expected = seal(b, key, aid)

    if byte_size(s) == byte_size(expected) and :crypto.hash_equals(s, expected),
      do: :ok,
      else: :error
  end

  def authenticate(_, _), do: :error

  defp seal(b, key, aid) do
    data = Enum.map([key, aid], &<<byte_size(&1)::32, &1::binary>>)
    :crypto.mac(:hmac, :sha256, b.seal_key, data) |> Base.encode16(case: :lower)
  end
end
