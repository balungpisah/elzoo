# yamerl — maintained parser latency patch (ELZ-601)

- Reporting issue: [#670](https://github.com/balungpisah/elzoo/issues/670);
  task [#1557](https://github.com/balungpisah/elzoo/issues/1557).
- Upstream: [yakaz/yamerl](https://github.com/yakaz/yamerl); peeled v0.10.0
  base [39981b9cb9d9edc227cf43a3e19dd16869493553](https://github.com/yakaz/yamerl/tree/39981b9cb9d9edc227cf43a3e19dd16869493553).
- Real GitHub fork: [balungpisah/yamerl](https://github.com/balungpisah/yamerl).
  Consumed commit [`4f938118f1e5d13521d4d7a9ee8ca9587c26dc9f`](https://github.com/balungpisah/yamerl/commit/4f938118f1e5d13521d4d7a9ee8ca9587c26dc9f).
  Its only parent is the base above. The reviewed [three-file delta](https://github.com/balungpisah/yamerl/compare/39981b9cb9d9edc227cf43a3e19dd16869493553...4f938118f1e5d13521d4d7a9ee8ca9587c26dc9f)
  is 13 insertions and 5 deletions; SHA-256 of the prepared and applied Git diff:
  `90bd9b26df1cfbcecfcd588264220b3e42d01d28350b086cb523c037e73061dd`.
- License: BSD-2-Clause, not Elzoo's Apache-2.0. The exact upstream LICENSE
  and copyright/disclaimer and source header notices are preserved. LICENSE
  and the three pre-patch sources were byte-compared with Hex 0.10.0.
  The three adopted sources, app metadata and LICENSE were also
  byte-compared across the fork checkout, root and clean exported consumer.
  For source distributions retain the notices; for binary distributions
  reproduce the copyright, conditions and disclaimer in the accompanying
  documentation/materials. The original license is at
  [LICENSE](https://github.com/balungpisah/yamerl/blob/4f938118f1e5d13521d4d7a9ee8ca9587c26dc9f/LICENSE).
  The original application, module, package identity and 0.10.0 version
  in `src/yamerl.app.src` are unchanged.
- Consumer: `workflow/skill`, through the unchanged `yaml_elixir` 2.12.2
  call. `mix.exs` and `mix.lock` pin the same Git revision; only the yamerl
  lock entry changes. `registry/providers.json` identifies the Git source,
  base version, license, revision-specific reference and `override: true`.
  The export receipt includes that provider, and the dependency instruction
  emits the override because yaml_elixir declares the Hex requirement
  `yamerl ~> 0.10`.

## Change and responsibility

Implicit core-schema float and integer construction reject impossible initial
characters without doing their original costly unsuccessful construction.
Explicit tags and legitimate numeric spellings still use the existing code.
Token emission avoids reversing a queue when no token is ready; the oldest
possible implicit key's readiness index is found by traversing the existing
stack. There is no new API, caching, schema change, altered default options,
or changed five-second limit. The base interface and untouched functions
retain upstream grounding; modified decisions and integration are our
responsibility.

The Elzoo dependency maintainer owns the three-module patch and pin; the
release/security maintainer monitors upstream releases, issues and advisories
at least weekly and before every release. Review every upstream change that
touches the patch or its assumptions, run the upstream and downstream gates
on the proposed exact revision, and keep the fork narrow. The coordinator
will offer this exact-base change upstream separately; upstream response
pending (not submitted as part of adoption). Track the response here.
When an upstream released fix passes the same semantic, deadline, consumer
and hosted gates, propose returning to the release and retire the fork's
consumed pin. A merged upstream change alone is not adoption evidence.

## Finite validation

Elixir 1.20.5, OTP 29, ERTS 17.1.1. Both original provider lock checksums
are kept in the differential harness; clean stock and fork consumer
projects were separately resolved and compiled. Each capture runs in a
fresh VM, checks module origins (including all three changed modules),
started apps and application versions. The two clean locks agree with the
original Hex pin and the adopted Git pin respectively; yaml_elixir remains
the exact same Hex artifact.

To reproduce the comparison, create two clean Mix projects using:

```elixir
# Stock
[{:yamerl, "== 0.10.0"}, {:yaml_elixir, "== 2.12.2"}]
# Fork: use the actual yamerl and yaml_elixir lines emitted by
# mix elzoo.take workflow/skill --to PATH (the receipt names the revision).
```

Run `mix deps.get` and `mix deps.compile` in each with the pinned toolchain,
then from Elzoo run:

```sh
elixir test/support/elz601_yaml_provider_differential.exs STOCK_PROJECT FORK_PROJECT
```

The harness checks both locks (including the original Hex checksums and
the root Git pin), fork checkout HEAD and fresh-VM code paths. It compares
each ordered external term, including error structs/positions and float
bits. The 1,690 seed results on each pin have SHA-256
`c4267abf934bbe1620b974530feb4e59f0ed450a8f16f6b292cec61d511b1ce5`.
With supplemental signed-zero cases (plain and explicit, alone and in
collections), whole-document scanner callbacks, seven directed chunked
streams (each cumulative callback sequence and continuation/completion/error
outcome, plus final stream and provider document outcomes), and the merge
marker relation, all 2,127 ordered outcomes are byte-identical:
`7dac98fb2b74621e5e64685ea1892c149921494a8b60f56567c86f2e64692780`.
Both plain and explicit positive/negative zero retain their distinct
IEEE-754 signs. The relationship of the unique merge key to the anchored
value is checked before comparing the otherwise exact map.
Exit 0 on the adopted pin.

Negative controls (temporary edits to a scratch fork dependency, compiled
one module at a time, then original source and BEAM restored):
excluding dot from the float guard gives a string instead of a float;
excluding plus from integer construction gives a string instead of the
integer zero; selecting the first rather than the oldest implicit key gives
an error instead of the expected flow map. Each comparison exits 1;
the restored comparison exits 0 with the same digest.

### Upstream EUnit: bounded baseline exception

Fresh exact-base and actual-fork checkouts, original tests and rebar3
`eunit -v` on the pinned toolchain: exit 1 on both (250 passed, 4 failed,
0 skipped in both combined runs). The four failures in
`test/construction/float.erl` are identical:

| Generator | EUnit case line | Assertion failure line |
| --- | ---: | ---: |
| schema_failsafe_float_simple_test_ | 69 | 85 |
| schema_failsafe_float_ext_simple_test_ | 97 | 113 |
| schema_failsafe_float_detailed_test_ | 410 | 532 |
| schema_failsafe_float_ext_detailed_test_ | 544 | 689 |

All are `assertMatch`; the expected third float is positive zero in both
simple-list and detailed-node patterns, but the returned value is negative
zero, as on stock. OTP 27+ distinguishes signed zero when pattern matching.
Complete failure sections from the named case through EUnit's output
line were compared, replacing only the checkout prefix with `CHECKOUT`;
equal SHA-256:
`f6ccc74d9324e294848a9becb8f7d6a0d5485fc7b3f6d3e2c8c88fca365ad73a`.
No upstream assertions were changed.

The combined suite flattens both empty modules into one `empty.beam`,
so separately compile each original file from each provider checkout
(`erlc -I include -pa PROVIDER_EBIN -o ISOLATED_DIR test/PHASE/empty.erl`),
then from the checkout run a fresh VM:
`erl -pa PROVIDER_EBIN -pa ISOLATED_DIR -noshell -eval 'case eunit:test(empty, [verbose]) of ok -> halt(0); _ -> halt(1) end.'`
with the two code paths checked against `code:which(empty)` and
`code:which(yamerl_parser)`. Parsing `empty:8 -single_test_/0-fun-1-`
(1/1) and construction `empty:14 -simple_test_/0-fun-1-`,
`empty:25 -detailed_test_/0-fun-1-` (2/2) all pass on stock and fork,
all four VM invocations exit 0. Deduplicating named passing cases from
the verbose suite and adding isolated empties yields the same 251 passing
named cases on each pin (sorted unique case labels, one per line, SHA-256
`6256b98685f64ecdfdb6deef4e90512df01ed5de2c1420fd290510c29a3dd46b`).
The combined nonzero result is not claimed green;
only the explicitly bounded stock-identical exception is accepted.

### Matched timing and deadline trials

Development host, four BEAM schedulers. In one reserved CPU-runner slot
per batch, CPU 6 only for idle and moderate load; one bounded CPU-bound
`yes` process on CPU 6 at nice +5 for moderate; CPUs 6,7 with one normal-
priority CPU-bound `yes` process on each for heavy. Affinity was set on the
BEAM and competitors; only owned competitor PIDs were stopped after each
bounded batch. No deliberate competing experiment on those CPUs. Each
VM was warmed on a small ordinary document, never on either fixture.
The stock probe used the exact ELZ-176 document and timed read, with a
30 s diagnostic yield to measure overruns; it compared every map entry
and padding after the timed call. The adopted probe ran the original
`bounded_time` test unchanged (only that test selected, in the separate
Mix consumer with the same pin), using
`mix test test/elz176_yaml_provider_test.exs:253 --repeat-until-failure 10`
once per condition: 11 successful iterations per condition and size.
All the stock diagnostic yields returned and all adopted strict yields
returned; cleanup was zero in every row. Inner call, caller elapsed and
reductions below are minimum/median/maximum, in microseconds except
reductions (counts).

| Load | Pin | Bytes | Inner parse (us) | Caller (us) | Reductions |
| --- | --- | ---: | --- | --- | --- |
| idle | stock | 16,384 | 17,724/18,133/21,022 | 17,894/18,318/21,980 | 741,970/742,038/742,570 |
| idle | stock | 1,048,576 | 3,054,986/3,099,825/3,135,041 | 3,066,616/3,112,844/3,148,095 | 48,285,281/48,375,113/48,446,937 |
| idle | adopted | 16,384 | 5,874/6,051/6,563 | 6,069/6,218/6,833 | 614,247/614,351/614,523 |
| idle | adopted | 1,048,576 | 2,069,007/2,099,806/2,134,290 | 2,083,240/2,116,966/2,148,932 | 40,203,094/40,298,158/40,384,906 |
| moderate | stock | 16,384 | 20,524/24,996/27,827 | 20,683/25,172/35,152 | 741,974/742,046/742,522 |
| moderate | stock | 1,048,576 | 4,034,577/4,079,434/4,208,632 | 4,050,801/4,096,719/4,228,581 | 50,045,713/50,136,473/50,553,881 |
| moderate | adopted | 16,384 | 5,914/9,019/9,280 | 6,077/9,180/9,438 | 614,243/614,323/614,487 |
| moderate | adopted | 1,048,576 | 2,734,430/2,775,009/2,829,965 | 2,757,219/2,798,771/2,850,410 | 41,660,018/41,891,422/42,018,510 |
| heavy | stock | 16,384 | 35,834/35,852/41,169 | 36,000/36,019/70,168 | 742,002/742,014/742,690 |
| heavy | stock | 1,048,576 | 6,136,192/6,477,656/6,561,450 | 6,159,985/6,501,986/6,582,782 | 54,175,705/54,370,641/55,274,653 |
| heavy | adopted | 16,384 | 11,766/14,767/28,483 | 11,936/14,940/28,807 | 614,287/614,387/614,639 |
| heavy | adopted | 1,048,576 | 4,062,177/4,223,801/4,549,517 | 4,103,232/4,259,561/4,585,228 | 45,306,526/45,615,810/46,311,114 |

Host load averages (1, 5, 15 minute) before → after each batch:

| Load | Stock | Adopted |
| --- | --- | --- |
| idle | 0.49, 0.63, 0.63 → 1.47, 0.86, 0.71 | 1.17, 1.16, 1.07 → 1.83, 1.32, 1.13 |
| moderate | 1.47, 0.86, 0.71 → 2.80, 1.33, 0.88 | 1.83, 1.32, 1.13 → 3.02, 1.68, 1.26 |
| heavy | 2.80, 1.33, 0.88 → 4.25, 2.16, 1.21 | 3.02, 1.68, 1.26 → 4.13, 2.23, 1.47 |


For 1 MiB, moderate median fell 31.98% (4.079 s to 2.775 s);
heavy median fell 34.80% (6.478 s to 4.224 s). Moderate caller maximum
2.851 s and heavy caller maximum 4.585 s meet the mandatory 3.5 s and
4.8 s targets respectively. The parse medians meet 3.0 s/4.5 s, both
improvements exceed 25%, and both 16 KiB parse and caller medians are
lower on the adopted pin under each load. All strict parse durations
are below 5,000,000 us and no strict yield exceeded 5,000 ms. The
idle median 2.100 s is close to the observational target; the heavy
caller maximum does not meet the aspirational 4.0 s target. The
observed heavy-load worst-case caller margin is only 0.415 s, not a
reliability guarantee for any runner.

The stock strict heavy-load control using the original acceptance had
a nil 1 MiB yield (caller 5,000,162 us, cleanup 28 us, exit 2).
The 30 s diagnostic observations above measured the latency regression
without killing the call at the strict deadline.

After the adopted batches, switching the isolated experiment back to
stock repeated the strict heavy 1 MiB nil yield (caller 5,040,193 us,
cleanup 28 us, exit 2). Restoring the fork and running the original test
again passed both fixtures (16 KiB 11,877 us parse, 12,074 us caller;
1 MiB 4,157,035 us parse, 4,191,124 us caller; zero cleanup, exit 0).
The separate adopted diagnostic with the same strict deadline and full
map/padding equality after the timed call also passed both sizes
(1 MiB 4,213,431 us parse, 4,248,512 us caller, exit 0).

### Downstream integration

`mix elzoo.take workflow/skill --to PATH` (exit 0) generated the actual
Git ref/override and yaml_elixir dependency lines. A new standalone Mix
project with just those two emitted lines, no pre-existing lock or
dependencies, resolved both packages with `mix deps.get` (exit 0),
compiled/started them via `mix run` (exit 0), and read an ordinary document.
The Git lock, checkout HEAD and loaded yamerl parser's consumer BEAM
origin matched the adopted revision, and both applications were started
with their original version numbers. A second clean project with the
same emitted lines minus `override: true` failed `mix deps.get` (exit 1)
with the divergent Git/Hex child dependency; no fallback to Hex is
accepted. The export test asserts the absent/true/false instructions
and receipt provider rows; the registry test also rejects non-Booleans.

`mix test test/elz176_yaml_provider_test.exs test/registry_test.exs`:
19 passed, exit 0, including all seven unchanged ELZ-176 behavioral and
pin/provenance groups. Local root strict parse/caller us: 16 KiB
6,163/6,331 and 1 MiB 2,120,106/2,136,121. The targeted Git override
export test passed (exit 0).

The existing skill tests pass on the adopted pin:
`mix test pieces/workflow/skill/test` (130 tests, exit 0), including
151,477 generated texts, 5,576 accepted, zero disagreements.
`ELZOO_SCAN_DIFFERENTIAL=full mix test pieces/workflow/skill/test/elzoo/skill_differential_test.exs`
(176 tests, exit 0) covers 1,511,472 generated texts, 54,341 accepted,
zero disagreements; directed escape cases 368 generated, 28 accepted,
zero disagreements. The scan's existing positive controls ran, unchanged.

The copied skill consumer also passed:
`mix test test/export_test.exs --trace --include new_piece_consumer:workflow/skill --only new_piece_consumer:workflow/skill`
(exit 0, one selected consumer, 47.2 s fixture through runtime VM).
The clean resolver above is independent of the copied consumer's reuse of
root dependency BEAMs. No new guarantee about hostile inputs, unrelated
upstream behavior, or scheduling under arbitrary contention follows
from these finite checks.
