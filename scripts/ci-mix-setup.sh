#!/bin/sh
# Set up Mix for a hosted CI job. Hex and Rebar3 are installed from pinned
# builds.hex.pm artifacts with SHA-512 verification (matching the pinned
# Elixir 1.20.5 / OTP 29.2 toolchain). `mix deps.get --check-locked` refuses a
# mix.lock that does not match its mix.exs (root project and the Ash spike)
# before `mix setup` runs; the plain deps.get of the setup alias would rewrite
# the lock on the runner and let a stale lockfile pass. `mix deps.clean --unused`
# removes stale deps/ and _build/ entries from restore-keys cache fallbacks
# before any new cache is saved.
set -eu
HEX_URL="https://builds.hex.pm/installs/1.20.0/hex-2.8.0-otp-29.ez"
HEX_SHA512="1d10ab72a0db26ad19488d4bee21d5367da6b42279fba688f66ae051a8284a63133888c9f4dedb1e40707ff4b88e64d7f6373770e755a22f0164112a5186164c"
REBAR3_URL="https://builds.hex.pm/installs/1.18.4/rebar3-3.28.0-otp-29"
REBAR3_SHA512="b51946058fbe4aa823185bfe27204be59be439982ac3a3e1dbd9f8260b9af046fcfdfbd9066283c3fbba5a2a45dc3570550c12a9a548daf223b80cac222a6d0f"
mix archive.install "$HEX_URL" --sha512 "$HEX_SHA512" --force
mix local.rebar rebar3 "$REBAR3_URL" --sha512 "$REBAR3_SHA512" --force
mix deps.get --check-locked
mix deps.clean --unused
(
  # The same environment that `mix elzoo.ash_spike --setup` gives the spike.
  cd spikes/ash_foundation
  unset MIX_BUILD_PATH MIX_DEPS_PATH
  MIX_ENV=test mix deps.get --check-locked
  MIX_ENV=test mix deps.clean --unused
)
mix setup
