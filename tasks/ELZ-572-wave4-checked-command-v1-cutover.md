# ELZ-572 — Wave 4 supports an offline cutover from the old checked-command resource

- Dependencies: ELZ-419, ELZ-567, ELZ-571

Closes #1071.

## Contract and scope

Support an offline cutover from the pre-ELZ-419 Wave 4 example to the
current channel. Move conversation history through `Conversation.import_v1/3`.
A migrated conversation uses a fresh segment reference and CheckedCommand
resource ID, and starts command revision at 0 in a fresh physical command
Store namespace. Preserve the tenant, actor, same-profile native target and
the native Run history used for the imported associations' summaries.
Old command outcomes remain readable through a read-only view under their
old scope. The new channel accepts new signed operations under its new
binding. Complete old pending approvals and deliveries under the old
deployment or settle them offline before cutover. Operators reconcile old
retries through the archive once ingress has moved.

Paths: `examples/support/wave4_channel.ex`, `test/wave4_channel_test.exs`,
`test/support/wave4_channel_helper.exs` and
`pieces/state/conversation/README.md`. Add the operator procedure and a
`## Changes` entry describing the Wave 4 cutover, command revision reset
and old retry behavior. State the exact `start_link/1` outcomes and scan
bounds below, including the whole tenant stream scope, Store mismatch
and refusal of over-bound or pruned current streams. The compatibility
boundary belongs to the example. `state/conversation` and
`assembly/checked-command` keep their ready IDs, manifests and indexes.

## Evidence on main

The pre-ELZ-419 example wrote the portable `"conversation"` field, and its
reply profile also wrote `"wave4_reply"` metadata with version text
`"1"`. Current `Intents.snapshot_metadata/2` allows only the current
intent and custody fields and rejects unsupported metadata. Importing the
history into Conversation does not change the CheckedCommand resource.

Current admission looks up the scoped identity with
`CheckedCommand.result/3`. A retained result selects the replay path,
which still calls `CheckedCommand.execute/3`. The old descriptor
identity includes version 1 and the current descriptor has version 2.
They yield different canonical bytes, so the old command cannot be an
exact retry under the new descriptor. A result read establishes identity
and outcome but does not compare the signed request, body or descriptor.
Keep current exact replay through `execute/3` and do not turn a retained
identity lookup into admission success.

`checked_stream/1` keys the command stream by tenant alone. A different
conversation ID in the same physical Store still shares the old receipts,
outbox and tenant stream rules. It therefore does not isolate the old
deployment.

## Cutover and runtime boundary

1. Stop ingress to the migrating channel. While its old code and its
   controlled writers and acknowledgers still run, drain in-flight
   writes and outbox custody, resolve or explicitly abandon pending
   ASKs, and finish old Runs and reply waits. After the drain and
   before the final snapshot, freeze all writes and acknowledgements
   for the migrating channel, including other processes acting on
   its resource, operation identities or outbox items. Keep the
   settled native history readable to the new host for the same
   tenant, actor and profile.

   Give operators scoped, read-only access to the old command
   history and outbox at the cut. If the command namespace is
   dedicated, freeze that namespace and use it as the archive. If
   other channels or tenants must keep writing there, take a
   consistent read-only snapshot for archive access before releasing
   the cutover hold. Include the old resource, command receipts
   and outbox state, with the stream and checkpoint data needed
   for scoped reads. Other channels can continue in their live old
   namespace, with the migrating channel's writes and acknowledgements
   kept disabled there.
2. Read the old resource with the trusted old resource scope. Pass only
   the `"conversation"` field to `Conversation.import_v1/3`, with the
   existing snapshot tenant/resource/revision and the fresh destination
   reference. Choose a new valid channel conversation segment. A Wave 4
   tenant must meet the current profile's segment requirement. A legacy
   tenant outside that requirement can export its conversation with
   `import_v1/3` to a valid reference, but live Wave 4 resumption would
   also require relocating native history and authority to a new tenant.
   Keep the destination exclusive until the verified import returns `{:ok, _}`.
   Re-run an interrupted import with the same frozen source and target.
   Write no current custody facts from the old metadata. Preserve
   imported message IDs and Run IDs. Use the frozen history for the
   final snapshot and all import retries.
