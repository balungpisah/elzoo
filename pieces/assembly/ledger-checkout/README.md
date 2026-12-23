# Ledger checkout

`assembly/ledger-checkout` is the saga of a **checkout**: it pays one invoice or tops up one
wallet through steps that each belong to a ready Piece, `domain/payment-lifecycle` (the charge),
`domain/invoice` (the invoice payment) and `domain/journal` (the posts), plus an optional host
**allowance** step for a top-up. It keeps its own durable log in plain Ecto and Postgrex tables
on PostgreSQL under the `state/tenant-isolation` floor (owner answer Q10 A: there is no
`workflow/saga` Piece). It names no payment provider (Q9 D): the charge's provider is
payment-lifecycle's provider Need, which the host gives.

Each step is recorded before it starts and is idempotent by its key. A succeeded step's
**compensation** is written in the same checkout transaction as its result. After a step fails
definitely, the compensations of the succeeded steps run in reverse order. A step whose outcome
is unknown records nothing and is never compensated blindly: the checkout waits at it.

Dependencies: `domain/payment-lifecycle`, `domain/invoice`, `domain/journal`, `domain/money`,
`state/tenant-isolation`, and `delivery/effect-intent` for the host's intents in the tests.

## Install

`Elzoo.LedgerCheckout.Migration.install(prefix)` from a consumer migration's `up/0`, as the
table owner, installs the tenant-isolation readers and two tables in the existing schema
`prefix`, each protected with the floor (`space_column: nil`). Install the three reused Pieces'
tables with their own `install/1` (the tests put all four in one schema):

| Table | Key | Rows |
| --- | --- | --- |
| `elzoo_checkout_checkouts` | `PRIMARY KEY (tenant, checkout_id)` | kind, the canonical declaration bytes, state, failure reason, revision, `lease_token`, `lease_until_ms` |
| `elzoo_checkout_steps` | `PRIMARY KEY (tenant, checkout_id, step)` | position, group, state, recorded result, compensation bytes, failure reason, revision |

A `CHECK` ties a step row's columns to its state: a `started` or `failed` row has no result and
no compensation, and every row with a result has its compensation. No row is deleted. A bad
`prefix` (not `^[a-z_][a-z0-9_]{0,62}$`) raises `ArgumentError` with a fixed message before any
DDL.

The step keys (`checkout.<id>`, `checkout/<id>`, `checkout/<id>/settle`, ...) are not
namespaced by the checkout's prefix, while the checkout table (and its row lease) is. So use one
checkout prefix per set of reused Piece tables: two checkout prefixes over the same payment,
invoice or journal tables would share one payment, application and journal operation for an equal
`checkout_id`.

### Grants

The minimum grants for the application role, beside those of the reused Pieces' READMEs:

```sql
GRANT USAGE ON SCHEMA prefix TO app_role;
GRANT SELECT, INSERT, UPDATE ON prefix.elzoo_checkout_checkouts, prefix.elzoo_checkout_steps
  TO app_role;
```

Nothing else: no `DELETE`. `UPDATE` on checkouts is also what `SELECT ... FOR UPDATE` needs.
Connect as a non-owner, non-`BYPASSRLS` role at READ COMMITTED.

## Interface

```elixir
{:ok, checkout} =
  Elzoo.LedgerCheckout.new(
    repo: MyApp.Repo, prefix: "billing", payments: lifecycle, invoices: invoices, journal: journal,
    allowance: %{grant: &MyApp.Allowance.grant/1, revoke: &MyApp.Allowance.revoke/1}
  )

{:ok, :applied} =
  Elzoo.LedgerCheckout.open(checkout, "t1", %{
    checkout_id: "order-42", kind: :invoice_payment, invoice_id: "2026-11/acct-7",
    amount: amount, recipient: "merchant-1",
    approved: %{amount: amount, recipient: "merchant-1"}, approval_ref: "appr-7",
    settle: %{to: "cash", from: "receivable:acct-7"}, actor_ref: "svc:checkout"
  })

{:ok, %{state: :running, wait: %{step: :charge, for: :charge_intent, admission: admission}}} =
  Elzoo.LedgerCheckout.resume(checkout, "t1", %{checkout_id: "order-42"})
```

