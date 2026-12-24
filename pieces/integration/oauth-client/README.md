# integration/oauth-client

A tenant's OAuth 2.0 **connections** to authorization servers that the host declares, in
PostgreSQL over a consumer-owned Ecto Repo. A connection is made by an authorization code
grant with PKCE S256 that a tenant admin consents to once, or by a client credentials grant.
Its access and refresh tokens are stored only as
[`integration/encryption`](../encryption/README.md) envelopes. `access_token/3` hands out a
token only while it is fresh under the trusted clock; otherwise it makes one exchange under the
connection row lock, so concurrent callers make one exchange. `revoke/3` ends a connection.

Plain Elixir, Ecto, Postgrex, Req, Jason and OTP `:crypto`: the Piece writes only the token
lifecycle (when to exchange, one exchange at a time, sealing, revocation); Req and Jason make
and parse the wire formats, and no OAuth library is used (owner answer Q3 A). The first caller
is the OAuth credential of `integration/mcp-runtime`; its credential Need is

```elixir
fn -> Elzoo.OauthClient.access_token(binding, tenant, %{connection_id: id}) end
```

which meets the `{:ok, bearer_token}` rule of [`integration/mcp-client`](../mcp-client/README.md).

## Copy and providers

Select `integration/oauth-client` with `mix elzoo.take`; the copy is owned by the consuming
application. See [consuming](../../../docs/consuming.md). Piece dependencies:
`state/tenant-isolation`, `integration/secrets`, `integration/egress-policy`,
`integration/encryption`, `runtime/bounded-call` and `integration/http` (its bounded body
collector). Providers: `req`, `jason`, `ecto_sql`, `postgrex`, `elixir` and OTP `crypto`; the
tests also use `plug` (the local authorization server is
a Req function plug) and `telemetry`. Exact versions and claim-level grounding are in
[piece.json](piece.json).

## Migration

Call `Elzoo.OauthClient.Migration.install(prefix)` from the `up/0` of a consumer Ecto migration,
run by the table owner, in an existing schema `prefix`. It installs the `state/tenant-isolation`
readers in `prefix` (`CREATE OR REPLACE`), creates two tables and protects each with the tenant
floor (`tenant_column: "tenant"`, `space_column: nil`):

| Table | Columns | Keys |
| --- | --- | --- |
| `elzoo_oauth_connections` | `tenant`, `connection_id`, `provider_id`, `grant_type`, `scopes text[]`, `state`, `access_token bytea`, `refresh_token bytea` (envelopes or `NULL`), `obtained_at_ms`, `expires_at_ms`, `revision` | `PRIMARY KEY (tenant, connection_id)` |
| `elzoo_oauth_attempts` | `tenant`, `state_digest bytea` (SHA-256 of the `state`), `connection_id`, `scopes text[]`, `verifier bytea` (the sealed PKCE verifier), `expires_at_ms`, `used` | `PRIMARY KEY (tenant, state_digest)`, index on `(tenant, connection_id)` |

`prefix` must match `^[a-z_][a-z0-9_]{0,62}$`; anything else raises `ArgumentError` with the
fixed message `"invalid oauth client prefix"` before any DDL. Nothing is reversible by the
Piece. Rows are never deleted: a used or expired attempt stays, and a revoked connection keeps
its row with the tokens removed.

### Grants

The minimum grants for the application role:

```sql
GRANT USAGE ON SCHEMA prefix TO app_role;
GRANT SELECT, INSERT, UPDATE ON prefix.elzoo_oauth_connections, prefix.elzoo_oauth_attempts TO app_role;
```

Nothing else: no `DELETE`. The floor also needs the PostgreSQL defaults for PUBLIC: `EXECUTE` on
the two reader functions and, for `verify/1`, the database `TEMP` privilege (see the
`state/tenant-isolation` README). Call `verify/1` at startup, connected as the application role.

## Interface: `Elzoo.OauthClient`

Every function after `new/1` takes the binding, the tenant (1..128 bytes of printable UTF-8)
and one request map with exactly the listed keys.

