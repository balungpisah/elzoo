# integration/ai-embedding

The provider-neutral embedding interface of the `integration/ai-model` family:
request, result, descriptor and outcome types, validation of every provider
response (count, indices, length, finiteness, served model, norm), a typed
provider-options slot, the provider behaviour, the call path through
`core/effect` admission and the `delivery/effect-intent` owner with bounded
retries from `delivery/retry-timeout`, and a provider conformance kit. Provider
Pieces (the first is `integration/ai-embedding-openai`) implement
`Elzoo.AiEmbedding.Provider`; a consumer copies the interface plus only the
providers it uses. It does not depend on `integration/ai-text`. Apache-2.0.

## Call path

1. `Elzoo.AiEmbedding.configure/1` builds the trusted Config: binding (a module
   using `Elzoo.AiEmbedding.Binding`, fixing the provider account), tenant,
   provider module and its construction term, the injected credential Need (a
   zero-arity function returning `{:ok, key}`), the model allowlist (each model
   declared by the provider), bounds (inputs per call, default 128, at most
   2,048; bytes per input, default 32,768; canonical request bytes, default and
   maximum 65,536), two time bounds and the result sink. The receive timeout
   (`receive_timeout_ms`, default 60,000 ms) is the provider's inactivity bound
   of one wait for data. The total timeout (`total_timeout_ms`, 1..3,600,000,
   default 600,000 ms) bounds the whole provider call; no ordering rule binds
   the two. The optional `call_supervisor` (`nil` by default, `:owner`, a pid,
   or a `Task.Supervisor` name: an atom other than `nil`, `true`, `false` and
   `:owner`, `{:global, n}`, `{:via, mod, n}` or `{name, node}`; any other
   value is `{:error, :configuration}`) names where the guard of each provider
   call starts (item 3).
   Fixed for its lifetime; no hot reconfiguration.
2. `Elzoo.AiEmbedding.admission/2` takes a `core/effect` declaration (untrusted,
   capability `integration/ai-embedding`, operation `embed`, command schema
   `elzoo/ai-embedding-request` version 1, explicit idempotency key and
   deadline; the payload is the request JSON described in
   `Elzoo.AiEmbedding.Request`). Every locally decided refusal
   (`invalid_request`, `unsupported_feature`, `too_large`) returns here: **no
   intent is created, no credential is read and the provider's transport is not
   called**.
