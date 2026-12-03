# SPDX-License-Identifier: Apache-2.0
# Monitored check of the `:gcs` dialect against one real Google Cloud Storage bucket with an HMAC
# key (ELZ-497); CI does not run it. The credential is an injected Need: here a function the
# application owns reads it from the environment (the Piece itself never reads the environment).
# Needs ELZOO_GCS_ENDPOINT, ELZOO_GCS_BUCKET, ELZOO_GCS_ACCESS_KEY_ID and
# ELZOO_GCS_SECRET_ACCESS_KEY. Run with:
#
#     mix run pieces/integration/object-store/examples/gcs_monitor.exs
#
# It prints one line per call: the operation with its status and reason, for reconcile_put its
# observation, and for the presigned GET the HTTP status of the fetch (never a URL, bucket, key ID
# or secret). It exits non-zero when a variable is missing or a call does not answer as
# expected.
{:ok, _} = Application.ensure_all_started(:req)

defmodule Elzoo.ObjectStore.GcsMonitor do
  @vars ~w(ELZOO_GCS_ENDPOINT ELZOO_GCS_BUCKET ELZOO_GCS_ACCESS_KEY_ID ELZOO_GCS_SECRET_ACCESS_KEY)

  def credentials do
    {:ok,
     %{
       access_key_id: System.fetch_env!("ELZOO_GCS_ACCESS_KEY_ID"),
       secret_access_key: System.fetch_env!("ELZOO_GCS_SECRET_ACCESS_KEY")
     }}
  end

  def run do
    case Enum.filter(@vars, &(System.get_env(&1) in [nil, ""])) do
      [] -> :ok
      missing -> fail("missing variable #{Enum.join(missing, ", ")}")
    end

    {:ok, store} =
      Elzoo.ObjectStore.new(
        store_id: "gcs-monitor",
        endpoint: System.fetch_env!("ELZOO_GCS_ENDPOINT"),
        bucket: System.fetch_env!("ELZOO_GCS_BUCKET"),
        region: "auto",
        credentials: {__MODULE__, :credentials, []},
        dialect: :gcs
      )

    prefix =
      "elzoo-gcs-monitor/#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}/"

    key = prefix <> "object"
    body = "elzoo gcs monitor body"
    sha = :crypto.hash(:sha256, body)
    hex = Base.encode16(sha, case: :lower)

    results = [
      check(:put, Elzoo.ObjectStore.put(store, key, body, content_type: "text/plain"), fn r ->
        match?(%{status: :committed, sha256: ^hex}, r)
      end),
      check(:head, Elzoo.ObjectStore.head(store, key), fn r ->
        match?(%{status: :found, metadata: %{sha256: ^hex}}, r)
      end),
      check(:get, Elzoo.ObjectStore.get(store, key), fn r ->
        match?(%{status: :found, body: ^body, metadata: %{sha256: ^hex}}, r)
      end),
      check(:list, Elzoo.ObjectStore.list(store, prefix), fn r ->
        match?(%{status: :listed}, r) and key in r.keys
      end),
      presigned_get(store, key, body),
      check(:reconcile_put, Elzoo.ObjectStore.reconcile_put(store, key, sha), fn r ->
        match?(%{status: :reconciled, observation: :match}, r)
      end),
      check(:delete, Elzoo.ObjectStore.delete(store, key), &match?(%{status: :committed}, &1)),
      check(:delete_missing, Elzoo.ObjectStore.delete(store, prefix <> "never-written"), fn r ->
        match?(%{status: :committed}, r)
      end)
    ]

    if Enum.all?(results), do: :ok, else: fail("a call did not answer as expected")
  end

  defp presigned_get(store, key, body) do
    case Elzoo.ObjectStore.presign(store, key, method: :get, expires_s: 60) do
      {:ok, link} ->
        # `link.url` is a bearer capability: it is fetched, never printed.
        status =
          case Req.get(link.url, retry: false, decode_body: false) do
            {:ok, %{status: 200, body: ^body}} -> 200
            {:ok, %{status: s}} -> s
            {:error, _} -> :transport
          end

        IO.puts("presign_get status=ok fetch=#{status}")
        status == 200

      refused ->
        print(:presign_get, refused)
        false
    end
  end

  defp check(operation, result, expected?) do
    print(operation, result)
    expected?.(result)
  end

  defp print(operation, %{status: :reconciled} = r),
    do: IO.puts("#{operation} status=reconciled observation=#{r.observation}")

  defp print(operation, r),
    do: IO.puts("#{operation} status=#{r.status} reason=#{Map.get(r, :reason, "-")}")

  defp fail(why) do
    IO.puts("gcs_monitor failed: #{why}")
    System.halt(1)
  end
end

Elzoo.ObjectStore.GcsMonitor.run()