- `new(opts)` takes `repo`, `prefix`, `payments` (an `%Elzoo.PaymentLifecycle{}`),
  `invoices` (an `%Elzoo.Invoice{}`), `journal` (an `%Elzoo.Journal{}`), optionally
  `allowance` (`%{grant, revoke}` of one-arity functions), and optionally `lease_ms`
  (integer `100..600_000`, default `30_000`). `{:ok, binding}` or `{:error, :invalid}`.
  The reused Pieces may be bound to the same Repo or to others. `journal` must pass
  `Elzoo.Journal.valid?/1`, the journal's own value check without a query. `open/3`,
  `resume/3`, `get/3` and `list_running/3` check the binding again by these rules on every
  call: a struct that `new/1` did not build is `{:error, :invalid}` before any query or call.
  So is a binding whose journal value a code upgrade of `Elzoo.Money.Registry` made stale (it
  holds the earlier `default/0`, or a custom checked registry whose code was purged): no step
  runs and nothing is recorded. The host builds the
  journal value and the binding again with `new/1` and calls `resume/3`, which continues the
  same checkout.
- `open(b, tenant, request)` stores the checkout `:running`, idempotent by `checkout_id`: an
  equal request is `{:ok, :duplicate}`, another `{:error, :conflict}`. `checkout_id` is 1..64
  bytes of `[A-Za-z0-9._-]`. Every field is checked against the bound of the Piece that takes
  it before anything is stored, so a shape fault costs no charge: `amount` and the approved
  amount are positive `domain/money` amounts that payment-lifecycle encodes and the journal
  accepts; `recipient`, the approved recipient and `approval_ref` are payment-lifecycle's
  1..256 bytes; `invoice_id` invoice's 1..100; account IDs, `actor_ref` and `grant_id` 1..128
  bytes of printable UTF-8; the two accounts differ. A fault is `{:error, :invalid}`. Either
  - `%{checkout_id, kind: :invoice_payment, invoice_id, amount, recipient, approved: %{amount,
    recipient}, approval_ref, settle: %{to, from}, actor_ref}`: steps `charge`, `invoice`,
    `settle`; or
  - `%{checkout_id, kind: :top_up, amount, recipient, approved, approval_ref, wallet: %{to,
    from}, allowance: nil | %{grant_id}, parallel: boolean, actor_ref}`: steps `charge`,
    `wallet` and, when `allowance` is set, `allowance`. `parallel: true` (only with an
    allowance) declares `wallet` and `allowance` one parallel group. An allowance with no
    `allowance` Needs in the binding is `:invalid`.

  `amount` may differ from the approved amount: payment-lifecycle refuses that drift at the
  charge (`:approval_mismatch`), a definite failure before any intent.
