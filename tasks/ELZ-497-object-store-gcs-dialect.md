# ELZ-497 — integration/object-store: a `gcs` dialect for Google Cloud Storage's XML API with HMAC keys

- Dependencies: none

## Outcome and scope

A consumer wants to keep objects in Google Cloud Storage (GCS) through its
S3-interoperable XML API, signed with an HMAC key (AWS SigV4, `region` set to
`auto`). On `main`, `integration/object-store` speaks one dialect, the one of
the pinned MinIO.

Observations against one GCS bucket with an HMAC key (2026-12-03, by the
coordinator; finite observations, not proofs):

1. Put with `x-amz-checksum-sha256`: HTTP 200. The response does not echo
   that header; it carries `x-amz-checksum-crc32c` and `x-goog-hash` (seen as
   two header values, `crc32c=…` and `md5=…`). A wrong SHA-256 value is also
   answered 200: the provider does not check it.
2. Put with a wrong `Content-MD5`: 400, code `BadDigest`.
3. Put with `If-None-Match: *` on an existing key: 200, the object is
   replaced. `x-goog-if-generation-match: 0` sent together with the SigV4
   `x-amz-*` headers: 400, code `ExcessHeaderValues` ("cannot specify both
   x-amz and x-goog headers"). So a create-only put has no header under SigV4.
4. `x-amz-meta-<name>` on a put is stored and comes back as
   `x-amz-meta-<name>` on HEAD and GET.
5. Delete of a missing key: 404, code `NoSuchKey` (MinIO answers 204).
6. A HEAD of a missing key is 404 with no error code in any header; a bucket
   HEAD of an existing bucket is 200. GET of a missing key (404 `NoSuchKey`),
   a missing bucket (404 `NoSuchBucket`), ListObjectsV2 with `max-keys` and
   `NextContinuationToken`, and a GET of a URL from `presign/3` (method
   `:get`, region `auto`) behave like the existing S3 rows. A presigned PUT
   was not observed.
7. A second run, 2026-12-02 from 19:09 to 19:10 UTC, made with raw SigV4
   requests (curl and a short script, not through the Piece) against one
   bucket in one region, over HTTP/1.1 and once over HTTP/2:
   - a put with a correct `Content-MD5` and `x-amz-meta-elzoo-sha256`, no
     `x-amz-checksum-sha256`, and the signer's `x-amz-content-sha256` (the
     hex SHA-256 of the body), for bodies of 11 bytes, 0 bytes and
     1,000,000 bytes: each 200, with `x-goog-hash` as two header lines,
     `crc32c=…` first and `md5=…` second, the `md5=` value equal to the
     sent `Content-MD5`, the ETag the quoted hex MD5 of the body, and the
     metadata not echoed on the put; the HTTP/2 put answered the same;
   - head and get of the 11-byte object with `x-amz-checksum-mode:
     ENABLED`: 200, `x-amz-meta-elzoo-sha256` equal to the sent value, no
     `x-amz-checksum-sha256`, `x-amz-checksum-crc32c` present;
   - delete of an existing key: 204 with `Content-Length: 0`; a HEAD of a
     missing key: 404 with `Content-Type: application/xml` and a
     `Content-Length`, but no body and no code header; the bucket HEAD:
     200 with `Transfer-Encoding: chunked` and no `Content-Length`;
   - observations 1 to 6 again, with the same answers (`If-None-Match: *`
     not enforced; a presigned GET, built by the script, answered 200);
     the error bodies of `BadDigest` and `NoSuchKey` name the bucket and
     key in `<Details>`.
   Not covered: a presigned PUT, a request without `x-amz-content-sha256`
   or with a wrong one, multipart, range reads, and head or get of the
   empty and the 1,000,000-byte objects.

