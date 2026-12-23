# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Artifact do
  @moduledoc """
  `state/artifact` (ELZ-096): tenant-owned, versioned artifact *references*
  in the ready Store whose bytes live in the ready `integration/object-store`
  Piece. The Piece owns identity, versioning, integrity verification,
  recorded access terms, expiry and retention; byte transport belongs to
  `Elzoo.ObjectStore`, policy evaluation to the consumer.

  Persistence layout (builder choice per the Contract): one Store stream
  `artifact/<tenant>/<artifact_id>` of self-contained version records under
  head-revision CAS, plus a best-effort tenant index stream
  `artifact-index/<tenant>` — there is no cross-stream transaction, so index
  consistency with commits is best-effort and documented. Object writes are
  content-addressed (`artifacts/<tenant>/<id>/v<version>/<sha256>`); an
  `unknown` put is reconciled by `head`/`reconcile_put` verification, never
  blind re-put.

  Every operation presents `caller = %{tenant, principal, scopes}` — a
  consumer-vouched identity (attribution, not authentication). Read paths
  enforce the recorded access terms and `access_expires_at_unix_ms`; mutating
  operations require `caller.tenant` to equal the record tenant, which is
  structural (the stream is tenant-scoped). Cross-tenant `artifact_id`
  lookup reads a different stream and returns `:not_found`.

  ## Results

  `{:ok, value}` or `{:error, reason}` with
  `reason ∈ :not_found | :access_denied | :expired | :deleted | :too_large |
  :invalid | {:invalid, field} | {:integrity_mismatch, info} |
  {:commit_failed, info} | :staging_expired | :store_unavailable |
  :caller_transaction | {:object_store_refused, reason} |
  :object_store_absent | {:object_store_unknown, reason}`.

  `{:commit_failed, %{expected, observed}}` is the Store CAS conflict (the
  losing commit changes nothing); `{:commit_failed, :indeterminate}` is the
  Store's unknown outcome — the write may have committed; `status/2` (or the
  ready Store's `confirm/5` by nonce) reveals the truth on the next call.
  """

  alias Elzoo.Artifact.{CheckpointTree, Record, Telemetry}
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.{Codec, Store}
  alias Elzoo.ObjectStore.Config

  @cure :"Cure.Elzoo.Artifact"
  @page 1_000
  @put_retries 2
  @max_list 100
  @max_index_repair_children 2_048

  defstruct [
    :store,
    :object_store,
    :clock,
    :fold,
    :limits,
    :max_bytes,
    :max_metadata_bytes,
    :staging_ttl_ms,
    :hash_format,
    :checkpoint_rows,
    :checkpoint_chunk_records,
    :checkpoint_fanout,
    :object_opts
  ]

  @doc "Artifact kinds to merge into the consumer's fold (all `:non_state_bearing`)."
  def kinds, do: Record.kinds()

  @doc "Reserved Store fold version for the incremental artifact and position roots."
  def checkpoint_version, do: CheckpointTree.checkpoint_version()

  @doc """
  Build the Piece. Options:

  - `store` — a ready Store term `{module, opts}`; its `opts.fold` and
    `opts.limits` are the source of truth (`fold.kinds` must contain
    `kinds/0`, `1` must be in `fold.versions`, `limits.max_record_bytes >=
    4_096`, `max_batch_size >= 1`). The PostgreSQL Store for durability, the
    Memory double for tests.
  - `object_store` — an `%Elzoo.ObjectStore.Config{}` binding (its credential
    Need resolves per call inside object-store; this Piece stores no
    credential material).
  - `clock` — a zero-arity function returning unix milliseconds (default
    `System.os_time(:millisecond)`), or `{:manual, pid}` accepting
    `GenServer.call(pid, :now)`.
  - `max_bytes` — staged byte bound, `1..min(object_store.max_object_bytes)`
    (default `min(16 MiB, max_object_bytes)`).
  - `max_metadata_bytes` — encoded-metadata bound, `1..65_536` (default
    `4_096`).
  - `staging_ttl_ms` — staging record lifetime; a commit later than
    `staged_at + staging_ttl_ms` is `:staging_expired` (default
    `3_600_000`).
  - `hash_format` — the declared content-hash format stamped on new records,
    positive `1..255` (default `1`; a format change is a declared migration,
    never silent reinterpretation).
  - `checkpoint_rows` — automatic checkpoint threshold, `16..100_000`
    (default 64). Use `:never` to disable automatic writes.
  - `checkpoint_chunk_records` — maximum records per chunk, `1..4_096`
    (default 64). Encoding limits can require smaller chunks.
  - `checkpoint_fanout` — maximum child entries per node, `2..256`
    (default 64). Encoding limits can require smaller nodes.
  - `object_opts` — keyword options forwarded to every `Elzoo.ObjectStore`
    call (for example `deadline_ms`); empty by default.

  No environment reads; no root Application.
  """
  def new(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      build_artifact(opts)
    else
      {:error, {:invalid, :opts}}
    end
  end

  def new(_), do: {:error, {:invalid, :opts}}

  defp build_artifact(opts) do
    store = Keyword.get(opts, :store)
    object_store = Keyword.get(opts, :object_store)
    clock = clock_fun(Keyword.get(opts, :clock))

    store_opts =
      case store do
        {m, o} when is_atom(m) and is_map(o) and not is_struct(o) ->
          o

        {m, o} when is_atom(m) and is_list(o) ->
          if Keyword.keyword?(o), do: Map.new(o), else: %{}

        _ ->
          %{}
      end

    fold = Map.get(store_opts, :fold)
    limits = Map.get(store_opts, :limits)
    max_bytes = Keyword.get(opts, :max_bytes)
    max_meta = Keyword.get(opts, :max_metadata_bytes, 4_096)
    ttl = Keyword.get(opts, :staging_ttl_ms, 3_600_000)
    fmt = Keyword.get(opts, :hash_format, 1)
    object_opts = Keyword.get(opts, :object_opts, [])
    checkpoint_rows = Keyword.get(opts, :checkpoint_rows, 64)
    checkpoint_chunk_records = Keyword.get(opts, :checkpoint_chunk_records, 64)
    checkpoint_fanout = Keyword.get(opts, :checkpoint_fanout, 64)

    cond do
      not match?({module, _} when is_atom(module), store) ->
        {:error, {:invalid, :store}}

      not match?(%Config{}, object_store) ->
        {:error, {:invalid, :object_store}}

      clock == :error ->
        {:error, {:invalid, :clock}}

      not (Codec.fold_valid?(fold) and
             Map.take(fold.kinds, Map.keys(Record.kinds())) == Record.kinds() and
               Record.version() in fold.versions) ->
        {:error, {:invalid, :fold}}

      not (is_map(limits) and is_integer(Map.get(limits, :max_record_bytes)) and
             limits.max_record_bytes >= 4_096 and
             is_integer(Map.get(limits, :max_batch_size)) and limits.max_batch_size >= 1) ->
        {:error, {:invalid, :limits}}

      not (is_nil(max_bytes) or (is_integer(max_bytes) and max_bytes >= 1)) ->
        {:error, {:invalid, :max_bytes}}

      not (is_integer(max_meta) and max_meta in 1..65_536) ->
        {:error, {:invalid, :max_metadata_bytes}}

      not (is_integer(ttl) and ttl >= 1) ->
        {:error, {:invalid, :staging_ttl_ms}}

      not (is_integer(fmt) and fmt in 1..255) ->
        {:error, {:invalid, :hash_format}}

      checkpoint_rows != :never and
          not (is_integer(checkpoint_rows) and checkpoint_rows in 16..100_000) ->
        {:error, {:invalid, :checkpoint_rows}}

      not (is_integer(checkpoint_chunk_records) and checkpoint_chunk_records in 1..4_096) ->
        {:error, {:invalid, :checkpoint_chunk_records}}

      not (is_integer(checkpoint_fanout) and checkpoint_fanout in 2..256) ->
        {:error, {:invalid, :checkpoint_fanout}}

      checkpoint_rows != :never and
          not (is_integer(Map.get(limits, :max_checkpoint_bytes)) and
                   limits.max_checkpoint_bytes >= limits.max_record_bytes + 1_024) ->
        {:error, {:invalid, :max_checkpoint_bytes}}

      not Keyword.keyword?(object_opts) ->
        {:error, {:invalid, :object_opts}}

      true ->
        bound = if max_bytes, do: max_bytes, else: min(16_777_216, object_store.max_object_bytes)

        if bound > object_store.max_object_bytes do
          {:error, {:invalid, :max_bytes}}
        else
          {:ok,
           %__MODULE__{
             store: store,
             object_store: object_store,
             clock: clock,
             fold: fold,
             limits: limits,
             max_bytes: bound,
             max_metadata_bytes: max_meta,
             staging_ttl_ms: ttl,
             hash_format: fmt,
             checkpoint_rows: checkpoint_rows,
             checkpoint_chunk_records: checkpoint_chunk_records,
             checkpoint_fanout: checkpoint_fanout,
             object_opts: object_opts
           }}
        end
    end
  end

  defp clock_fun(nil), do: fn -> System.os_time(:millisecond) end
  defp clock_fun(f) when is_function(f, 0), do: f
  defp clock_fun({:manual, pid}) when is_pid(pid), do: fn -> GenServer.call(pid, :now) end
  defp clock_fun(_), do: :error

  defp read_clock_raw(art) do
    now = art.clock.()
    if Record.stamp?(now), do: {:ok, now}, else: {:invalid, now}
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp read_clock(art) do
    case read_clock_raw(art) do
      {:ok, now} -> {:ok, now}
      _ -> {:error, :invalid}
    end
  end

  # ── stage / commit / abort / put / new_version ───────────────────────

  @doc """
  `stage/3` of the Contract: `stage(art, caller, artifact_id, input)`.
  Validates bounds and segments, hashes the bytes under the declared
  `hash_format`, appends the staging record (`upload: :uncertain`) through
  the Store CAS, and only then `ObjectStore.put`s the content-addressed key
  (ELZ-491), so no byte is written without a record. A lost CAS, a rejection
  or an indeterminate append writes no byte. A `refused` put aborts the
  version it just recorded and returns the typed failure; a committed and an
  unknown put both return the record, and the staged event's `upload`
  metadata says which was observed. The record's `:uncertain` is resolved by
  `commit`/`status` verification, never blind re-put. `input` keys: `bytes`, `media_type` (default
  `application/octet-stream`), `access` (default
  `%{tenant: caller.tenant, principals: :any, scopes: :any}`; a supplied
  `access.tenant` must equal `caller.tenant`), `metadata` (JSON-encodable,
  ≤ `max_metadata_bytes` encoded), `access_expires_at_unix_ms` and `retain_until_unix_ms`
  (`:never` or a unix-ms stamp; both default `:never` and must be declared
  explicitly by the caller or defaulted by the Piece — they are always
  recorded).
  """
  def stage(art, caller, artifact_id, input) do
    case do_stage(art, caller, artifact_id, input) do
      {:ok, rec, _upload} -> {:ok, rec}
      {:error, _} = failure -> failure
    end
  end

  # stage/4 plus the outcome of its own object put (`:committed` or `:uncertain`), which
  # put/5 needs to tell an acknowledged upload from an unknown one.
  defp do_stage(art, caller, artifact_id, input) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         {:ok, in_norm} <- input(input, art, caller),
         {:ok, now} <- read_clock(art) do
      case load(art, caller.tenant, artifact_id, [:max_version]) do
        {:error, reason} ->
          {:error, reason}

        {:ok, view} ->
          version = view.folded.max_version + 1
          sha = Record.content_hash(art.hash_format, in_norm.bytes)
          osha = Base.encode16(:crypto.hash(:sha256, in_norm.bytes), case: :lower)

          key =
            Record.object_key(caller.tenant, artifact_id, version, sha, Record.stage_segment())

          rec = %{
            artifact_id: artifact_id,
            version: version,
            tenant: caller.tenant,
            sha256: sha,
            hash_format: art.hash_format,
            object_sha256: osha,
            size_bytes: byte_size(in_norm.bytes),
            media_type: in_norm.media_type,
            object_key: key,
            access: in_norm.access,
            created_at_unix_ms: now,
            state_at: now,
            access_expires_at_unix_ms: in_norm.access_expires_at_unix_ms,
            retain_until_unix_ms: in_norm.retain_until_unix_ms,
            metadata: in_norm.metadata,
            upload: :committed,
            state: :staging
          }

          payload_size = Record.max_payload_bytes(rec)

          if payload_size > art.limits.max_record_bytes do
            {:error, :too_large}
          else
            # ELZ-491: the staging record is the intent. It is appended before any byte is
            # written, so every key that this Piece writes is named by a record first and the
            # staging TTL (reap) and the deleted-cleanup sweep cover it. The record cannot know
            # the upload outcome, so it says :uncertain; commit/status verification resolves it.
            rec = %{rec | upload: :uncertain}

            case stage_record(art, view, rec) do
              {:ok, rec} -> upload(art, caller, rec, in_norm.bytes)
              {:error, _} = failure -> failure
            end
          end
      end
    else
      {:error, _} = failure -> failure
    end
  end

  # The object put after the staging record. A refused put aborts the record it just wrote (its
  # object delete is reported by the deleted event); a failed abort leaves the version staging
  # for reap/3 or delete_all/3. The staged event carries the observed outcome.
  defp upload(art, caller, rec, bytes) do
    case put_object(art, rec.object_key, bytes, rec.media_type) do
      :ok ->
        Telemetry.staged(%{rec | upload: :committed})
        {:ok, rec, :committed}

      {:uncertain, _} ->
        Telemetry.staged(rec)
        {:ok, rec, :uncertain}

      {:refused, :local, reason} ->
        # origin: :local is attested no-send (no HTTP PUT was dispatched); abort the
        # staging record without issuing an HTTP DELETE (which would otherwise target a
        # key never uploaded or honor a mismatched caller "delete" declaration).
        _ = abort_without_delete(art, caller, rec.artifact_id, rec.version)
        {:error, {:object_store_refused, reason}}

      {:refused, _origin, reason} ->
        _ =
          abort(
            %{art | object_opts: delete_after_put_opts(art.object_opts)},
            caller,
            %{artifact_id: rec.artifact_id, version: rec.version}
          )

        {:error, {:object_store_refused, reason}}
    end
  end

  defp stage_record(art, view, rec) do
    case append(art, view, [
           {Record.staged(), Record.version(), Record.payload(rec)}
         ]) do
      {:committed, _} ->
        index(art, rec.tenant, rec.artifact_id, rec.created_at_unix_ms)
        {:ok, rec}

      {:error, _} = failure ->
        failure
    end
  end

  @doc """
  `commit/3` of the Contract: `commit(art, caller, artifact_id, version)`.
  Verifies object presence and size/hash evidence through `reconcile_put`
  (the recorded transport checksum and size, never blind re-put) before the
  Store write flips `staging → committed`. Re-committing a committed version
  is idempotent: it writes nothing and returns `{:ok, record}` to a caller
  the version's own recorded terms and expiry admit, and the typed read
  refusal (`:access_denied`, `:expired`) to any other caller of the tenant.
  """
  def commit(art, caller, artifact_id, version) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         :ok <- check_version(version),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [:head, {:version, version}]),
         {:ok, rec} <- fetch(view, artifact_id, version),
         {:ok, now} <- read_clock(art) do
      cond do
        # No transition happens here: the answer is a read of the record, so
        # it passes the record's own terms like get/4 and status/3.
        rec.state == :committed ->
          access(rec, caller, now)

        rec.state == :deleted ->
          {:error, :deleted}

        rec.state_at + art.staging_ttl_ms <= now ->
          {:error, :staging_expired}

        true ->
          case append_gate(view.folded.head, caller, now) do
            :ok ->
              case verify(art, rec) do
                :ok -> commit_record(art, view, rec, now)
                {:error, _} = failure -> failure
              end

            {:error, _} = failure ->
              failure
          end
      end
    end
  end

  # Promoting a staging version on an artifact that already has a committed
  # head requires passing that head's recorded access terms and
  # `access_expires_at_unix_ms` — the same rule as reads, so a caller denied by the
  # current head cannot append a new head through any path (`put`,
  # `new_version` or a manual stage+commit). The first committed head is
  # ungated creation: there is no prior access face to enforce. `stage`
  # itself stays tenant-scoped only — a staging record never becomes a head
  # without passing this gate, and it expires through `staging_ttl_ms`/`reap`.
  defp append_gate(nil, _caller, _now), do: :ok

  defp append_gate(head, caller, now) do
    case access(head, caller, now) do
      {:ok, _} -> :ok
      {:error, _} = failure -> failure
    end
  end

  defp commit_record(art, view, rec, now) do
    case transition(art, view, rec, :commit, now) do
      {:ok, committed, _view} ->
        Telemetry.committed(committed)
        {:ok, committed}

      {:error, _} = failure ->
        failure
    end
  end

  @doc """
  `abort/2` of the Contract: `abort(art, caller, %{artifact_id, version})`.
  `staging → deleted` plus a best-effort object delete whose outcome is
  reported (`:deleted`, `:refused`, `:unknown`, `:absent`), never hidden.
  """
  def abort(art, caller, %{artifact_id: artifact_id, version: version}) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         :ok <- check_version(version) do
      terminate(art, caller, artifact_id, version, :abort)
    end
  end

  def abort(_, _, _), do: {:error, :invalid}

  @doc """
  `put/4` of the Contract: `put(art, caller, artifact_id, input, opts \\ [])`.
  `stage` + `commit` convenience on the next version (`max + 1`; `v1` for a
  new artifact). A Store CAS conflict retries the whole sequence at most
  #{@put_retries} times; an indeterminate Store write is never retried —
  `status` reconciles. `opts` forwards to `Elzoo.ObjectStore.put/4`.
  """
  def put(art, caller, artifact_id, input, opts \\ []) do
    if Keyword.keyword?(opts),
      do: do_put(art, caller, artifact_id, input, opts, @put_retries),
      else: {:error, :invalid}
  end

  # stage+commit under one bounded conflict retry: a CAS conflict on either
  # write usually means a version race; an indeterminate write is never
  # retried (its outcome is unknown — status reconciles). A version this call
  # staged and then abandons on a definite commit failure is aborted first, so
  # it does not stay `:staging` (ELZ-487).
  defp do_put(art, caller, artifact_id, input, object_opts, retries) do
    merged_opts = merge_opts(art.object_opts, object_opts)
    art_put = %{art | object_opts: merged_opts}
    art_verify = %{art | object_opts: non_put_object_opts(merged_opts)}
    art_abandon = %{art | object_opts: delete_after_put_opts(merged_opts)}

    case do_stage(art_put, caller, artifact_id, input) do
      {:ok, rec, upload} ->
        case commit(art_verify, caller, artifact_id, rec.version) do
          {:ok, _} = ok ->
            ok

          {:error, reason} = failure ->
            if abandon?(reason, upload),
              do: _ = abandon(art_abandon, caller, artifact_id, rec.version, @put_retries)

            case reason do
              {:commit_failed, %{observed: _}} when retries > 0 ->
                do_put(art, caller, artifact_id, input, object_opts, retries - 1)

              _ ->
                failure
            end
        end

      {:error, {:commit_failed, %{observed: _}}} when retries > 0 ->
        do_put(art, caller, artifact_id, input, object_opts, retries - 1)

      {:error, _} = failure ->
        failure
    end
  end

  # The abort of an abandoned version. An abort that loses its own CAS to another writer is
  # tried again (it reloads), at most #{@put_retries} more times; then the version stays
  # staging, reported by no event, for delete_all/3 or reap/3. Its result never changes put's.
  defp abandon(art, caller, artifact_id, version, tries) do
    case abort(art, caller, %{artifact_id: artifact_id, version: version}) do
      {:error, {:commit_failed, %{expected: _, observed: _}}} when tries > 0 ->
        abandon(art, caller, artifact_id, version, tries - 1)

      result ->
        result
    end
  end

  # The definite commit failures after which put/5 aborts the version it staged. An absent
  # object aborts only when this call's own upload was acknowledged; after an unknown upload
  # the object may still land. Every other failure keeps the version for commit/status, or
  # for delete_all/3 and reap/3.
  defp abandon?({:commit_failed, %{expected: _, observed: _}}, _upload), do: true

  defp abandon?({:commit_failed, %{evidence: e}}, _upload)
       when e in [:object_mismatch, :size_mismatch], do: true

  defp abandon?({:commit_failed, %{evidence: :absent}}, upload), do: upload == :committed
  defp abandon?(reason, _upload), do: reason in [:staging_expired, :access_denied, :expired]

  defp merge_opts(base, extra), do: Keyword.merge(base || [], extra || [])

  @doc """
  `new_version/4` of the Contract: `new_version(art, caller, artifact_id,
  input, opts \\ [])` — the same as `put` on an existing `artifact_id`
  (at least one recorded version, any state), `version = max + 1`; otherwise
  `:not_found`.

  Appending to an artifact that already has a committed head enforces that
  head's recorded access terms and `access_expires_at_unix_ms` — the same rule as
  reads. A caller denied by the head gets its typed failure and cannot
  append through any path: `commit` re-checks the gate before every
  `staging → committed` transition (covering manual `stage`+`commit` and
  `put`), so the early check here only fails faster. With no committed
  head there is no access face yet and appends follow the base mutation
  rule (tenant equality) — the first commit establishes the face. The new
  version's declared `access` is the caller's own declaration: a caller
  who passed the head's terms may narrow or widen them (widening policy
  beyond the recorded terms is consumer-owned; the presented identity is
  consumer-vouched attribution, not authentication).
  """
  def new_version(art, caller, artifact_id, input, opts \\ []) do
    with :ok <- check_caller(caller), :ok <- check_segment(:artifact_id, artifact_id) do
      case load(art, caller.tenant, artifact_id, [:head, :max_version]) do
        {:error, reason} ->
          {:error, reason}

        {:ok, view} ->
          if view.folded.max_version >= 1 do
            with {:ok, now} <- read_clock(art),
                 :ok <- append_gate(view.folded.head, caller, now) do
              put(art, caller, artifact_id, input, opts)
            end
          else
            {:error, :not_found}
          end
      end
    end
  end

  # ── reads ────────────────────────────────────────────────────────────

  @doc """
  `head/3` of the Contract: `head(art, caller, artifact_id, opts \\ [])`.
  The artifact's head — its highest committed non-`deleted` version — with
  the recorded access terms and `access_expires_at_unix_ms` enforced.
  """
  def head(art, caller, artifact_id, _opts \\ []) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [:head]) do
      case view.folded.head do
        nil ->
          {:error, :not_found}

        rec ->
          with {:ok, now} <- read_clock(art), do: access(rec, caller, now)
      end
    end
  end

  @doc """
  `get/3` of the Contract: `get(art, caller, artifact_id, version)` with
  `version` a positive integer or `:head`. Downloads the bytes and recomputes
  SHA-256 over `<<hash_format, bytes>>` under the record's *stored* format
  before returning them; a disagreement is
  `{:error, {:integrity_mismatch, info}}` and the bytes are never served.
  """
  def get(art, caller, artifact_id, version) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         :ok <- check_version(version),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [version_need(version)]),
         {:ok, rec} <- fetch(view, artifact_id, version),
         {:ok, now} <- read_clock(art) do
      cond do
        rec.state == :deleted ->
          {:error, :deleted}

        rec.state != :committed ->
          {:error, {:invalid, :state}}

        true ->
          case access(rec, caller, now) do
            {:ok, _} ->
              download(art, rec)

            {:error, _} = failure ->
              failure
          end
      end
    end
  end

  defp download(art, rec) do
    case Elzoo.ObjectStore.get(
           art.object_store,
           rec.object_key,
           non_put_object_opts(art.object_opts)
         ) do
      %{status: :found, metadata: meta, body: body} ->
        observed = Record.content_hash(rec.hash_format, body)

        cond do
          observed == rec.sha256 and meta.size == rec.size_bytes ->
            {:ok, %{record: rec, bytes: body}}

          true ->
            Telemetry.integrity_failure(rec, :get)

            {:error,
             {:integrity_mismatch,
              %{
                artifact_id: rec.artifact_id,
                version: rec.version,
                expected: rec.sha256,
                observed: observed,
                expected_bytes: rec.size_bytes,
                observed_bytes: meta.size
              }}}
        end

      %{status: :absent} ->
        {:error, :object_store_absent}

      %{status: :refused, reason: reason} ->
        {:error, {:object_store_refused, reason}}

      %{status: :unknown, reason: reason} ->
        {:error, {:object_store_unknown, reason}}
    end
  end

  @doc """
  `list/3` of the Contract: `list(art, caller, limit, cursor)`. One bounded
  page (≤ #{@max_list}) of the caller-tenant index: `{artifact_id, head}`
  entries for committed heads the caller may access under the recorded terms
  and `access_expires_at_unix_ms` (denied or expired entries are omitted; staging or
  fully deleted artifacts are not listed). `cursor` is `nil` (from the
  start) or a previously returned `next_cursor`; the index is best-effort —
  its consistency with commits is documented, not guaranteed. A storage
  failure while loading an indexed artifact's stream fails the whole page
  with the typed error — a storage failure never looks like a valid
  filtered page.
  """
  def list(art, caller, limit, cursor) do
    offset = cursor || 0

    with :ok <- check_caller(caller),
         :ok <- check_list(limit, cursor),
         {:ok, view} <- index_rows(art, caller.tenant, {:page, offset, limit}),
         {:ok, _now} <- read_clock(art) do
      if view.index_write?, do: maybe_checkpoint(art, view, :position)
      {ids, count} = index_page(view, offset, limit)
      results = Enum.map(ids, &list_entry(art, caller, &1))

      case Enum.find(results, &match?({:error, _}, &1)) do
        nil ->
          entries = for {:ok, entry} <- results, do: entry
          next = if offset + limit < count, do: offset + limit
          {:ok, %{entries: entries, cursor: next}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp index_page(%{partial?: true, page_ids: ids, index_count: count}, _offset, _limit),
    do: {ids, count}

  defp index_page(%{ids: ids}, offset, limit), do: {Enum.slice(ids, offset, limit), length(ids)}

  defp list_entry(art, caller, artifact_id) do
    case load(art, caller.tenant, artifact_id, [:head]) do
      {:ok, %{folded: %{head: nil}}} ->
        :skip

      {:ok, %{folded: %{head: rec}}} ->
        with {:ok, now} <- read_clock(art) do
          case access(rec, caller, now) do
            {:ok, head_rec} -> {:ok, %{artifact_id: artifact_id, head: head_rec}}
            {:error, _} -> :skip
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  `versions/2` of the Contract: `versions(art, caller, artifact_id)`. The
  recorded versions of the artifact, sorted ascending, after enforcing the
  head record's (or the latest record's, when nothing is committed) access
  terms and `access_expires_at_unix_ms` — then filtered again per version: each
  returned record must satisfy *its own* recorded terms and expiry against
  the caller. Versions the caller may not access are omitted entirely
  (their terms, keys and metadata are never disclosed), the same rule
  `list/4` applies to denied heads.
  """
  def versions(art, caller, artifact_id) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         {:ok, view} <- load(art, caller.tenant, artifact_id) do
      case latest_for_access(view.folded) do
        nil ->
          {:error, :not_found}

        rec ->
          with {:ok, now} <- read_clock(art),
               {:ok, _} <- access(rec, caller, now) do
            visible =
              view.folded.versions
              |> Map.values()
              |> Enum.sort_by(& &1.version)
              |> Enum.filter(&match?({:ok, _}, access(&1, caller, now)))

            {:ok, visible}
          end
      end
    end
  end

  defp latest_for_access(%{head: %{state: :committed} = head}), do: head

  defp latest_for_access(%{versions: v, max_version: max}) when max >= 1,
    do: Map.get(v, max)

  defp latest_for_access(_), do: nil

  # ── delete / reap / status ───────────────────────────────────────────

  @doc """
  `delete/3` of the Contract: `delete(art, caller, artifact_id, version)`.
  `committed → deleted` under the recorded access terms and
  `access_expires_at_unix_ms`, plus a best-effort reported object delete. A staging
  version is `{:error, {:invalid, :state}}` — `abort` is its transition.
  """
  def delete(art, caller, artifact_id, version) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         :ok <- check_version(version),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [version_need(version)]),
         {:ok, rec} <- fetch(view, artifact_id, version) do
      cond do
        rec.state == :deleted ->
          {:error, :deleted}

        true ->
          with {:ok, now} <- read_clock(art),
               :ok <- mutate_access(rec, caller, now) do
            terminate(art, caller, artifact_id, version, :delete, view, rec)
          end
      end
    end
  end

  @doc """
  `reap/3`: `reap(art, caller, artifact_id)`. Records past
  `access_expires_at_unix_ms` or `retain_until_unix_ms`, and staging records past
  `staging_ttl_ms`, move to `:deleted` in bounded CAS batches and their bytes are
  deleted best-effort and reported. Pending deleted versions are retried
  under `cleanup`. Confirmations are appended only after a successful
  delete observed at or beyond the late-upload window and deletion stamp.
  `confirmed` lists acknowledged confirmations; a stopped confirmation
  append adds `confirm_interrupted: reason`. Caller-driven only.
  `caller.tenant` must equal the artifact's tenant.
  """
  def reap(art, caller, artifact_id) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         {:ok, now} <- read_clock(art),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [{:reap, now, art.staging_ttl_ms}]) do
      due =
        view.folded.versions
        |> Map.values()
        |> Enum.filter(&due?(&1, now, art.staging_ttl_ms))
        |> Enum.sort_by(& &1.version)
        |> Enum.map(&%{&1 | state: :deleted, state_at: now})

      {reaped, next, interruption} =
        due
        |> Enum.chunk_every(art.limits.max_batch_size)
        |> Enum.reduce_while({[], view, nil}, fn batch, {acc, append_view, _} ->
          specs = Enum.map(batch, &{Record.deleted(), Record.version(), Record.payload(&1)})

          case append(art, append_view, specs) do
            {:committed, updated} -> {:cont, {acc ++ batch, updated, nil}}
            {:error, _} = failure -> {:halt, {acc, append_view, failure}}
          end
        end)

      object_results = delete_records(art, reaped)
      cleanup_results = delete_records(art, pending_cleanup(view.folded))

      {_next, confirmed, confirm_interruption} =
        if interruption,
          do: {next, [], nil},
          else: confirm_absences(art, next, Map.merge(object_results, cleanup_results), now)

      for record <- reaped do
        Telemetry.deleted(
          record,
          :reap,
          object_results[record.version],
          record.version in confirmed
        )
      end

      result = %{
        reaped: Enum.map(reaped, & &1.version),
        object: object_results,
        cleanup: cleanup_results,
        confirmed: confirmed
      }

      result = if interruption, do: Map.put(result, :interrupted, interruption), else: result

      result =
        if confirm_interruption,
          do: Map.put(result, :confirm_interrupted, confirm_interruption),
          else: result

      {:ok, result}
    end
  end

  defp delete_records(art, records) do
    Map.new(records, &{&1.version, delete_object(art, &1.object_key)})
  end

  defp due?(%{state: :staging} = rec, now, ttl),
    do:
      rec.state_at + ttl <= now or past?(rec.access_expires_at_unix_ms, now) or
        past?(rec.retain_until_unix_ms, now)

  defp due?(rec, now, _ttl),
    do:
      rec.state != :deleted and
        (past?(rec.access_expires_at_unix_ms, now) or past?(rec.retain_until_unix_ms, now))

  defp past?(:never, _now), do: false
  defp past?(stamp, now), do: stamp <= now

  @doc """
  `delete_all/3`: `delete_all(art, caller, artifact_id)`. Moves every recorded
  version that is not `:deleted` to `:deleted`, whatever `versions/3` would
  show the caller, and deletes its bytes best-effort. The event of each
  version is the Cure `erase_event/2`: a staging version is aborted and a due
  committed version (past `access_expires_at_unix_ms` or
  `retain_until_unix_ms`) is reaped under the tenant rule; any other
  committed version is deleted under its own recorded terms, and a version
  they deny is left unchanged under `refused`. The transitions are appended
  in CAS batches of `max_batch_size`; a CAS conflict reloads and retries the
  remaining versions at most #{@put_retries} more times, then the call stops
  with `interrupted: reason` (the bare reason of the failing append), as any
  other append failure does at once. Pending deleted versions are retried
  under `cleanup`. Confirmations follow successful eligible deletes and
  are reported under `confirmed`; their append failures use `interrupted`.
  After object deletes and confirmations, a moved head reloads and runs
  another pass within the same retry budget.

  `{:ok, %{deleted, object, cleanup, confirmed, refused, unsettled, complete}}`
  (plus `interrupted`). A never-committed version with an uncertain upload
  inside its window is `unsettled`. Completion requires no refusal,
  interruption or unsettled version and every version deleted with an
  acknowledged confirmation or, for an ever-committed version inside its
  window, successful deletion observed in this call. Confirmed versions
  are skipped; pending versions are retried even after earlier completion.
  If a retry sees a concurrent confirmation, a version this call moved
  may need no object delete and so may be absent from its object map.
  `{:error, :not_found}` when the artifact has no recorded version.
  """
  def delete_all(art, caller, artifact_id) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [:cleanup_all]) do
      if view.folded.max_version == 0 do
        {:error, :not_found}
      else
        acc = %{moved: [], object: %{}, cleanup: %{}, confirmed: []}
        {:ok, sweep(art, caller, artifact_id, view, @put_retries, acc)}
      end
    end
  end

  # Each pass uses its own pre-delete reading and retries every still-pending
  # version, including those moved by earlier passes. The head recheck is
  # against our own last acknowledged append, including confirmations.
  defp sweep(art, caller, artifact_id, view, tries, acc) do
    {view, moved, refused, interruption, tries} =
      erase(art, caller, artifact_id, view, tries, [])

    {now, clock_interruption} =
      case read_clock_raw(art) do
        {:ok, t} -> {t, nil}
        {:invalid, t} when is_integer(t) -> {t, nil}
        _ -> {nil, :invalid}
      end

    interruption = interruption || clock_interruption
    all_moved = acc.moved ++ moved
    moved_versions = MapSet.new(all_moved, fn {rec, _cause} -> rec.version end)

    {owned, prior} =
      view.folded
      |> pending_cleanup()
      |> Enum.split_with(&MapSet.member?(moved_versions, &1.version))

    object = delete_records(art, owned)
    cleanup = delete_records(art, prior)

    # Preserve the sweep's bounded head-movement retry before starting
    # confirmations. A conflict in an actual confirmation append stops
    # the call instead; it is not part of the lifecycle retry budget.
    interruption = interruption || changed_head(art, view)

    {next, confirmed, confirm_interruption} =
      if interruption,
        do: {view, [], nil},
        else: confirm_absences(art, view, Map.merge(object, cleanup), now)

    for {record, cause} <- moved, Map.has_key?(object, record.version) do
      Telemetry.deleted(record, cause, object[record.version], record.version in confirmed)
    end

    acc = %{
      moved: all_moved,
      object: Map.merge(acc.object, object),
      cleanup: Map.merge(acc.cleanup, cleanup),
      confirmed: acc.confirmed ++ confirmed
    }

    revision = next.head.revision

    interruption =
      interruption || confirm_interruption ||
        if(confirmed != [], do: changed_head(art, next))

    case interruption do
      {:moved, _} when tries > 0 ->
        case load(art, caller.tenant, artifact_id, [:cleanup_all]) do
          {:ok, fresh} -> sweep(art, caller, artifact_id, fresh, tries - 1, acc)
          {:error, reason} -> result(art, next, acc, refused, reason, now)
        end

      {:moved, observed} ->
        reason = {:commit_failed, %{expected: revision, observed: observed}}
        result(art, next, acc, refused, reason, now)

      reason ->
        result(art, next, acc, refused, reason, now)
    end
  end

  defp changed_head(art, view) do
    revision = view.head.revision

    case store_head(art, view.stream) do
      {:ok, %{revision: ^revision}} -> nil
      {:ok, %{revision: observed}} -> {:moved, observed}
      {:error, reason} -> reason
    end
  end

  defp result(art, view, acc, refused, interruption, now) do
    unsettled =
      view.folded
      |> pending_cleanup()
      |> Enum.filter(
        &(&1.upload == :uncertain and not MapSet.member?(view.folded.committed, &1.version) and
            (not is_integer(now) or &1.created_at_unix_ms + art.staging_ttl_ms > now))
      )
      |> Enum.map(& &1.version)
      |> Enum.sort()

    outcomes = Map.merge(acc.object, acc.cleanup)

    complete =
      refused == %{} and is_nil(interruption) and unsettled == [] and
        Enum.all?(Map.values(view.folded.versions), fn rec ->
          rec.state == :deleted and
            (Map.has_key?(view.folded.absent_at, rec.version) or
               (MapSet.member?(view.folded.committed, rec.version) and
                  Record.stamp?(now) and
                  rec.created_at_unix_ms + art.staging_ttl_ms > now and
                  Map.get(outcomes, rec.version) in [:deleted, :absent]))
        end)

    result = %{
      deleted: acc.moved |> Enum.map(fn {rec, _} -> rec.version end) |> Enum.sort(),
      object: acc.object,
      cleanup: acc.cleanup,
      confirmed: Enum.sort(acc.confirmed),
      refused: refused,
      unsettled: unsettled,
      complete: complete
    }

    if interruption, do: Map.put(result, :interrupted, interruption), else: result
  end

  # The versions of `view` that are not yet `:deleted`, moved in CAS batches: the view it read
  # last, the versions moved (with their cause), the refused ones, the interruption, the stream
  # revision after its last append and the tries left. On a CAS conflict it reloads and runs
  # again with one try less.
  defp erase(art, caller, artifact_id, view, tries, moved) do
    non_deleted =
      view.folded.versions
      |> Map.values()
      |> Enum.reject(&(&1.state == :deleted))

    case read_clock_raw(art) do
      {:ok, now} ->
        do_erase(art, caller, artifact_id, view, tries, moved, non_deleted, now)

      {:invalid, _} when non_deleted == [] ->
        {view, moved, %{}, nil, tries}

      _ ->
        {view, moved, %{}, :invalid, tries}
    end
  end

  defp do_erase(art, caller, artifact_id, view, tries, moved, non_deleted, now) do
    {due, refused} =
      non_deleted
      |> Enum.sort_by(& &1.version)
      |> Enum.reduce({[], %{}}, fn rec, {due, refused} ->
        event =
          apply(@cure, :erase_event, [
            state_tag(rec.state),
            past?(rec.access_expires_at_unix_ms, now) or past?(rec.retain_until_unix_ms, now)
          ])

        allowed = if event == :EvDelete, do: mutate_access(rec, caller, now), else: :ok

        case allowed do
          :ok -> {[{rec, cause(event)} | due], refused}
          {:error, reason} -> {due, Map.put(refused, rec.version, reason)}
        end
      end)

    due = Enum.reverse(due)

    result =
      due
      |> Enum.chunk_every(art.limits.max_batch_size)
      |> Enum.reduce_while({:ok, view, moved}, fn batch, {:ok, append_view, acc} ->
        specs =
          Enum.map(batch, fn {rec, _cause} ->
            {Record.deleted(), Record.version(),
             Record.payload(%{rec | state: :deleted, state_at: now})}
          end)

        case append(art, append_view, specs) do
          {:committed, next} ->
            moved =
              Enum.map(batch, fn {rec, cause} ->
                {%{rec | state: :deleted, state_at: now}, cause}
              end)

            {:cont, {:ok, next, acc ++ moved}}

          {:error, reason} ->
            {:halt, {:error, reason, append_view, acc}}
        end
      end)

    case result do
      {:ok, append_view, moved} ->
        {append_view, moved, refused, nil, tries}

      {:error, {:commit_failed, %{expected: _, observed: _}} = reason, append_view, moved} ->
        if tries > 0 do
          case load(art, caller.tenant, artifact_id, [:cleanup_all]) do
            {:ok, fresh} -> erase(art, caller, artifact_id, fresh, tries - 1, moved)
            {:error, _} -> {append_view, moved, refused, reason, tries}
          end
        else
          {append_view, moved, refused, reason, tries}
        end

      {:error, reason, append_view, moved} ->
        {append_view, moved, refused, reason, tries}
    end
  end

  @doc """
  `sweep_unrecorded/4`: `sweep_unrecorded(art, caller, artifact_id, opts \\ [])`.
  Removes objects that earlier revisions uploaded before their staging record
  and left with no record (ELZ-491), and reappeared confirmed keys. Caller, segment and `opts` (only
  `page_size` and `continuation`) are checked first, then the stream's maximum
  version is loaded. A load failure returns before the object listing.
  The listing reads one bounded page under `artifacts/<tenant>/<artifact_id>/`.
  A key outside that prefix or an invalid object key returns
  `{:error, {:object_store_unknown, :unexpected}}` before any delete. A
  fresh load retrieves the maximum and records of the listed versions.
  The sweep attempts to delete each listed key that no record names
  and that no stage can still claim. A key in the current layout
  (`v<version>/<stage>/<sha256>`) is written only by its own stage, after that
  stage's record, so an unrecorded one is deleted. A key in the layout of
  earlier revisions (`v<version>/<sha256>`, which a copy of an earlier
  revision still writes before its record) whose version is above the fresh
  load's `max_version` is kept, because that copy may still record it; once
  the stream has passed that version, a later sweep deletes it. `kept` counts
  the live, pending and claimable keys. An exact recorded key of a confirmed
  version is deleted separately under `stray`, without changing the record.
  The list comes before the fresh load: under this revision a key exists only
  after its record, so a key present at list time is named by that load.
  Tenant rule as `reap/3` (the caller's tenant only; recorded principals and
  scopes are not consulted). Needs the object-store binding to allow `list`.

  `{:ok, %{deleted: %{key => outcome}, stray: %{key => outcome}, kept: count,
  continuation: token | nil}}`;
  an outcome other than `:deleted` or `:absent` leaves that key, so a walk
  that reports one runs again from `continuation: nil` once the store is
  healed. A list that is refused or unknown is
  `{:error, {:object_store_refused, reason}}` or
  `{:error, {:object_store_unknown, reason}}`; load failures as `reap/3`.
  """
  def sweep_unrecorded(art, caller, artifact_id, opts \\ []) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         :ok <- check_sweep_opts(opts),
         prefix = "artifacts/#{caller.tenant}/#{artifact_id}/",
         {:ok, _} <- load(art, caller.tenant, artifact_id, [:max_version]),
         {:ok, page} <- list_objects(art, prefix, opts),
         keys = Enum.map(page.keys, &{&1, sweep_key_version(&1, prefix)}),
         needs = for({_key, {version, _layout}} <- keys, do: {:version, version}),
         {:ok, view} <- load(art, caller.tenant, artifact_id, needs) do
      {stray, rest} = Enum.split_with(keys, &confirmed_sweep_key?(&1, view.folded))
      {kept, unrecorded} = Enum.split_with(rest, &keep_sweep_key?(&1, view.folded))

      {:ok,
       %{
         deleted: Map.new(unrecorded, fn {key, _} -> {key, delete_object(art, key)} end),
         stray: Map.new(stray, fn {key, _} -> {key, delete_object(art, key)} end),
         kept: length(kept),
         continuation: if(page.truncated, do: page.continuation, else: nil)
       }}
    end
  end

  defp sweep_key_version(key, prefix) do
    suffix = String.replace_prefix(key, prefix, "")

    case Regex.run(~r/\Av([1-9][0-9]*)\/((?:[0-9a-f]{32}\/)?)[0-9a-f]{64}\z/, suffix,
           capture: :all_but_first
         ) do
      [version, stage] ->
        {String.to_integer(version), if(stage == "", do: :legacy, else: :current)}

      nil ->
        nil
    end
  end

  # An earlier copy can upload its version's key before the record is
  # appended. Keep it while that version is still available to claim.
  defp keep_sweep_key?({_key, {version, :legacy}}, %{max_version: max}) when version > max,
    do: true

  defp keep_sweep_key?({key, {version, _layout}}, %{versions: versions}),
    do: match?(%{object_key: ^key}, Map.get(versions, version))

  defp keep_sweep_key?({_key, nil}, _folded), do: false

  defp confirmed_sweep_key?({key, {version, _layout}}, folded) do
    Map.has_key?(folded.absent_at, version) and
      match?(%{object_key: ^key}, Map.get(folded.versions, version))
  end

  defp confirmed_sweep_key?({_key, nil}, _folded), do: false

  defp check_sweep_opts(opts) do
    if is_list(opts) and Keyword.keyword?(opts) and
         Keyword.keys(opts) -- [:page_size, :continuation] == [],
       do: :ok,
       else: {:error, :invalid}
  end

  defp list_objects(art, prefix, opts) do
    list_opts =
      Keyword.take(opts, [:page_size, :continuation]) ++ non_put_object_opts(art.object_opts)

    case Elzoo.ObjectStore.list(art.object_store, prefix, list_opts) do
      %{status: :listed, keys: keys, truncated: truncated} = page ->
        # A store, proxy or gateway that ignores the prefix must not turn the sweep into a
        # delete of other artifacts' or other tenants' keys.
        if Enum.all?(keys, &under?(&1, prefix)),
          do:
            {:ok, %{keys: keys, truncated: truncated, continuation: Map.get(page, :continuation)}},
          else: {:error, {:object_store_unknown, :unexpected}}

      %{status: :refused, reason: reason} ->
        {:error, {:object_store_refused, reason}}

      %{status: :unknown, reason: reason} ->
        {:error, {:object_store_unknown, reason}}
    end
  end

  # key?/1 refuses an empty segment, so the bare prefix (it ends in a slash) is refused too.
  defp under?(key, prefix),
    do: String.starts_with?(key, prefix) and Elzoo.ObjectStore.key?(key)

  defp cause(:EvAbort), do: :abort
  defp cause(:EvReap), do: :reap
  defp cause(:EvDelete), do: :delete

  @doc """
  `status/2` of the Contract: `status(art, caller, %{artifact_id, version})`.
  The honest state of one version — the record plus observed object evidence
  (`:verified`, `:absent`, `:mismatch`, `{:refused, reason}`,
  `{:unknown, reason}`) — under the recorded access terms. Every staging
  record of this revision carries `upload: :uncertain` (the record is written
  before the put); status exposes the object evidence, never converts the
  record's `upload` to absent.
  """
  def status(art, caller, %{artifact_id: artifact_id, version: version}) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         :ok <- check_version(version),
         {:ok, view} <- load(art, caller.tenant, artifact_id, [version_need(version)]),
         {:ok, rec} <- fetch(view, artifact_id, version),
         {:ok, now} <- read_clock(art) do
      case access(rec, caller, now) do
        {:ok, _} -> {:ok, %{record: rec, object: object_status(art, rec)}}
        {:error, _} = failure -> failure
      end
    end
  end

  def status(_, _, _), do: {:error, :invalid}

  defp object_status(art, rec) do
    case Elzoo.ObjectStore.head(
           art.object_store,
           rec.object_key,
           non_put_object_opts(art.object_opts)
         ) do
      %{status: :found, metadata: meta} ->
        if meta.sha256 == rec.object_sha256 and meta.size == rec.size_bytes do
          :verified
        else
          Telemetry.integrity_failure(rec, :status)
          :mismatch
        end

      %{status: :absent} ->
        :absent

      %{status: :refused, reason: reason} ->
        {:refused, reason}

      %{status: :unknown, reason: reason} ->
        {:unknown, reason}
    end
  end

  # ── shared internals ─────────────────────────────────────────────────

  defp abort_without_delete(art, caller, artifact_id, version) do
    terminate(art, caller, artifact_id, version, :abort, delete_object?: false)
  end

  defp terminate(art, caller, artifact_id, version, cause, opts \\ []) do
    with {:ok, view} <- load(art, caller.tenant, artifact_id, [version_need(version)]),
         {:ok, rec} <- fetch(view, artifact_id, version) do
      terminate(art, caller, artifact_id, version, cause, view, rec, opts)
    end
  end

  defp terminate(art, _caller, _id, _version, cause, view, rec, opts \\ []) do
    with {:ok, now} <- read_clock(art) do
      event = if cause == :abort, do: :EvAbort, else: :EvDelete

      case apply(@cure, :step, [state_tag(rec.state), event]) do
        {:GoTo, :VDeleted} ->
          case transition(art, view, rec, cause, now) do
            {:ok, deleted, next} ->
              {outcome, confirmed} =
                if Keyword.get(opts, :delete_object?, true) do
                  outcome = delete_object(art, rec.object_key)

                  {_view, confirmed_versions, _interruption} =
                    confirm_absences(art, next, %{deleted.version => outcome}, now)

                  {outcome, deleted.version in confirmed_versions}
                else
                  {:absent, false}
                end

              Telemetry.deleted(rec, cause, outcome, confirmed)
              {:ok, %{record: deleted, object: outcome}}

            {:error, _} = failure ->
              failure
          end

        :RefuseDeleted ->
          {:error, :deleted}

        :RefuseInvalid ->
          {:error, {:invalid, :state}}
      end
    end
  end

  defp transition(art, view, rec, cause, now) do
    {kind, cure_event} =
      case cause do
        :commit -> {Record.committed(), :EvCommit}
        :abort -> {Record.deleted(), :EvAbort}
        :delete -> {Record.deleted(), :EvDelete}
        :reap -> {Record.deleted(), :EvReap}
      end

    case apply(@cure, :step, [state_tag(rec.state), cure_event]) do
      {:GoTo, next} ->
        transitioned = %{rec | state: state_name(next), state_at: now}

        case append(art, view, [
               {kind, Record.version(), Record.payload(transitioned)}
             ]) do
          {:committed, next} ->
            {:ok, transitioned, next}

          {:error, _} = failure ->
            failure
        end

      :RefuseDeleted ->
        {:error, :deleted}

      :RefuseInvalid ->
        {:error, {:invalid, :state}}
    end
  end

  defp state_tag(:staging), do: :VStaging
  defp state_tag(:committed), do: :VCommitted
  defp state_tag(:deleted), do: :VDeleted
  defp state_name(:VCommitted), do: :committed
  defp state_name(:VDeleted), do: :deleted

  defp version_need(:head), do: :head
  defp version_need(version), do: {:version, version}

  defp fetch(view, _artifact_id, :head),
    do: if(view.folded.head, do: {:ok, view.folded.head}, else: {:error, :not_found})

  defp fetch(view, _artifact_id, version) do
    case Map.fetch(view.folded.versions, version) do
      {:ok, rec} -> {:ok, rec}
      :error -> {:error, :not_found}
    end
  end

  # delete enforces the recorded terms and access_expires_at_unix_ms (the Contract
  # lists it among the enforced operations) in addition to the structural
  # tenant match every mutation requires; abort and reap are tenant-match only.
  defp mutate_access(rec, caller, now) do
    case access(rec, caller, now) do
      {:ok, _} -> :ok
      {:error, _} = failure -> failure
    end
  end

  defp access(rec, caller, now) do
    if rec.tenant != caller.tenant or rec.access.tenant != caller.tenant do
      {:error, :not_found}
    else
      principal_ok = term_present?(rec.access.principals, caller.principal)
      scopes_ok = terms_covered?(rec.access.scopes, caller.scopes)
      order = expiry_order(rec.access_expires_at_unix_ms, now)

      case apply(@cure, :decide, [principal_ok, scopes_ok, order]) do
        :AccessPermit -> {:ok, rec}
        :AccessDenied -> {:error, :access_denied}
        :AccessExpired -> {:error, :expired}
      end
    end
  end

  defp term_present?(:any, _value), do: true
  defp term_present?(list, value) when is_list(list), do: value in list

  defp terms_covered?(:any, _scopes), do: true

  defp terms_covered?(required, scopes) when is_list(required) and is_list(scopes),
    do: Enum.all?(required, &(&1 in scopes))

  defp expiry_order(:never, _now), do: :StampBefore
  defp expiry_order(stamp, now), do: apply(@cure, :compare, [now, stamp])

  defp put_object(art, key, bytes, media_type) do
    case Elzoo.ObjectStore.put(
           art.object_store,
           key,
           bytes,
           [content_type: media_type] ++ art.object_opts
         ) do
      %{status: :committed} -> :ok
      %{status: :refused, origin: origin, reason: reason} -> {:refused, origin, reason}
      %{status: :unknown, reason: reason} -> {:uncertain, reason}
    end
  end

  # Verify the recorded object evidence before a commit: presence, the stored
  # transport checksum and size through `reconcile_put` — never a blind re-put.
  defp verify(art, rec) do
    {:ok, raw} = Base.decode16(rec.object_sha256, case: :lower)

    case Elzoo.ObjectStore.reconcile_put(
           art.object_store,
           rec.object_key,
           raw,
           non_put_object_opts(art.object_opts)
         ) do
      %{status: :reconciled, observation: :match, head: %{metadata: meta}} ->
        if meta.size == rec.size_bytes,
          do: :ok,
          else: integrity_failure(rec, :commit, :size_mismatch)

      %{status: :reconciled, observation: :mismatch} ->
        integrity_failure(rec, :commit, :object_mismatch)

      %{status: :reconciled, observation: :absent} ->
        {:error, {:commit_failed, %{evidence: :absent}}}

      %{status: :refused, reason: reason} ->
        {:error, {:object_store_refused, reason}}

      %{status: :unknown, reason: reason} ->
        {:error, {:object_store_unknown, reason}}
    end
  end

  defp integrity_failure(rec, via, detail) do
    Telemetry.integrity_failure(rec, via)
    {:error, {:commit_failed, %{evidence: detail}}}
  end

  defp delete_object(art, key) do
    case Elzoo.ObjectStore.delete(art.object_store, key, non_put_object_opts(art.object_opts)) do
      %{status: :committed} -> :deleted
      %{status: :refused} -> :refused
      %{status: :unknown} -> :unknown
      %{status: :absent} -> :absent
    end
  end

  defp non_put_object_opts(opts) when is_list(opts),
    do: Keyword.drop(opts, [:content_sha256, :content_type, :if_absent])

  defp non_put_object_opts(other), do: other

  # A put/5 or stage/4 caller may supply an ObjectStore "put" Effect declaration
  # (accepted by put and reconcile_put, refused by delete). Drop :declaration
  # only on internal cleanup aborts after put/4 already accepted it.
  defp delete_after_put_opts(opts) when is_list(opts),
    do: opts |> non_put_object_opts() |> Keyword.delete(:declaration)

  defp delete_after_put_opts(other), do: other

  defp pending_cleanup?(record, folded),
    do: record.state == :deleted and not Map.has_key?(folded.absent_at, record.version)

  defp pending_cleanup(folded) do
    folded.versions
    |> Map.values()
    |> Enum.filter(&pending_cleanup?(&1, folded))
  end

  defp confirm_absences(art, view, outcomes, now) do
    specs =
      view.folded
      |> pending_cleanup()
      |> Enum.sort_by(& &1.version)
      |> Enum.flat_map(fn rec ->
        outcome = Map.get(outcomes, rec.version)

        if outcome in [:deleted, :absent] and Record.stamp?(now) and
             now >= rec.created_at_unix_ms + art.staging_ttl_ms and now >= rec.state_at do
          [
            {rec.version,
             {Record.absent(), Record.version(), Record.absent_payload(rec, outcome, now)}}
          ]
        else
          []
        end
      end)

    specs
    |> Enum.chunk_every(art.limits.max_batch_size)
    |> Enum.reduce_while({view, [], nil}, fn batch, {current, confirmed, nil} ->
      case append(art, current, Enum.map(batch, &elem(&1, 1))) do
        {:committed, next} -> {:cont, {next, confirmed ++ Enum.map(batch, &elem(&1, 0)), nil}}
        {:error, reason} -> {:halt, {current, confirmed, reason}}
      end
    end)
  end

  defp append(art, view, specs) do
    %{stream: stream, head: %{revision: expected}} = view

    case Record.rows(stream, expected, specs, art.fold, art.limits) do
      {:ok, rows, request} ->
        view = preload_checkpoint_edge(art, view, rows, request.target)

        case Store.write(art.store, :append, [stream, expected, rows, []], request) do
          {:committed, revision} ->
            next = %{view | head: %{view.head | revision: revision}, digest: List.last(rows).digest}

            folded = Record.fold(rows, fold_with_limits(art), view.folded)
            folded = %{folded | max_version: max(folded.max_version, view.folded.max_version)}

            next =
              art
              |> maybe_checkpoint(%{next | folded: folded}, :artifact)
              |> Map.delete(:checkpoint_edge_failed?)

            {:committed, next}

          {:conflict, %{expected: e, observed: o}} ->
            {:error, {:commit_failed, %{expected: e, observed: o}}}

          {:rejected, :caller_transaction} ->
            {:error, :caller_transaction}

          {:rejected, :record_too_large} ->
            {:error, :too_large}

          {:rejected, reason} ->
            {:error, {:commit_failed, %{rejected: reason}}}

          {:indeterminate, _info} ->
            {:error, {:commit_failed, :indeterminate}}
        end

      {:error, {:rejected, reason}} ->
        if reason == :record_too_large, do: {:error, :too_large}, else: {:error, {:invalid, reason}}
    end
  end

  defp preload_checkpoint_edge(%{checkpoint_rows: :never}, view, _rows, _target), do: view

  defp preload_checkpoint_edge(art, %{partial?: true} = view, rows, target) do
    count = view.tree.node.count

    adds_version? =
      view.folded.max_version > count or Enum.any?(rows, &(&1.kind == Record.staged()))

    if target - view.tree.sequence >= art.checkpoint_rows and adds_version? do
      case CheckpointTree.select(view.tree, [count]) do
        {:ok, tree} ->
          %{view | tree: tree, folded: merge_seed(view.folded, artifact_seed(tree.values))}

        :pruned_child ->
          recover_checkpoint_edge(art, view)

        _ ->
          Map.put(view, :checkpoint_edge_failed?, true)
      end
    else
      view
    end
  end

  defp preload_checkpoint_edge(_art, view, _rows, _target), do: view

  defp recover_checkpoint_edge(art, view) do
    versions = view.folded.versions

    # The append was prepared at this revision using these records.
    with {:ok, anchor} <- fallback_stream(art, view.stream, view.scope, :artifact, view.head),
         {:ok, replacement} <- fold_artifact_view(art, anchor),
         true <- replacement.folded.max_version == view.folded.max_version,
         true <- Map.take(replacement.folded.versions, Map.keys(versions)) == versions do
      replacement
    else
      _ -> Map.put(view, :checkpoint_edge_failed?, true)
    end
  end

  defp load(art, tenant, artifact_id, needs \\ :full) do
    stream = Record.stream(tenant, artifact_id)
    scope = %{tenant: tenant, artifact_id: artifact_id}

    case load_stream(art, stream, scope, :artifact, true, needs) do
      {:ok, %{folded: _folded} = view} ->
        {:ok, Map.delete(view, :rows)}

      {:ok, view} ->
        fold_artifact_view(art, view)

      error ->
        error
    end
  end

  defp fold_artifact_view(art, view) do
    folds = fold_with_limits(art)

    folded =
      if view.tree do
        Record.fold(view.rows, folds, artifact_seed(view.tree.values))
      else
        Record.fold(view.rows, folds)
      end

    with :ok <- check_fold(folded, view.head.low_water, tree_revision(view.tree)) do
      {:ok, view |> Map.delete(:rows) |> Map.put(:folded, folded)}
    end
  end

  defp selective_fold(_art, view, :full), do: {:ok, view}

  defp selective_fold(art, view, needs) do
    requested = for {:version, version} <- needs, do: version
    versions = requested ++ tail_versions(view.rows)

    with {:ok, tree} <- CheckpointTree.select(view.tree, versions),
         {:ok, tree} <- select_cleanup(tree, needs),
         folded = Record.fold(view.rows, fold_with_limits(art), artifact_seed(tree.values)),
         :ok <- check_selective_fold(folded, tree.node.count),
         {:ok, tree, folded} <- select_head(tree, folded, :head in needs) do
      folded = %{folded | max_version: max(folded.max_version, tree.node.count)}
      {:ok, view |> Map.put(:folded, folded) |> Map.merge(%{tree: tree, partial?: true})}
    end
  end

  defp select_cleanup(tree, [{:reap, now, ttl}]) do
    CheckpointTree.select_matching(tree, fn entry ->
      entry.pending_cleanup > 0 or entry.min_expiry <= now or entry.min_staging_at + ttl <= now
    end)
  end

  defp select_cleanup(tree, [:cleanup_all]) do
    CheckpointTree.select_matching(tree, &(&1.live_count > 0 or &1.pending_cleanup > 0))
  end

  defp select_cleanup(tree, _needs), do: {:ok, tree}

  defp tail_versions(rows) do
    kinds = Record.kind_names()

    Enum.flat_map(rows, fn row ->
      with true <- row.kind in kinds,
           {:ok, %{"version" => version}} when is_integer(version) and version > 0 <-
             Jason.decode(row.payload) do
        [version]
      else
        _ -> []
      end
    end)
  end

  defp check_selective_fold(%{damage: []} = folded, seed_max) do
    added = Enum.count(folded.versions, fn {version, _} -> version > seed_max end)

    if folded.max_version <= seed_max or folded.max_version == seed_max + added,
      do: :ok,
      else: incomplete_prefix()
  end

  defp check_selective_fold(folded, _seed_max), do: check_fold(folded, 0, 0)

  defp select_head(tree, folded, false), do: {:ok, tree, folded}

  defp select_head(tree, folded, true) do
    loaded = if folded.head, do: folded.head.version, else: 0
    unseen = CheckpointTree.unread_head(tree)

    if unseen > loaded do
      with {:ok, tree} <- CheckpointTree.select(tree, [unseen]),
           seed = artifact_seed(tree.values),
           %{state: :committed} = record <- Map.get(seed.versions, unseen) do
        {:ok, tree, %{merge_seed(folded, seed) | head: record}}
      else
        :retained -> :retained
        _ -> :invalid
      end
    else
      {:ok, tree, folded}
    end
  end

  defp merge_seed(folded, seed) do
    %{
      folded
      | versions: Map.merge(seed.versions, folded.versions),
        committed: MapSet.union(seed.committed, folded.committed),
        absent_at: Map.merge(seed.absent_at, folded.absent_at)
    }
  end

  defp artifact_seed(values) do
    Enum.reduce(values, %{versions: %{}, committed: MapSet.new(), absent_at: %{}}, fn item, acc ->
      version = item.record.version

      %{
        versions: Map.put(acc.versions, version, item.record),
        committed: if(item.committed, do: MapSet.put(acc.committed, version), else: acc.committed),
        absent_at:
          if(item.absent_at,
            do: Map.put(acc.absent_at, version, item.absent_at),
            else: acc.absent_at
          )
      }
    end)
  end

  defp load_stream(art, stream, scope, kind, restart?, needs) do
    with {:ok, head} <- store_head(art, stream),
         {:ok, newest} <- latest_root(art, stream, kind) do
      result =
        case seed_stream(art, stream, scope, kind, head, newest, needs) do
          reason when reason in [:invalid, :pruned_child] ->
            fallback_stream(art, stream, scope, kind, head)

          result ->
            result
        end

      case result do
        :retained when restart? ->
          load_stream(art, stream, scope, kind, false, needs)

        :retained ->
          with {:ok, fresh} <- store_head(art, stream) do
            case fallback_stream(art, stream, scope, kind, fresh) do
              :retained -> incomplete_prefix()
              result -> result
            end
          end

        result ->
          result
      end
    end
  end

  defp latest_root(art, stream, kind) do
    incremental_key = CheckpointTree.root_version(kind, :incremental)
    anchor_key = CheckpointTree.root_version(kind, :anchor)

    with {:ok, incremental} <- Store.read(art.store, :latest_checkpoint, [stream, incremental_key]),
         {:ok, anchor} <- Store.read(art.store, :latest_checkpoint, [stream, anchor_key]) do
      {candidate, key} =
        case {incremental, anchor} do
          {%{sequence: i}, %{sequence: a}} when is_integer(i) and is_integer(a) and i > a ->
            {incremental, incremental_key}

          {_, %{sequence: a}} when is_integer(a) ->
            {anchor, anchor_key}

          {%{sequence: i}, absent} when is_integer(i) and absent in [:none, :absent] ->
            {incremental, incremental_key}

          _ ->
            {nil, nil}
        end

      case candidate do
        %{fold_version: ^key} -> {:ok, candidate}
        _ -> {:ok, nil}
      end
    else
      {:error, :caller_transaction} = error -> error
      {:error, :malformed} -> {:error, {:store_damaged, :malformed_reply}}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp fallback_stream(art, stream, scope, _kind, %{low_water: 0} = head) do
    with {:ok, rows} <- store_rows(art, stream, 1, head.revision, nil) do
      {:ok, stream_view(stream, scope, head, nil, nil, rows)}
    end
  end

  defp fallback_stream(art, stream, scope, kind, head) do
    version = CheckpointTree.root_version(kind, :anchor)

    case Store.read(art.store, :read_checkpoint, [stream, head.low_water, version]) do
      {:ok, %{fold_version: ^version} = anchor} ->
        case seed_stream(art, stream, scope, kind, head, anchor) do
          :invalid -> incomplete_prefix()
          {:ok, view} -> {:ok, %{view | replace_tree?: true}}
          result -> result
        end

      {:ok, :absent} ->
        case store_head(art, stream) do
          {:ok, %{low_water: low_water}} when low_water > head.low_water -> :retained
          _ -> incomplete_prefix()
        end

      {:error, :caller_transaction} = error ->
        error

      _ ->
        incomplete_prefix()
    end
  end

  defp seed_stream(art, stream, scope, kind, head, checkpoint, needs \\ :full)

  defp seed_stream(art, stream, scope, :position, head, checkpoint, {:index, mode}) do
    with {:ok, tree} <- CheckpointTree.open(art.store, stream, scope, :position, checkpoint, head),
         do: seed_index(art, stream, scope, head, tree, mode)
  end

  defp seed_stream(art, stream, scope, kind, head, checkpoint, needs) do
    open = if needs == :full, do: &CheckpointTree.load/6, else: &CheckpointTree.open/6

    with {:ok, tree} <- open.(art.store, stream, scope, kind, checkpoint, head),
         {:ok, membership} <- read_membership(art, stream, scope, head, tree),
         {:ok, rows} <- seed_rows(art, stream, kind, head, tree, head.revision) do
      selective_fold(art, stream_view(stream, scope, head, tree, membership, rows), needs)
    end
  end

  defp seed_rows(art, stream, kind, head, tree, through) do
    if tree.sequence > head.low_water do
      validator = &witness_valid?(kind, &1, fold_with_limits(art))

      case store_rows(art, stream, tree.sequence, through, {tree.witness, validator}) do
        {:ok, [_witness | rows]} -> {:ok, rows}
        result -> result
      end
    else
      store_rows(art, stream, tree.sequence + 1, through, nil)
    end
  end

  defp read_membership(art, stream, scope, head, tree, mode \\ :full)

  defp read_membership(_art, _stream, _scope, _head, %{node: %{kind: :artifact}}, _mode),
    do: {:ok, nil}

  defp read_membership(art, stream, scope, head, tree, mode) do
    family =
      if tree.checkpoint.fold_version == CheckpointTree.root_version(:position, :anchor),
        do: :anchor,
        else: :incremental

    version = CheckpointTree.root_version(:membership, family)
    open = if mode == :full, do: &CheckpointTree.load/6, else: &CheckpointTree.open/6

    with {:ok, %{fold_version: ^version} = checkpoint} <-
           Store.read(art.store, :read_checkpoint, [stream, tree.sequence, version]),
         {:ok, membership} <- open.(art.store, stream, scope, :membership, checkpoint, head),
         true <-
           membership.sequence == tree.sequence and membership.witness == tree.witness and
             membership.node.count == tree.node.count,
         true <- mode == :partial or MapSet.new(membership.values) == MapSet.new(tree.values) do
      {:ok, membership}
    else
      {:ok, :absent} ->
        case store_head(art, stream) do
          {:ok, %{low_water: low_water}} when low_water > tree.sequence -> :retained
          _ -> :invalid
        end

      :retained ->
        :retained

      _ ->
        :invalid
    end
  end

  defp witness_valid?(:artifact, row, fold), do: Record.event(row, fold) != :unreadable
  defp witness_valid?(:position, row, fold), do: Record.index_event(row, fold) != :unreadable

  defp stream_view(stream, scope, head, tree, membership, rows) do
    digest =
      case List.last(rows) do
        nil -> tree && tree.witness
        row -> row.digest
      end

    %{
      stream: stream,
      scope: scope,
      head: head,
      tree: tree,
      membership: membership,
      rows: rows,
      digest: digest,
      replace_tree?: false,
      partial?: false
    }
  end

  defp tree_revision(nil), do: 0
  defp tree_revision(tree), do: tree.sequence
  defp incomplete_prefix, do: {:error, {:store_damaged, :incomplete_prefix}}

  # Fail closed on persisted damage. Sequence coverage and low_water are
  # checked before folding; contiguous version numbers cannot detect all
  # erased lifecycle transitions or a lost highest version. `info.first` is
  # the earliest damage diagnostic `{:unreadable, seq}`,
  # `{:inconsistent_version, v}` or `{:illegal_transition, v}`.
  defp check_fold(%{damage: []} = folded, low_water, seed_revision) do
    if Record.complete?(folded, low_water, seed_revision),
      do: :ok,
      else: {:error, {:store_damaged, :incomplete_prefix}}
  end

  defp check_fold(%{damage: damage}, _low_water, _seed_revision) do
    {:error, {:store_damaged, %{count: length(damage), first: List.last(damage)}}}
  end

  defp fold_with_limits(art),
    do: Map.merge(%{kinds: art.fold.kinds, versions: art.fold.versions}, %{limits: art.limits})

  defp store_head(art, stream) do
    case Store.read(art.store, :head, [stream]) do
      {:ok, head} -> {:ok, head}
      {:error, :caller_transaction} -> {:error, :caller_transaction}
      {:error, :malformed} -> {:error, {:store_damaged, :malformed_reply}}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp store_rows(art, stream, from, revision, witness),
    do: store_rows(art, stream, from, revision, witness, [])

  defp store_rows(_art, _stream, from, revision, _witness, acc) when from > revision,
    do: {:ok, Enum.reverse(acc)}

  defp store_rows(art, stream, from, revision, witness, acc) do
    limit = min(@page, revision - from + 1)

    case Log.read(art.store, stream, from, limit) do
      {:ok, _rows, %{low_water: low_water}} when low_water >= from ->
        :retained

      {:ok, rows, head} ->
        with :ok <- check_witness(rows, art, stream, from, witness),
             true <- head.revision >= revision,
             true <- rows != [] and length(rows) <= limit,
             :ok <- check_rows(rows, art, stream, from) do
          store_rows(art, stream, from + length(rows), revision, nil, Enum.reverse(rows, acc))
        else
          false -> {:error, {:store_damaged, :incomplete_history}}
          failure -> failure
        end

      {:error, :caller_transaction} ->
        {:error, :caller_transaction}

      {:error, {:pruned, _}} ->
        :retained

      {:error, :malformed} ->
        {:error, {:store_damaged, :malformed_reply}}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  defp check_witness(_rows, _art, _stream, _from, nil), do: :ok

  defp check_witness([%{digest: digest} = row | _], art, stream, from, {digest, validate}) do
    if check_rows([row], art, stream, from) == :ok and validate.(row), do: :ok, else: :invalid
  end

  defp check_witness(_rows, _art, _stream, _from, _witness), do: :invalid

  defp check_rows(rows, art, stream, from) do
    rows
    |> Enum.with_index(from)
    |> Enum.reduce_while(:ok, fn {row, expected}, :ok ->
      if is_map(row) and Map.get(row, :stream) == stream and
           Map.get(row, :sequence) == expected and
           Log.validate_row(row, art.fold, art.limits) == :ok do
        {:cont, :ok}
      else
        {:halt, {:error, {:store_damaged, %{count: 1, first: {:unreadable, expected}}}}}
      end
    end)
  end

  # Best-effort tenant index: an `artifact_index` record per staging call,
  # deduplicated at read. Any failure (conflict, unavailability) is skipped —
  # the Contract declares the index a separate record whose consistency with
  # commits is best-effort, so a missing entry is a documented gap, not a bug.
  defp index(art, tenant, artifact_id, at) do
    stream = Record.index_stream(tenant)

    snapshot =
      if art.checkpoint_rows != :never do
        case index_rows(art, tenant, {:stage, artifact_id}) do
          {:ok, view} -> view
          _ -> nil
        end
      end

    with {:ok, head} <- if(snapshot, do: {:ok, snapshot.head}, else: store_head(art, stream)),
         {:ok, rows, request} <-
           Record.rows(
             stream,
             head.revision,
             [{Record.index_kind(), Record.version(), Record.index_payload(artifact_id, at)}],
             art.fold,
             art.limits
           ),
         {:committed, revision} <-
           Store.write(art.store, :append, [stream, head.revision, rows, []], request),
         %{index_write?: true} = snapshot <- snapshot do
      next = %{snapshot | head: %{head | revision: revision}, digest: List.last(rows).digest}

      maybe_checkpoint(art, next, :position)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp index_rows(art, tenant, mode \\ :full) do
    stream = Record.index_stream(tenant)
    scope = %{tenant: tenant, artifact_id: nil}
    needs = if mode == :full, do: :full, else: {:index, mode}

    case load_stream(art, stream, scope, :position, true, needs) do
      {:ok, %{partial?: true} = view} ->
        {:ok, view}

      {:ok, view} ->
        full_index_view(art, view, mode)

      error ->
        error
    end
  end

  defp full_index_view(art, view, mode) do
    seeded = if view.tree, do: view.tree.values, else: []

    with {:ok, tail} <- index_tail(view.rows, seeded, fold_with_limits(art)) do
      ids = include_stage(seeded ++ tail, mode)
      {:ok, view |> Map.delete(:rows) |> Map.merge(%{ids: ids, index_write?: true})}
    end
  end

  defp seed_index(art, stream, scope, head, tree, {:page, offset, limit})
       when offset + limit < tree.node.count do
    last = offset + limit

    with {:ok, []} <- seed_rows(art, stream, :position, head, tree, tree.sequence),
         {:ok, tree} <- CheckpointTree.select(tree, Enum.to_list((offset + 1)..last)) do
      view = stream_view(stream, scope, head, tree, nil, [])

      {:ok,
       Map.merge(view, %{
         partial?: true,
         page_ids: CheckpointTree.positions(tree, offset + 1, last),
         index_count: tree.node.count,
         index_write?: false
       })}
    end
  end

  defp seed_index(art, stream, scope, head, tree, mode) do
    write? = index_write_due?(art, head, tree, mode)

    if match?({:stage, _}, mode) and not write? do
      view = stream_view(stream, scope, head, tree, nil, [])
      {:ok, Map.merge(view, %{partial?: true, index_write?: false})}
    else
      with {:ok, rows} <- seed_rows(art, stream, :position, head, tree, head.revision),
           {:ok, tail} <- index_tail(rows, [], fold_with_limits(art)) do
        ids = include_stage(tail, mode)
        view = stream_view(stream, scope, head, tree, nil, rows)

        case index_members(art, view, ids) do
          {:ok, members} ->
            select_index_page(view, members, ids, mode, write?)

          :invalid ->
            recover_index(view)

          :pruned_child ->
            case recover_index(view) do
              {:error, :index_repair_limit} -> :pruned_child
              other -> other
            end

          :retained ->
            :retained
        end
      end
    end
  end

  defp index_members(art, view, ids) do
    with {:ok, members} <-
           read_membership(art, view.stream, view.scope, view.head, view.tree, :partial),
         do: CheckpointTree.select_members(members, ids)
  end

  defp select_index_page(view, members, ids, mode, write?) do
    new_ids = Enum.reject(ids, &CheckpointTree.member?(members, &1))
    positions = index_positions(view.tree.node.count, mode, write? and new_ids != [])

    with {:ok, tree} <- CheckpointTree.select(view.tree, positions) do
      # A decoded position disproves a membership miss. Do not use the
      # damaged membership tree to answer the page or seed a write.
      if MapSet.disjoint?(MapSet.new(new_ids), MapSet.new(tree.values)) do
        {:ok,
         %{view | tree: tree, membership: members}
         |> Map.delete(:rows)
         |> Map.merge(%{
           partial?: true,
           page_ids: seeded_index_page(tree, new_ids, mode),
           new_ids: new_ids,
           index_count: tree.node.count + length(new_ids),
           index_write?: write?
         })}
      else
        recover_index(view)
      end
    end
  end

  defp recover_index(view) do
    case CheckpointTree.complete(view.tree, @max_index_repair_children) do
      {:ok, position} ->
        {:ok, %{view | tree: position, replace_tree?: true}}

      :limit ->
        {:error, :index_repair_limit}

      error ->
        error
    end
  end

  defp index_write_due?(%{checkpoint_rows: :never}, _head, _tree, _mode), do: false

  defp index_write_due?(art, head, tree, mode) do
    appended = if match?({:stage, _}, mode), do: 1, else: 0
    head.revision + appended - tree.sequence >= art.checkpoint_rows
  end

  defp include_stage(ids, {:stage, id}), do: if(id in ids, do: ids, else: ids ++ [id])
  defp include_stage(ids, _mode), do: ids

  defp index_positions(count, mode, right_edge?) do
    page =
      case mode do
        {:page, offset, limit} -> Enum.to_list((offset + 1)..min(offset + limit, count)//1)
        {:stage, _} -> []
      end

    if right_edge?, do: [count | page], else: page
  end

  defp seeded_index_page(tree, new_ids, {:page, offset, limit}) do
    count = tree.node.count

    seeded =
      if offset < count,
        do: CheckpointTree.positions(tree, offset + 1, min(offset + limit, count)),
        else: []

    seeded ++ Enum.slice(new_ids, max(offset - count, 0), limit - length(seeded))
  end

  defp seeded_index_page(_tree, _new_ids, {:stage, _}), do: []

  defp index_tail(rows, seeded, fold) do
    result =
      Enum.reduce_while(rows, {[], MapSet.new(seeded)}, fn row, {acc, seen} ->
        case Record.index_event(row, fold) do
          {:index, id, _at} ->
            if MapSet.member?(seen, id),
              do: {:cont, {acc, seen}},
              else: {:cont, {[id | acc], MapSet.put(seen, id)}}

          :foreign ->
            {:cont, {acc, seen}}

          :unreadable ->
            {:halt, {:error, {:store_damaged, %{count: 1, first: {:unreadable, row.sequence}}}}}
        end
      end)

    case result do
      {ids, seen} when is_list(ids) and is_struct(seen, MapSet) -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  defp maybe_checkpoint(%{checkpoint_rows: :never}, view, _kind), do: view

  defp maybe_checkpoint(art, view, kind) do
    rows_since = view.head.revision - tree_revision(view.tree)

    if rows_since >= art.checkpoint_rows do
      case checkpoint(art, view, kind, :automatic) do
        {:ok, :written, tree, membership} ->
          updated = %{view | tree: tree, membership: membership, replace_tree?: false}

          case kind do
            :artifact -> put_in(updated.folded.changed, MapSet.new())
            :position -> updated
          end

        _ ->
          view
      end
    else
      view
    end
  end

  defp checkpoint(art, view, kind, trigger) do
    result =
      if trigger == :automatic and not view.replace_tree? and
           not CheckpointTree.reusable_layout?(art, view.stream, [view.tree, view.membership]) do
        {:error, :checkpoint_layout_exceeds_limits,
         %{chunks_written: 0, nodes_written: 0, depth: 0}}
      else
        case kind do
          :artifact -> checkpoint_artifact(art, view, trigger)
          :position -> checkpoint_index(art, view, trigger)
        end
      end

    {outcome, stats} =
      case result do
        {:ok, outcome, _tree, _membership, stats} -> {outcome, stats}
        {:error, _reason, stats} -> {:failed, stats}
      end

    Telemetry.checkpoint(
      view.scope,
      kind,
      trigger,
      outcome,
      Map.merge(stats, %{
        sequence: view.head.revision,
        rows_since: view.head.revision - tree_revision(view.tree)
      })
    )

    case result do
      {:ok, status, tree, membership, _stats} -> {:ok, status, tree, membership}
      {:error, reason, _stats} -> {:error, reason}
    end
  end

  defp checkpoint_artifact(_art, %{checkpoint_edge_failed?: true}, :automatic),
    do: {:error, :store_unavailable, %{chunks_written: 0, nodes_written: 0, depth: 0}}

  defp checkpoint_artifact(art, view, trigger) do
    previous = if trigger == :automatic and not view.replace_tree?, do: view.tree
    folded = view.folded
    items = CheckpointTree.artifact_items(folded)

    changed =
      Enum.filter(items, fn {version, _item} -> MapSet.member?(folded.changed, version) end)

    case write_tree(art, view, :artifact, items, previous, changed, folded.max_version) do
      {:ok, status, tree, stats} -> {:ok, status, tree, nil, stats}
      error -> error
    end
  end

  defp checkpoint_index(art, %{partial?: true} = view, :automatic) do
    positions = CheckpointTree.position_items(view.new_ids, view.tree.node.count)
    members = CheckpointTree.membership_items(view.new_ids)

    write_index_trees(
      art,
      view,
      view.tree,
      {positions, positions},
      {members, members},
      view.index_count
    )
  end

  defp checkpoint_index(art, view, trigger) do
    previous = if trigger == :automatic and not view.replace_tree?, do: view.tree
    positions = CheckpointTree.position_items(view.ids)
    members = CheckpointTree.membership_items(view.ids)
    tail = Enum.drop(positions, if(previous, do: previous.node.count, else: 0))
    new_members = tail |> Enum.map(&elem(&1, 1)) |> CheckpointTree.membership_items()

    write_index_trees(
      art,
      view,
      previous,
      {positions, tail},
      {members, new_members},
      length(positions)
    )
  end

  defp write_index_trees(art, view, previous, {positions, tail}, {members, new_members}, count) do
    previous_membership = if previous, do: view.membership

    with {:ok, status, tree, member_stats} <-
           write_tree(art, view, :membership, members, previous_membership, new_members, count),
         {:ok, members} <-
           verified_membership(art, view, status, tree, previous_membership, members) do
      case write_tree(art, view, :position, positions, previous, tail, count) do
        {:ok, status, tree, stats} ->
          {:ok, status, tree, members, combined_stats(member_stats, stats)}

        {:error, reason, stats} ->
          {:error, reason, combined_stats(member_stats, stats)}
      end
    else
      {:error, reason} -> {:error, reason, %{chunks_written: 0, nodes_written: 0, depth: 0}}
      error -> error
    end
  end

  defp verified_membership(_art, _view, :written, members, _previous, _items), do: {:ok, members}

  defp verified_membership(art, view, :exists, expected, previous, items) do
    family = if previous, do: :incremental, else: :anchor
    mode = if view.partial?, do: :partial, else: :full

    with {:ok, members} <- read_checkpoint_tree(art, view, :membership, family, mode),
         true <- members.witness == view.digest,
         true <- same_membership?(mode, members, expected, items) do
      {:ok, members}
    else
      _ -> {:error, :checkpoint_conflict}
    end
  end

  defp same_membership?(:partial, members, expected, _items), do: members.node == expected.node

  defp same_membership?(:full, members, _expected, items),
    do: members.values == Enum.map(items, &elem(&1, 1))

  defp combined_stats(left, right) do
    %{
      chunks_written: left.chunks_written + right.chunks_written,
      nodes_written: left.nodes_written + right.nodes_written,
      depth: max(left.depth, right.depth)
    }
  end

  defp write_tree(art, view, kind, items, previous, updates, count) do
    CheckpointTree.write(
      art,
      view.stream,
      view.scope,
      kind,
      view.head.revision,
      view.digest,
      items,
      previous,
      updates,
      count
    )
  end

  @doc """
  Compact the caller's artifact stream through a verified full checkpoint.
  Access terms are checked by operations on the artifact's content. This
  operation uses the caller's tenant to select the stream.
  """
  def compact(art, caller, artifact_id) do
    with :ok <- check_caller(caller),
         :ok <- check_segment(:artifact_id, artifact_id),
         {:ok, view} <- load(art, caller.tenant, artifact_id),
         false <- view.folded.max_version == 0 do
      compact_view(art, view, :artifact, CheckpointTree.artifact_items(view.folded))
    else
      true -> {:error, :not_found}
      error -> error
    end
  end

  @doc "Compact the caller's index through verified full position and membership trees."
  def compact_index(art, caller) do
    with :ok <- check_caller(caller),
         {:ok, view} <- index_rows(art, caller.tenant) do
      case view do
        %{ids: [], head: %{revision: 0}} -> compacted(view.stream, 0)
        %{ids: []} -> {:error, {:invalid, :empty_index}}
        _ -> compact_view(art, view, :position, CheckpointTree.position_items(view.ids))
      end
    end
  end

  defp compact_view(art, view, kind, items) do
    through = view.head.revision
    anchor = CheckpointTree.root_version(kind, :anchor)

    if (view.head.low_water == through and view.tree) &&
         view.tree.checkpoint.fold_version == anchor do
      compacted(view.stream, through)
    else
      case ensure_anchor(art, view, kind, items) do
        :ok -> retain(art, view.stream, view.head.low_water, through)
        :retained -> {:error, :contended}
        :invalid -> {:error, {:store_damaged, :checkpoint}}
        :absent -> {:error, {:store_damaged, :checkpoint}}
        error -> error
      end
    end
  end

  defp ensure_anchor(art, view, kind, items) do
    case verify_anchor(art, view, kind, items) do
      :absent ->
        case compact_checkpoint(art, view, kind) do
          {:ok, _, _, _} ->
            verify_anchor(art, view, kind, items)

          {:error, {:invalid, :checkpoint_conflict}} = conflict ->
            case verify_anchor(art, view, kind, items) do
              :absent -> conflict
              verified -> verified
            end

          error ->
            error
        end

      verified ->
        verified
    end
  end

  defp verify_anchor(art, view, kind, items) do
    with {:ok, tree} <- read_checkpoint_tree(art, view, kind, :anchor),
         true <- tree.witness == view.digest and tree.values == Enum.map(items, &elem(&1, 1)),
         {:ok, _membership} <- read_membership(art, view.stream, view.scope, view.head, tree) do
      :ok
    else
      false -> :invalid
      error -> error
    end
  end

  defp compact_checkpoint(art, view, kind) do
    case checkpoint(art, view, kind, :compact) do
      {:error, reason} when reason in [:store_unavailable, :caller_transaction] -> {:error, reason}
      {:error, reason} -> {:error, {:invalid, reason}}
      result -> result
    end
  end

  defp read_checkpoint_tree(art, view, kind, family, mode \\ :full) do
    version = CheckpointTree.root_version(kind, family)
    open = if mode == :full, do: &CheckpointTree.load/6, else: &CheckpointTree.open/6

    case Store.read(art.store, :read_checkpoint, [view.stream, view.head.revision, version]) do
      {:ok, %{fold_version: ^version} = checkpoint} ->
        open.(art.store, view.stream, view.scope, kind, checkpoint, view.head)

      {:ok, :absent} ->
        :absent

      {:error, :caller_transaction} = error ->
        error

      {:error, :unavailable} ->
        {:error, :store_unavailable}

      _ ->
        :invalid
    end
  end

  @max_retain_chunk 10_000

  defp retain(_art, stream, through, through), do: compacted(stream, through)

  defp retain(art, stream, expected, through) do
    chunk_through = min(through, expected + @max_retain_chunk)
    nonce = :crypto.strong_rand_bytes(16)
    request = Codec.receipt(:retain, stream, expected, chunk_through, nonce)

    result =
      case Store.write(art.store, :retain, [stream, expected, chunk_through, nonce], request) do
        {:indeterminate, _} -> Log.confirm_retention(art.store, request)
        other -> other
      end

    case result do
      {:committed, ^chunk_through} when chunk_through == through -> compacted(stream, through)
      {:committed, ^chunk_through} -> retain(art, stream, chunk_through, through)
      {:conflict, _} -> {:error, :contended}
      {:rejected, :caller_transaction} -> {:error, :caller_transaction}
      {:unknown, :caller_transaction} -> {:error, :caller_transaction}
      {:rejected, reason} -> {:error, {:invalid, reason}}
      _ -> {:error, :store_unavailable}
    end
  end

  defp compacted(stream, through),
    do: {:ok, %{stream: stream, retained_through: through, revision: through}}

  # ── validation ───────────────────────────────────────────────────────

  defp check_caller(%{tenant: tenant, principal: principal, scopes: scopes}) do
    cond do
      not Record.segment?(tenant) -> {:error, :invalid}
      not Codec.text?(principal) -> {:error, :invalid}
      not text_list?(scopes) -> {:error, :invalid}
      true -> :ok
    end
  end

  defp check_caller(_), do: {:error, :invalid}

  defp text_list?([]), do: true
  defp text_list?([head | tail]), do: Codec.text?(head) and text_list?(tail)
  defp text_list?(_), do: false

  defp check_segment(_field, value),
    do: if(Record.segment?(value), do: :ok, else: {:error, :invalid})

  defp check_version(:head), do: :ok
  defp check_version(v) when is_integer(v) and v >= 1, do: :ok
  defp check_version(_), do: {:error, :invalid}

  defp check_list(limit, cursor) do
    cond do
      not (is_integer(limit) and limit in 1..@max_list) -> {:error, :invalid}
      not (is_nil(cursor) or (is_integer(cursor) and cursor >= 0)) -> {:error, :invalid}
      true -> :ok
    end
  end

  defp input(input, art, caller) when is_map(input) do
    bytes = Map.get(input, :bytes)
    media = Map.get(input, :media_type, "application/octet-stream")
    metadata = Map.get(input, :metadata, %{})
    access = Map.get(input, :access)
    expires = Map.get(input, :access_expires_at_unix_ms, :never)
    retain = Map.get(input, :retain_until_unix_ms, :never)

    with :ok <- input_bytes(bytes, art.max_bytes),
         :ok <- input_media(media),
         {:ok, meta} <- input_metadata(metadata, art.max_metadata_bytes),
         {:ok, access_terms} <- input_access(access, caller.tenant),
         :ok <- input_stamp(:access_expires_at_unix_ms, expires),
         :ok <- input_stamp(:retain_until_unix_ms, retain) do
      {:ok,
       %{
         bytes: bytes,
         media_type: media,
         metadata: meta,
         access: access_terms,
         access_expires_at_unix_ms: expires,
         retain_until_unix_ms: retain
       }}
    else
      {:error, :too_large} -> {:error, :too_large}
      _ -> {:error, :invalid}
    end
  end

  defp input(_, _, _), do: {:error, :invalid}

  defp input_bytes(bytes, max) when is_binary(bytes),
    do: if(byte_size(bytes) > max, do: {:error, :too_large}, else: :ok)

  defp input_bytes(_, _), do: {:error, :invalid}

  defp input_media(media), do: if(Record.media?(media), do: :ok, else: {:error, :invalid})

  defp input_metadata(metadata, max) do
    try do
      encoded = Jason.encode!(metadata)

      if byte_size(encoded) <= max,
        do: {:ok, Jason.decode!(encoded)},
        else: {:error, :too_large}
    rescue
      _ -> {:error, :invalid}
    end
  end

  defp input_access(nil, tenant), do: {:ok, %{tenant: tenant, principals: :any, scopes: :any}}

  defp input_access(%{tenant: t, principals: p, scopes: s} = access, tenant)
       when map_size(access) == 3 do
    cond do
      t != tenant -> :error
      not (p == :any or text_list?(p)) -> :error
      not (s == :any or text_list?(s)) -> :error
      true -> {:ok, %{tenant: tenant, principals: p, scopes: s}}
    end
  end

  defp input_access(_, _), do: :error

  defp input_stamp(field, :never),
    do: if(field in [:access_expires_at_unix_ms, :retain_until_unix_ms], do: :ok, else: :error)

  defp input_stamp(_field, n), do: if(Record.stamp?(n), do: :ok, else: :error)
end
