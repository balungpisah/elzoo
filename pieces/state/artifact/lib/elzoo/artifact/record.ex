# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Artifact.Record do
  @moduledoc """
  `state/artifact` record kinds, self-contained JSON payloads
  (schema_version 1, Jason 1.4.5 as the ready `integration/json` recipe
  prescribes) and the fold of an artifact stream's rows into per-version
  records and a committed head.

  Every `artifact_staged`, `artifact_committed` and `artifact_deleted` row
  carries the *full* version record plus its resulting `state`/`state_at`.
  Self-contained rows do not establish complete lifecycle history: prefix
  retention can erase a higher version or a deletion without leaving a gap
  in version numbers. The caller validates every sampled sequence above
  a verified checkpoint seed, or the full history when no seed exists.
  An artifact stream is `artifact/<tenant>/<artifact_id>`;
  the tenant index is `artifact-index/<tenant>` of `artifact_index` records
  (best-effort, duplicates deduplicated at read).
  """
  alias Elzoo.DurableLog, as: Log
  alias Elzoo.DurableLog.Codec

  @version 1
  @staged "artifact_staged"
  @committed "artifact_committed"
  @deleted "artifact_deleted"
  @absent "artifact_absent"
  @index_kind "artifact_index"
  @states [:staging, :committed, :deleted]
  @max_segment 64
  @max_media 256
  @max_stamp 9_223_372_036_854_775_807
  @segment ~r/\A[A-Za-z0-9._-]+\z/

  def version, do: @version

  @doc "Artifact kinds for the consumer's fold: all `:non_state_bearing`."
  def kinds,
    do: %{
      @staged => :non_state_bearing,
      @committed => :non_state_bearing,
      @deleted => :non_state_bearing,
      @absent => :non_state_bearing,
      @index_kind => :non_state_bearing
    }

  def kind_names, do: [@staged, @committed, @deleted, @absent]
  def staged, do: @staged
  def committed, do: @committed
  def deleted, do: @deleted
  def absent, do: @absent
  def index_kind, do: @index_kind

  @doc """
  A safe object-key and stream-name segment: UTF-8 alphanumerics plus `-_.`,
  1..#{@max_segment} bytes, never `.` or `..`. Validated before any key or
  stream construction; an unsafe value is `{:error, :invalid}` at the API.
  """
  def segment?(s),
    do:
      is_binary(s) and String.valid?(s) and byte_size(s) in 1..@max_segment and
        String.match?(s, @segment) and s not in [".", ".."]

  def stream(tenant, artifact_id), do: "artifact/" <> tenant <> "/" <> artifact_id
  def index_stream(tenant), do: "artifact-index/" <> tenant

  @doc """
  The object key layout of earlier revisions, `artifacts/<tenant>/<id>/v<version>/<sha256>`:
  records of those revisions carry it. The current layout shares only its directory,
  `artifacts/<tenant>/<id>/v<version>/`, and puts a stage segment before the hash.
  """
  def object_key(tenant, artifact_id, version, sha256_hex),
    do: "artifacts/#{tenant}/#{artifact_id}/v#{version}/#{sha256_hex}"

  @doc """
  The object key of a version staged by this revision (ELZ-491):
  `artifacts/<tenant>/<id>/v<version>/<stage>/<sha256>`, where `stage` is 32 lowercase hex
  characters (128 random bits) drawn once per stage call. The key is written into the staging
  record before the PUT, so it exists in the object store only through that stage's own PUT: no
  other stage and no earlier revision writes it, and commit/4 can never verify bytes that this
  stage did not put. (Copies of an earlier revision still share one earlier-layout key for one
  version and hash.) Readers of this revision take the key from the record and never rebuild
  it; a reader of an earlier revision does not decode this layout. The segment
  sits before the hash, so no current key lies under an earlier-layout key
  (`.../v<version>/<sha256>`): object stores that keep keys as paths (MinIO) cannot hold an
  object both at a path and under it, and a leftover earlier-layout object would otherwise
  refuse the new stage's PUT.
  """
  def object_key(tenant, artifact_id, version, sha256_hex, stage)
      when is_binary(stage) and byte_size(stage) == 32,
      do: "artifacts/#{tenant}/#{artifact_id}/v#{version}/#{stage}/#{sha256_hex}"

  @doc "A fresh stage segment: 128 bits from :crypto.strong_rand_bytes/1, lowercase hex."
  def stage_segment, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # A record's key is valid in either layout for its own tenant, id, version and hash.
  defp key_for?(key, tenant, id, ver, sha) do
    dir = "artifacts/#{tenant}/#{id}/v#{ver}/"

    key == object_key(tenant, id, ver, sha) or
      (String.starts_with?(key, dir) and String.ends_with?(key, "/" <> sha) and
         byte_size(key) == byte_size(dir) + 33 + byte_size(sha) and
         binary_part(key, byte_size(dir), 32) =~ ~r/\A[0-9a-f]{32}\z/)
  end

  def stamp?(n), do: is_integer(n) and n >= 0 and n <= @max_stamp
  def media?(m), do: Codec.text?(m) and byte_size(m) in 1..@max_media

  @doc "SHA-256 over the versioned canonical preimage `<<hash_format::8, bytes>>`; hex output."
  def content_hash(hash_format, bytes) when is_integer(hash_format) and hash_format in 1..255,
    do: Base.encode16(:crypto.hash(:sha256, <<hash_format::8, bytes::binary>>), case: :lower)

  def content_hash(_, _), do: nil

  # ── payloads ─────────────────────────────────────────────────────────

  @doc """
  The self-contained payload of one version row: every field of the version
  record plus its resulting `state` and `state_at`. `artifact_staged` rows
  carry `state: :staging` (`state_at == created_at_unix_ms`); `artifact_committed`
  and `artifact_deleted` rows carry the same record with the transitioned
  state, so the row alone determines the version's full state.
  """
  def payload(record), do: Jason.encode!(payload_map(record))

  @doc false
  def payload_map(r),
    do: %{
      "v" => @version,
      "artifact_id" => r.artifact_id,
      "version" => r.version,
      "tenant" => r.tenant,
      "sha256" => r.sha256,
      "hash_format" => r.hash_format,
      "object_sha256" => r.object_sha256,
      "size_bytes" => r.size_bytes,
      "media_type" => r.media_type,
      "object_key" => r.object_key,
      "access" => encode_access(r.access),
      "created_at_unix_ms" => r.created_at_unix_ms,
      "state_at" => r.state_at,
      "access_expires_at_unix_ms" => stamp_or_null(r.access_expires_at_unix_ms),
      "retain_until_unix_ms" => stamp_or_null(r.retain_until_unix_ms),
      "metadata" => r.metadata,
      "upload" => Atom.to_string(r.upload),
      "state" => Atom.to_string(r.state)
    }

  @doc "Largest encoded lifecycle payload, reserving every valid state timestamp width before upload."
  def max_payload_bytes(rec) do
    for state <- @states, upload <- [:committed, :uncertain] do
      byte_size(payload(%{rec | state: state, state_at: @max_stamp, upload: upload}))
    end
    |> Enum.max()
  end

  @doc false
  def absent_payload(record, observed, at) when observed in [:deleted, :absent] do
    Jason.encode!(%{
      "v" => @version,
      "tenant" => record.tenant,
      "artifact_id" => record.artifact_id,
      "version" => record.version,
      "object_key" => record.object_key,
      "observed" => Atom.to_string(observed),
      "at" => at
    })
  end

  def index_payload(artifact_id, at),
    do: Jason.encode!(%{"v" => @version, "artifact_id" => artifact_id, "at" => at})

  defp encode_access(%{tenant: t, principals: p, scopes: s}),
    do: %{
      "tenant" => t,
      "principals" => rule(p),
      "scopes" => rule(s)
    }

  defp rule(:any), do: "any"
  defp rule(list) when is_list(list), do: list
  defp stamp_or_null(:never), do: nil
  defp stamp_or_null(n), do: n

  # ── fold of an artifact stream ───────────────────────────────────────
  #
  # `fold/2` reduces the visible rows of one artifact stream into
  # `%{versions: %{version => record}, head: record | nil, damage: [diag],
  # max_version: n}`. Every artifact row is self-contained: it seeds its
  # version when unseen and otherwise must agree on every immutable field
  # and follow a legal state edge (the same edges the Cure `step/2` table
  # admits for writes). Any validation, JSON, version, field, consistency or
  # transition failure on an artifact row is a recorded `damage` diagnostic
  # (fail closed, never silently skipped); rows of other kinds (a consumer's
  # own records, including `artifact_index` rows) are ignored.

  def fold(rows, fold_spec),
    do: fold(rows, fold_spec, %{versions: %{}, committed: MapSet.new(), absent_at: %{}})

  @doc false
  def fold(rows, fold_spec, seed) do
    seed = seed |> Map.put(:damage, []) |> Map.put_new(:changed, MapSet.new())

    rows
    |> Enum.reduce(seed, &row(&1, &2, fold_spec))
    |> finish()
  end

  defp row(row, acc, fold_spec) do
    case event(row, fold_spec) do
      {:record, rec} ->
        apply_record(mark_changed(acc, rec.version), rec)

      {:absent, observed} ->
        apply_absent(mark_changed(acc, observed.version), observed, row.sequence)

      :foreign ->
        acc

      :unreadable ->
        damage(acc, {:unreadable, Map.get(row, :sequence)})
    end
  end

  # Fields that must be identical on every row of one version; only `state`
  # and `state_at` may change between rows (the transitions the write path
  # performs). `version` is the map key and `artifact_id`/`tenant` are
  # stream-invariant, but they are compared anyway — a disagreement is
  # corruption, not a new fact.
  @immutable [
    :artifact_id,
    :version,
    :tenant,
    :sha256,
    :hash_format,
    :object_sha256,
    :size_bytes,
    :media_type,
    :object_key,
    :access,
    :created_at_unix_ms,
    :access_expires_at_unix_ms,
    :retain_until_unix_ms,
    :metadata,
    :upload
  ]

  # ELZ-487: the versions that were ever committed (their object was verified present at the
  # commit, so their upload is settled), for delete_all/3.
  defp apply_record(acc, %{state: :committed} = rec),
    do: apply_version(%{acc | committed: MapSet.put(acc.committed, rec.version)}, rec)

  defp apply_record(acc, rec), do: apply_version(acc, rec)

  defp apply_version(acc, rec) do
    case Map.fetch(acc.versions, rec.version) do
      :error ->
        # Self-contained rows can describe a surviving version, but load
        # must establish complete history separately before using this view.
        %{acc | versions: Map.put(acc.versions, rec.version, rec)}

      {:ok, old} ->
        cond do
          Map.take(old, @immutable) != Map.take(rec, @immutable) ->
            damage(acc, {:inconsistent_version, rec.version})

          legal_transition?(old.state, rec.state) ->
            %{acc | versions: Map.put(acc.versions, rec.version, rec)}

          true ->
            damage(acc, {:illegal_transition, rec.version})
        end
    end
  end

  defp apply_absent(acc, observed, sequence) do
    %{tenant: tenant, artifact_id: id, version: version, object_key: key, at: at} = observed

    case Map.fetch(acc.versions, version) do
      :error ->
        damage(acc, {:unreadable, sequence})

      {:ok, %{tenant: ^tenant, artifact_id: ^id, object_key: ^key} = record} ->
        if record.state == :deleted and at >= record.state_at and
             not Map.has_key?(acc.absent_at, version) do
          %{acc | absent_at: Map.put(acc.absent_at, version, at)}
        else
          damage(acc, {:illegal_transition, version})
        end

      {:ok, _record} ->
        damage(acc, {:inconsistent_version, version})
    end
  end

  @doc false
  def state_tag(:staging), do: :VStaging
  def state_tag(:committed), do: :VCommitted
  def state_tag(:deleted), do: :VDeleted

  @doc false
  def step(rec, event, now) do
    case next_state(rec.state, event) do
      {:GoTo, :VCommitted} -> {:ok, %{rec | state: :committed, state_at: now}}
      {:GoTo, :VDeleted} -> {:ok, %{rec | state: :deleted, state_at: now}}
      :RefuseDeleted -> {:error, :deleted}
      :RefuseInvalid -> {:error, {:invalid, :state}}
    end
  end

  defp next_state(from, event), do: apply(:"Cure.Elzoo.Artifact", :step, [state_tag(from), event])

  # Rows store the destination only. Accept an edge if a matching event exists.
  defp legal_transition?(_from, :staging), do: false

  defp legal_transition?(from, to) do
    events = if to == :committed, do: [:EvCommit], else: [:EvAbort, :EvDelete, :EvReap]

    Enum.any?(events, fn event ->
      next_state(from, event) == {:GoTo, state_tag(to)}
    end)
  end

  defp finish(acc) do
    versions = acc.versions

    head =
      versions
      |> Enum.filter(fn {_, r} -> r.state == :committed end)
      |> Enum.map(fn {_, r} -> r end)
      |> Enum.max_by(& &1.version, fn -> nil end)

    %{
      versions: versions,
      head: head,
      damage: acc.damage,
      committed: acc.committed,
      absent_at: acc.absent_at,
      changed: acc.changed,
      max_version: versions |> Map.keys() |> Enum.max(fn -> 0 end)
    }
  end

  defp mark_changed(acc, version), do: %{acc | changed: MapSet.put(acc.changed, version)}
  defp damage(acc, diag), do: %{acc | damage: [diag | acc.damage]}

  @doc """
  A necessary fold check, after the caller has validated complete sequence
  coverage through the sampled Store revision. Version contiguity alone
  cannot detect a lost highest version or a lost lifecycle transition.
  A retained prefix requires a verified checkpoint seed at or above the
  Store's low-water mark.
  """
  def complete?(%{versions: versions, max_version: max}, low_water, seed_revision \\ 0) do
    map_size(versions) == max and seed_revision >= low_water
  end

  @doc "Decode an artifact row into `{:record, record}`, `{:absent, observation}`, `:foreign` or `:unreadable`. Rows of kinds this Piece does not own (including `artifact_index` rows, which live on their own stream) are `:foreign` (skipped, never damage)."
  def event(row, fold_spec) do
    if is_map(row) and Map.get(row, :kind) not in kind_names() do
      :foreign
    else
      with :ok <- Log.validate_row(row, fold_spec, Map.get(fold_spec, :limits, %{})),
           true <- row.schema_version == @version,
           {:ok, %{"v" => @version} = data} <- Jason.decode(row.payload) do
        decode(row.kind, data)
      else
        _ -> :unreadable
      end
    end
  rescue
    _ -> :unreadable
  end

  @kind_state %{@staged => "staging", @committed => "committed", @deleted => "deleted"}

  @doc false
  def checkpoint_record(%{"v" => @version, "state" => state} = data) do
    case state do
      "staging" -> decode(@staged, data)
      "committed" -> decode(@committed, data)
      "deleted" -> decode(@deleted, data)
      _ -> :unreadable
    end
  end

  def checkpoint_record(_), do: :unreadable

  defp decode(@absent, %{
         "tenant" => tenant,
         "artifact_id" => id,
         "version" => version,
         "object_key" => key,
         "observed" => observed,
         "at" => at
       }) do
    if segment?(tenant) and segment?(id) and is_integer(version) and version >= 1 and
         Codec.text?(key) and observed in ["deleted", "absent"] and stamp?(at) do
      {:absent, %{tenant: tenant, artifact_id: id, version: version, object_key: key, at: at}}
    else
      :unreadable
    end
  end

  defp decode(@absent, _), do: :unreadable

  defp decode(kind, data) do
    with %{
           "artifact_id" => id,
           "version" => ver,
           "tenant" => tenant,
           "sha256" => sha,
           "hash_format" => fmt,
           "object_sha256" => osha,
           "size_bytes" => size,
           "media_type" => media,
           "object_key" => key,
           "access" => access,
           "created_at_unix_ms" => at,
           "access_expires_at_unix_ms" => expires,
           "retain_until_unix_ms" => retain,
           "state_at" => sat,
           "metadata" => meta,
           "upload" => upload,
           "state" => state
         } <- data,
         true <-
           segment?(id) and is_integer(ver) and ver >= 1 and segment?(tenant) and
             hex?(sha) and is_integer(fmt) and fmt in 1..255 and hex?(osha) and
             is_integer(size) and size >= 0 and media?(media) and is_binary(key) and
             stamp?(at) and stamp?(sat) and upload in ["committed", "uncertain"] and
             state == Map.fetch!(@kind_state, kind) and
             expiry?(expires) and expiry?(retain) and
             key_for?(key, tenant, id, ver, sha),
         {:ok, access_terms} <- decode_access(access, tenant) do
      {:record,
       %{
         artifact_id: id,
         version: ver,
         tenant: tenant,
         sha256: sha,
         hash_format: fmt,
         object_sha256: osha,
         size_bytes: size,
         media_type: media,
         object_key: key,
         access: access_terms,
         created_at_unix_ms: at,
         state_at: sat,
         access_expires_at_unix_ms: expiry(expires),
         retain_until_unix_ms: expiry(retain),
         metadata: meta,
         upload: String.to_atom(upload),
         state: String.to_atom(state)
       }}
    else
      _ -> :unreadable
    end
  end

  defp hex?(s), do: is_binary(s) and byte_size(s) == 64 and String.match?(s, ~r/\A[0-9a-f]+\z/)
  defp expiry?(nil), do: true
  defp expiry?(n), do: stamp?(n)
  defp expiry(nil), do: :never
  defp expiry(n), do: n

  defp decode_access(%{"tenant" => t, "principals" => p, "scopes" => s}, tenant) do
    cond do
      t != tenant -> :error
      not rule?(p) -> :error
      not rule?(s) -> :error
      true -> {:ok, %{tenant: t, principals: access_rule(p), scopes: access_rule(s)}}
    end
  end

  defp decode_access(_, _), do: :error

  defp rule?("any"), do: true
  defp rule?(l) when is_list(l), do: Enum.all?(l, &Codec.text?/1)
  defp rule?(_), do: false

  defp access_rule("any"), do: :any
  defp access_rule(l), do: l

  @doc "Decode an `artifact_index` row into `{:index, artifact_id, at}`, `:foreign` (a row of another kind) or `:unreadable` (a corrupt index row)."
  def index_event(row, fold_spec) do
    cond do
      not (is_map(row) and Map.get(row, :kind) == @index_kind) ->
        :foreign

      true ->
        with :ok <- Log.validate_row(row, fold_spec, Map.get(fold_spec, :limits, %{})),
             true <- row.schema_version == @version,
             {:ok, %{"v" => @version, "artifact_id" => id, "at" => at}} <- Jason.decode(row.payload),
             true <- segment?(id) and stamp?(at) do
          {:index, id, at}
        else
          _ -> :unreadable
        end
    end
  rescue
    _ -> :unreadable
  end

  @doc """
  Build the Store records of one batch at `expected` revision from
  `{kind, payload}` specs (schema_version 1) sharing one fresh nonce — the
  same shape `Elzoo.Lease.Record.records/4` produces. Returns
  `{:ok, rows, request}` or `{:error, {:rejected, reason}}` when the ready
  Store's static validation refuses them.
  """
  def rows(stream_name, expected, specs, fold_spec, limits) do
    nonce = :crypto.strong_rand_bytes(16)

    rows =
      specs
      |> Enum.with_index(expected + 1)
      |> Enum.map(fn {{kind, ver, payload}, sequence} ->
        row = %Log.Record{
          stream: stream_name,
          sequence: sequence,
          kind: kind,
          schema_version: ver,
          payload: payload,
          nonce: nonce
        }

        %{row | digest: Log.digest(row)}
      end)

    tuples = Enum.map(specs, fn {kind, ver, payload} -> {kind, ver, payload} end)

    with :ok <-
           Log.preflight(
             %{stream: stream_name, expected: expected, records: tuples, outbox: []},
             fold_spec,
             limits
           ),
         true <- Enum.all?(rows, &(Log.validate_row(&1, fold_spec, limits) == :ok)) do
      request = %{
        operation: :append,
        stream: stream_name,
        expected: expected,
        target: expected + length(rows),
        nonce: nonce,
        digest: Codec.hash(Enum.map(rows, &Log.canonical_bytes/1)),
        records: rows
      }

      {:ok, rows, request}
    else
      {:rejected, reason} -> {:error, {:rejected, reason}}
      false -> {:error, {:rejected, :record_too_large}}
    end
  end
end