- `new(opts)` returns `{:ok, binding}` or `{:error, :invalid}` and calls no Need. Options, each
  once:
  - `repo` and `prefix`;
  - `providers`: 1..64 maps, unique by `provider_id`, each exactly `%{provider_id,
    authorization_endpoint, token_endpoint, revocation_endpoint, redirect_uri, client_id,
    client_secret_ref, client_auth, scopes_allowed, refresh_rotation, default_lifetime_s}`.
    `provider_id` is 1..64 bytes of `[a-z0-9._-]`; the endpoints (`revocation_endpoint` may be
    `nil`) pass `Elzoo.EgressPolicy.check/2` under `policy`, and `authorization_endpoint`'s query
    must not contain reserved OAuth parameters (`response_type`, `client_id`, `redirect_uri`,
    `scope`, `state`, `code_challenge`, `code_challenge_method`, checked case-insensitively after
    query decoding); `redirect_uri` is an `https` URL of
    at most 2,048 bytes without userinfo or fragment, only placed in requests, never fetched;
    `client_id` is 1..256 bytes; `client_secret_ref` is `nil` or a Secrets `%{ref, scope}`;
    `client_auth` is `:client_secret_basic`, `:client_secret_post` or `:none` (`:none` exactly
    when `client_secret_ref` is `nil`); `scopes_allowed` is 1..64 unique RFC 6749 scope tokens
    of 1..128 bytes; `refresh_rotation` is `true` when the provider may rotate refresh tokens;
    `default_lifetime_s` is `nil` or 1..31,536,000, the lifetime assumed for an access token
    whose response has no `expires_in`;
  - `policy` (an `Elzoo.EgressPolicy.policy/1` value) and `resolver` (the egress resolver Need);
  - `transport`: a one-argument Need given `%{host, port, addresses}` that returns
    `{:ok, req_options}`, a keyword list added to the Req request (production: options such as
    `[finch: [name: pool]]` with `conn_opts: [hostname: host]` on the pool, or `connect_options`,
    and optionally an IP-pinned `:url` or `:base_url` choosing one address in `addresses`; tests:
    `[plug: stub]`). For non-`:plug` requests, the Piece connects directly to a resolved IP literal
    from `addresses` (preserving a validated IP-pinned `:url` or `:base_url` with the endpoint's
    path and query, or pinning to the first address when neither is supplied), sets the `Host`
    header to `host` (or `host:port` when `port != 443`), and ensures `connect_options: [hostname:
    host]` for TLS SNI and certificate hostname verification unless `:finch` is supplied (in which
    case the consumer configures `conn_opts: [hostname: host]` on its Finch pool and must not also
    pass `:connect_options`). For `:plug` transports without `:url`/`:base_url`, the logical
    endpoint URL is kept; if `:url`/`:base_url` is supplied with `:plug`, the validated IP-pinned
    URL and `Host` header are preserved. Any unpinned, non-resolved, mismatched or duplicate
    `:url`/`:base_url`, conflicting `:finch` + `:connect_options`, or mismatched
    `connect_options[:hostname]` is refused as `:egress` before any byte is sent. The Piece sets
    `retry: false`, `redirect: false`, `compressed: false`, `raw: true`, its body collector and
    `receive_timeout` after the host's options, so they cannot be turned back on;
  - `exchange_timeout_ms` (1..30,000, default 10,000): the deadline of every exchange, which
    starts its stop (step 5 says when the call returns);
  - optional `refresh_deadline`: a map with exactly `lock_wait_ms`, `overhead_ms` and
    `persistence_reserve_ms`, all positive integer milliseconds. The reserve must not exceed
    the overhead, and `lock_wait_ms + exchange_timeout_ms + overhead_ms` must not exceed
    600,000. Omit the key for the Repo default; `nil` is invalid;
  - `secrets`: a one-argument function from a Secrets request to its trusted context;
  - `sealing`: `%{key_id, key, keys}`: `key_id` 1..128 bytes, `key` a zero-argument Need
    returning `{:ok, %Elzoo.Secrets.Credential{}}` (the current 32-byte key), `keys` the
    `Elzoo.Encryption.open/3` key Need;
  - `clock`: a zero-argument trusted Need returning Unix milliseconds (0..2^53−1);
  - optional `skew_ms` (0..3,600,000, default 60,000).

  `inspect/1` of the binding is `#Elzoo.OauthClient<redacted>`.
