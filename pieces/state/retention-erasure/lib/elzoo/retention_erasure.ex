# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.RetentionErasure do
  @moduledoc """
  A per-subject personal-data vault over a consumer-owned Ecto Repo (PostgreSQL 19), supporting
  both legacy unscoped vaults (`vault/1`) and Format-2 tenant-scoped RLS vaults
  (`scoped_vault/1`).

  In legacy unscoped mode (`Migration.install/1`, `vault/1`, `put/3`, `fetch/2`, `erase/2`,
  `status/2`), each entry is sealed with `Elzoo.Encryption` under its subject's key (key ID =
  subject, `aad` = the entry's `"v1_"` ref) and the subject key is stored sealed under the host
  KEK Need (key ID `"elzoo-vault-kek"`, `aad` = `<<version::64, subject::binary>>`).

  In Format-2 tenant-scoped mode (`Migration.install_scoped/1`, `Migration.verify_scoped/2`,
  `scoped_vault/1`, `put/4`, `fetch/3`, `erase/3`, `status/3`), every operation executes inside a
  single `Elzoo.TenantIsolation.transact/3` transaction over forced-RLS tables (`space_column:
  nil`) and binds `tenant` cryptographically into both Format-2 AADs:

    * entry AAD: `<<"elzoo.vault.entry.v2", 0, byte_size(tenant)::16, tenant::binary, ref::binary>>`
    * wrapped-key AAD: `<<"elzoo.vault.key.v2", 0, byte_size(tenant)::16, tenant::binary, version::64, subject::binary>>`

  Handles are strictly mode-bound: calling scoped operations on a `vault/1` handle or legacy
  operations on a `scoped_vault/1` handle returns `{:error, :malformed}` before any transaction
  check, query, or KEK Need call.

  Errors are fixed atoms and never echo a tenant, subject, plaintext, key or envelope. The Piece
  emits no telemetry and no log; all vault queries pass `log: false` (legacy transactions also
  pass `log: false`; scoped transactions use `Elzoo.TenantIsolation.transact/3`, whose
  `BEGIN`/`COMMIT`/`ROLLBACK` boundary follows the Repo's log level, and the Repo's query
  telemetry still receives parameters — see the README).
  """
  alias Ecto.Adapters.SQL
  alias Elzoo.Encryption
  alias Elzoo.RetentionErasure.Migration
  alias Elzoo.Secrets.Credential
  alias Elzoo.TenantIsolation

  @enforce_keys [:repo, :prefix, :kek]
  defstruct [:repo, :prefix, :kek, mode: :legacy]

  @opaque t :: %__MODULE__{
            repo: module(),
            prefix: String.t(),
            kek: (term() -> term()),
            mode: :legacy | :scoped
          }

  @kek_id "elzoo-vault-kek"
  @max_plaintext 65_536

  @doc """
  Build a legacy unscoped vault from exactly `repo:`, `prefix:` and `kek:` (an arity-1 Need
  called as `kek.(:current)` or `kek.(version)`). Raises `ArgumentError` with a fixed message
  otherwise.
  """
  @spec vault(keyword()) :: t()
  def vault(opts) do
    if Keyword.keyword?(opts) and Enum.sort(Keyword.keys(opts)) == [:kek, :prefix, :repo] and
         valid_repo?(opts[:repo]) and is_function(opts[:kek], 1) do
      %__MODULE__{repo: opts[:repo], prefix: Migration.prefix!(opts[:prefix]), kek: opts[:kek]}
    else
      raise ArgumentError, Migration.message()
    end
  end

  @doc """
  Build a Format-2 tenant-scoped vault from exactly `repo:`, `prefix:` and `kek:` (an arity-1
  Need called as `kek.(:current)` or `kek.(version)`). Raises `ArgumentError` with a fixed
  message otherwise.

  Must be used against tables installed with `Elzoo.RetentionErasure.Migration.install_scoped/1`
  and verified with `Elzoo.RetentionErasure.Migration.verify_scoped/2`. Refuses legacy 2-/3-arg
  operations with `{:error, :malformed}`.
  """
  @spec scoped_vault(keyword()) :: t()
  def scoped_vault(opts) do
    if Keyword.keyword?(opts) and Enum.sort(Keyword.keys(opts)) == [:kek, :prefix, :repo] and
         valid_repo?(opts[:repo]) and is_function(opts[:kek], 1) do
      %__MODULE__{
        repo: opts[:repo],
        prefix: Migration.prefix!(opts[:prefix]),
        kek: opts[:kek],
        mode: :scoped
      }
    else
      raise ArgumentError, Migration.message()
    end
  end

  @doc """
  Seal `plaintext` (0..65,536 bytes) for `subject` in a legacy unscoped vault and return
  `{:ok, ref}`, or `{:error, :malformed | :in_transaction | :unavailable | :erased}`.
  """
  @spec put(t(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, :malformed | :in_transaction | :unavailable | :erased}
  def put(vault, subject, plaintext) do
    call(vault, :legacy, subject?(subject) and plaintext?(plaintext), fn v ->
      ref = "v1_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

      v.repo.transact(
        fn ->
          if read_committed?(v) do
            q!(
              v,
              "INSERT INTO #{v.prefix}.elzoo_vault_subjects (subject, state) VALUES ($1, 'active') ON CONFLICT (subject) DO NOTHING",
              [subject]
            )

            case q!(
                   v,
                   "SELECT state FROM #{v.prefix}.elzoo_vault_subjects WHERE subject = $1 FOR UPDATE",
                   [subject]
                 ) do
              [["active"]] -> seal_entry(v, subject, ref, plaintext)
              [["erased"]] -> {:error, :erased}
            end
          else
            {:error, :unavailable}
          end
        end,
        log: false
      )
    end)
  end

  @doc """
  Seal `plaintext` (0..65,536 bytes) for `(tenant, subject)` in a Format-2 tenant-scoped vault
  inside one `Elzoo.TenantIsolation.transact/3` transaction and return `{:ok, ref}`, or
  `{:error, :malformed | :in_transaction | :unavailable | :erased}`.
  """
  @spec put(t(), String.t(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, :malformed | :in_transaction | :unavailable | :erased}
  def put(vault, tenant, subject, plaintext) do
    call(vault, :scoped, subject?(tenant) and subject?(subject) and plaintext?(plaintext), fn v ->
      ref = "v1_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

      case TenantIsolation.transact(v.repo, %{tenant: tenant}, fn ->
             if scoped_read_committed?(v) do
               scoped_q!(
                 v,
                 "INSERT INTO #{v.prefix}.elzoo_vault_subjects (tenant, subject, state) VALUES ($1, $2, 'active') ON CONFLICT (tenant, subject) DO NOTHING",
                 [tenant, subject]
               )

               case scoped_q!(
                      v,
                      "SELECT state FROM #{v.prefix}.elzoo_vault_subjects WHERE tenant = $1 AND subject = $2 FOR UPDATE",
                      [tenant, subject]
                    ) do
                 [["active"]] -> seal_scoped_entry(v, tenant, subject, ref, plaintext)
                 [["erased"]] -> {:error, :erased}
                 _ -> {:error, :unavailable}
               end
             else
               {:error, :unavailable}
             end
           end) do
        {:ok, ^ref} -> {:ok, ref}
        {:error, :erased} -> {:error, :erased}
        {:error, {:tenant_isolation, :in_transaction}} -> {:error, :in_transaction}
        _ -> {:error, :unavailable}
      end
    end)
  end

  @doc """
  Open the entry `ref` in a legacy unscoped vault and return `{:ok, plaintext}`, or
  `{:error, :malformed | :in_transaction | :not_found | :unavailable | :invalid}`.
  """
  @spec fetch(t(), String.t()) ::
          {:ok, binary()}
          | {:error, :malformed | :in_transaction | :not_found | :unavailable | :invalid}
  def fetch(vault, ref) do
    call(vault, :legacy, ref?(ref), fn v ->
      # One statement, one snapshot: the entry and its stored key version together.
      case q!(
             v,
             """
             SELECT e.subject, e.key_version, e.envelope, k.wrapped
             FROM #{v.prefix}.elzoo_vault_entries e
             LEFT JOIN #{v.prefix}.elzoo_vault_keys k
               ON k.subject = e.subject AND k.version = e.key_version
             WHERE e.ref = $1
             """,
             [ref]
           ) do
        [] ->
          {:error, :not_found}

        [[subject, version, envelope, wrapped]] ->
          keys = fn
            ^subject, ^version when is_binary(wrapped) ->
              unwrap(v, subject, version, wrapped)

            ^subject, ^version ->
              {:error, :not_found}

            _, _ ->
              {:error, :unavailable}
          end

          case Encryption.open(envelope, ref, keys) do
            {:ok, plaintext} -> {:ok, plaintext}
            {:error, :invalid} -> {:error, :invalid}
            {:error, _} -> {:error, :unavailable}
          end
      end
    end)
  end

  @doc """
  Open the entry `(tenant, ref)` in a Format-2 tenant-scoped vault (reading under one
  `Elzoo.TenantIsolation.transact/3` transaction, then unwrapping and decrypting after releasing
  the connection) and return `{:ok, plaintext}`, or
  `{:error, :malformed | :in_transaction | :not_found | :unavailable | :invalid}`.
  """
  @spec fetch(t(), String.t(), String.t()) ::
          {:ok, binary()}
          | {:error, :malformed | :in_transaction | :not_found | :unavailable | :invalid}
  def fetch(vault, tenant, ref) do
    call(vault, :scoped, subject?(tenant) and ref?(ref), fn v ->
      case TenantIsolation.transact(v.repo, %{tenant: tenant}, fn ->
             {:ok,
              scoped_q!(
                v,
                """
                SELECT e.subject, e.key_version, e.envelope, k.wrapped
                FROM #{v.prefix}.elzoo_vault_entries e
                LEFT JOIN #{v.prefix}.elzoo_vault_keys k
                  ON k.tenant = e.tenant AND k.subject = e.subject AND k.version = e.key_version
                WHERE e.tenant = $1 AND e.ref = $2
                """,
                [tenant, ref]
              )}
           end) do
        {:ok, []} ->
          {:error, :not_found}

        {:ok, [[subject, version, envelope, wrapped]]} ->
          keys = fn
            ^subject, ^version when is_binary(wrapped) ->
              unwrap_scoped(v, tenant, subject, version, wrapped)

            ^subject, ^version ->
              {:error, :not_found}

            _, _ ->
              {:error, :unavailable}
          end

          case Encryption.open(envelope, entry_aad(tenant, ref), keys) do
            {:ok, plaintext} -> {:ok, plaintext}
            {:error, :invalid} -> {:error, :invalid}
            {:error, _} -> {:error, :unavailable}
          end

        {:error, {:tenant_isolation, :in_transaction}} ->
          {:error, :in_transaction}

        _ ->
          {:error, :unavailable}
      end
    end)
  end

  @doc """
  Mark `subject` erased and delete its key and entry rows in one transaction (legacy unscoped
  vault): `:ok` or `{:error, :malformed | :in_transaction | :unavailable}`.
  """
  @spec erase(t(), String.t()) :: :ok | {:error, :malformed | :in_transaction | :unavailable}
  def erase(vault, subject) do
    call(vault, :legacy, subject?(subject), fn v ->
      result =
        v.repo.transact(
          fn ->
            if read_committed?(v) do
              # The upsert takes the subject row lock that put/3 holds FOR UPDATE. The first
              # erasure time is kept.
              q!(
                v,
                """
                INSERT INTO #{v.prefix}.elzoo_vault_subjects AS s (subject, state, erased_at)
                VALUES ($1, 'erased', floor(extract(epoch FROM clock_timestamp()))::bigint)
                ON CONFLICT (subject) DO UPDATE
                  SET state = 'erased', erased_at = COALESCE(s.erased_at, EXCLUDED.erased_at)
                """,
                [subject]
              )

              q!(v, "DELETE FROM #{v.prefix}.elzoo_vault_entries WHERE subject = $1", [subject])
              q!(v, "DELETE FROM #{v.prefix}.elzoo_vault_keys WHERE subject = $1", [subject])
              {:ok, :ok}
            else
              {:error, :unavailable}
            end
          end,
          log: false
        )

      with {:ok, :ok} <- result, do: :ok
    end)
  end

  @doc """
  Mark `(tenant, subject)` erased and delete its key and entry rows inside one
  `Elzoo.TenantIsolation.transact/3` transaction (Format-2 tenant-scoped vault): `:ok` or
  `{:error, :malformed | :in_transaction | :unavailable}`.
  """
  @spec erase(t(), String.t(), String.t()) ::
          :ok | {:error, :malformed | :in_transaction | :unavailable}
  def erase(vault, tenant, subject) do
    call(vault, :scoped, subject?(tenant) and subject?(subject), fn v ->
      case TenantIsolation.transact(v.repo, %{tenant: tenant}, fn ->
             if scoped_read_committed?(v) do
               # The upsert takes the (tenant, subject) row lock that put/4 holds FOR UPDATE.
               # The first erasure time is kept.
               scoped_q!(
                 v,
                 """
                 INSERT INTO #{v.prefix}.elzoo_vault_subjects AS s (tenant, subject, state, erased_at)
                 VALUES ($1, $2, 'erased', floor(extract(epoch FROM clock_timestamp()))::bigint)
                 ON CONFLICT (tenant, subject) DO UPDATE
                   SET state = 'erased', erased_at = COALESCE(s.erased_at, EXCLUDED.erased_at)
                 """,
                 [tenant, subject]
               )

               scoped_q!(
                 v,
                 "DELETE FROM #{v.prefix}.elzoo_vault_entries WHERE tenant = $1 AND subject = $2",
                 [tenant, subject]
               )

               # Fail closed (and roll back) if any visible entry or wrapped key survived DELETE
               # (for example, under a narrowed permissive RLS policy blocking DELETE).
               entries_left =
                 scoped_q!(
                   v,
                   "SELECT 1 FROM #{v.prefix}.elzoo_vault_entries WHERE tenant = $1 AND subject = $2 LIMIT 1",
                   [tenant, subject]
                 )

               if entries_left == [] do
                 scoped_q!(
                   v,
                   "DELETE FROM #{v.prefix}.elzoo_vault_keys WHERE tenant = $1 AND subject = $2",
                   [tenant, subject]
                 )

                 keys_left =
                   scoped_q!(
                     v,
                     "SELECT 1 FROM #{v.prefix}.elzoo_vault_keys WHERE tenant = $1 AND subject = $2 LIMIT 1",
                     [tenant, subject]
                   )

                 if keys_left == [], do: {:ok, :ok}, else: {:error, :unavailable}
               else
                 {:error, :unavailable}
               end
             else
               {:error, :unavailable}
             end
           end) do
        {:ok, :ok} -> :ok
        {:error, {:tenant_isolation, :in_transaction}} -> {:error, :in_transaction}
        _ -> {:error, :unavailable}
      end
    end)
  end

  @doc """
  Read `subject`'s state in a legacy unscoped vault: `{:ok, :absent | :active | :erased}` or
  `{:error, :malformed | :in_transaction | :unavailable}`.
  """
  @spec status(t(), String.t()) ::
          {:ok, :absent | :active | :erased}
          | {:error, :malformed | :in_transaction | :unavailable}
  def status(vault, subject) do
    call(vault, :legacy, subject?(subject), fn v ->
      case q!(v, "SELECT state FROM #{v.prefix}.elzoo_vault_subjects WHERE subject = $1", [
             subject
           ]) do
        [] -> {:ok, :absent}
        [["active"]] -> {:ok, :active}
        [["erased"]] -> {:ok, :erased}
      end
    end)
  end

  @doc """
  Read `(tenant, subject)`'s state in a Format-2 tenant-scoped vault inside one
  `Elzoo.TenantIsolation.transact/3` transaction: `{:ok, :absent | :active | :erased}` or
  `{:error, :malformed | :in_transaction | :unavailable}`.
  """
  @spec status(t(), String.t(), String.t()) ::
          {:ok, :absent | :active | :erased}
          | {:error, :malformed | :in_transaction | :unavailable}
  def status(vault, tenant, subject) do
    call(vault, :scoped, subject?(tenant) and subject?(subject), fn v ->
      case TenantIsolation.transact(v.repo, %{tenant: tenant}, fn ->
             case scoped_q!(
                    v,
                    "SELECT state FROM #{v.prefix}.elzoo_vault_subjects WHERE tenant = $1 AND subject = $2",
                    [tenant, subject]
                  ) do
               [] -> {:ok, :absent}
               [["active"]] -> {:ok, :active}
               [["erased"]] -> {:ok, :erased}
               _ -> {:error, :unavailable}
             end
           end) do
        {:ok, state} when state in [:absent, :active, :erased] -> {:ok, state}
        {:error, {:tenant_isolation, :in_transaction}} -> {:error, :in_transaction}
        _ -> {:error, :unavailable}
      end
    end)
  end

  defp read_committed?(v) do
    q!(v, "SELECT pg_catalog.current_setting('transaction_isolation')", []) == [["read committed"]]
  end

  defp scoped_read_committed?(v) do
    scoped_q!(v, "SELECT pg_catalog.current_setting('transaction_isolation')", []) == [
      ["read committed"]
    ]
  end

  # Mode and shape first, the handle's repo and prefix included (the prefix is interpolated into
  # SQL, so only the quoted form the constructors build passes, never a value put into the struct
  # by other means), then the caller's transaction, both before any query or Need call. Any
  # failure of the Repo, the database or the driver is :unavailable; nothing raised reaches the
  # caller, so no driver message (which can quote parameters) does either.
  defp call(%__MODULE__{mode: mode} = v, mode, true, fun) when mode in [:legacy, :scoped] do
    cond do
      not (valid_repo?(v.repo) and Migration.quoted?(v.prefix)) -> {:error, :malformed}
      v.repo.in_transaction?() -> {:error, :in_transaction}
      true -> fun.(v)
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp call(_, _, _, _), do: {:error, :malformed}

  # Inside put/3's transaction under the subject row's FOR UPDATE lock; an error rolls back.
  defp seal_entry(v, subject, ref, plaintext) do
    with {:ok, key} <- subject_key(v, subject),
         {:ok, envelope} <- Encryption.seal(plaintext, ref, subject, key) do
      q!(
        v,
        "INSERT INTO #{v.prefix}.elzoo_vault_entries (ref, subject, key_version, envelope) VALUES ($1, $2, $3, $4)",
        [ref, subject, key.version, envelope]
      )

      {:ok, ref}
    else
      _ -> {:error, :unavailable}
    end
  end

  # Inside put/4's TenantIsolation.transact/3 under the (tenant, subject) FOR UPDATE lock.
  defp seal_scoped_entry(v, tenant, subject, ref, plaintext) do
    with {:ok, key} <- scoped_subject_key(v, tenant, subject),
         {:ok, envelope} <- Encryption.seal(plaintext, entry_aad(tenant, ref), subject, key) do
      scoped_q!(
        v,
        "INSERT INTO #{v.prefix}.elzoo_vault_entries (tenant, ref, subject, key_version, envelope) VALUES ($1, $2, $3, $4, $5)",
        [tenant, ref, subject, key.version, envelope]
      )

      {:ok, ref}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp subject_key(v, subject) do
    case newest_key(v, subject) do
      [[version, wrapped]] -> unwrap(v, subject, version, wrapped)
      [] -> create_key(v, subject)
    end
  end

  defp scoped_subject_key(v, tenant, subject) do
    case newest_scoped_key(v, tenant, subject) do
      [[version, wrapped]] -> unwrap_scoped(v, tenant, subject, version, wrapped)
      [] -> create_scoped_key(v, tenant, subject)
      _ -> {:error, :unavailable}
    end
  end

  defp newest_key(v, subject),
    do:
      q!(
        v,
        "SELECT version, wrapped FROM #{v.prefix}.elzoo_vault_keys WHERE subject = $1 ORDER BY version DESC LIMIT 1",
        [subject]
      )

  defp newest_scoped_key(v, tenant, subject),
    do:
      scoped_q!(
        v,
        "SELECT version, wrapped FROM #{v.prefix}.elzoo_vault_keys WHERE tenant = $1 AND subject = $2 ORDER BY version DESC LIMIT 1",
        [tenant, subject]
      )

  # Version 1 from 32 random bytes sealed under the current KEK. A concurrent first put that
  # stored version 1 first wins: this insert does nothing and the stored key is read back.
  defp create_key(v, subject) do
    key = :crypto.strong_rand_bytes(32)

    with {:ok, kek} <- current_kek(v),
         {:ok, wrapped} <- Encryption.seal(key, wrap_aad(subject, 1), @kek_id, kek) do
      case q!(
             v,
             "INSERT INTO #{v.prefix}.elzoo_vault_keys (subject, version, wrapped) VALUES ($1, 1, $2) ON CONFLICT (subject, version) DO NOTHING RETURNING version",
             [subject, wrapped]
           ) do
        [[1]] ->
          {:ok, credential(key, 1)}

        [] ->
          case newest_key(v, subject) do
            [[version, stored]] -> unwrap(v, subject, version, stored)
            [] -> {:error, :unavailable}
          end
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp create_scoped_key(v, tenant, subject) do
    key = :crypto.strong_rand_bytes(32)

    with {:ok, kek} <- current_kek(v),
         {:ok, wrapped} <- Encryption.seal(key, wrap_aad(tenant, subject, 1), @kek_id, kek) do
      case scoped_q!(
             v,
             "INSERT INTO #{v.prefix}.elzoo_vault_keys (tenant, subject, version, wrapped) VALUES ($1, $2, 1, $3) ON CONFLICT (tenant, subject, version) DO NOTHING RETURNING version",
             [tenant, subject, wrapped]
           ) do
        [[1]] ->
          {:ok, credential(key, 1)}

        [] ->
          case newest_scoped_key(v, tenant, subject) do
            [[version, stored]] -> unwrap_scoped(v, tenant, subject, version, stored)
            _ -> {:error, :unavailable}
          end

        _ ->
          {:error, :unavailable}
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp current_kek(v) do
    result =
      try do
        v.kek.(:current)
      catch
        _, _ -> :error
      end

    case result do
      {:ok, %Credential{} = kek} -> {:ok, kek}
      _ -> {:error, :unavailable}
    end
  end

  # Encryption.open/3 catches the Need's raise, throw or exit and checks its credential's size
  # and version; the KEK Need is asked only for the version in the wrapped key's header.
  defp unwrap(v, subject, version, wrapped) do
    keks = fn
      @kek_id, kek_version -> v.kek.(kek_version)
      _, _ -> {:error, :unavailable}
    end

    case Encryption.open(wrapped, wrap_aad(subject, version), keks) do
      {:ok, <<_::binary-size(32)>> = key} -> {:ok, credential(key, version)}
      _ -> {:error, :unavailable}
    end
  end

  defp unwrap_scoped(v, tenant, subject, version, wrapped) do
    keks = fn
      @kek_id, kek_version -> v.kek.(kek_version)
      _, _ -> {:error, :unavailable}
    end

    case Encryption.open(wrapped, wrap_aad(tenant, subject, version), keks) do
      {:ok, <<_::binary-size(32)>> = key} -> {:ok, credential(key, version)}
      _ -> {:error, :unavailable}
    end
  end

  defp wrap_aad(subject, version), do: <<version::64, subject::binary>>

  defp entry_aad(tenant, ref),
    do: <<"elzoo.vault.entry.v2", 0, byte_size(tenant)::16, tenant::binary, ref::binary>>

  defp wrap_aad(tenant, subject, version),
    do:
      <<"elzoo.vault.key.v2", 0, byte_size(tenant)::16, tenant::binary, version::64,
        subject::binary>>

  defp credential(key, version),
    do: %Credential{value: key, version: version, expires_at_unix_ms: 0}

  defp q!(v, sql, params), do: SQL.query!(v.repo, sql, params, log: false).rows

  defp scoped_q!(v, sql, params), do: SQL.query!(repo_target(v.repo), sql, params, log: false).rows

  defp repo_target(repo) do
    if is_atom(repo) and Code.ensure_loaded?(repo) and
         function_exported?(repo, :get_dynamic_repo, 0),
       do: repo.get_dynamic_repo(),
       else: repo
  end

  defp valid_repo?(repo), do: is_atom(repo) and not is_nil(repo) and not is_boolean(repo)

  defp plaintext?(plaintext), do: is_binary(plaintext) and byte_size(plaintext) <= @max_plaintext

  defp ref?(<<"v1_", rest::binary-size(22)>>), do: rest =~ ~r/\A[A-Za-z0-9_-]{22}\z/
  defp ref?(_), do: false

  # The domain/principal text rule, also the integration/encryption key-ID rule and the
  # state/tenant-isolation tenant rule: 1..128 bytes of valid UTF-8 with no C0 (U+0000..U+001F)
  # or C1 (U+007F..U+009F) character.
  defp subject?(subject) when is_binary(subject) and byte_size(subject) in 1..128,
    do: String.valid?(subject) and no_control?(subject)

  defp subject?(_), do: false

  defp no_control?(<<>>), do: true

  defp no_control?(<<char::utf8, rest::binary>>)
       when char >= 0x20 and (char < 0x7F or char > 0x9F),
       do: no_control?(rest)

  defp no_control?(_), do: false

  defimpl Inspect do
    def inspect(_, _), do: "#Elzoo.RetentionErasure<redacted>"
  end
end
