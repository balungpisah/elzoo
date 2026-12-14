# domain/money

Exact currency amounts and the closed, versioned ISO 4217 registry behind them
(ELZ-031, issue #48). A currency is a registry member, never a bare string. An
amount is an integer count of minor units scaled by that currency's exponent
(JPY 0, EUR 2, BHD 3), never a fixed hundredth. No Float is accepted or
produced.

Status: ready (subset). Kind: owned. Providers: Cure (pinned), Elixir,
Decimal. Piece dependencies: none. The bundle is pure: no process, no
Repo and no `Elzoo.Application`.

## Interface

`Elzoo.Money` (all functions return `{:ok, value}` or `{:error, {reason, detail}}`):

| Function | Purpose |
| --- | --- |
| `parse/2`, `parse_numeric/2` | Untrusted alpha code (three ASCII letters, no trimming) or three-digit numeric code to a registry member. `parse_numeric` resolves only among codes active in the stated version. |
| `numeric_candidates/2` | An enumeration, not a parse: every alpha that any held version links to a numeric code. It never chooses among reused codes. |
| `current_status/2` | The code's status in the newest held version. |
| `from_minor_units/3` | An amount from an integer number of minor units. |
| `from_decimal_string/3`, `from_decimal/4` | Exact decimal string, or a `%Decimal{}` rounded with a declared mode. |
| `add/3`, `subtract/3`, `compare/3`, `negate/2` | Same-currency arithmetic (Cure). |
| `allocate/4` | Ratio allocation with stated residual placement (Cure). |
| `round/4` | Round to a declared scale with a declared mode. |
| `to_decimal/2`, `to_decimal_string/2` | Exact output: `JPY 1000` is `"1000"`, `BHD 1234` is `"1.234"`. |

`Elzoo.Money.Codec.encode/2` and `decode/2` write and read canonical bytes,
for example `elzoo-money/1 2026-09-17 BHD 048 3 1234`: format tag, registry
version, alpha, numeric, exponent, minor units.

`Elzoo.Money.Registry` (all pure):

| Function | Purpose |
| --- | --- |
| `default/0`, `build!/1` | The compiled registry; a registry from other extract texts. |
| `valid?/1` | Whether a value has the shape `build!/1` writes. The default (`===`) and a genuine checked value are not walked; any other value is walked in full. |
| `check/1` | Walk once: `{:ok, checked}`, an opaque `Elzoo.Money.Registry.Checked`, else `{:error, {:invalid_registry, nil}}`. The compiled default also gives a checked value; a genuine checked value gives `{:ok, same}`. |
| `versions/1`, `latest/1` | The held versions, oldest first; the newest. |
| `entry/3`, `held?/2` | The entry of an alpha in a version, or nil; whether a version is held. |

The positional functions `versions/1`, `latest/1`, `entry/3`, `held?/2` and
`Elzoo.Money.member/2,3` take the default, a raw registry or a checked value
and do not validate: a genuine checked value is unwrapped, any other value is
read as given. A forged checked value (a value of the checked struct's shape
that `check/1` did not return) is such an other value and its closure is
never called. For one with only the struct's fields (`__struct__` and
`read`): `versions/1` and `latest/1` raise `FunctionClauseError`,
`entry/3` raises `UndefinedFunctionError` (the struct has no Access),
`held?/2` raises `KeyError`, and `member/2,3` raises `KeyError` for a
`%Currency{}` it would look up, else returns `forged_currency` as for any
registry. A forged value that also carries registry keys such as `versions`
or `snapshots` is read through those keys, unchecked, by `versions/1`,
`latest/1` and `held?/2`; `entry/3`, and `member/2,3` when it reaches an
entry lookup, still raise `UndefinedFunctionError`, because a value tagged
with the struct has no Access.

Options on every call: `registry:` (default the compiled registry) and
`version:`. An explicit `registry:` is decided first, by one check: the
compiled default by `===`; a checked value by a constant-time test that it is
the struct `check/1` returns and that its closure is the sealing closure of
`Elzoo.Money.Registry` (module, `local` type, arity 0 and the compiler's name,
read with `:erlang.fun_info/2`); any other value by
`Elzoo.Money.Registry.valid?/1`. A refused value, including a forged checked
value, is `{:error, {:invalid_registry, nil}}`. For `parse` and `parse_numeric`, `version:` selects the version to
resolve under (default the newest held version); for `numeric_candidates` it
limits the enumeration to that version; for every function that takes a
currency, an amount or codec bytes it is a check: each value must belong to that
version, else `forged_currency`. A `version:` the registry does not hold is
`unknown_registry_version`.

### Rejections