- A **connection** is `%{connection_id, provider_id, grant, scopes, state, expires_at_ms,
  revision}`: `grant` `:authorization_code` or `:client_credentials`; `state` `:pending`,
  `:active`, `:reauthorization_required` or `:revoked`; `expires_at_ms` `nil` or the access
  token's expiry by the trusted clock; `revision` from 1, bumped by every change of the row.
  `scopes` records what the client requested. The Adapter checks only that a token
  response's optional `scope` is a string. Do not use the connection's scopes as
  evidence of which permissions the provider granted.
- `begin_authorization(b, tenant, %{connection_id, provider_id, scopes})` creates the connection
  `:pending` (grant `:authorization_code`), or takes an existing one of the same provider and
  grant in any state but `:revoked` (`:revoked` is returned); another provider or grant is
  `:conflict`. It records one attempt: a `state` of 32 random bytes, stored only as its
  SHA-256, and a PKCE S256 verifier of 32 random bytes, stored sealed, valid for 600,000 ms by
  the trusted clock. It returns `{:ok, %{authorization_url: url}}`: the authorization endpoint
  (its own query kept) with `response_type=code`, `client_id`, `redirect_uri`, `scope`,
  `state`, `code_challenge` and `code_challenge_method=S256`. **The URL holds the `state`**: it
  is the one result that carries a secret value of the attempt, so treat it like one.
- `complete_authorization(b, tenant, %{state, code})` takes the host's callback values (each
  1..2,048 bytes). An unknown, used or expired `state`, or one of another tenant, is
  `:invalid_state` before any exchange. The transaction that reads the attempt marks it used
  and commits before the exchange, so a `state` is used at most once, also when the exchange
  is refused or its outcome unknown. A refusal before any byte is sent (`:egress`,
  `:secret_unavailable`, `:seal`) commits nothing, and the `state` stays usable. Then one
  authorization code exchange; success makes the connection `:active` with the new sealed
  tokens and the attempt's scopes and returns `{:ok, connection}`; a refused, unknown or
  malformed exchange leaves the connection as it was.
- `connect_client(b, tenant, %{connection_id, provider_id, scopes})` creates an `:active` client
  credentials connection with no token: `{:ok, :applied}`, `{:ok, :duplicate}` for an existing
  one with equal provider, grant and scopes, `:revoked` for a revoked one of that provider, else
  `:conflict`.
- `access_token(b, tenant, %{connection_id})` returns `{:ok, token}` or `{:error, reason}`
  ("Tokens" below). It is the one function that returns a token value.
- `revoke(b, tenant, %{connection_id})` makes one RFC 7009 revocation call when the provider has
  a `revocation_endpoint` and the connection holds a token (the refresh token when there is
  one, else the access token, with its `token_type_hint`), then sets `:revoked` with the tokens
  removed whatever that call returns, also when it cannot be made: `{:ok, :applied}`. A repeat
  is `{:ok, :duplicate}` with no call.
- `get(b, tenant, %{connection_id})` returns `{:ok, connection}`, without any token.
- `verify(b)` runs `Elzoo.TenantIsolation.verify/3` for both tables and returns `:ok` or
  `{:error, {table, reason}}`; a binding that `new/1` did not build is `{:error, :invalid}`
  before any query.

Errors are `{:error, reason}` with one of the fixed atoms `:invalid`, `:in_transaction`,
`:isolation`, `:unknown_provider`, `:unknown_connection`, `:conflict`, `:scope`,
`:invalid_state`, `:not_active`, `:reauthorization_required`, `:revoked`, `:egress`,
`:secret_unavailable`, `:seal`, `:exchange_refused`, `:exchange_unknown`,
`:malformed_response` and `:unavailable`. No error echoes an ID, a URL, a token, a code or a
provider message. A connection of another tenant is `:unknown_connection` under row security.

## Exchanges

Each token exchange (authorization code, refresh, client credentials) and each revocation is one
POST of `application/x-www-form-urlencoded` to the provider's endpoint:

1. For an exchange that returns tokens, the sealing key Need, checked by a probe seal; a failure
   is `:seal`, before any byte, so a rotated refresh token is never received without a key to
   seal it.
2. `Elzoo.EgressPolicy.resolve/3` of the endpoint; an error is `:egress`, before any byte.
3. The client secret, when there is one, through `Elzoo.Secrets.resolve/2`, placed by
   `client_auth`: `client_secret_basic` as `Authorization: Basic` over the form-encoded
   `client_id:secret` (RFC 6749 section 2.3.1), `client_secret_post` as `client_id` and
   `client_secret` in the body, `none` as `client_id` in the body. A failure is
   `:secret_unavailable`, before any byte.
4. The transport Need with the resolved `%{host, port, addresses}`; a failure is `:egress`.
5. Exactly one Req request, with retries, redirects and compression off, run through
   `runtime/bounded-call` under `exchange_timeout_ms`. It leaves no reply, `:DOWN` or `:EXIT`
   message in the caller, a request process that crashes or is killed is a stopped exchange
   (as one stopped at the bound), and the caller's death stops it. `exchange_timeout_ms`
   starts the stop: the request process is killed when bounded-call's guard acts on it, so
   the call normally returns just after the deadline, and at the latest
   `exchange_timeout_ms` plus 5,000 ms (bounded-call's second bound, reached when its guard
   is suspended). The call returns only after the request process has ended, except for one
   inside a long native call, which can outlast that bound (bounded-call's Limits). The
   Piece never repeats an exchange inside one call.

Its result is one of:

- **refused**: a 4xx; for a refresh, a JSON object without duplicate keys (recursively) whose
  `error` is `invalid_grant` is its own case (ambiguous or duplicate-key JSON is treated as
  `:exchange_refused`, not `invalid_grant`);
- **unknown**: a 5xx, a 3xx (not followed), a transport error, or the exchange stopped at the bound;
- **malformed**: a 2xx whose body is not a JSON object without duplicate keys (recursively across
  nested objects and arrays) of at most 65,536 bytes with an `access_token` of 1..4,096 bytes
  matching RFC 6750 `b64token` (`[A-Za-z0-9\-._~+\/]+=*`), `token_type` `bearer` (ASCII
  case-insensitive), an integer `expires_in` of 1..31,536,000 when present, an optional
  `refresh_token` of 1..4,096 bytes of valid UTF-8 with no C0 or C1 control characters (including
  NUL, CR and LF) and an optional string `scope`;
- **success**: `obtained_at_ms` is the clock before the request and `expires_at_ms` that plus
  `expires_in` (or `default_lifetime_s`) × 1,000. Without `expires_in` and with
  `default_lifetime_s` `nil`, `expires_at_ms` is the clock before the request, so the next
  `access_token/3` exchanges again.

A token returned by the exchange that this call just made is returned even when its lifetime
is shorter than `skew_ms`.

## Tokens

`access_token/3` reads the connection with `SELECT ... FOR UPDATE` in one transaction:

1. `:revoked` → `:revoked`; `:reauthorization_required` → `:reauthorization_required`;
   `:pending` → `:not_active`.
2. A fresh token → `{:ok, token}`, nothing written. A token is fresh when `expires_at_ms > now`
   and `expires_at_ms − now ≥ min(skew_ms, (expires_at_ms − obtained_at_ms) div 2)`: the skew,
   or half the token's lifetime when that is shorter, so a provider that issues tokens with less
   than `skew_ms` of life is not asked again by the next caller.
3. Otherwise, still holding the lock: a client credentials exchange for `:client_credentials`;
   one refresh with the stored refresh token for `:authorization_code` (none stored →
   `:reauthorization_required` is set and returned). Success stores the new tokens (a refresh
   response without `refresh_token` keeps the old one), bumps `revision` and returns the token.
4. A refresh refused `invalid_grant` sets `:reauthorization_required`; another refusal is
   `:exchange_refused` and changes nothing.
5. A refresh with an unknown or malformed outcome: with `refresh_rotation: true` the refresh
   token may be spent and is never sent again: the connection is set `:reauthorization_required`
   and that is returned. With `refresh_rotation: false` nothing changes and `:exchange_unknown`
   (or `:malformed_response`) is returned; the next call may refresh with the same token. A
   client credentials connection changes nothing on any failure: the next call asks again.

Concurrent callers serialize on the row: the waiting caller returns the fresh token after a
successful refresh. By default the host sets the Repo's `:timeout` (Consumer Needs). A
`:reauthorization_required` connection takes a new consent through `begin_authorization/3`.

With `refresh_deadline`, `access_token/3` gives the sum above to `TenantIsolation.transact/4`
before taking the row lock, even for a fresh token. An existing checkout is `:unavailable`;
an open transaction is still `:in_transaction`. The lock budget allocates transaction time,
not a per-statement timeout. Immediately after preparing a refresh or client credentials
request, the Piece checks elapsed monotonic time since before transaction entry. If less than
`exchange_timeout_ms + persistence_reserve_ms` remains it returns `:unavailable` without a
request or a row change. It never shortens or retries the exchange.

## Sealing

Every token and every PKCE verifier is sealed with `Elzoo.Encryption.seal/4` under
`sealing.key_id` and the current key, and opened with `sealing.keys`. The AAD is the canonical
bytes of `{tenant, connection_id, field}`: the ASCII tag `elzoo-oauth-client/1`, then each of
the three parts as a 32-bit big-endian byte length and its bytes; `field` is `access_token`,
`refresh_token` or `pkce_verifier`. An envelope copied to another tenant, connection or field
does not open. A failure to open is `:seal`. A per-tenant key is a host convention through
`key_id` and the key Needs.

## Writes

Every call, `verify/1` included, checks the binding's repo and prefix again against the rules of
`new/1` (the prefix is interpolated into SQL), so a binding that `new/1` did not build (for
example a struct updated with another prefix) is `:invalid` and never reaches a query.

Every function except `new/1` and `verify/1` checks shape and bounds (`:invalid`), then
`repo.in_transaction?()` (`:in_transaction`), both before any query, then runs in
`Elzoo.TenantIsolation.transact/3` (or `/4` with the explicit timeout) with scope `%{tenant: t}`, reads
`pg_catalog.current_setting('transaction_isolation')` (schema-qualified, so a `search_path` that
puts another schema's `current_setting` first cannot answer for it) first and refuses anything but `read committed` as
`:isolation`. Every statement passes `log: false`. A refusal commits nothing. A database
failure is `:unavailable` and says nothing about whether a write committed.

## Consumer Needs

- PostgreSQL and READ COMMITTED, the server default; the Piece checks the level but cannot set
  it. The migration runs as the table owner; the application connects as a non-owner role
  without `BYPASSRLS` or superuser, with the grants above.
- Without `refresh_deadline`, and for operations other than `access_token/3`, the existing
  Repo timeout Need applies. The Repo's `:timeout` (DBConnection's default is 15,000 ms)
  must exceed the time a call holds
  its transaction: the pool queue wait, the row-lock wait, `exchange_timeout_ms` plus the return
  delay after it (normally none; up to 5,000 ms, bounded-call's second bound, when its guard is
  suspended) and the time of the Secrets, resolver, sealing key and transport Needs. These transactions run in
  `Elzoo.TenantIsolation.transact/3`, which sets no transaction timeout of its own, so the Repo's
  value bounds the whole checkout, from the queue on. Otherwise DBConnection disconnects the
  connection at that deadline while the exchange is still in flight, and the server rolls the
  transaction back: the call returns `:unavailable`, the tokens that the provider just issued are
  lost, and under rotation the next call sends the spent refresh token again and ends in
  `:reauthorization_required`.
- For opt-in `access_token/3`, the host must bound pool wait, its Needs and local work within
  the overhead, including response processing, persistence and commit within the post-dispatch
  reserve. The reserve, `persistence_reserve_ms`, must also hold the return delay after the
  exchange's deadline (up to 5,000 ms, bounded-call's second bound, when its guard is
  suspended): at the latest permitted dispatch only `exchange_timeout_ms +
  persistence_reserve_ms` remains, so that delay is taken from the reserve before processing,
  persistence and commit. A pre-dispatch check cannot enforce those bounds or recover a result
  lost after dispatch.