The unchanged Piece was also run against that bucket: `put/4` returns
`unknown{unverified}` (the `200` branch of the put clause in `request.ex`
compares `header(resp, "x-amz-checksum-sha256") == sent`), and `delete/3` of
a missing key returns `unknown{unexpected}` (`Result.classify_error/4` limits
its `absent` clause to `[:get, :head]`). `head/3` (including a missing key,
`absent` through the bucket-HEAD fallback), `get/3`, `list/3` and a presigned
GET answered as on MinIO.

Under the existing Piece ID `integration/object-store` (a new optional input,
so not a breaking change):

- `Elzoo.ObjectStore.Config` takes an optional `dialect`: `:s3` (the default)
  or `:gcs`. Any other value, `nil` given explicitly included, is
  `{:error, {:invalid_config, :dialect}}`. Add it to `@keys` and the struct.
  `inspect/1` stays unchanged. With `:s3`, every request and every result is
  as on `main`.
- The dialect is read from the Config inside the Piece. It does not appear
  in any result map, and the shared clauses of `Result.classify_error/4`
  keep their `:s3` meaning: a `:gcs` row is decided before or beside them,
  never by a clause that also matches `:s3`.
- With `dialect: :gcs`:
  - Put of a binary body sends `Content-MD5` (Base64 of the MD5 of the body)
    and `x-amz-meta-elzoo-sha256` (Base64 of the 32-byte SHA-256 that the put
    uses today), and does not send `x-amz-checksum-sha256`. The result is
    `committed` only on 200 when `x-goog-hash` carries the sent MD5, and
    otherwise `unknown{unverified}`. `x-goog-hash` may come as several header
    values or as one comma-separated value; `header/2` in `request.ex`
    returns only the first value, so read every value. The property: split
    each value on `,`, trim each item, and an item that starts with `md5=`
    matches when the text after that first `md5=` equals the sent Base64
    (the Base64 ends in `=` padding, so do not split on `=`). The
    `committed` row keeps today's fields; `sha256` is the hex of the SHA-256
    that was sent. A 400 `BadDigest` stays `refused{checksum_mismatch}`
    (already in `classify_error/4`).
  - In `put/4`, after every existing local check of `put/4` (key,
    declaration, deadline, content type, `if_absent` type, body: SHA option
    shape, size, checksum), two more local refusals, both
    `refused{invalid_request}` with origin `:local` and no connection: a
    `{:stream, enumerable, length}` body (the MD5 is not known before the
    body is sent), and `if_absent: true` (observation 3). The stream refusal
    exists only in `put/4`.
  - `presign/3` with `method: :put` is `refused{invalid_request}` with origin
    `:local`: an object uploaded through a presigned URL would carry no
    `x-amz-meta-elzoo-sha256`, so a later `reconcile_put/4` could only answer
    `:mismatch`. It is decided with the existing method and expiry check,
    before credentials resolve. `method: :get` is unchanged.
  - Get and head send the same request as under `:s3` (with
    `x-amz-checksum-mode: ENABLED`; observations 6 and 7 were made with
    that header). They take `metadata.sha256` from `x-amz-meta-elzoo-sha256` with
    the existing decode rule (absent: `nil`; present but not Base64 of 32
    bytes: `:malformed`, which gives `unknown{integrity}`), and never read
    `x-amz-checksum-sha256`. The existing comparison of the get body with
    `metadata.sha256` applies unchanged.
  - Delete answered 404 with `NoSuchKey` is `committed` with the fields of
    today's 204 row (`etag: nil, bytes: 0, sha256: nil`). As for S3,
    `committed` acknowledges the request; it does not say that an object
    existed. Delete 404 `NoSuchBucket` stays `refused{no_such_bucket}`.
  - Head of a missing key uses the existing path: 404 with no code, then the
    one bucket HEAD. List, `reconcile_put/4` (through head) and the Binding
    use the existing paths.