- `resume(b, tenant, %{checkout_id})` runs the checkout as far as it can now and returns
  `{:ok, %{state, wait}}`. `state` is `:running`, `:compensating`, `:completed`,
  `:compensated` or `:needs_operator`; `wait` is `nil` or `%{step, for, admission}` with `for`
  `:charge_intent` or `:refund_intent` (with the intent's admission), `:retry` or `:busy`
  (admission `nil`). A checkout with an allowance resumed through a binding without the Needs
  is `{:error, :invalid}` with nothing called. On a `:compensated` checkout that has a `failed`
  `invoice`, `settle` or `wallet` step, `resume/3` asks that Piece for a late effect (see "A
  late effect whose holder is gone"): it can answer `:compensated` with `wait` `:retry`, or
  `:needs_operator`.
- `get(b, tenant, %{checkout_id})` returns `{:ok, %{checkout_id, kind, state, failure,
  revision, steps}}`, each step `%{step, position, group, state, result, failure,
  compensation}` in position order. A step's `state` is `:started`, `:succeeded`, `:failed`,
  `:compensated` or `:compensation_failed`; `group` is `1` for the members of the parallel
  group, else `nil`; `failure` is a fixed atom or `{:state, state}`.
- `list_running(b, tenant, %{after, limit, state})`, `after` `nil` or a `checkout_id`, `limit`
  1..256, returns `{:ok, %{checkout_ids, more}}` of the checkouts `:running` or `:compensating`
  (`state: :open`) or `:needs_operator` (`state: :needs_operator`), in byte order of
  `checkout_id`; `more` says whether one more follows.

Errors are fixed atoms that never echo an ID or amount: `:invalid`, `:in_transaction`,
`:isolation`, `:unknown_checkout`, `:unavailable`, `:conflict`. Every call checks its shape,
then `repo.in_transaction?()`, before any query; each own transaction runs through
`Elzoo.TenantIsolation.transact/3`, checks READ COMMITTED and passes `log: false`. A database
failure of its own is `:unavailable` and says nothing about whether the write committed; resume
again. The declaration, the step kinds, the wait reasons, the states and the errors may gain
members and keys in place before the first release.

## Steps

Every call to another Piece or Need runs outside the checkout's own transactions, which only
record. A step's row is written `started` before its first call. The step's result and its
compensation are written together in one checkout transaction, once: an equal recording again
changes nothing, another is `{:error, :conflict}` with nothing written.

| Step | Call | Key | Compensation recorded with the result |
| --- | --- | --- | --- |
| `charge` | payment-lifecycle `create/3` with the approved terms on every pass; `get/3`; `charge/3` with `amount` and `recipient` | `payment_id` `checkout.<id>` | `%{kind: :refund, payment_id, refund_id: "comp/charge", amount: :remaining}`, as `get/3` returns it |
| `invoice` | invoice `apply_payment/3` with the amount | `payment_ref` `checkout/<id>` | `%{kind: :reverse_payment, reversal_id: "checkout/<id>/c/invoice", payment_ref, amount: :remaining}` |
| `settle`, `wallet` | journal `post/3`: `to` +amount, `from` −amount, the checkout's `actor_ref` | `operation_id` `checkout/<id>/settle` or `checkout/<id>/wallet` | `%{kind: :reverse, operation_id: "checkout/<id>/c/<step>", reverses: <the step's operation_id>}` |
| `allowance` | the `grant` Need, `%{tenant, checkout_id, grant_id, amount}` | `grant_id` | `%{kind: :revoke, grant_id}` |

**Contract constants.** The journal's request digest includes `reason`, so a retry must send
the same text: the settle post's `reason` is `"elzoo.ledger-checkout settle"`, the wallet
post's `"elzoo.ledger-checkout wallet"`, and every journal reversal's
`"elzoo.ledger-checkout compensate"`.

- **The charge.** Each pass first calls `create/3` with the approved terms: `{:ok, :applied}`
  or `{:ok, :duplicate}` continues, and `:conflict` (a payment under that ID of other approved
  terms) is a definite failure. Then `get/3`: a payment whose amount or recipient differs from
  the checkout's `amount` and `recipient` is a definite failure, `:approval_mismatch`, with
  nothing compensated, so the checkout never adopts a payment of other terms. Otherwise by the
  payment's state: `:created`, `:pending` or `:unknown` call `charge/3`, and the checkout waits
  `:charge_intent` with the admission; `:succeeded` records the step with its compensation;
  `:failed` is a definite failure (`:payment_failed`). `charge/3`'s `:approval_mismatch` is a
  definite failure. `charge/3`'s `{:error, {:state, _}}` (the host's reconciliation settled
  the payment after the read) is not a failure: the step reads `get/3` again and acts on that
  state. A `:pending` or `:unknown` payment is never compensated: the checkout waits until the
  host's reconciliation (a verified event or a poll) makes it definite.
- **Answers.** `{:ok, :applied}` and `{:ok, :duplicate}` of the invoice and the journal record
  the step; `:ok` of `grant` records it and `{:error, :refused}` is a definite failure. After a
  crash between a Piece's commit and the record, the next `resume/3` asks again by the same
  key, gets `:duplicate` and records the result and compensation then.
- **Waits and errors.** `{:error, :unavailable}` of a Piece, and any answer of a Need other
  than `:ok` or `{:error, :refused}` (a raise, throw or exit included), waits `:retry` at that
  step with nothing recorded. `{:error, :in_transaction}` and `{:error, :isolation}` of a Piece
  record nothing and are returned as `resume/3`'s own error: the Pieces check them before their
  idempotency check, so they can follow an `:unavailable` that did commit. The journal's
  `{:error, :invalid}` while the binding's journal value no longer passes
  `Elzoo.Journal.valid?/1` (a code upgrade of `Elzoo.Money.Registry` during the call) is the
  same: the binding is stale, not the posting refused, so the step stays `started` (or
  `succeeded` with its compensation still to run), nothing is recorded, no compensation starts,
  and `resume/3` returns `{:error, :invalid}`; with a binding built again the step runs again
  by the same key. Any other error of a Piece, the journal's `:invalid` with a valid journal
  value included, is a definite failure, recorded with its fixed reason (`{:state, s}`
  included).
- **The parallel group.** With `parallel: true` the checkout starts both `wallet` and
  `allowance`, one after the other in that order in the holder's process, whatever the first
  returns; each member's definite outcome is recorded before the next member is called, so a
  crash inside the grant Need keeps a wallet refusal already read. The group is decided only
  when both are definite: a member waiting `:retry` keeps the checkout waiting at it, and its
  sibling is never skipped (a later `resume/3` runs only the member that is not definite).
  When one member fails, the checkout's failure is that member's; when both fail it is the
  `wallet` step's, and each member's own failure is on its row.

## Compensation

After a definite failure the checkout is `:compensating`. It runs the recorded compensations
of the succeeded steps one at a time in reverse order of position. The one parallel group is
the last two steps of a top-up, so a failure inside it leaves at most one succeeded member,
whose compensation runs first.

- `:refund`: payment-lifecycle `refund/3` with `comp/charge` and `:remaining`, waiting
  `:refund_intent` with its admission until `get/3` shows that refund `:succeeded`
  (compensated) or `:failed` (failed, `:refund_failed`); `:nothing_to_refund` is compensated.
  `:remaining` leaves out what other refunds hold, a host refund still `:pending` or
  `:unknown` included, so `:compensated` covers the checkout's own refund only.
- `:reverse_payment`: invoice `reverse_payment/3` as recorded; `{:ok, _}` and
  `:nothing_applied` are compensated.
- `:reverse`: journal `reverse/3` with the checkout's `actor_ref` and the reason constant;
  `{:ok, _}` and `:already_reversed` are compensated; `:insufficient_funds` (a spent wallet)
  and the other refusals fail it.
- `:revoke`: the `revoke` Need, `%{tenant, checkout_id, grant_id}`; `:ok` is compensated,
  `{:error, :refused}` fails it.

A failed compensation is recorded as that step's `compensation_failed` with its reason; no
further compensation runs and the checkout is `:needs_operator`, with the compensations not run
still recorded. When every compensation is done the checkout is `:compensated` (also when the
first step failed, with none to run). All steps succeeded makes it `:completed`.

**A late effect after `:compensated`.** A stale holder (see "One holder per checkout") whose
step's effect lands after a replacement recorded that step `failed` and finished the
compensation runs that effect's compensation at once. Under the checkout's row lock, and only
while the checkout is still `:compensated` and the step `failed`, it records the outcome on
the step with the effect's result and compensation: compensated makes the step `compensated`;
a definite failure makes it `compensation_failed` and the checkout `:needs_operator`; a
compensation that waits (a `:refund_intent`), answers `:retry`, or gets a reused Piece's
`:in_transaction` or `:isolation`, or the `:invalid` of a journal value made stale during the
call, makes the step `succeeded` and the checkout `:compensating` again, so `list_running/3` lists it and the next `resume/3` runs that compensation like any
other until it is definite (or returns that error). Any other answer makes the step
`compensation_failed` with `:unexpected` and the checkout `:needs_operator`. If the checkout
already reached `:needs_operator` while the stalled step was recorded `failed`, the late effect
is recorded `succeeded` with its result and compensation for operator inspection and the checkout
stays `:needs_operator` with no further compensation run.

**A late effect whose holder is gone.** The paragraph above needs the stale holder alive and
its own writes to succeed. A stale holder that dies right after its call commits (or whose
database is unavailable then) records nothing, and the checkout cannot prevent that commit: the
reused Pieces run their own transactions and refuse a caller's, so no checkout lease or state
is checked in the transaction of the effect. The checkout asks for the effect instead. For
each `failed` `invoice`, `settle` or `wallet` step, every `resume/3` that finds the checkout
`:compensated` or makes it so runs that step's compensation by its key before it returns.

- The Piece knows nothing under the key (the journal's `:unknown_operation`; the invoice's
  `:unknown_payment`, `:unknown_invoice` or `:nothing_applied`): nothing is written.
- The effect was there and is reversed now, or was reversed before (the journal's
  `:already_reversed`, the invoice's `:duplicate`): the step is `compensated` with result
  `:applied` and its compensation, and the checkout stays or becomes `:compensated`.
- The effect is there and its reversal is refused (a spent wallet's `:insufficient_funds`):
  the step is `compensation_failed` with that reason and the checkout `:needs_operator`, so
  `list_running/3` lists it.
- The Piece is `:unavailable`: nothing is written and `resume/3` returns the stored state with
  `wait: %{step, for: :retry, admission: nil}`, for a `:compensated` checkout too; its
  `:in_transaction` or `:isolation`, and a stale journal value's `:invalid`, are `resume/3`'s
  own error.

A step that failed with `:conflict` is not asked: its key holds another request, which is not
the checkout's to reverse. The `charge` and `allowance` steps are not asked either: a payment's
state is final in payment-lifecycle, and a grant after a refusal is against the Need's rule.
A credit that commits after the last check stays in the wallet with the step `failed` until the
next `resume/3` of that checkout (see "Limits").

## The host's side

- **Intents.** The checkout drives no intent. A `:charge_intent` or `:refund_intent` wait
  carries payment-lifecycle's admission `%{key, identity, arguments, deadline}`; the host starts
  `Elzoo.EffectIntent` with it, its own `use Elzoo.PaymentLifecycle.Binding` module of the
  operation and `adapter_context:` the lifecycle value, advances it, calls payment-lifecycle's
  `record/3` (or applies verified events), then calls `resume/3` again. The same admission comes
  back on every `resume/3` until the operation is definite.
- **Finding work.** `list_running/3` with `state: :open` lists every checkout not yet
  `:completed` or `:compensated` that is not waiting for an operator; the host resumes each
  after a restart and after each `:retry` wait. `state: :needs_operator` lists the stopped ones.
- **The allowance Needs.** `grant` is idempotent by `grant_id`, a refusal included (a repeated
  `grant` after `{:error, :refused}` answers it again), and grants nothing after a `revoke` of
  that `grant_id` (it answers `{:error, :refused}`). `revoke` is idempotent by `grant_id` too
  (a repeat answers `:ok`). A `grant_id` belongs to one checkout: the host binds it to the
  first `checkout_id` that the `grant` Need receives with it and answers `{:error, :refused}`
  to a grant of it for another checkout, so one checkout's revoke never takes back another's
  allowance. The host bounds both in time.
- **One holder per checkout.** `resume/3` acquires a bounded durable row lease on the checkout
  row (`lease_token`, `lease_until_ms`, default `lease_ms: 30_000`, range `100..600_000`) inside
  a short checkout transaction, releases the database connection immediately before calling any
  other Piece or Need, renews and fences its `lease_token` on every checkout write (`start`,
  `record`, `move`), and clears its own `lease_token` before returning. A caller that observes an
  unexpired lease calls no Piece and no Need and returns the stored state with
  `wait: %{step, for: :busy, admission: nil}`; `step` is the step it would run next, the step
  whose compensation runs next, or the step whose compensation failed, and `nil` for a
  `:completed` or `:compensated` checkout. Two concurrent `resume/3` calls never both call
  another Piece while the lease is valid, and if a holder stalls past `lease_ms` and another
  caller takes over, the stale holder's writes are fenced (`{:error, :unavailable}`). Answer
  `:busy` by resuming later.
- **Repo `:timeout`.** The checkout's own transactions call no Need and hold no session lock
  across Piece or Need calls, so pool connections are held only for short SQL statements and
  ordinary Repo `:timeout` settings apply everywhere. A slow allowance Need holds zero database
  connections and cannot starve other checkouts on the same pool (including a `pool_size: 1`
  Repo).

## Limits

- The payment provider is scripted in the tests (Q9 D): no claim about a provider's
  settlement, idempotency or events; a balanced journal does not prove external settlement.
- The host drives the charge and refund intents and the allowance Needs, and calls
  `resume/3`. A checkout it never resumes stays running and is listed; a charge or refund
  intent that the host never brings to a definite state leaves the checkout listed for ever.
- If a holder crashes uncatchably (for example `:kill` or host reboot), its durable row lease
  stays held until `lease_until_ms` expires (up to `lease_ms`), during which concurrent `resume/3`
  calls answer `:busy`. If an external Need runs longer than `lease_ms`, a second caller can take
  over after expiry; the stale holder's checkout writes are fenced (`{:error, :unavailable}`),
  though the in-flight Need's side effect remains subject to the Need's idempotency contract.
  Choose `lease_ms` to exceed the host's Need time bound.
- A stale holder's effect can commit after the checkout is `:compensated`, and the checkout
  cannot prevent it: no lease is checked in the reused Piece's transaction. While that holder
  lives and its writes succeed it compensates at once. If it dies at its commit, the wallet
  keeps the credit (or the invoice the payment) and the checkout reads `:compensated` with the
  step `failed` until a later `resume/3` of that checkout finds and reverses it; nothing lists
  it before, because `list_running/3` lists no `:compensated` checkout. The host resumes a
  checkout once more after `resume/3` returned `:compensated`, later than its longest stall
  (a paused process, a Need or statement timeout), and keeps the IDs to do so. A stale holder
  paused longer than that is found only by a still later `resume/3`. A checkout already
  `:needs_operator` is not checked. A late grant after a refusal is the allowance Need's to
  prevent.
- `:compensated` covers the checkout's own refund, not a host refund still pending.
- A failed compensation stops the checkout for an operator, and no operator API is supplied.
  No inventory reservation, per-step timeout, quota adjustment or tax.
- The `state/tenant-isolation` limits apply; READ COMMITTED is a consumer Need that the Piece
  checks but cannot set. The Repo's query telemetry receives the tenant.

Telemetry: none (`log: false`). Config: the binding from `new/1`, fixed. Control: none of its
own; the host owns the intents, the Needs and when to resume.

## Changes

- **2026-12-23 (breaking):** a stale holder's effect that committed with nobody left to
  reconcile it (the holder died at its commit, or its own writes failed) is now found. Before,
  the wallet kept the credit, or the invoice the payment, while the checkout read
  `:compensated` with the step `failed`, and no call recorded it. Now `resume/3` runs the
  compensation of each `failed` `invoice`, `settle` or `wallet` step by its key whenever it
  finds the checkout `:compensated` or makes it so, and records what it finds (see "A late effect whose holder is gone"). What breaks: a
  `resume/3` of a `:compensated` checkout with such a step is no longer free of Piece calls
  (one refused `reverse/3` or `reverse_payment/3` per call when nothing is there); it can
  return `:compensated` with `wait: %{for: :retry}` when that Piece is unavailable, a Piece's
  `:in_transaction` or `:isolation`, or `:needs_operator` when a found effect cannot be
  reversed; a step can move from `failed` to `compensated` or `compensation_failed` and the
  checkout from `:compensated` to `:needs_operator`; and reaching `:compensated` takes one
  more Piece call per such step. The commit itself is still not prevented. **To move:** after
  `resume/3` returns `:compensated`, resume that checkout once more later than the host's
  longest stall, and once every checkout that an earlier revision left `:compensated` with a
  `failed` `invoice`, `settle` or `wallet` step; handle a `:retry` wait on a `:compensated`
  checkout by resuming again. No schema change.
- **2026-12-13 (breaking):** a stale holder's late effect on a `:compensated` checkout is now
  recorded on its step. Before, a compensation that completed left the step `failed` with no
  result, and a compensation that waited for a `:refund_intent` or answered `:retry` (a
  charge's refund, a revoke Need that was unavailable) marked the step
  `compensation_failed` with `:unexpected` and the checkout `:needs_operator`, with the
  refund admission dropped. Now the first makes the step `compensated`, and the second (and a
  reused Piece's `:in_transaction` or `:isolation`, or the journal's `:invalid` for a
  journal value made stale during the call) makes the step `succeeded` and the checkout
  `:compensating` again, so the host's next `resume/3` drives that compensation to its end;
  any other answer still stops the checkout with `:unexpected`. What breaks: a
  `:compensated` checkout can return to `:compensating` and be listed by `list_running/3` with `state: :open`, and a
  step can move from `failed` to `compensated` or `succeeded`. **To move:** resume every
  checkout that `list_running/3` lists, as before; a checkout that an earlier revision stopped
  `:needs_operator` with a `compensation_failed` step of reason `:unexpected` after
  `:compensated` stays for an operator, who checks and runs that step's compensation.
- **2026-12-13 (breaking):** `open/3`, `resume/3`, `get/3` and `list_running/3` check
  the binding by the rules of `new/1` on every call: `payments` an
  `%Elzoo.PaymentLifecycle{}`, `invoices` an `%Elzoo.Invoice{}`, `journal` an
  `%Elzoo.Journal{}` that `Elzoo.Journal.valid?/1` accepts and `allowance` `nil` or
  `%{grant, revoke}` of one-arity functions. Another value is `{:error, :invalid}` before any
  query or call, `new/1` included. Before, a struct updated with another value reached the
  steps, where for example a payments value of another Piece failed the charge definitely and
  compensated the checkout. With domain/journal's own check of the same date, a journal value
  kept across a code upgrade of `Elzoo.Money.Registry` that changed `default/0` (or that
  purged the code of a custom checked registry) makes the binding `:invalid` on every call, before any step; and the journal's `:invalid` for such a
  value during a step is returned as `resume/3`'s own error with nothing recorded, never a
  step failure or a compensation. **To move:** build every binding with `new/1` and never
  update its fields; after a code upgrade of `Elzoo.Money.Registry`, build the journal value
  and the binding again with `new/1` and resume each checkout that `list_running/3` lists.

- ELZ-416 (2026-11-26): the server this Piece states and is tested on moves from
  PostgreSQL 16 to PostgreSQL 19; its tests now require a PostgreSQL 19 server.
  A host on an older server upgrades to PostgreSQL 19 before taking this
  revision. No code or API change: only the module documentation names the new
  server.
- **2026-12-10**: Replaced `repo.checkout(timeout: :infinity)` +
  `pg_try_advisory_lock`/`pg_advisory_unlock` with a fenced durable row lease
  (`lease_token`, `lease_until_ms`, optional `lease_ms:` option in `new/1`,
  default `30_000`, range `100..600_000`) and added partial index
  `elzoo_checkout_checkouts_open_idx` on
  `(tenant, state, checkout_id COLLATE "C") WHERE state IN ('running', 'compensating', 'needs_operator')`.
  External Need and Piece calls now run with zero database connections held and
  work cleanly behind transaction-mode poolers. What breaks: schema adds
  `lease_token bytea`, `lease_until_ms bigint`, their `CHECK` constraint, and
  the partial index; after an uncatchable process kill, a checkout remains
  `:busy` until `lease_ms` elapses rather than unlocking on socket close. How
  to move: re-run `Elzoo.LedgerCheckout.Migration.install/1` on fresh databases
  or add the two columns, `CHECK` constraint, and partial index in a migration,
  and size `lease_ms:` above the allowance Need's timeout bound.
- **2026-12-14 (breaking):** An unstarted or stopped Ecto Repo now returns
  `{:error, :unavailable}` from `repo.in_transaction?()` and inside
  `TenantIsolation.transact/3` instead of raising Ecto's lookup `RuntimeError`.
  Non-Repo modules and unrelated exceptions still raise. How to move: handle
  `{:error, :unavailable}` instead of rescuing Ecto's Repo lookup error.