- The trusted clock, the resolver, the Secrets context, the sealing key Needs and the transport
  Need are host Needs. For non-`:plug` exchanges the Piece pins the request URL to an address from
  `EgressPolicy.resolve/3`, sets `Host` to `host` (or `host:port`) and, unless a named `:finch`
  pool or `:connect_options` is supplied, sets `finch: [conn_opts: [hostname: host],
  pool_max_idle_time: 60_000]` (and when `:connect_options` is supplied, validates or injects
  `hostname: host`); when supplying a custom `:finch` pool (atom or keyword list with `:name`),
  the host must configure `conn_opts: [hostname: host]` and a bounded `pool_max_idle_time` on
  that pool, and if supplying a custom `:adapter`, that adapter must connect only to the
  request's pinned address.
- The host passes the callback `state` and `code` only for its own redirect URI, and keeps the
  authorization URL as secret as the `state` it carries.

## Kept open

The provider map, the connection and the request maps may gain optional keys, and the grant,
state, `client_auth` and error sets may gain members, in place before the first release:
per-person connections (an optional `subject`, owner Q2 B); authorization server discovery
(RFC 8414) and MCP protected-resource metadata; dynamic client registration (RFC 7591);
private-key JWT client authentication; the device code grant.

## Limits

- The `state/tenant-isolation` limits apply: the table owner can turn forcing off or drop the
  policies, and a superuser or `BYPASSRLS` role ignores them. The consumer Repo's query
  telemetry still receives the scope parameters (the tenant).
