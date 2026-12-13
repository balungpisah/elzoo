#!/bin/sh
# Set up Mix for a hosted CI job. `mix deps.get --check-locked` refuses a mix.lock
# that does not match its mix.exs (root project and the Ash spike) before
# `mix setup` runs; the plain deps.get of the setup alias would rewrite the lock
# on the runner and let a stale lockfile pass. With both locks checked, the
# alias's own deps.get has nothing left to change.
set -eu
mix local.hex --force
mix local.rebar --force
mix deps.get --check-locked
(
  # The same environment that `mix elzoo.ash_spike --setup` gives the spike.
  cd spikes/ash_foundation
  unset MIX_BUILD_PATH MIX_DEPS_PATH
  MIX_ENV=test mix deps.get --check-locked
)
mix setup
