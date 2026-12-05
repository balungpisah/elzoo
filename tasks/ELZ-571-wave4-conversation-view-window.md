# ELZ-571 — Wave 4 exposes the conversation window in its read view

- Dependencies: ELZ-419, ELZ-567

Closes #1070.

## Contract and scope

Expose the delivered Conversation window in every successful Wave 4
`view/2` and JSON GET for both channel profiles:

```elixir
conversation_window: %{first_sequence: first_sequence, last_sequence: last_sequence}
```

The two endpoints are inclusive Conversation Store row sequences. For an
empty Conversation, return `%{first_sequence: nil, last_sequence: 0}` (JSON
`null` for the first sequence). A first sequence above 1 means older entries
were omitted. Keep the newest 32 **entries**, counting inputs, answers and
associations together. Preserve their existing projections, order, Run
summaries and reply-profile event waits. An answer or association in that
window may refer to an older input. Consumers can see this is a bounded
slice and, with an authorized Conversation Store scope, use the existing
`Conversation.page/5` to read the earlier rows. The GET remains a bounded
view with its current route, query handling and authorization. Existing
`view.revision` still reports the CheckedCommand **resource revision** and
may differ from either cursor endpoint.

Paths: `examples/support/wave4_channel.ex`, `test/wave4_channel_test.exs`
and `pieces/state/conversation/README.md`. Add the view shape and client
handling to the Wave 4 documentation and a `## Changes` entry for
ELZ-571. Clients with strict response schemas must allow the new field.
State in Changes that the 1 MiB limit applies to the complete encoded
response, including the cursor. The extra bytes can make a previously
successful response near the limit return unavailable.
This is an additive example interface change. The ready
`state/conversation` Piece keeps its existing ID, manifest and indexes.

## Evidence on main and implementation

`read_view/2` matches only `entries` from `Conversation.tail/4`, projects
messages and associations separately and discards their sequences.
`view.revision` comes from `CheckedCommand.resource/3`, so a client cannot
use it to locate an older input. At a Conversation head of 33, a valid
input at sequence 1, its association at 2 and its answer at 3 leave both
references visible while the input is absent. At head 34 only the answer
from that round remains in the slice.

Derive the endpoints from that single validated tail result. Keep the
cursor and projections together through view construction and response
size validation. A newer append during the read may leave the sampled tail
behind the current head. The cursor describes the sampled tail. Keep the
read bounded and use the existing Store and scope path.

## Scenarios and acceptance

1. Cover an empty Conversation, a short nonempty Conversation, and the
   exact 32/33/34 boundary with a completed round followed by enough valid
   delivered records. Use the normal Conversation owner to place the
   fixture rows, with a real native Run summary where the view requests one.
   At heads 32, 33 and 34 assert exact windows `1..32`, `2..33` and
   `3..34`. Assert stable ordering, the old input present only in the
   first view, the association and answer still visible at 33, and the
   answer still visible at 34. Check the summary exists when its association
   is in the slice. Assert exact projected IDs and a deliberately different
   command resource revision.
2. Verify JSON field names and empty value encoding through the authenticated
   GET. At Conversation head 33, assert that an authenticated GET returns
   HTTP 200 with JSON integer endpoints 2 and 33. On the same route with
   the same authentication, assert a nonempty query string still returns
   HTTP 404. Exercise a successful reply-profile view that already has a
   live event wait and check the cursor alongside the existing wait. Keep
   the existing 1 MiB and 1 MiB plus one byte response tests, counting the
   cursor in the encoded response. Preserve forbidden, unavailable and
   wrong-route behavior. Confirm the cursor adds no Conversation read or
   write beyond the existing bounded tail read.
3. Use a Store read barrier to append a valid entry after the tail samples
   its head and before it reads the rows. Assert the first view still pairs
   the old sampled endpoints with precisely the old rows. A subsequent view
   includes the new head. Do not use a sleep to position the append.
4. Negative controls, each as a temporary edit: remove the field and run
   the public interface assertion, pin the first endpoint to 1 and run the
   head-33 case, then substitute the current Store head for the sampled
   endpoint and run the barrier case. Each must fail at its cursor
   assertion. Record the failing commands and exit codes and revert the
   edits.
5. Run the focused Wave 4 tests and `mix test test/wave4_channel_test.exs`,
   then `mix check --affected origin/main` and `git diff --check`. Use the
   full hosted check on the exact head and one independent review under
   AGENTS.md.
