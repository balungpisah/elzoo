# OpenAI Audio Transcriptions

Provider for the reference-only audio adapter. Use a trusted HTTPS origin
and a fixed model per binding. See the provider options example.

## Contract

Set `provider: Elzoo.AiAudio.OpenAI` in `Elzoo.AiAudio.configure/1`. The
`provider_config` map must supply `base_url` (the HTTPS origin only) and
`model`. An optional `language` is a two-letter lowercase code. The optional
`response_format` is `json` or `verbose_json`. The host must select a model
that accepts the chosen options and media type and bind the account and
policy to a distinct intent binding. The origin must be trusted. Never accept
a destination from the caller or put credentials in the configuration.

The audio Piece verifies staging and duration before invoking the credential
Need. This provider sends one multipart POST to `/v1/audio/transcriptions`.
The request uses the pinned Req steps with retries and redirects disabled.
The receive timeout bounds one wait. The parent bounds the complete exchange, including connection pool checkout.
On success the decoder hands text to the parent for volatile delivery only.
Whole reported seconds become audio usage. Missing, fractional and token-only
usage leave the integer seconds counter unknown. No usage is inferred from
the local reservation.

Response collection (`Elzoo.Http.BoundedBody` of `integration/http`) stops above 1 MiB. Invalid or oversized responses yield
a fixed failure tag. Transport failures and timeouts leave dispatch uncertain.
A redirect is never followed. Treat transcript data as untrusted and keep it
out of logs. The host must keep library telemetry and exception reporting
private and review external provider retention before use.

## Evidence and limits

Upstream contracts are Req 0.7.5, Jason 1.4.5, Elixir 1.20.5, OTP 29.2 and
the OpenAI Audio Transcriptions multipart and JSON interface. The tests use
only synthetic data through Plug and Req.Test. Reserve the optional `plug`
setting exclusively for tests because multipart parsing can create temporary
uploads. No live API, billing, transcription quality, runtime monitor or
formal proof is claimed. No streaming or subtitle output.