3. Provision an independently empty command namespace for the tenant, such
   as a new migrated PostgreSQL schema. Build every current CheckedCommand
   handle, the host's command Store and its outbox view against the same new
   command namespace. Use the imported Conversation Store for both owner
   and readers. Bind and authorize the new reference with a new source ID,
   and a new reply source ID in the reply profile. Switch signed ingress
   only after validation and import. Producers take their first
   `expected_revision` from the new resource (0), then use the live
   resource revision. Operators can query retained old outcomes through
   the trusted read-only archive for reconciliation. Use that archive
   only for scoped operator reads. Keep ingress stopped on a failed
   preflight. After the new deployment accepts a write, reconcile the
   two histories offline before reopening the old deployment.
4. Check startup before starting the Conversation owner. Require each
   active CheckedCommand handle to use the configured command Store
   value and require `append_visibility: :atomic` on that Store,
   including for an empty stream. Scan the whole CheckedCommand
   stream of the selected tenant, from sequence 1 through its sampled
   head, with `low_water == 0`. Use bounded pages and the existing
   cursor bounds of 4,096 rows, 1,048,576 payload bytes per row and
   their product over the scan. Require a valid head shape and
   contiguous coverage, with each page and the final head agreeing
   with the initial sampled head. On head movement restart from
   sequence 1, for at most five total attempts. Do not accumulate
   the history across pages.

   Use CheckedCommand's exact row fields: stream, sequence, kind,
   schema version, payload, nonce and digest. Require the expected
   tenant stream and sequence, bounded binary payload, valid nonce
   and matching Store row digest. Apply the existing row-local checks:

   - For `checked_command` schema 1 or 2, decode with
     `CheckedCommand.Codec.decode_record/1`, require the payload
     version to equal the row schema, and use
     `CheckedCommand.Projection.validate_record/2` for the tenant,
     descriptor, canonical bytes and digest, preparation, decision,
     outcome, delta and static record checks.
   - For `checked_command_maintenance` schema 1, use
     `CheckedCommand.Codec.decode_marker/1` and require a
     nonnegative signed 64-bit watermark. A valid marker passes
     the startup scan without a descriptor.

   The startup scan validates row-local integrity and detects
   legacy descriptors. Normal CheckedCommand projection loading
   retains responsibility for cross-row semantics such as watermark
   transitions, receipt transitions and resource revisions.

   Classify a validated command as legacy by descriptor version
   1 and one of the pre-ELZ-419 descriptor IDs, `wave4/input`,
   `wave4/reply`, `wave4/association`, `wave4/reply-association`
   or `wave4/answer`. If the bounded stable scan succeeds and
   found a legacy descriptor, return `{:error, :legacy_command_store}`.
   An empty or supported tenant stream without legacy commands
   passes. A mismatched or non-atomic Store, invalid head, failed
   read, damaged row, pruned or over-bound history, or exhaustion
   of the scan attempts returns `{:error, :invalid_options}`.
   These failures have no startup write or acknowledgement.

## Scenarios and acceptance