| Reason | Returned by |
| --- | --- |
| `malformed_code` | `parse`, `parse_numeric`, `numeric_candidates`: input is not three ASCII letters or three digits. |
| `unknown_currency` | `parse`, `parse_numeric`; `Codec.decode` for an alpha held in no version. |
| `invalid_registry` | any call with an explicit `registry:` that is not the default, not a genuine checked value and refused by `Elzoo.Money.Registry.valid?/1`, before any other check; `Registry.check/1` of such a value; the detail is `nil` and never echoes the registry. |
| `unknown_registry_version` | any call naming a version the registry does not hold, including in bytes. |
| `forged_currency` | any call whose currency is not the member in effect at its own version (identity and status), or is not a `%Currency{}`; `Codec.decode` for an identity of another version. |
| `no_minor_unit` | construction for an ISO `N.A.` code (XAU, XXX, XTS and others). |
| `retired_currency` | construction for a retired code whose exponent no held version recorded (for example HRK). |
| `malformed_amount` | a non-integer minor-unit value, a malformed decimal string or `%Decimal{}`, a non-integer scale, non-canonical codec bytes (including a value outside the amount range). |
| `scale_overflow` | a decimal string finer than the exponent; a rounding scale outside `-18..exponent`; any amount, constructed or computed, outside the declared range `abs(minor_units) < 10^38`. |
| `currency_mismatch` | `add`, `subtract`, `compare` on different identities; detail names both alpha codes. |
| `invalid_ratios` | `allocate` with ratios that are not 1 to 1000 non-negative integers with a positive sum. |
| `unknown_placement`, `unknown_rounding_mode` | a placement or mode outside the declared atoms. |
| `invalid_options` | any call given non-keyword or improper `opts`; detail is `nil` and never echoes `opts`. |

## Contract

- **Registry.** Folded at compile time from the dated extracts in
  `lib/elzoo/money/iso4217/` by `Elzoo.Money.Registry.Source`. Each current
  row with a code is an active identity `{alpha, numeric, minor_unit}`; `N.A.`
  stays `:not_applicable`. A historic-only code is retired with its latest
  withdrawal text verbatim, and keeps an exponent recorded by a prior version,
  else `:not_recorded`. A code known before and absent from a new version is
  retained as retired. A code that was active before and is retired now takes
  its withdrawal text only from historic rows the earlier version did not hold;
  without such a row it is `{:retired, :not_recorded}`, never an older
  country-level date. No entry is ever removed. Active numeric codes are unique
  within a version.
- **Identity and membership.** Two amounts are the same currency when
  `{alpha, numeric, minor_unit}` are equal. A `%Currency{}` also carries its
  status and the version it was resolved under; it is a member only when both
  equal the registry entry at that version.
- **Allocation.** Share i is `trunc(total * ratio_i / sum)`. The residual,
  `total - sum(shares)`, is zero or has the total's sign. `:first` places it on
  the first positive-ratio part, `:last` on the last, `:spread` adds one minor
  unit of its sign to each positive-ratio part in order until it is used. The
  result is `%{parts: [Amount], residual_placed: integer}`; the residual is
  already inside the parts, so adding it again double counts.
- **Amount range.** Every amount satisfies `abs(minor_units) < 10^38`
  (`Elzoo.Money.bound/0`), checked at construction and after every add,
  subtract and rounding step (`scale_overflow` beyond it). Every accepted amount
  therefore encodes in at most 75 bytes and decodes again; `Codec.decode/2`
  rejects bytes longer than 128 or with a value outside the range.
- **Rounding.** `round/4` and `from_decimal/4` use integer arithmetic for the
  seven Decimal mode names; the process Decimal context never applies.
- **Replay.** Bytes encoded under one version decode to the same identity
  after a later version is added; the decoded currency carries the status at
  its own version, and `current_status/2` shows a later retirement.

## Dataset and derivation

`lib/elzoo/money/iso4217/2026-09-17.tsv` is a derived factual extract (codes,
numeric codes, minor units, withdrawal text, fund flag; no names). Its header
records the source URLs, publication dates (current list 2026-09-17, historic
list 2026-01-01), download date (2026-11-08) and the SHA-256 of both source
files. No SIX file is committed. To check the extract against a fresh download
(exit 0 equal; 1 hash or row difference or missing hash; 2 unreadable input or
parse failure):

```sh
elixir pieces/domain/money/test/support/iso4217_derive_test_helper.exs \
  list-one.xml list-three.xml \
  --check pieces/domain/money/lib/elzoo/money/iso4217/2026-09-17.tsv
```

Without `--check` (and with `--downloaded YYYY-MM-DD`) it prints a new extract.
A new ISO publication is added as a new dated `.tsv`; the fold keeps older
identities. Run that check on 2026-11-08: exit 0, `EXTRACT MATCHES: 449 rows`.

Dataset disposition (G5, disposed by recorded decision, not verified):

> The committed extract reproduces factual currency data (alphabetic codes, numeric codes, minor units, withdrawal dates) derived from the ISO 4217 lists published by the maintenance agency; no publisher file is redistributed; the source URLs, publication dates, download dates and SHA-256 of the source files are recorded with a re-derivation command that fails on drift. The coordinator took this as a prudence decision on 2026-11-09 and reported it to the owner; the applicable redistribution terms of the publisher were not legally verified and remain a recorded residual.

## Grounding

- **Proof (pinned Cure):** the 13 laws in `cure/elzoo/money.cure`, listed in
  `piece.json`: decision-split closure and mismatch for add, subtract and
  compare; negate keeps the currency; invalid ratios allocate nothing; one part
  per ratio and the total's currency on every part, for every placement.
