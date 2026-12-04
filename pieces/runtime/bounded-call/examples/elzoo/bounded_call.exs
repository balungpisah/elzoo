# SPDX-License-Identifier: Apache-2.0
# Both variants of Elzoo.BoundedCall.run, from a caller that traps exits: every
# outcome is a result, and the caller's mailbox stays empty.
{:ok, sup} = Task.Supervisor.start_link(max_children: 2)
Process.flag(:trap_exit, true)

results = %{
  plain_value: Elzoo.BoundedCall.run(fn -> 1 + 2 end, 1_000),
  plain_crash: Elzoo.BoundedCall.run(fn -> raise "not logged, not returned" end, 1_000),
  plain_timeout: Elzoo.BoundedCall.run(fn -> Process.sleep(:infinity) end, 50),
  supervised_value: Elzoo.BoundedCall.run(fn -> :ok end, 1_000, supervisor: sup),
  supervised_slots_free: Task.Supervisor.children(sup) == []
}

{:messages, mailbox} = Process.info(self(), :messages)
results = Map.put(results, :mailbox, mailbox)
IO.inspect(results, label: "bounded call")
results
