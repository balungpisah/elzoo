# integration/object-store

An object-store Adapter for the S3 API (ELZ-053) on `req_s3`
and the pinned Req. One `Elzoo.ObjectStore.Config` binds one S3-compatible endpoint and one
bucket under a named backing-store identity, in one of two dialects: `:s3` (the default, the pinned
MinIO) or `:gcs` (Google Cloud Storage's XML API with an HMAC key, see [GCS dialect](#gcs-dialect)).
Each call performs one operation and returns one result of a finite table; the Adapter never
retries. This README is the Contract record.

## Interface

```elixir
{:ok, store} =
  Elzoo.ObjectStore.new(
    store_id: "reports-minio",
    endpoint: "http://127.0.0.1:9000",
    bucket: "reports",
    region: "us-east-1",
    credentials: {MyApp.Secrets, :object_store, []},
    dialect: :s3
  )

Elzoo.ObjectStore.put(store, "r/1.pdf", bytes, content_type: "application/pdf", deadline_ms: 5_000)
Elzoo.ObjectStore.get(store, "r/1.pdf")
Elzoo.ObjectStore.head(store, "r/1.pdf")
Elzoo.ObjectStore.list(store, "r/", page_size: 100, continuation: nil)
Elzoo.ObjectStore.delete(store, "r/1.pdf")
Elzoo.ObjectStore.presign(store, "r/1.pdf", method: :get, expires_s: 900)
Elzoo.ObjectStore.reconcile_put(store, "r/1.pdf", sha256)
Elzoo.ObjectStore.to_delivery_result(result, %{"message_id" => id})
```

`dialect` is optional: `:s3` (the default; every request and result as before ELZ-497) or `:gcs`.
Any other value, `nil` given explicitly included, is `{:error, {:invalid_config, :dialect}}`. The
dialect never appears in a result or in `inspect/1` of the Config.

A put body is a binary or `{:stream, enumerable, length}`; a stream needs `content_sha256`
(32 raw bytes). Every result carries `operation`, `store`, `bucket`, and `key` for key-addressed
operations or `prefix` for `list`.

| Result | Meaning |
| --- | --- |
| `committed{etag, bytes, sha256}` | put: HTTP 200 **and**, under `:s3`, the provider echoed the SHA-256 checksum that was sent (under `:gcs`: `x-goog-hash` carries the MD5 that was sent, and `sha256` is the SHA-256 sent as metadata, see [GCS dialect](#gcs-dialect)); delete: 204 (`:gcs` also 404 `NoSuchKey`), which acknowledges the request, not that an object existed or that absence persists |
| `found{metadata, body}` / `found{metadata}` | get (body ≤ `max_object_bytes`, SHA-256 compared when stored) / head |
| `absent` | get/head: `NoSuchKey` only |
| `listed{keys, truncated, continuation}` | one bounded page; `continuation` is the next token when `truncated`. The page body is read up to 64 KiB plus 8 KiB per requested key and decoded only after that check; a 200 page over it is `unknown{unexpected}` |
| `refused{reason, origin}` | `denied`, `no_such_bucket`, `precondition_failed`, `too_large`, `invalid_key`, `checksum_mismatch`, `invalid_request`, `credentials_unavailable`; `origin` is `:local` (before any connection), `:provider` or `:adapter` |
| `unknown{reason}` | `deadline`, `transport`, `server_error`, `unverified`, `unexpected`, `integrity`, `adapter_error` |

`to_delivery_result/2` maps every row to the ELZ-011 delivery result (checked by
`Elzoo.Envelope.validate_result/1`): local refusals are `rejected/not_dispatched`, provider and
adapter refusals `failed/dispatched`, `unknown{deadline}` is `timed_out/unknown`,
`unknown{transport | adapter_error}` is `unknown/unknown`, the other unknowns `unknown/dispatched`.
An optional `declaration:` (an ELZ-011 `Elzoo.Effect` declaration) must name
`integration/object-store` and the called operation (`put`, `get`, `head`, `list`, `delete`,
`presign`), otherwise `refused{invalid_request}`. `reconcile_put/4` checks a supplied declaration at
the reconciliation boundary, accepting the operation `reconcile_put` or `put` (the uncertain write it
reconciles), and runs its inner `head` without it. A declaration is not authorization.

## GCS dialect

With `dialect: :gcs` the Config speaks Google Cloud Storage's S3-interoperable XML API, signed by
Req's AWS SigV4 with an HMAC key; set `endpoint` to the provider's XML API endpoint and `region` to
`auto`. The rows that differ from `:s3`:

| Call | `:gcs` row |
| --- | --- |
| `put/4`, binary body | sends `Content-MD5` (Base64 MD5 of the body) and `x-amz-meta-elzoo-sha256` (Base64 of the SHA-256 the put computes or is given), never `x-amz-checksum-sha256`. `committed` only on 200 when `x-goog-hash` carries the sent MD5 (every header value is read, each split on `,`; an item `md5=<value>` matches when `<value>` equals the sent Base64); a 200 without the matching MD5 is `unknown{unverified}`; `sha256` is the hex SHA-256 that was sent. 400 `BadDigest` (the provider's MD5 check) is `refused{checksum_mismatch}` |
| `put/4`, `{:stream, _, _}` body | `refused{invalid_request}`, origin `:local`, no connection (the MD5 is not known before the body is sent); decided after every other local check |
| `put/4`, `if_absent: true` | `refused{invalid_request}`, origin `:local`, no connection: under SigV4 the provider has no create-only header (`If-None-Match: *` overwrites; `x-goog-if-generation-match` cannot be combined with `x-amz-*` headers) |
| `presign/3`, `method: :put` | `refused{invalid_request}`, origin `:local`, decided with the method and expiry check before the credential resolves: an object uploaded through such a URL would carry no `x-amz-meta-elzoo-sha256`. `method: :get` is unchanged |
| `get/3`, `head/3` | `metadata.sha256` comes from `x-amz-meta-elzoo-sha256` with the same decode rule (absent: `nil`; not Base64 of 32 bytes: `unknown{integrity}`); `x-amz-checksum-sha256` is never read. A get still compares its body with `metadata.sha256` |
| `delete/3` | a 404 whose error code is `NoSuchKey` (GCS's answer for a missing key, where S3 answers 204) is `committed{etag: nil, bytes: 0, sha256: nil}`, as a 204; as for S3 it acknowledges the request, not that an object existed. Any other 404 keeps its `:s3` row: `NoSuchBucket` is `refused{no_such_bucket}`, no code or another code is `unknown{unexpected}` |

A missing-key head (404 with no code, then the one bucket HEAD), `list/3`, `reconcile_put/4` (through
head) and the Binding take the existing paths. These rows are decided in the request before
`Result.classify_error/4`, whose clauses keep their `:s3` meaning.

## Needs

- **Endpoint, bucket and region**: passed explicitly; `req_s3`'s environment fallbacks
  (`AWS_ENDPOINT_URL_S3`, `AWS_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) are never reached.
- **Credential** (main coordinator decision, no secrets Piece first): an injected reference, a
  `{module, function, args}` tuple or a zero-arity function returning
  `{:ok, %{access_key_id: binary, secret_access_key: binary}}`. It is resolved inside the request
  process at each call and never stored in the Config; the Piece never reads global configuration or
  the environment for it. Do not put the secret itself in `args`. A failing Need is
  `refused{credentials_unavailable}` and its term is not echoed.
- **Applications**: `:req` (Req's Finch pool, or a Finch pool named by `finch:`), `:crypto`.

The secret access key never appears in any Adapter result, error, `inspect` value, Adapter log or
Adapter event. The access-key ID is an identifier: it occurs in a returned presigned URL (a bearer
capability; `inspect` and errors redact it and the Adapter never logs or emits it) and in signed
upstream request headers. Telemetry handlers you install on Req/Finch events can see those headers;
their collection and redaction are your responsibility.

## Deadline and unknown outcomes

Every call that performs I/O takes one deadline: `deadline_ms` (the remaining time, 1..4 294 967 295
ms; default `default_deadline_ms`) or `deadline_unix_ms` (an absolute integer UTC Unix-millisecond
instant). `deadline_unix_ms` is turned into the remaining time against `now_unix_ms`, a 0-arity
function returning integer Unix milliseconds (default the OS clock), read once in the caller;
`now_unix_ms` is read for nothing else. Both deadlines given, a remaining time outside the bound
(an instant already reached included), a non-integer `deadline_unix_ms`, or a `now_unix_ms` that is
not a 0-arity function, returns a non-integer or raises, exits or throws is `refused{invalid_request}`,
origin `:local`. `presign/3`'s `now` must be a `%DateTime{}` (default the current UTC time); a
non-UTC value is converted to UTC and truncated to whole seconds before signing and computing
`expires_at`, so it signs the same URL as the equal UTC instant. Any other value, or a struct that
cannot be converted, is `refused{invalid_request}`, origin `:local`.

Local checks run in the caller before any connection. The request runs through [runtime/bounded-call](../../runtime/bounded-call/README.md),
which starts the stop at the deadline or when it observes caller death. An answer already
reaching the guard can win; the return is bounded by the deadline plus 5,000 ms, subject to
that Piece's scheduling and native-call limits. A deadline after dispatch is `unknown{deadline}`, never `absent` or
`committed`. A dropped connection or a failing body stream is `unknown{transport}`. After an
`unknown` put, reconcile with `reconcile_put/3` (a `head` comparing the stored SHA-256; under `:gcs`
the SHA-256 stored as the object metadata `x-amz-meta-elzoo-sha256`, see Evidence and limits):
`:match`, `:mismatch` or `:absent`. Absence is an observation at that moment, never proof that the write had
no effect; do not re-send blindly.

## delivery/effect-intent Binding

```elixir
defmodule MyApp.ReportUpload do
  use Elzoo.ObjectStore.Binding,
    id: "report-upload",
    operation: :put,
    provider_account: "s3://reports-minio/reports"
end
```

Start the `Elzoo.EffectIntent` owner with identity `[tenant, provider_account, id, "put", ref]`,
arguments `Elzoo.ObjectStore.Binding.arguments(:put, key:, sha256:, bytes:, content_type:)` (the
object reference, never the body: the argument bound is 64 KiB) and
`adapter_context: Elzoo.ObjectStore.Binding.context(store, body: fn ref -> bytes end)`. The fixed
failure table attests no-send only for checks decided before a connection (`invalid_key`,
`too_large`, `checksum_mismatch`, `invalid_request`, `credentials_unavailable`). `poll` reconciles by
`head`: a matching SHA-256 completes (under `:gcs` the metadata match of `reconcile_put/4`, which
shows only that the object carries that SHA-256 as metadata); `absent` or another SHA-256 is pending,
never `no_effect`. Under `:gcs`, a `body` function that returns `{:stream, …}` gives
`refused{invalid_request}` (no-send attested). A
delete binding completes when `absent` is observed at poll (an observation, not proof that this
attempt deleted anything). Results carry a process-local HMAC seal, so a public observation cannot
complete an attempt.

## Defaults (first callers C8 upload and transform, C2 report artifact)

`max_object_bytes` 64 MiB (at most 5 GiB, the single-PUT limit; no multipart, `ex_aws_s3` not
added), `default_page_size` 100, `max_page_size` 1000, `presign_default_s` 900, `presign_max_s`
3600, `default_deadline_ms` 30 000. These are first-caller Config defaults, not universal S3 limits.

## Operations

Telemetry `planned` (no event or log line is emitted; own events through `runtime/telemetry`: future
task when a consumer needs them). ELZ-052 merged first, but `inherited` means supplied through a named
direct provider or Piece dependency (docs/operational-contracts.md) and this Piece has none, so the
Contract's "inherited from the ELZ-052 family if merged first" condition does not hold (main coordinator
decision 2026-11-09). Config `supported` (construction-time and
per-call settings above, no hot update); Control `not_applicable` (call-scoped; the deadline and
caller death start the request-process stop, which cannot erase a dispatched write).

## Evidence and limits

Finite tests against the pinned disposable MinIO `RELEASE.2025-09-07T16-13-09Z` (`ELZOO_TEST_S3_*`,
scripts/ci-minio.py; the tests fail closed without them) and a loopback stub; no proof is claimed.
S3 semantics, MinIO durability, `req_s3`, Req and Finch behaviour are upstream contracts. No
versioning, retention, lifecycle, ACL, content ownership (`state/artifact`), cross-store atomicity,
multipart or TLS certification. Apache-2.0 covers this source; `req_s3` and Req are Apache-2.0.

The `:gcs` dialect:

- Its rows are tested against a loopback stub that answers like finite observations of one GCS
  bucket; no CI job reaches GCS. GCS behaviour (its XML API, SigV4 with HMAC keys, `x-goog-hash`,
  error codes) is an upstream contract.
- The SHA-256 is metadata written by the client, not a provider checksum: the provider checks the
  MD5 on upload, and the get compares the body with the stored SHA-256.
- `state/artifact` calls what `reconcile_put/4` checks "the stored transport checksum"; under
  `:gcs` that value is client-written metadata.
- An object written without that metadata (by another client, or with the `:s3` dialect) reads
  with `sha256` nil.
- No create-only put, no streamed put and no presigned PUT.
- Every missing-key head sends the bucket HEAD, so the HMAC key's role needs read access to the
  bucket; otherwise a missing key is `refused{denied}`, not `absent`. This reaches
  `reconcile_put/4` and the delete Binding's poll.
- A `reconcile_put/4` `:match`, and so a Binding put poll that completes with `match_at_poll`,
  shows only that the object carries that SHA-256 as metadata: an object that this dialect wrote
  had its MD5 checked by the provider in the same request, but any other writer with write access
  to the object can store metadata that does not match its bytes.
- MD5 detects corruption in transfer, not a deliberate substitution.
- The provider's answer to the `:gcs` put request (a correct `Content-MD5` and the metadata header:
  200 with the sent MD5 in the `md5=` item of `x-goog-hash`) was first observed with raw requests
  (observation 7 of ELZ-497). On 2026-12-03 one run of `examples/gcs_monitor.exs` sent the Piece's
  own `:gcs` requests to one GCS bucket in one region with an HMAC key: the put was `committed`,
  head and get were `found` with the put's SHA-256, list held the key, a presigned GET answered 200
  with the body, `reconcile_put/4` answered `:match`, and the delete of that key and of a missing
  key were `committed`. That is one finite observation, not a proof. Not observed through the
  Piece: a `BadDigest` refusal, an `unverified` 200, `refused{denied}` or `no_such_bucket`, a
  missing-key head, an empty or a large body, other regions or buckets, and every local refusal
  (they open no connection). The monitor prints one line per call: the operation with its
  `status` and `reason`, for `reconcile_put/4` its `observation`, and for the presigned GET the
  HTTP status of the fetch; never a URL, bucket, key ID or secret.
- GCS accepted the signed `x-amz-content-sha256` on every request of observation 7; whether it
  checks that value was not observed, and no claim rests on it.
- The bucket rule is unchanged: a GCS bucket name with `_` or over 63 bytes is
  `{:invalid_config, :bucket}`.

## Changes

- ELZ-497 (not breaking): a new optional Config setting `dialect` (`:s3` by default, or `:gcs` for
  Google Cloud Storage's XML API with an HMAC key). A copy without `dialect` behaves as before and
  needs no change; no result carries the setting. To use GCS, take again, set `dialect: :gcs` and
  `region: "auto"`, give the HMAC key's role read access to the bucket, and do not use
  `if_absent: true`, streamed bodies or a presigned PUT. Objects written to GCS before with the S3
  dialect read `sha256: nil`, and `reconcile_put/4` answers `:mismatch` for them.
- **2026-12-10 (breaking):** `Config.new/1` now rejects non-UTF-8 or control-character `endpoint`
  strings and boolean `finch` values (`true`/`false`). `Request` omits `connect_options` when a
  named `finch:` pool is configured (avoiding Req's option conflict) and uses a fixed connect
  timeout when `finch:` is `nil` so `Req.FinchSupervisor` does not leak dynamic pools across
  varying `deadline_ms` values (`BoundedCall` and `receive_timeout` continue to enforce the per-call
  deadline). **To move:** pass valid UTF-8 HTTP(S) endpoints and an explicit Finch pool atom (or
  `nil`) for `finch:`.
- **2026-12-13 (not breaking):** a malformed clock option no longer raises in the caller.
  `now_unix_ms` (used with `deadline_unix_ms`) that is not a 0-arity function, returns a
  non-integer or raises, exits or throws, and a `presign/3` `now` that is not a `%DateTime{}`
  (explicit `nil` included) or a `%DateTime{}` that cannot be converted to UTC, are now
  `refused{invalid_request}`, origin `:local`, where they raised `BadFunctionError`,
  `BadArityError`, `ArithmeticError`, `FunctionClauseError` or the clock's own exception before
  (a malformed `%DateTime{}` struct was `unknown{adapter_error}`). A non-UTC `now` is converted to
  UTC and truncated to whole seconds before signing and computing `expires_at`. Before, it was
  `unknown{adapter_error}` under the default UTC-only time-zone database, and with a full
  time-zone database configured it was signed in its own zone (an invalid `X-Amz-Date`, across UTC
  midnight the wrong credential-scope date) and `expires_at` kept the zone. Every UTC value gives
  the same result as before. **To move:** nothing for valid callers; a caller that rescued those exceptions matches
  the refused result instead.
- **2026-12-13 (breaking):** `list/3` reads the page body through the bounded collector of
  `integration/http` (`Elzoo.Http.BoundedBody`, now a direct dependency) with a cap of 64 KiB plus
  8 KiB per requested key (`page_size`), and decodes the XML only after that check. Before, the
  whole body was buffered and decoded with no bound. A 200 page over the cap is now
  `unknown{unexpected}` where it was `listed` (or decoded and then refused as malformed). A list
  error body is no longer decoded: its code is read from its first bytes, as put, get and delete
  already did, so an empty or malformed `application/xml` error body is classified by its status
  (for example a 403 is `refused{denied}`) where it was `unknown{adapter_error}`.
  Put, get and delete use the same collector with unchanged results. **To move:** nothing for a
  provider that answers ListObjectsV2 pages of at most `page_size` keys of at most 1,024 bytes;
  a caller that saw `unknown{unexpected}` from list asks for a smaller `page_size`.
- **2026-12-14 (breaking):** All seven operations (`put/4`, `get/3`, `head/3`, `list/3`,
  `delete/3`, `reconcile_put/4`, `presign/3`) now validate `opts` as a keyword list containing
  only that operation's accepted option keys and return `refused{invalid_request}` (origin
  `:local`, before any connection) on non-keyword/improper `opts` or unknown option keys.
  Previously, non-keyword or improper `opts` raised `FunctionClauseError`/`ArgumentError` and
  unknown keys (such as a misspelled `if_absent`) were silently ignored. Accepted option keys:
  - `put/4`: `content_sha256`, `content_type`, `if_absent`, `deadline_ms`, `deadline_unix_ms`,
    `now_unix_ms`, `declaration`
  - `get/3`, `head/3`, `delete/3`, `reconcile_put/4`: `deadline_ms`, `deadline_unix_ms`,
    `now_unix_ms`, `declaration`
  - `list/3`: `page_size`, `continuation`, `deadline_ms`, `deadline_unix_ms`, `now_unix_ms`,
    `declaration`
  - `presign/3`: `method`, `expires_s`, `now`, `declaration`
  **To move:** pass only keyword lists with accepted option keys for each operation, and remove
  or correct any unrecognized option keys.
- **2026-12-14 (breaking):** `put/4` now rejects improper lists in `{:stream, enumerable, length}`
  locally as `refused{invalid_request}` (origin `:local`, `not_dispatched`, before any connection).
  Previously, `Enumerable.impl_for/1` matched improper lists as `Enumerable.List`, allowing `put/4`
  to open a connection and fail mid-stream as `unknown`. **To move:** pass a proper list or other
  valid `Enumerable` in `{:stream, enumerable, length}`, and match `refused{invalid_request}`
  instead of `unknown` for malformed stream lists.
- **2026-12-15 (breaking):** Hardened XML decoding, Binding framing, streamed uploads, and bucket
  name validation (Proposal #1737, #1745):
  - `list/3` disables and bypasses `req_s3`'s `:req_s3_decode_body` (`:xmerl`) step and parses
    `ListBucketResult` (`Contents/Key`, `IsTruncated`, `NextContinuationToken`) with an internal
    non-atom-creating binary XML 1.0 parser (`Elzoo.ObjectStore.ListXml`), preventing BEAM atom
    table exhaustion from untrusted XML element/attribute names while refusing DOCTYPE/DTD markup
    and malformed XML as `unknown{unexpected}`.
  - `Binding.arguments/2` now raises `ArgumentError` unless `key` satisfies
    `Elzoo.ObjectStore.key?/1`, `content_type` satisfies `Config.text?/2` (valid UTF-8, no control
    characters, 1..256 bytes), `bytes` is an integer in `0..0xFFFFFFFFFFFFFFFF`, and each length-
    prefixed frame fits in 16 bits (`<= 65_535` bytes); `Binding.decode/1` also validates
    `content_type` with `Config.text?/2`. Previously, oversized `bytes` and frame lengths wrapped
    silently and invalid keys were accepted until `decode/1`.
  - Streamed `put/4` (`{:stream, enumerable, length}`) now fails fast as `unknown{transport}` when
    the stream finishes with fewer bytes than the declared `length` (underflow) instead of halting
    silently and waiting for the deadline.
  - `Config.new/1` (`bucket?/1`) now rejects bucket names containing consecutive dots (`..`) or
    formatted as dotted-decimal IPv4 addresses (for example `192.168.1.1`) with
    `{:error, {:invalid_config, :bucket}}`.
  **To move:** pass valid S3 keys, UTF-8 `content_type` values of at most 256 bytes, and 64-bit
  unsigned `bytes` counts to `Binding.arguments/2`; ensure streamed `put/4` enumerables yield
  exactly their declared byte `length`; and use valid non-IPv4 S3 bucket names without `..`.