- READ COMMITTED is a consumer Need. A refresh holds a database transaction and the row lock open
  for one exchange.
- Req with `finch: [conn_opts: [hostname: h], pool_max_idle_time: 60_000]` (used automatically
  for non-`:plug` exchanges when neither a named `:finch` pool nor `:connect_options` is
  supplied) starts one Finch instance per distinct hostname and never stops it
  (`integration/egress-policy` README), while expiring idle per-IP HTTP/1 pools after 60,000 ms
  so retired addresses do not accumulate after DNS rotation; the host bounds the providers it
  declares (1..64) or pools its own transport with a named `:finch` pool configured with
  `conn_opts: [hostname: h]` and bounded `pool_max_idle_time`.
- The Piece emits no event, but upstream Req and Finch do: the `[:finch, :request, ...]`, `:send`
  and `:recv` telemetry events carry the `%Finch.Request{}`, whose body holds the `code`, the
  `code_verifier`, the `refresh_token`, the revoked token and, under `client_secret_post`, the
  client secret, and whose headers hold the `Authorization: Basic` value. Because the Piece
  collects the body with `into:`, Req streams through `Finch.stream_while/5`, so the
  `[:finch, :request, :stop]` metadata `result` also holds the Req request (with the form) and
  the collected token response body: the new `access_token` and `refresh_token`.
  Consumer-installed handlers of those events can observe all of these; their collection and
  redaction are the consumer's responsibility.
- Attempt rows are never deleted (no `DELETE` grant): each `begin_authorization/3` adds one row
  with a sealed verifier, without a bound. Rate-limiting consent and pruning old attempts as the
  table owner are the host's.
- A `revoke/3` that commits while the code exchange of `complete_authorization/3` is in flight
  makes that call return `:revoked`; the tokens the provider just issued are dropped without a
  revocation call and stay valid at the provider until they expire.
- Tokens are sealed with one AES-256-GCM layer under the host's key: a person who holds the key
  and the database reads them. The authorization URL carries the `state`.
- A token without `expires_in` lives `default_lifetime_s`, or, with that `nil`, is exchanged
  again at the next call.
- An unstarted or stopped Ecto Repo returns `{:error, :unavailable}`; a non-Repo module or an
  unrelated exception still raises.
- No live authorization server is exercised: the evidence is a local test server (a Req function
  plug or custom adapter double through the transport Need) behind a resolver double, with no
  socket and no successful public connect.
- No discovery, dynamic registration, JWT client authentication, device code, per-person
  connection, telemetry or log.

## Changes