3. The host starts `Elzoo.EffectIntent` with `adapter_context: config` and
   advances `:dispatch`. `Elzoo.AiEmbedding.Adapter.send_effect/1` calls the
   credential Need, the provider's pure `translate/2`, exactly one `call/2`,
   then `decode/2` or `classify_failure/1`, then the interface's response
   checks. The Adapter never retries. `call/2` runs in a process of its own,
   never in the send task, and the send task is never linked to it: the send
   task starts a guard (by default with `spawn_monitor/1`); the guard traps exits, monitors
   the send task and runs `call/2` in a process linked to the guard. When the
   call has not returned within `total_timeout_ms`, the guard kills that
   process and the outcome is `unknown{timeout}`. A provider does its whole
   exchange in that process (or in processes linked to it), so the kill stops
   the exchange and frees its connection. A raise, throw or exit inside
   `call/2`, or an exit of that process before the bound (a crashed process
   linked to it, a kill), is the tag `adapter_error` (Contract outcome
   `unknown{provider_error}`): the guard observes the exit and the send task
   survives it. When the send task goes down, the guard kills the call
   process. The send task's trap-exit flag is never changed and no link to it
   is made, so an exit signal sent to the send task during the call acts on it
   exactly as without the call, and no `:EXIT` message reaches it.
   The mechanism, exactly:
   - Where the guard starts.
     - **Default (`call_supervisor: nil`).** The send task starts the guard
       with `spawn_monitor/1`: it monitors the guard and is not linked to it.
       The guard takes no slot of any supervisor. The call process ends after
       the send task has ended (the guard sees the send task's `:DOWN` and
       kills it). No supervisor's stop waits for it.
     - **With `call_supervisor`** (`:owner` is the `Task.Supervisor` at the
       head of the send task's `$ancestors`, as for a task of
       `Task.Supervisor.async_nolink/3` like the EffectIntent owner's send
       task): for each call the guard is started as a temporary child of that
       supervisor with `Task.Supervisor.start_child/3` and
       `shutdown: :infinity`, and the send task monitors it.
       - The supervisor is recognised by its `$initial_call`,
         `{:supervisor, Task.Supervisor, 1}`, read with
         `:erlang.process_info/2` and without calling it, after
         `node(pid) == node()` is tested; a remote pid, and `{name, node}` for
         another node, are used as given. A name is resolved once with
         `GenServer.whereis/1`, and `start_child` goes to the pid that was
         resolved and checked, never to the name again; a name that resolves
         to nothing, or a lookup that raises or exits, takes the fallback.
         `:owner` takes the fallback when the head of the send task's
         `$ancestors` is not a pid of a live local `Task.Supervisor` (for
         example an Agent or GenServer under a locally named
         `Task.Supervisor`, whose head is the atom name, or a process started
         by `Task.async/1` or `spawn_link/1` inside a supervised task).
       - Single commit of the start: the guard waits up to 5,000 ms for
         `{ref, :go}`, which the send task sends once `start_child` returned
         `{:ok, guard}` and the guard is monitored (`ref` is new for each
         attempt). An `:EXIT` from its supervisor, the send task's `:DOWN` or
         the end of that wait ends the guard without starting the call
         process. So a start whose outcome is unknown never runs `call/2`,
         and the fallback guard makes the only call.
       - Identification: the guard's first act is `{ref, :ready, self()}`.
         The start commits, and the go is sent, only when the pid of
         `{:ok, pid}` is the pid that so identified itself, within
         `total_timeout_ms` (a bound of the identification only; the
         `start_child` request itself has no bound). Otherwise no go was sent
         to anyone, so no call ran for that attempt, and the fallback guard
         makes the only call. Every `ref` is an alias of the send task; an
         abandoned attempt (any reply but `{:ok, pid}` of the identified
         guard, a supervisor that dies or exits during `start_child`, a
         foreign identification, no identification in time) has its alias
         removed and its messages flushed at once, so nothing of it stays in
         the send task's mailbox, and a guard that identified itself is told
         to stop (a message, never an exit signal). The same is done when the
         call ends. Identification protects against a supervisor that starts
         the wrong process, or replies with the wrong pid, by mistake. It
         does not authenticate the guard against a hostile supervisor, which
         can read `ref` from the function it is given and forge the
         identification (and could forge a result too). What bounds such a
         target is the stop wait: after a result, or after the stop at
         `total_timeout_ms`, the send task waits for the guard's `:DOWN` at
         most `@stop_wait_ms` (5,000 ms,
         `Elzoo.AiEmbedding.Adapter.stop_wait_ms/0`; a real guard's cleanup,
         a kill and a monitor wait, normally takes far less). If it does not
         come, the send task does not return while the call may still run:
         it kills the call process with `:kill` and waits for its `:DOWN`,
         and only then kills the guard, so the guard's supervisor never sees
         its child end while the provider still runs; both waits together
         last at most `@kill_wait_ms` (1,000 ms, `kill_wait_ms/0`). The call
         process runs `call/2` only after the send task has authorized it:
         the guard spawns the call process (which waits), reports
         `{ref, :call, pid}`, and the send task checks that the pid is a call
         process of this guard (on this node and linked to the guard, or on
         the remote guard's own node), monitors it and itself sends
         `{ref, :run}`. So no provider code runs before the send task holds
         and watches the pid. A report that names any other process (the
         send task itself, or an unrelated process) is a crash of that send:
         the named process gets no signal and no message. A call on a remote
         guard's node is authorized and monitored but never killed from the
         send task. The send task then
         returns the result it already holds, or after a stop a result already
         in its mailbox, else `timeout`. A real guard's
         result is real; the send task does not wait for the guard's end to
         accept it (the task text's "waits for the guard's `:DOWN`" is that
         bounded wait). Counted from the supervisor's reply to `start_child`
         (whose delay a hostile supervisor controls, see the Limits), the send
         then takes at most the identification bound plus the call bound plus
         `@stop_wait_ms` plus `@kill_wait_ms`: up to 2 x `total_timeout_ms` +
         6,000 ms when the forged identification comes late. It never causes
         a second call.
       - Guarantee: a stop of that supervisor by `Supervisor.stop/1`, by its
         parent's stop or by its parent's death returns, and gives its
         `:DOWN`, only after the call process has ended (for example
         `assembly/knowledge-ingest`'s per-step supervisor, which it names).
         The guarantee is about the named supervisor only; an orderly stop of
         it while the send task lives on ends the call with the tag
         `adapter_error`.
       - Cost: one child slot of that supervisor per call in flight. If the
         send task also runs under it, `max_children` caps concurrent sends
         at about half.
       - Fallback: a local value (or the `:owner` head of `$ancestors`) that
         does not name a live local `Task.Supervisor`, a name that resolves to
         nothing, and a `start_child` that is refused (`max_children`), exits
         or returns anything but `{:ok, pid}` of a process other than the send
         task start the guard with `spawn_monitor/1`, as by default, and no error of the first attempt reaches the send. A
         guard that fell back loses the guarantee: no supervisor's stop waits
         for its call.
     - Either way the send task is never linked to the guard, and its
       trap-exit flag is never read or changed.
   - The guard traps exits, monitors the send task and starts the call process
     linked to the guard only and monitored by it from the start
     (`Process.spawn/2` with `[:link, :monitor]`). The guard waits on the call
     process's `:DOWN`, which `call/2` cannot remove, not on its `:EXIT`,
     which an unlink would remove. The call process has the send task in
     `$callers`.
   - `call/2` returns: the call process sends the result to the guard and
     ends; the guard waits for its `:DOWN`, forwards the result and ends; the
     send task takes the result and waits for the guard's `:DOWN`.
   - A raise, throw or exit inside `call/2`: caught in the call process and
     reported as a crash.
   - The call process ends before it sent a result (a crashed process linked
     to it, a kill): the guard sees its `:DOWN` and reports a crash.
   - The guard ends without reporting: the send task sees its `:DOWN` and
     takes a crash; the call process, linked to the guard, ends through that
     link unless it traps exits or has unlinked itself from the guard; such a
     call (when the guard was killed from outside, for example) is killed by
     the send task itself, which kills the verified local call process and
     waits for it at most `@kill_wait_ms` before it returns the crash. A crash
     is the tag `adapter_error`.
   - The bound runs out: the send task sends the guard a stop and waits for
     its `:DOWN`; the guard kills the call process and waits for its `:DOWN`.
     (The check after the `:DOWN` is `Elzoo.AiEmbedding.Adapter.after_stop/1`,
     `@doc false`, a function of its own only so that a test can load the
     mailbox and check each case.)
     If the guard received the call's result before it read the stop, it forwards
     that result, which arrives before its `:DOWN` and is taken; a crash report
     the guard sent before it read the stop is taken the same way and gives a
     crash, not a timeout. A result that the call sent before the kill ended it
     but that sits behind the stop in the guard's mailbox is forwarded too,
     after the kill and before the guard ends, and is taken the same way.
     Otherwise the tag is `timeout`. The send task waits for the guard's
     `:DOWN` at most `@stop_wait_ms` (above); past it, it kills the guard and
     the call and waits for them at most `@kill_wait_ms`, and the tag is
     `timeout`.
   - The send task ends (any reason): the guard sees the send task's `:DOWN`,
     kills the call process and ends.
   - The named supervisor stops (only for a guard started there): the
     guard, which traps exits, receives `{:EXIT, supervisor, reason}`, kills
     the call process, waits for its `:DOWN` and ends with that reason. The
     guard takes its supervisor's pid from the head of its own `$ancestors`
     and acts only on an `:EXIT` from that pid and on its call process's
     `:DOWN`; a trappable exit signal from any other process, `:normal`
     included, is ignored and does not end the call, and the default guard
     ignores them likewise. A `:kill` from any process kills the guard, which
     is a crash of its own call only. A guard started there is a temporary child: it is never
     restarted, its crash takes only its own call (the send gets a crash),
     and after a normal call it leaves no child behind.
4. The typed outcome goes to the **volatile result sink** once per attempt
   (`{:outcome, attempt_id, outcome}`, or `{:sink_failed, attempt_id}`). The
   completed envelope holds only an outcome digest and a process-local seal:
   vectors, credentials and raw provider bodies never enter EffectIntent state.
   The input texts are part of the canonical request, which is the intent's
   `arguments`: `delivery/effect-intent` persists those as classified durable
   data whose access control belongs to the host's store (as for the text
   interface's prompts). Results, errors, inspect values, Adapter logs and
   events never carry them.
5. `Elzoo.AiEmbedding.Retry.next/4` decides with the ready
   `Elzoo.RetryTimeout.classify/1`, `decide/3` and `backoff/2`.

## Request

`{"version": 1, "model", "inputs": [text, ...], "dimensions"?, "input_type"?,
"provider_options"?}`. `inputs` holds 1..`max_inputs` nonempty UTF-8 strings,
each at most `max_input_bytes`. `dimensions`, when present, must be in the range
the provider declares for the model; absent means the model's native
dimension. `input_type` is `query | document | unspecified` (default
`unspecified`); a provider declares the values it honours and a value it does
not declare is refused `unsupported_feature` before any credential read (no
silent hint). `provider_options` keys must be declared by the provider and pass
its validator, otherwise `invalid_request`.

**The request bound.** The exact UTF-8 bytes of the canonical JSON command
payload (object keys sorted, no insignificant whitespace, Jason's string
escaping), which are the EffectIntent `arguments`, must be 1..65,536 bytes
(`max_request_bytes` may narrow it): the `delivery/effect-intent` argument
bound. Every member and all JSON escaping count; a larger request is refused
`too_large` before any intent, credential read or transport call. This is not an
HTTP-body limit. A raw payload over 1 MiB is refused `too_large` without parsing.

### Worked example: how many chunks fit in one call

With `"model": "text-embedding-3-small"` and no optional member, the canonical
payload is `{"inputs":[...],"model":"text-embedding-3-small","version":1}`: 58
bytes of overhead, plus for each input its UTF-8 bytes (after JSON escaping),
two quotes and one comma between inputs (`57 + k × (bytes + 3)` for `k`
inputs). For chunks of 2,000 graphemes (the `integration/text-chunking`
default):

| Chunk text | Bytes per chunk in the payload | Chunks per call |
| --- | --- | --- |
| ASCII without escapes | 2,003 | 32 |
| ASCII, every grapheme a newline (`\n` is escaped to 2 bytes) | 4,003 | 16 |
| Three-byte UTF-8 (most CJK) | 6,003 | 10 |
| Four-byte UTF-8 (for example emoji) | 8,003 | 8 |

A chunk of mixed text lies in between; quotes, backslashes and control
characters cost 2 bytes or more each once escaped. A caller sizes each group by
measuring the canonical payload (`Elzoo.AiEmbedding.Request.canonical/1`), not
by counting chunks, and treats a `too_large` refusal as its own signal to
split. A single chunk whose canonical text exceeds 65,476 bytes (with this model name) cannot be
embedded in one call. The table is checked by the "batch-size example" test.

## Outcomes

- `{:completed, %{embeddings: [%{index, vector}], descriptor, usage,
  provenance}}`; `vector` is a list of floats; `usage` and `provenance` are the
  family core's values (`provenance.model_ref.model_id` is the requested model,
  `provenance.provider_model` the served one).
- `{:refused, reason, %{retry_after: seconds | nil}}`, reason one of
  `credentials_unavailable | invalid_request | unsupported_feature | too_large |
  authentication_failed | permission_denied | throttled | overloaded |
  not_found`.
- `{:unknown, reason}`, reason one of `timeout | transport | malformed_response
  | provider_error`: possibly dispatched and charged.

## Response checks and the descriptor

Before any vector is delivered the Adapter requires exactly one item per input,
the indices exactly `0..length(inputs)-1` (no missing, duplicated or
out-of-range index), every vector exactly the expected dimension (the requested
`dimensions` or the model's native one), every element a finite number within
the float32 range (integers are taken as floats), and a nonempty served model
equal to the requested model. Any defect is `unknown{malformed_response}` with
no vectors, never a shorter or partial list. Only then are the items sorted by
their validated index, so input order is list order.

`descriptor = %{provider, model, dimensions, dtype: :float32, normalization}`
(`Elzoo.AiEmbedding.Descriptor`): `provider` is the provider name (for example
`"openai"`), `model` the requested model identifier, `dimensions` the validated
length. `normalization` is `:unit_l2_verified` when every vector of the call
satisfies `abs(norm_l2(v) - 1) <= 1.0e-3`; the tolerance is fixed by the
Contract and is not a setting, so the value has one meaning in every
descriptor. Otherwise the call completes with `normalization: :none`; a store
binding that requires unit vectors (such as a cosine index) refuses it. Two
descriptors are compatible only when all five fields are equal
(`Descriptor.compatible?/2`). `input_type` is not part of the descriptor. Model
aliases and snapshots are not supported: a served model other than the
requested identifier is malformed.

## Failure tags and delivery results

The Cure decision `Elzoo.AiEmbeddingOutcome`
(`cure/elzoo/ai_embedding_outcome.cure`) maps each failure tag to its Contract
outcome and to the delivery result; the Binding compiles the same table
statically and `configure/1` refuses construction if the two differ. The table
is the same as `integration/ai-text`'s, duplicated so the two interfaces stay
independently copyable:

| Tag | Contract outcome | outcome / dispatch / error class | No-send attested |
| --- | --- | --- | --- |
| `credentials_unavailable` | refused | timed_out / not_dispatched / unavailable | yes |
| `provider_invalid_request`, `provider_too_large`, `authentication_failed`, `permission_denied`, `not_found` | refused | failed / dispatched / permanent | no |
| `throttled`, `overloaded` | refused | failed / dispatched / retryable | no |
| `provider_error`, `malformed_response` | unknown | unknown / dispatched / unclassified | no |
| `provider_timeout`, `timeout` | unknown | timed_out / unknown / unclassified | no |
| `transport`, `adapter_error` | unknown | unknown / unknown / unclassified | no |

`throttled` and `overloaded` are provider-reported rejections after the request
reached transport (the family rule of ELZ-079 amendment 1): they reach the
caller with the provider's `retry_after` and are **not redispatched by
default**. A caller that retries submits a new logical request reference,
accepting that the first request may have been processed. Only
`credentials_unavailable` is retried automatically, after `:rearm`, within the
policy and the deadline; `unknown` is never retried, in every policy mode.

A provider call that has not returned within `total_timeout_ms` is the tag
`timeout`, like a transport timeout after the request was sent.

## Conformance kit

`Elzoo.AiEmbedding.Conformance` holds provider-neutral scenarios (single and
multiple inputs, reversed indices, fewer, more, duplicated and out-of-range
indices, wrong length, a null element, an element beyond float32, non-unit
vectors, another served model, usage omitted, malformed 2xx, timeout after send,
throttled, overloaded, server error), the neutral items each success stub lists
(`items/2`) and plain check functions returning `:ok` or `{:error, scenario,
reason}`. A provider's own test encodes the items in its documented format and
passes the observed request count; the kit has no ExUnit or test-only
dependency.

`deadline_scenarios/0` holds `:stall_past_total` apart from `scenarios/0`: the
provider's test configures `deadline_options/0` (`receive_timeout_ms` 1,000,
`total_timeout_ms` 2,000), its stub keeps the response open (a plug that sleeps
in steps of `drip_interval_ms/0`, or a loopback socket that sends one body byte
every `drip_interval_ms/0`), and `check_deadline/4` requires one request,
`{:unknown, :timeout}` within 3,000 ms of `:dispatch` and the exchange stopped
(the plug's process dead, or the socket closed by the client). `scenario/1`,
`request/3`, `stub/2` and `items/2` resolve the deadline id too; the kit keeps
no stub server and no process.

## Grounding, operations and limits

- Type/contract check: pinned Cure compiles the outcome decision; the
  `delivery/effect-intent` Binding checks the failure table and the no-send set
  at build time. Not a proof of provider behaviour.
- Tests (`test/elzoo/ai_embedding_call_supervisor_test.exs`): `call_supervisor`
  accepts `nil`, `:owner`, a pid and the name forms and refuses every other
  value; the Config keeps it; a stop of the `Task.Supervisor` that runs the send
  (`Supervisor.stop/1`, or its parent killed) ends only after the provider call
  has ended, for every accepted form naming that supervisor (its pid, an atom
  name, `{:global, n}`, `{:via, Registry, n}`, `{name, node()}`) and `:owner`.
  Finite scenarios, not proofs.
- Tests (`test/elzoo/ai_embedding_test.exs`, scripted test provider, volatile
  Memory store): call path, the conformance kit, local refusals, the payload
  bound at exactly 65,536 and 65,537 bytes, response defects, the tolerance edge,
  retries, one identity one send, the classification table against Cure, sink
  failures, descriptor compatibility, configuration and redaction, the
  batch-size example and a source audit of this Piece's own files. Tests
  (`test/elzoo/ai_embedding_deadline_test.exs`): a call that never returns and
  a call that drips below the receive timeout both end `unknown{timeout}` at
  `total_timeout_ms` with the call's process dead; a call within the bound
  completes; a raise, throw or exit inside it, a crashed process linked to
  it and a kill of it are the tag `adapter_error` (reaching the sink) with no
  credential in the logs; a send task shut down or killed during the call takes
  the call process with it; the send task is never linked to the call and its
  trap-exit flag is not changed during it (the design control); 100 exit signals sent while the call is in
  progress (the call reports that it entered) each end the send task and the call,
  100 sent after the send returned each find trap-exit false and no `:EXIT`
  message, and 500 jittered signals check the same per run (a stress, not a
  detector of a narrow trap window); by default the guard takes no slot of
  the send task's `Task.Supervisor`; with `call_supervisor: :owner` (the send
  a task of that supervisor) and `call_supervisor: sup` (the send outside it),
  while the guard is suspended neither `Supervisor.stop/1` returns nor, after
  its parent is killed, the supervisor's `:DOWN` arrives, and once the guard
  resumes the call, which traps exits, is dead (also under the deprecated
  `shutdown: :brutal_kill`); during a call the guard is a child of the named
  supervisor, a normal call leaves no child behind and a killed guard is a
  crash of that send only; every fallback case (`:owner` heads that are dead,
  an Agent, a `DynamicSupervisor`, a false `Task.Supervisor`, a name or absent,
  a `Task.Supervisor` at `max_children`; a dead pid, an Agent, a
  `DynamicSupervisor` or an unregistered name given directly) starts the guard
  with `spawn_monitor/1`; the name forms and check-then-call; a start whose
  outcome is unknown runs `call/2` once; on both paths the send task keeps no
  message or monitor of the call and is never linked to the guard; an exit
  signal from another process does not end the call; an abandoned start leaves
  no message in the send task and its guard is told to stop; a forged
  identification ends as `timeout` within the call bound plus the 5,000 ms stop
  wait, with no call; a connected loopback peer runs the guard and the call as a
  child of its `Task.Supervisor` (by name and by pid) and an orderly stop of it
  ends a trapping call; the `total_timeout_ms` edges; the kit's deadline check. Finite
  scenarios, not proofs.
- Upstream contracts: the ready `core/effect`, `delivery/effect-intent`,
  `delivery/retry-timeout` and `integration/ai-model` Contracts; Jason; Cure,
  Elixir 1.20.5 and OTP 29.1.3 (`:crypto` HMAC). The total bound relies on
  OTP `spawn_monitor/1`, links, trap-exit in the guard and the ordering of
  signals between one pair of processes (a message sent before an exit arrives
  before that exit's `:EXIT` or `:DOWN`). `call_supervisor` relies on Elixir
  `Task.Supervisor.start_child/3` (it runs the child's function before the
  supervisor replies), `DynamicSupervisor` child termination (it waits for
  each child up to its shutdown) and the process-dictionary keys `$ancestors`
  and `$initial_call` that the check reads.
- Telemetry `planned` (no Elzoo event). Config `supported` at construction only.
  Control `not_applicable`: dispatch, rearm and expiry are the EffectIntent
  owner's Control; a deadline cannot erase a dispatched call.
- The total bound covers `call/2` only: the credential Need, `translate/2`,
  `decode/2` and the response checks run outside it, so a send task can last
  somewhat longer than `total_timeout_ms`.
- With `call_supervisor`, starting the guard is a call to that supervisor and
  is not inside `total_timeout_ms`: a supervisor that does not answer delays
  the send, and so does a process that claims the `Task.Supervisor`
  `$initial_call` and never answers. A remote supervisor is called unchecked,
  and the guard and the call process then run on its node with the call's
  arguments (the credential included). A direct kill of the named supervisor
  does not wait for the call. A guard that fell back gives the default
  behaviour: no supervisor's stop waits for its call. Identification does not
  authenticate the guard against a hostile supervisor or remote target; after
  its reply to `start_child`, such a target can hold the send for at most the
  identification bound plus the call bound plus `@stop_wait_ms` plus
  `@kill_wait_ms`, never causes a second call, and can forge a result, which
  is returned. Past the stop wait the send task kills the verified call and
  then the guard before it returns; only a call on a node that cannot be
  reached, a call on a remote guard's node (which the send task does not
  kill), or one stuck in a long NIF or dirty call (which a kill does not
  interrupt at once), can outlive the send.
- Not supplied: chunking, storage, similarity, int8 or binary dtypes, base64
  encoding, batch-mode submission, caching, model aliases.

## Changes

- ELZ-535 (#1114, non-breaking): an optional input is added; nothing accepted
  before is refused, and no result changes. `configure/1` takes
  `call_supervisor` (`nil` by default, `:owner`, a pid, or a name: an atom,
  `{:global, n}`, `{:via, mod, n}` or `{name, node}`) and keeps it in the
  Config. On this revision it has no other effect, because every provider call
  runs inside the send task. It is the sequencing step that lets
  `assembly/knowledge-ingest` (ELZ-536) name its supervisor before ELZ-478
  moves the call out of the send task. How to move: nothing to do.
- ELZ-478 (#1114, breaking): each provider call is bounded in total by the new
  `total_timeout_ms` (1..3,600,000, default 600,000), and `call_supervisor`
  takes effect. What breaks:
  1. A provider call that runs longer than `total_timeout_ms` (600,000 by
     default) in total is now `{:unknown, :timeout}`.
  2. `call/2` runs in a process linked only to a guard, not in the send task
     itself. By default the guard is started with `spawn_monitor/1`: the call
     ends after the send task, and no supervisor's stop waits for it.
  3. With `call_supervisor`, each call in flight takes one child slot of the
     named `Task.Supervisor`. If the send task also runs under it,
     `max_children` caps concurrent sends at about half.

  How to move:
  1. Set `total_timeout_ms` (up to 3,600,000) if calls legitimately run
     longer.
  2. A host-written provider does its exchange in the calling process.
  3. Recopy `integration/ai-embedding-openai` at its revision from this set of
     tasks.