- **Type/contract check:** pinned Cure checks the result schema and the
  production module with a clean audit; mutated copies are rejected at the
  named law.
- **Test:** `test/elzoo/money_test.exs` and `test/elzoo/money_registry_test.exs`
  (listed scenarios, a bounded exhaustive allocation range, negative controls
  for a dropped residual, fixed-hundredth scaling, a Float path and a deleting
  fold). The repository test `test/elz031_money_persistence_test.exs` runs the
  codec round trip through `integration/sql`; it is not part of this bundle.
- **Upstream contract:** Decimal struct fields, `Decimal.new/3` and mode
  names; pinned Cure; Elixir integer arithmetic.
- **Monitored behavior:** none. The timings under Limits are a one-session
  local benchmark, not an ongoing monitor.

## Limits

- The allocation sum, the residual bound and the Elixir boundaries are finite
  tests, not proofs. Pinned Cure keeps native `Int` addition and
  `Std.Builtin.struct_eq` neutral on symbolic values, so arithmetic laws take
  the currency and validity decisions as evidence. A test records that a copy
  which drops the residual still checks.
- The registry is current only as of the held extract. Codes retired before the
  first held version construct no amount (`retired_currency`).
- No exchange rates, locale formatting, journal posting or payment semantics.
  Whether a posting context accepts a retired currency is `domain/journal`'s
  decision.
- Calling `Cure.Elzoo.Money` directly bypasses the membership check.
- The cost of each form of an explicit `registry:`: the compiled default, one
  `===` comparison; a checked value, the constant-time test; a raw map, one
  walk on every call, about 65–80 µs for a registry the size of the default
  (one version, 307 entries; ELZ-316). Measured in one local session on the
  pinned toolchain (ELZ-319), three runs each: `valid?/1` of such a raw
  registry 64.64, 61.18 and 60.29 µs; of its checked value 0.139, 0.140 and
  0.130 µs. `valid?/1` checks shape, field types and ranges, not that the
  data came from a held extract.
- A checked value resists ordinary Elixir code, not the external term format:
  code that edits those bytes can build one, and decoding untrusted bytes with
  `:erlang.binary_to_term/2`, `:safe` included, can produce one that is
  accepted. A host never decodes a registry from untrusted bytes (a raw map
  decoded that way is still walked).
- A checked value works only with the `Elzoo.Money.Registry` code that made
  it. After a purge of that code, or decoded where that exact build is not
  loaded, `:erlang.fun_info/2` gives `[]` as its name, so a `registry:` call
  refuses it with `invalid_registry` and a positional function takes it as any
  other value; so does a value from an older build whose sealing closure has
  another compiler name than the literal of the current build. The
  constant-time test alone decides acceptance; this limit claims only these
  refusals. A host checks again after a code upgrade and does not send
  checked values between nodes.
- The registry is only as faithful as the extract: `mix check` compares the
  registry with the committed extract, not with the publisher's files.

## Provider choice

ex_money 6.3.0 and Decimal were compared on construction from untrusted
strings, allocation residuals, 0- and 3-exponent currencies and an
`integration/sql` round trip during catalogue research (that probe is not part
of this Piece's source). Decimal was selected: ex_money does not distinguish
malformed from unknown codes, accepts sub-minor-unit strings, has no ratio allocation, and persists equal values as
different bytes. ex_money remains a reasonable choice for formatting or
exchange rates, which are out of scope. AshMoney applies only where an Ash
resource owns the amount.

## Changes

- **2026-12-10**: Added version-free canonical value encoding
  `Elzoo.Money.Codec.value_bytes/2` (`"elzoo-money-value/1 <alpha> <numeric>
  <exponent> <minor_units>"`) and `Elzoo.Money.equal?/3` so downstream Pieces
  can compare and digest monetary values across ISO 4217 registry snapshots
  without embedding `registry_version` in comparison bytes. `Codec.encode/2`
  and `Money` arithmetic semantics are unchanged.
- **2026-12-14 (breaking)**: `Elzoo.Money.member/3` now uses strict equality
  (`===`) when checking a `%Elzoo.Money.Currency{}` against the registry entry
  (and `equal?/3`, `numeric_candidates/2`, and `Codec.decode/2` use `===` for
  identity fields). Forged `%Currency{}` structs whose `numeric` or `minor_unit`
  fields are floats equal under `==` (for example `978.0` or `2.0`) are now
  refused with `{:error, {:forged_currency, currency}}` instead of passing
  membership checks or being misclassified as `:retired_currency`. **To move:**
  construct currencies via `parse/2`, `parse_numeric/2`, or `Codec.decode/2`
  (or pass integer `numeric` and `minor_unit` fields).
- **2026-12-14 (breaking):** `Elzoo.Money` option-taking functions and
  `Elzoo.Money.Codec.decode/2` now validate that `opts` is a proper keyword list
  before calling `Keyword.get/2-3`, returning `{:error, {:invalid_options, nil}}`
  instead of raising on non-lists/improper lists or silently skipping non-tuple
  elements (such as `[:x, version: ...]`). **To move:** pass a proper keyword
  list of `{atom, value}` pairs.