- 2026-12-15 (breaking; proposal #1737, issue #1744): hardened token validation, JSON decoding,
  IP-pinned transport handling, authorization URL construction, and SQL-sink prefix checking:
  - `access_token` values must now match RFC 6750 `b64token` (`[A-Za-z0-9\-._~+\/]+=*`, 1..4,096
    bytes), and `refresh_token` values must be 1..4,096 bytes of valid UTF-8 with no C0 or C1
    control characters (including NUL, CR and LF); non-conforming responses are now refused as
    `:malformed_response` (or `:reauthorization_required` on a rotating refresh).
  - Token and 4xx error JSON bodies are now decoded with `objects: :ordered_objects` and any
    duplicate JSON key (top-level or nested in objects/arrays) is rejected (`:malformed_response`
    or `:reauthorization_required` on 2xx; treated as `:exchange_refused` rather than
    `invalid_grant` on 4xx).
  - `new/1` now rejects `authorization_endpoint` URLs whose query contains reserved OAuth
    parameters (`response_type`, `client_id`, `redirect_uri`, `scope`, `state`, `code_challenge`,
    `code_challenge_method`, case-insensitively after query decoding) or malformed percent-encoding
    in parameter names with `{:error, :invalid}`.
  - Non-`:plug` exchanges now pin the request URL to a resolved IP literal from
    `EgressPolicy.resolve/3`, set the `Host` header to `host` (or `host:port`), set
    `finch: [conn_opts: [hostname: host], pool_max_idle_time: 60_000]` unless a named `:finch`
    pool or `:connect_options` is supplied (and validate/inject `connect_options[:hostname]` when
    `:connect_options` is supplied), and preserve (while validating) a transport-supplied
    IP-pinned `:url` or `:base_url` instead of overwriting it with the unpinned hostname.
    Unpinned, non-resolved, mismatched or duplicate `:url`/`:base_url`, unnamed or invalid
    `:finch` keyword lists, conflicting `:finch` + `:connect_options`, or mismatched
    `connect_options[:hostname]` are now refused as `{:error, :egress}`.
  - Internal `table/2` now also re-validates `prefix` through `Elzoo.OauthClient.Migration.prefix!/1`
    at the SQL sink.
  - How to move: remove any reserved OAuth query parameters from configured
    `authorization_endpoint` URLs; if supplying a custom `:finch` pool in `transport`, pass a
    named pool (`finch: [name: MyFinch, ...]` or `finch: MyFinch`) configured with `conn_opts:
    [hostname: host]` and bounded `pool_max_idle_time` and omit `:connect_options`; if returning
    `:url` or `:base_url` from `transport`, target an `https` IP literal from `target.addresses`
    on `target.port` without a conflicting path or query; ensure authorization servers issue
    RFC 6750 `b64token` access tokens, control-free UTF-8 refresh tokens, and duplicate-key-free
    JSON.

- 2026-12-14 (breaking): an unstarted or stopped Ecto Repo now returns
  `{:error, :unavailable}` from `repo.in_transaction?()` and inside `TenantIsolation.transact/3`
  instead of raising Ecto's lookup `RuntimeError`. Non-Repo modules and unrelated exceptions
  still raise. How to move: handle `{:error, :unavailable}` instead of rescuing Ecto's Repo
  lookup error.

- 2026-12-13 (breaking): every call checks the binding's repo and prefix again, as
  `domain/metering` and `domain/quota` do, because the prefix is interpolated into SQL. A
  binding that `new/1` did not build, with a prefix outside `^[a-z_][a-z0-9_]{0,62}$` or a repo
  of `nil`, `true`, `false` or a non-atom, is now `{:error, :invalid}` from all six
  operations and from `verify/1`, before any query or Need call (before, such a binding reached
  `repo.in_transaction?()` and the SQL text, so an operation answered `:unavailable` or raised,
  and `verify/1` raised the `ArgumentError` of `Elzoo.TenantIsolation.verify/3` or answered a
  floor result for another schema). How to move: build every binding with `new/1` and never
  update its fields.

- ELZ-416 (2026-11-26): the server this Piece states and is tested on moves from
  PostgreSQL 16 to PostgreSQL 19; its tests now require a PostgreSQL 19 server.
  A host on an older server upgrades to PostgreSQL 19 before taking this
  revision. No code or API change.