- Documents that become wrong and must change: `Elzoo.ObjectStore`
  moduledoc ("S3-only") and the `put/4` doc ("committed only when the
  provider echoes"); the `presign/3` doc ("`method` (`:get` default, or
  `:put`)"); `Elzoo.ObjectStore.Result` moduledoc (the `committed` row's
  "hex SHA-256 the provider echoed"). In `README.md`: line 3 ("An S3-only
  object-store Adapter"); the `committed` row of the Interface table ("the
  provider echoed the SHA-256 checksum that was sent"); the reconcile
  sentence of "Deadline and unknown outcomes" ("a `head` comparing the
  stored SHA-256"); and the poll sentence of the Binding section ("a
  matching SHA-256 completes"). Each says what holds under `:gcs`. The
  `summary` of the row in `registry/catalogue.json` ("S3-only object-store
  Adapter …") is not changed: "S3" there names the S3 API, which the GCS
  XML API speaks; the moduledoc and README line 3 say "S3 API" and name the
  two dialects.
- README: the setting in Interface; a "GCS dialect" section with the rows
  above; Evidence and limits:
  - under `:gcs` the SHA-256 is metadata written by the client, not a
    provider checksum: the provider checks the MD5 on upload, and the get
    compares the body with the stored SHA-256;
  - `state/artifact` calls what `reconcile_put/4` checks "the stored
    transport checksum"; under `:gcs` that value is client-written metadata;
  - an object written without that metadata reads with `sha256` nil;
  - no create-only put, no streamed put, no presigned PUT;
  - every missing-key head under `:gcs` sends the bucket HEAD, so the HMAC
    key's role needs read access to the bucket, otherwise a missing key is
    `refused{denied}`, not `absent` (this reaches `reconcile_put/4` and the
    delete Binding's poll);
  - a `reconcile_put/4` `:match`, and so a Binding put poll that completes
    with `match_at_poll`, shows only that the object carries that SHA-256
    as metadata: an object that this dialect wrote had its MD5 checked by
    the provider in the same request, but any other writer with write
    access to the object can store metadata that does not match its bytes;
  - MD5 detects corruption in transfer, not a deliberate substitution;
  - the provider's answer to the `:gcs` put request (a correct
    `Content-MD5` and the metadata header: 200 with the sent MD5 in the
    `md5=` item of `x-goog-hash`) was observed with raw requests
    (observation 7), not through the Piece; the Piece's own `:gcs` requests
    against a real bucket rest on observation 7 and the stub rows until a
    run of `examples/gcs_monitor.exs` is recorded (Monitored, below);
  - GCS accepted the signed `x-amz-content-sha256` on every request of
    observation 7; whether it checks that value was not observed, and no
    claim rests on it;
  - the bucket rule is unchanged: a GCS bucket name with `_` or over 63
    bytes is `{:invalid_config, :bucket}`;
  - GCS behaviour is an upstream contract.
  In the Binding section: under `:gcs`, a `body` function that returns
  `{:stream, …}` gives `refused{invalid_request}` (no-send attested), and
  the poll's match is the metadata match above.
  Add a `## Changes` section with a non-breaking entry (ELZ-497): a copy
  without `dialect` behaves as before and needs no change; to use GCS, take
  again, set `dialect: :gcs` and `region: "auto"`, give the HMAC key's role
  read access to the bucket, and do not use `if_absent: true`, streamed
  bodies or a presigned PUT; objects written to GCS before with the S3
  dialect read `sha256: nil`, and `reconcile_put/4` answers `:mismatch` for
  them.
- `piece.json`: `contract` (name the dialect and its put, delete, stream,
  `if_absent` and presign rows); `operations.config.contract`; `limits`
  (the HEAD-fallback limit, which says it is tested against a loopback stub
  only, now also covers every `:gcs` missing-key head; the limit "a put
  overwrites unless if_absent is given" says that under `:gcs` `if_absent:
  true` is refused; the limit "other S3 implementations are an unverified
  assumption" says that GCS through the `:gcs` dialect rests on the stub
  rows and the upstream contract); `grounding` (add an `upstream` row with
  `"provider": "req_s3"`, the declared provider through which GCS is
  reached, and an `https://` reference to the GCS XML API interoperability
  documentation; do not add a provider to `providers` or to
  `registry/providers.json`: `lib/elzoo/registry.ex` refuses an `upstream`
  row whose provider the Piece does not declare; add the `:gcs` rows to the
  claim of the `test/elzoo/object_store_stub_test.exs` row; and name the
  dialect in the MinIO-only `assumption` row); `files` (add
  `examples/gcs_monitor.exs`, see Monitored). Index files: `docs/plans/release-plan.json`
  `manifest_sha256` and `note` equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/object-store/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

Not changed, but a consumer of the test helper: the root test
`test/elz100_circuit_composition_test.exs` requires
`test/support/object_store_test_helper.exs` and must pass unchanged.

New external dependencies: none. No change to `state/artifact` or to any
other Piece.

## Acceptance

- Stub harness. Extend `test/support/object_store_test_helper.exs`:
  - a stub sends its owner the request head that it received, as
    `{:stub_request, ref, head}`, before it writes the reply, so a test can
    read the request headers; `:silent`, `{:reply, _}` and the sequence mode
    send it, `{:proxy, _, _}` does not;
  - a stub mode answers a sequence of replies, one per connection (for the
    object HEAD then the bucket HEAD); a connection after the last reply
    gets the last reply again.
  The existing stub modes keep their behaviour.
- Config. The default is `:s3`. `:gcs` is accepted. `"gcs"`, `:azure` and
  an explicit `nil` are refused with `{:invalid_config, :dialect}`.
- GCS rows against the loopback stub, answering like observations 1 to 7.
  Each case that reaches the stub reads the request from
  `{:stub_request, ref, head}`:
  - put committed when `x-goog-hash` carries the sent MD5, once as two
    header values in the observed order (`crc32c=…` first, `md5=…` second,
    so a read of the first value alone fails) and once as one
    comma-separated value; the request has `content-md5`,
    `x-amz-meta-elzoo-sha256` and `x-amz-content-sha256` (the hex SHA-256
    of the body, the request shape of observation 7) and no
    `x-amz-checksum-sha256`;
  - put of an empty binary: the request carries `content-md5:
    1B2M2Y8AsgTpgAmY7PhCfg==`, and the result is `committed` when that MD5
    is echoed;
  - put `unknown{unverified}` when `x-goog-hash` is missing, has no `md5=`
    item, or has another MD5;
  - put 400 `BadDigest` gives `refused{checksum_mismatch}` with origin
    `:provider`;
  - put of a stream with a valid `content_sha256` and a length within
    `max_object_bytes` (one that `:s3` would send), put with
    `if_absent: true`, and `presign/3` with `method: :put` each give
    `refused{invalid_request}` with origin `:local`, and the stub sees no
    connection;
  - get with matching metadata is `found`; with another SHA-256 or a
    malformed value it is `unknown{integrity}`; with no metadata and a
    mismatching `x-amz-checksum-sha256` in the response it is `found` with
    `sha256` nil;
  - head returns the metadata SHA-256 in hex when the same response also
    carries a different valid `x-amz-checksum-sha256`;
  - head: object HEAD 404 with no code, then bucket HEAD 200, is `absent`,
    with both replies shaped as observed: the object HEAD 404 carries
    `content-type: application/xml` and a `content-length` but no body, and
    the bucket HEAD 200 carries `transfer-encoding: chunked` and no
    `content-length` (written as a raw reply);
  - delete 204 with `content-length: 0` is `committed` as today; delete
    404 `NoSuchKey` is `committed`; delete 404 `NoSuchBucket` is
    `refused{no_such_bucket}`; the 404 bodies carry a `<Details>` element
    with a marker text (GCS names the bucket and key there), and no result
    or delivery map carries that marker;
  - `to_delivery_result/2` maps each of these rows as its row in the
    existing table.
- `reconcile_put/4` under `:gcs` against the stub: `:match` when the
  metadata SHA-256 equals the intended one; `:mismatch` when it differs;
  `:absent` when the object HEAD is 404 with no code and the bucket HEAD 200
  (the sequence mode).
- `:s3` unchanged. The existing MinIO, stub and Binding tests, and the root
  test `test/elz100_circuit_composition_test.exs`, pass without edits.
  Added stub cases:
  - before you change `lib/`, record from the stub the request header names
    of each `:s3` call on the base commit (put, put with `if_absent: true`,
    get, head with its bucket HEAD, delete, list); the added test asserts
    that each call under `:s3`, and under a Config built with no `dialect`,
    sends exactly those header names and the same values, the SigV4
    signature and date values aside. Among them: put sends `content-type`,
    `content-length` and `x-amz-checksum-sha256` (plus `if-none-match: *`
    with `if_absent: true`) and neither `content-md5` nor
    `x-amz-meta-elzoo-sha256`; get and head send `x-amz-checksum-mode:
    ENABLED`;
  - `OS.new(base)` and `OS.new(base ++ [dialect: :s3])` return equal
    structs;
  - under `:s3`, delete 404 `NoSuchKey` stays `unknown{unexpected}`;
  - no result map of either dialect carries the dialect.
- Secrets. A new stub test, beside the existing checks, runs the `:gcs` rows
  with the stub's credential and asserts `H.free_of?/2` on each result, each
  delivery map and the Config; a successful presign result is checked as
  the existing S11 test checks it, with `inspect/1` of the presign value.
  The existing redaction test stays unchanged.
- Negative controls (record each, then revert it):
  - make the `:gcs` put compare `x-amz-checksum-sha256` as `:s3` does; the
    committed stub case then fails;
  - remove the `:gcs` stream refusal; the stream case then fails.
- Monitored, outside CI. The provider's answer to the `:gcs` put request
  (a correct `Content-MD5` and `x-amz-meta-elzoo-sha256` under SigV4,
  answered 200 with the sent MD5 in the `md5=` item of `x-goog-hash`) was
  observed with raw requests (observation 7). The Piece itself has not run
  against GCS with `dialect: :gcs`: until someone with a bucket runs the
  check below, the Piece's own requests rest on observation 7 and the stub
  rows. Add `examples/gcs_monitor.exs`, the check of the Piece itself
  against a real bucket. Its
  credential Need reads `ELZOO_GCS_ACCESS_KEY_ID` and
  `ELZOO_GCS_SECRET_ACCESS_KEY`, and it reads `ELZOO_GCS_ENDPOINT` and
  `ELZOO_GCS_BUCKET`, as `examples/object_store.exs` reads its variables
  (the Piece reads no environment). It builds a `dialect: :gcs`,
  `region: "auto"` Config and runs, under one new prefix: put, head, get,
  list, presign GET (fetched with Req), `reconcile_put/4`, delete, and
  delete of a missing key. It prints one line per call, the operation and
  its `status` and `reason` only, never a URL, bucket, key ID or secret. It
  exits non-zero when a variable is missing or unless put is `committed`,
  head and get are `found` with the put's SHA-256, list is `listed` with
  the key, the presigned GET answers 200 with the body, `reconcile_put/4`
  is `:match`, and both deletes are `committed`. A person with a bucket and
  an HMAC key runs
  `mix run pieces/integration/object-store/examples/gcs_monitor.exs`; CI
  does not run it. A worker with a bucket runs it and records each printed
  line in the pull request body, by command and outcome only (no bucket,
  project, key ID or person). A worker without a bucket writes that in
  `Assumptions:` (the Piece's own `:gcs` requests were not run against
  GCS; they rest on observation 7, made with raw requests, and the stub
  rows; the example was not run), and the README limit above stays.
- Run `mix test pieces/integration/object-store/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- Before the merge queue, require:
  - a green exact-head hosted `check-piece`;
  - the full-depth independent review of `AGENTS.md` section 6 (the Piece
    has external-effect, unknown-outcome and secret weight);
  - the automated review pass, or its authorized replacement.
