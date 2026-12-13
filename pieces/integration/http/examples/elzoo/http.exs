# SPDX-License-Identifier: Apache-2.0
# Set ELZOO_HTTP_URL to an endpoint you intend to call.
# receive_timeout bounds the wait for each chunk; request_timeout bounds the response
# time, with at most one more receive_timeout at its end (so about 20 s here); the
# collector halts the body transfer past 1 MiB.
alias Elzoo.Http.BoundedBody

request =
  Req.new(
    url: System.fetch_env!("ELZOO_HTTP_URL"),
    retry: false,
    redirect: false,
    decode_body: false,
    receive_timeout: 5_000,
    request_timeout: 15_000,
    into: BoundedBody.collector(1_048_576)
  )

case Req.get(request) do
  {:ok, response} ->
    if BoundedBody.oversize?(response),
      do: IO.inspect({response.status, :oversize}),
      else: IO.inspect({response.status, BoundedBody.body(response) || ""})

  {:error, exception} ->
    IO.inspect({:transport_error, exception})
end