1. Use a pre-ELZ-419 compatible fixture with real persisted CheckedCommand
   rows, old input/answer/association history, a scoped retained input
   identity, and version-1 custody metadata for the reply profile. Generate
   it with the old descriptor/preparer or freeze validated rows from the
   old implementation. A stubbed result or a current handle with a renamed
   field alone is insufficient. Record the old resource and scoped outcome.
   Show the current descriptor's identity conflict independently of the
   new startup guard. Exercise these startup cases:

   - A valid unrelated schema-1 command by itself passes. Generate
     or freeze a valid schema-1 stream with that unrelated command
     before the legacy Wave 4 row. Allocate its sequences in order
     when constructing the fixture so its outbox keys remain valid.
     Startup gives `{:error, :legacy_command_store}` with either the
     old resource ID or a fresh resource ID. A valid
     schema-2 command row carrying an old Wave 4 descriptor ID
     at version 1 also gives `{:error, :legacy_command_store}`.
     Build that row with the current CheckedCommand writer and a
     version-1 descriptor, or prove it loads under the current
     projection. Keep the positive and negative cases independent
     so each reaches the descriptor test.
   - Start on supported current rows containing a valid
     `checked_command_maintenance` schema-1 marker after a schema-2
     command from another descriptor. Keep the stream unpruned.
     An invalid marker watermark and a contiguous, correctly
     framed command with valid Store digest but invalid command
     contents both give `{:error, :invalid_options}`. For the
     latter, change the decoded command's canonical digest, encode
     it and recompute the outer Store digest so the failure reaches
     the command validation. Cover a bad outer digest and row
     schema/payload mismatch as separate cases.
   - A fresh atomic command Store with an old handle fails the
     Store match. A non-atomic Store fails even when empty. Cover
     a failed read, a malformed or incomplete page, and pruned or
     over-bound current history. These starts all return
     `{:error, :invalid_options}`. Use a Store barrier to move
     the head once between the first sample and a page or final
     read, assert startup restarts from 1 and succeeds on the
     stable stream, then force movement through all five attempts
     and assert `{:error, :invalid_options}`.

   Assert failed starts perform no append or acknowledgement and
   never start the Conversation owner.
2. Follow the documented cut in a disposable PostgreSQL test using two
   physical command namespaces with the same tenant key. Import in an
   exclusive destination, cut one import after a verified prefix and
   complete it on retry, then run it again and get `{:ok, :already_present}`.
   Compare the ordered messages and exact input-to-Run mappings with the
   source, including old answers and a Run summary from the preserved
   native history. Keep the old resource, outbox and outcome readable and
   unchanged across the cut. A conflicting import target must fail closed.
3. Start current Wave 4 on the new namespace and prove the new resource
   has revision 0 with neither legacy resource field nor custody. Test one
   fresh signed round through real admission, delivery, Run completion and
   acknowledgement. Exercise both profiles, including fresh reply custody
   for the reply profile. Confirm the view contains imported history and
   new entries, with the ELZ-571 cursor spanning the delivered rows in
   the short fixture. The command revision advances independently.
   Restart after the completed round has acknowledged its outbox.
   For both profiles compare durable Conversation rows, resource
   revision and fields, scoped receipts and outbox before and after
   restart. In the non-reply profile, compare successful views
   immediately. In the reply profile keep the settled custody
   metadata and check the immediate authenticated GET is 503,
   before any advance and while the restarted host has no live
   native reader. The successful reply-profile view comparison
   is before that restart with the normal live reader present.

   Freeze the webhook clock and capture a fresh old-source retry.
   Under the old source and broad resource grant, show the same
   bytes reach the admission callback using a read-only test
   observer. Send those bytes, timestamp and signature to the
   new source with the same clock, key and grant so source binding
   is the variable. Assert HTTP 401, zero new admission callback
   calls, and unchanged durable state. Read the archived terminal
   outcome through its old scope. For a current signed operation,
   an exact replay has one effect and a changed body under the
   same identity conflicts with zero additional effects.
4. Negative controls. Apply and revert each temporary edit separately.

   - Skip the legacy check entirely and observe the legacy startup
     assertion fail.
   - Check only the selected resource and observe the fresh-resource
     case fail. In a separate edit, check only the first row and
     observe the unrelated-predecessor case fail.
   - Replace the legacy predicate with a command row schema-1
     predicate. The unrelated schema-1 success and the schema-2
     legacy refusal assertions must both fail. Separately substitute
     row schema version for descriptor version while keeping the ID
     filter. The schema-2 legacy refusal assertion must fail.
   - Skip the static command validation and observe that the
     correctly framed invalid-content case fails.
   - Return a retained outcome based on identity alone and observe
     the changed-body assertion fail.

   Record each command, failing assertion and exit code.
5. Run the migration and admission scenarios, `mix test
   test/wave4_channel_test.exs`, `mix test pieces/state/conversation/test`,
   `mix check --affected origin/main` and `git diff --check`. Require one
   independent review of the cutover and identity boundary and a green
   full hosted check at the exact head under AGENTS.md.
