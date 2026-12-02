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
  - Get and head take `metadata.sha256` from `x-amz-meta-elzoo-sha256` with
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
  "hex SHA-256 the provider echoed").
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
  - GCS behaviour is an upstream contract.
  Add a `## Changes` section with a non-breaking entry: the new optional
  setting.
- `piece.json`: `contract` (name the dialect and its put, delete, stream,
  `if_absent` and presign rows); `operations.config.contract`; `limits`
  (the HEAD-fallback limit, which says it is tested against a loopback stub
  only, now also covers every `:gcs` missing-key head); `grounding` (add an
  `upstream` row for the GCS XML API interoperability documentation, and
  name the dialect in the MinIO-only `assumption` row); `files` only if a
  file is added. Index files: `docs/plans/release-plan.json`
  `manifest_sha256` and `note` equal to `contract`, plus the generated views.

Paths:

- `pieces/integration/object-store/**`.
- Its `entries` row in `docs/plans/release-plan.json` (keep the primary `job`).
- The generated index files: `LEDGER.md`, `docs/plans/views.md`,
  `docs/plans/dependencies.mmd`.

New external dependencies: none. No change to `state/artifact` or to any
other Piece.

## Acceptance

- Stub harness. Extend `test/support/object_store_test_helper.exs`:
  - a stub sends its owner the request head that it received, as
    `{:stub_request, ref, head}`, before it writes the reply, so a test can
    read the request headers; `:silent`, `{:reply, _}` and the sequence mode
    send it, `{:proxy, _, _}` does not;
  - a stub mode answers a sequence of replies, one per connection (for the
    object HEAD then the bucket HEAD).
  The existing stub modes keep their behaviour.
- Config. The default is `:s3`. `:gcs` is accepted. `"gcs"`, `:azure` and
  an explicit `nil` are refused with `{:invalid_config, :dialect}`.
- GCS rows against the loopback stub, answering like observations 1 to 6.
  Each case that reaches the stub reads the request from
  `{:stub_request, ref, head}`:
  - put committed when `x-goog-hash` carries the sent MD5, once as two
    header values and once as one comma-separated value; the request has
    `content-md5` and `x-amz-meta-elzoo-sha256` and no
    `x-amz-checksum-sha256`;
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
  - head: object HEAD 404 with no code, then bucket HEAD 200, is `absent`;
  - delete 404 `NoSuchKey` is `committed`; delete 404 `NoSuchBucket` is
    `refused{no_such_bucket}`;
  - `to_delivery_result/2` maps each of these rows as its row in the
    existing table.
- `reconcile_put/4` under `:gcs` against the stub: `:match` when the
  metadata SHA-256 equals the intended one; `:mismatch` when it differs;
  `:absent` when the object HEAD is 404 with no code and the bucket HEAD 200
  (the sequence mode).
- `:s3` unchanged. The existing MinIO, stub and Binding tests pass without
  edits. Added stub cases: an `:s3` put still sends `x-amz-checksum-sha256`
  and sends neither `content-md5` nor `x-amz-meta-elzoo-sha256`; under
  `:s3`, delete 404 `NoSuchKey` stays `unknown{unexpected}`; no result map of
  either dialect carries the dialect.
- Secrets. A new stub test, beside the existing checks, runs the `:gcs` rows
  with the stub's credential and asserts `H.free_of?/2` on each result, each
  delivery map and the Config; a successful presign result is checked as
  the existing S11 test checks it, with `inspect/1` of the presign value.
  The existing redaction test stays unchanged.
- Negative controls (record each, then revert it):
  - make the `:gcs` put compare `x-amz-checksum-sha256` as `:s3` does; the
    committed stub case then fails;
  - remove the `:gcs` stream refusal; the stream case then fails.
- Monitored, outside CI (record in the pull request body, by command and
  outcome only; no bucket, project, key ID or person): one run of put, head,
  get, list, presign GET, `reconcile_put/4`, delete and delete of a missing
  key against a real GCS bucket with an HMAC key and `dialect: :gcs`. If no
  bucket is available to the worker, write that in `Assumptions:`; the stub
  rows are then the evidence.
- Run `mix test pieces/integration/object-store/test`, `mix check --piece
  "$(git merge-base origin/main HEAD)"` and `git diff --check`. Report each
  command and its exit code.
- Before the merge queue, require:
  - a green exact-head hosted `check-piece`;
  - the full-depth independent review of `AGENTS.md` section 6 (the Piece
    has external-effect, unknown-outcome and secret weight);
  - the automated review pass, or its authorized replacement.
