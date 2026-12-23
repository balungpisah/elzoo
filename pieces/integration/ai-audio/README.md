# Reference-only transcription

Use a distinct binding id per provider account, model, billing unit and policy.
Only opaque identifiers may enter the declaration. The host must authorize each
scoped read, supply fresh per-record 256-bit keys, enforce consent and purge,
and isolate volatile local delivery. Never log the request, transcript, or Needs.

## Contract

Use `Elzoo.AiAudio.configure/1` with a binding module (see example), provider
module and provider_config, tenant, host_scope, staged_audio, credentials and
sink. The last three are injected functions. The scoped read receives
`%{id: id, tenant: tenant}, host_scope` and returns
`{:ok, %{id: id, mime_type: mime, raw_bytes: bytes, hmac_key: key}}`.
The credential Need takes no arguments and returns `{:ok, bearer}`.
Keep all reads and the two-argument sink bounded. See `Sink.to_pid/1` for
local delivery. Only the provider exchange runs under the total timeout
(default 90 seconds, receive timeout 30 seconds).

Pass `admission/2` a config and an untrusted transcribe declaration
(see `Conformance.declaration/3`). The payload is JSON with exactly
`audio_staging_id`, `mime_type`, `byte_size`, lowercase hex `hmac_sha256`
of the raw bytes and `max_billable_seconds`. The latter caps the count of
billing units, with `billing_unit_s` defaulting to one second. Reserve the
returned `billing_units` before dispatch. Pass only identity, canonical
arguments and deadline to the intent owner, with the config as adapter
context. Both reads verify key, length, MAC and timing before any transport.
Admission refuses unverifiable duration, over 120 seconds or excess reservation
locally. A failed second read is an attested no-send. See `Retry.next/4`.

The sink alone receives transcript and usage. Treat transcripts as untrusted.
Unknown provider seconds remain unknown. A completion stores a locally
generated response id and keyed outcome digest with a process-local seal.
Delivery can be lost. Reconcile uncertain dispatches outside the adapter.

## Limits and evidence

Accept up to 25,000,000 bytes. Require PCM RIFF, single-stream Ogg Opus
without continuation pages, single-track single-chunk unfragmented AAC-LC MP4
with optional priming edit, or sized WebM with a declared duration and one
unlaced Opus track. Reject unsupported or inconsistent timing.
For WebM, validate the declared end within one timestamp tick and bill playable
samples after removing codec delay and final discard padding.
Container and packet timing is checked without decoding audio or estimating
duration from bitrate. No streaming, synthesis or spend ledger.

Cure type-checks the finite outcome table. Tests exercise the binding
and host boundary with synthetic data. No proof or runtime monitor is claimed.
Upstream contracts include OTP crypto MAC and constant-time comparison,
Elixir bit syntax and Jason ordered JSON decoding.

## Changes

- **2026-12-23 (breaking):** two changes in `Adapter.send_effect/1`.
  1. An attempt that ends with the tag `adapter_error` outside the provider
     exchange (a binding digest that does not match, arguments that do not
     decode, or an exception in the send) now gives the sink its one
     delivery, `{:outcome, attempt_id, {:unknown, :provider_error}}`; before,
     the sink got nothing for it. The return value and the settlement are
     unchanged, and a failure before the exchange still reads no credential
     and calls no provider. A completed outcome reaches the sink only after
     its envelope is built, so one attempt never delivers both a completed and
     an unknown outcome.
  2. `key` and `attempt_id` must be binaries. **What breaks:** a direct call
     of `send_effect/1` with a `key` or an `attempt_id` that is not a binary
     (`nil` or an atom, for example) is now refused first: it returns
     `{:error, :adapter_error, _}` with no sink delivery, no credential read
     and no provider call. Before, such a call ran on: with the credential
     unavailable it returned `credentials_unavailable` and delivered that
     refusal, and with a provider that answered the sink received the
     completed outcome before the envelope failed to seal. A request without
     a Config returns the tag with no delivery, as before.

  **To move:** pass a binary `key` and a binary `attempt_id`;
  `delivery/effect-intent` already does, so a host that sends through it has
  nothing to change. A sink that assumed an `adapter_error` attempt is silent
  must now accept its `unknown` delivery.

- **2026-12-15 (breaking):** `Elzoo.AiAudio.configure/1` now rejects non-keyword lists, duplicate keyword keys, and caller-supplied `:seal_key` with `{:error, :config}` (#1737, #1757). **To move:** pass a keyword list with unique keys (omitting `:seal_key`) to `configure/1`.
