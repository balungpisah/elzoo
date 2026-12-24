# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/ledger_checkout_test_helper.exs", __DIR__)

defmodule Elzoo.LedgerCheckoutTest do
  # The cases share one database server, one scripted provider and hold session locks across
  # connections: not async.
  use ExUnit.Case, async: false
  alias Elzoo.DurableLog.Memory
  alias Elzoo.EffectIntent, as: Intent
  alias Elzoo.EffectIntent.StoreHost
  alias Elzoo.{Invoice, Journal, Money}
  alias Elzoo.LedgerCheckout, as: LC
  alias Elzoo.PaymentLifecycle, as: PL

  alias Elzoo.LedgerCheckoutTest.{
    Allowance,
    AppRepo,
    ChargeBinding,
    FaultRepo,
    Faults,
    Harness,
    Log,
    OwnerRepo,
    RefundBinding,
    RepeatableRepo,
    Script,
    ShortRepo
  }

  alias Elzoo.TenantIsolation, as: TI

  @moduletag :capture_log
  @ok {:ok, %{provider_ref: "ch_1", state: :succeeded}}
  @refunded {:ok, %{provider_ref: "re_1", state: :succeeded}}
  @steps_insert ~r/INSERT INTO "[a-z0-9_]+"\.elzoo_checkout_steps/
  @steps_update ~r/UPDATE "[a-z0-9_]+"\.elzoo_checkout_steps/
  @journal_insert ~r/INSERT INTO "[a-z0-9_]+"\.elzoo_journal_operations/
  # A resume/3 held right after verify_step_lease commits for :wallet, before the journal post.
  @before_wallet_post [@steps_insert, @steps_insert, "commit", "commit"]

  setup_all do
    if Enum.any?(
         [OwnerRepo, AppRepo, RepeatableRepo, ShortRepo, FaultRepo, Script, Allowance, Log, Faults],
         &Process.whereis/1
       ),
       do: raise("the ledger checkout test processes are already running")

    for m <- [Log, Faults, Script, Allowance], do: {:ok, _} = m.start!()
    role = Harness.start_repos!()
    Harness.role_guard!(role)

    on_exit(fn ->
      Harness.stop_repos!()
      for m <- [Script, Allowance, Faults, Log], do: m.stop!()
    end)

    {:ok, role: role}
  end

  setup %{role: role} do
    p = Harness.install!(role)
    for m <- [Script, Allowance, Faults, Log], do: m.reset!()
    Harness.q!(FaultRepo, "SET default_transaction_isolation = 'read committed'")
    on_exit(fn -> Harness.drop!(p) end)

    {:ok, lc} =
      PL.new(
        repo: AppRepo,
        prefix: p,
        provider: Script,
        provider_account: "acct-1",
        deadline_ms: 600_000,
        clock: fn -> System.os_time(:millisecond) end
      )

    {:ok, inv} = Invoice.new(repo: AppRepo, prefix: p)
    journal = Journal.new(repo: AppRepo, prefix: p)

    for {account, negative} <- [
          {"cash", true},
          {"receivable", true},
          {"wallet:alice", false},
          {"float", true},
          {"shop", true}
        ],
        do:
          {:ok, :applied} =
            Journal.open_account(journal, "T1", %{
              account_id: account,
              currency: eur_currency(),
              allow_negative: negative
            })

    {:ok, b} = binding(AppRepo, p, lc, inv, journal)
    intents = start_supervised!({Task.Supervisor, []})
    {:ok, p: p, lc: lc, inv: inv, journal: journal, b: b, intents: intents}
  end

  # ------------------------------------------------------------ fixtures

  defp binding(repo, p, lc, inv, journal, allowance \\ Allowance.needs()) do
    LC.new(
      [repo: repo, prefix: p, payments: lc, invoices: inv, journal: journal] ++
        if(allowance, do: [allowance: allowance], else: [])
    )
  end

  defp eur_currency do
    {:ok, c} = Money.parse("EUR")
    c
  end

  defp eur(units) do
    {:ok, a} = Money.from_minor_units(eur_currency(), units)
    a
  end

  defp invoice_payment(id, opts \\ []) do
    %{
      checkout_id: id,
      kind: :invoice_payment,
      invoice_id: Keyword.get(opts, :invoice, "inv-" <> id),
      amount: eur(Keyword.get(opts, :units, 100)),
      recipient: "merchant-1",
      approved: %{amount: eur(100), recipient: "merchant-1"},
      approval_ref: "approval-" <> id,
      settle: %{to: Keyword.get(opts, :to, "cash"), from: "receivable"},
      actor_ref: "svc:checkout"
    }
  end

  defp top_up(id, opts \\ []) do
    %{
      checkout_id: id,
      kind: :top_up,
      amount: eur(Keyword.get(opts, :units, 100)),
      recipient: "merchant-1",
      approved: %{amount: eur(100), recipient: "merchant-1"},
      approval_ref: "approval-" <> id,
      wallet: %{to: Keyword.get(opts, :to, "wallet:alice"), from: "float"},
      allowance: if(g = Keyword.get(opts, :grant), do: %{grant_id: g}),
      parallel: Keyword.get(opts, :parallel, false),
      actor_ref: "svc:checkout"
    }
  end

  defp open!(b, declaration), do: {:ok, :applied} = LC.open(b, "T1", declaration)
  defp resume(b, id, tenant \\ "T1"), do: LC.resume(b, tenant, %{checkout_id: id})
  defp get(b, id, tenant \\ "T1"), do: LC.get(b, tenant, %{checkout_id: id})

  defp get!(b, id) do
    {:ok, c} = get(b, id)
    c
  end

  defp step(b, id, name), do: Enum.find(get!(b, id).steps, &(&1.step == name))

  defp list(b, state, after_id \\ nil, limit \\ 256),
    do: LC.list_running(b, "T1", %{after: after_id, limit: limit, state: state})

  # An open invoice of one adjustment line.
  defp invoice!(ctx, id, units \\ 100) do
    {:ok, :applied} =
      Invoice.create(ctx.inv, "T1", %{
        invoice_id: id,
        billing_account: "acct-1",
        currency: eur_currency(),
        series: "S"
      })

    {:ok, _} =
      Invoice.add_line(ctx.inv, "T1", %{
        invoice_id: id,
        line: {:adjustment, "l1", eur(units), "plan", "ref/l1"}
      })

    {:ok, _} =
      Invoice.finalize(ctx.inv, "T1", %{invoice_id: id, issued_at_ms: 1_000, due_at_ms: 2_000})
  end

  defp invoice(ctx, id) do
    {:ok, d} = Invoice.get(ctx.inv, "T1", %{invoice_id: id})
    d
  end

  defp balance(ctx, account) do
    {:ok, amount} = Journal.balance(ctx.journal, "T1", account)
    amount.minor_units
  end

  defp balances(ctx),
    do: Map.new(~w(cash receivable wallet:alice float shop), &{&1, balance(ctx, &1)})

  defp operations(ctx),
    do:
      Harness.scoped(
        "T1",
        ~s{SELECT operation_id, reverses FROM "#{ctx.p}".elzoo_journal_operations ORDER BY operation_id COLLATE "C"}
      )

  defp applications(ctx),
    do:
      Harness.scoped(
        "T1",
        ~s{SELECT invoice_id, payment_ref FROM "#{ctx.p}".elzoo_invoice_applications ORDER BY 1, 2}
      )

  defp refunds(ctx, id) do
    {:ok, %{refunds: refunds}} = PL.get(ctx.lc, "T1", %{payment_id: "checkout." <> id})
    Enum.map(refunds, &{&1.refund_id, &1.amount.minor_units, &1.state})
  end

  # The stored declaration bytes of the given checkouts, in the order of their IDs.
  defp declarations(ctx, ids),
    do:
      Harness.scoped(
        "T1",
        ~s{SELECT checkout_id, declaration FROM "#{ctx.p}".elzoo_checkout_checkouts WHERE checkout_id = ANY($1) ORDER BY checkout_id COLLATE "C"},
        [ids]
      )

  # Every step row of every checkout of the tenant: a result always has its compensation.
  defp assert_rows!(ctx) do
    for [step, state, result, compensation] <-
          Harness.scoped(
            "T1",
            ~s{SELECT step, state, result, compensation FROM "#{ctx.p}".elzoo_checkout_steps}
          ) do
      assert result == nil == (compensation == nil), "#{step} #{state} without its compensation"
    end
  end

  # The compensation and step effects since `mark`, of the given kinds, in order.
  defp effects(mark, kinds),
    do: Log.entries() |> Enum.drop(mark) |> Log.effects() |> Enum.filter(&(&1 in kinds))

  # ------------------------------------------------------------ the host's intents

  # The ready effect-intent owner over a volatile Memory Store, acknowledged for the tests.
  defp owner(ctx, binding, admission) do
    memory =
      start_supervised!({Memory, fold: Intent.fold(binding), limits: Intent.limits()},
        id: make_ref()
      )

    host =
      start_supervised!({Memory, fold: StoreHost.fold(), limits: StoreHost.limits()},
        id: make_ref()
      )

    {:ok, pid} =
      Intent.start_link(
        binding: binding,
        identity: admission.identity,
        arguments: admission.arguments,
        deadline: admission.deadline,
        clock: fn -> System.os_time(:millisecond) end,
        store: Memory.store(memory),
        host: {StoreHost, %{store: Memory.store(host), authorize: fn _, _ -> :fresh end}},
        task_supervisor: ctx.intents,
        adapter_context: ctx.lc,
        allow_volatile: true
      )

    pid
  end

  defp settled(pid, tries \\ 250) do
    cond do
      :sys.get_state(pid).tasks == %{} -> Intent.status(pid)
      tries == 0 -> flunk("attempt never settled")
      true -> Process.sleep(20) && settled(pid, tries - 1)
    end
  end

  defp advance(pid, command) do
    assert {:ok, _} = Intent.advance(pid, command)
    settled(pid)
  end

  # The host starts the intent of an admission, dispatches it with one scripted answer and
  # calls record/3; returns the owner and the operation's state.
  defp intent!(ctx, binding, admission, operation, callback, answer) do
    Script.script(callback, [answer])
    pid = owner(ctx, binding, admission)
    advance(pid, :dispatch)

    {:ok, %{state: state}} =
      PL.record(ctx.lc, "T1", %{operation: operation, attempt: 1, fallback: nil})

    {pid, state}
  end

  # The first resume/3 waits at the charge intent; the host drives it.
  defp charged!(ctx, id, answer \\ @ok) do
    assert {:ok, %{state: :running, wait: %{step: :charge, for: :charge_intent, admission: a}}} =
             resume(ctx.b, id)

    assert a.identity |> List.last() == "checkout." <> id <> "/charge"
    intent!(ctx, ChargeBinding, a, {:charge, "checkout." <> id}, :charge, answer)
  end

  defp refund!(ctx, id, admission, answer \\ @refunded),
    do:
      intent!(
        ctx,
        RefundBinding,
        admission,
        {:refund, "checkout." <> id, "comp/charge"},
        :refund,
        answer
      )

  # ------------------------------------------------------------ processes

  # A resume/3 in its own unlinked process, held at a query by the gate and killed there.
  defp crash_at!(b, id, patterns) do
    short = %{b | lease_ms: 150}
    pid = spawn(fn -> receive(do: (:go -> resume(short, id))) end)
    Log.gate!(patterns, pid)
    send(pid, :go)
    assert_receive {:gated, ^pid}, 5_000
    Process.exit(pid, :kill)
    assert Harness.advisory_locks() == 0
    await_lease_free!(b.prefix, id)
  end

  defp await_lease_free!(p, id, tenant \\ "T1") do
    Harness.await!(fn ->
      case Harness.scoped(
             tenant,
             ~s{SELECT lease_token IS NULL OR lease_until_ms <= (FLOOR(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000))::bigint FROM "#{p}".elzoo_checkout_checkouts WHERE tenant = $1 AND checkout_id = $2},
             [tenant, id]
           ) do
        [[true]] -> true
        _ -> false
      end
    end)
  end

  # A resume/3 in a Task, held at a query by the gate until `release/1`.
  defp held(b, id, patterns) do
    task =
      Task.async(fn ->
        receive do
          :go -> resume(b, id)
        end
      end)

    Log.gate!(patterns, task.pid)
    send(task.pid, :go)
    assert_receive {:gated, pid}, 5_000
    assert pid == task.pid
    task
  end

  defp release(task) do
    send(task.pid, :open)
    Task.await(task, 10_000)
  end

  # A shadow current_setting(text) in the test schema that answers 'read committed', found
  # before pg_catalog by an explicit session search_path on one pinned connection of the
  # repeatable read Repo. The Piece refuses a caller's transaction, so the search_path is set
  # for the session (and reset after), not with SET LOCAL. Inside a repeatable read
  # transaction the unqualified call reads the shadow; then `fun` calls the Piece.
  defp shadowed(p, fun) do
    Harness.q!(
      OwnerRepo,
      ~s{CREATE FUNCTION "#{p}".current_setting(text) RETURNS text LANGUAGE sql AS $$SELECT 'read committed'::text$$}
    )

    RepeatableRepo.checkout(fn ->
      Harness.q!(RepeatableRepo, ~s{SET search_path TO "#{p}", pg_catalog})

      try do
        {:ok, control} =
          RepeatableRepo.transaction(fn ->
            Harness.q!(
              RepeatableRepo,
              "SELECT current_setting('transaction_isolation'), pg_catalog.current_setting('transaction_isolation')"
            )
          end)

        assert control == [["read committed", "repeatable read"]]
        fun.()
      after
        Harness.q!(RepeatableRepo, "RESET search_path")
      end
    end)
  end

  # A resume/3 in its own unlinked process, held at a query by the gate, so a test can kill it.
  defp held_unlinked(b, id, patterns) do
    pid = spawn(fn -> receive(do: (:go -> resume(b, id))) end)
    Log.gate!(patterns, pid)
    send(pid, :go)
    assert_receive {:gated, ^pid}, 5_000
    pid
  end

  # A top-up to an account not yet open whose stale holder is held before the wallet post while
  # a replacement (lease `lease_ms`) takes the expired lease, is refused the post
  # (:unknown_account) and refunds the charge. A second resume/3 entered the wallet step, so
  # the checkout is not :compensated: it stays :compensating, listed, for its confirming check.
  # The account opens after. Returns the held stale process and the replacement's binding.
  defp late_wallet!(ctx, id, lease_ms \\ 400) do
    short = %{ctx.b | lease_ms: 150}
    quick = %{ctx.b | lease_ms: lease_ms}
    open!(short, top_up(id, to: "wallet:bob"))
    charged!(%{ctx | b: short}, id)
    stale = held_unlinked(short, id, @before_wallet_post)
    await_lease_free!(ctx.p, id)

    assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
             resume(quick, id)

    refund!(ctx, id, a)
    assert resume(quick, id) == confirm_wait(:wallet, lease_ms)
    assert %{state: :failed, failure: :unknown_account} = step(ctx.b, id, :wallet)
    assert %{state: :compensated} = step(ctx.b, id, :charge)
    assert {:ok, %{checkout_ids: [^id]}} = list(ctx.b, :open)
    open_bob!(ctx)
    {stale, quick}
  end

  defp confirm_wait(step, lease_ms),
    do:
      {:ok,
       %{
         state: :compensating,
         wait: %{step: step, for: :confirm, admission: nil, after_ms: lease_ms}
       }}

  defp open_bob!(ctx) do
    assert {:ok, _} =
             Journal.open_account(ctx.journal, "T1", %{
               account_id: "wallet:bob",
               currency: eur_currency(),
               allow_negative: false
             })
  end

  # Lets the held stale holder run its Piece call and kills it right after that call's commit:
  # the effect is durable and the holder reconciles nothing.
  defp commit_and_die!(stale, insert \\ @journal_insert) do
    Log.gate!([insert, "commit"], stale)
    send(stale, :open)
    assert_receive {:gated, ^stale}, 5_000
    Process.exit(stale, :kill)
  end

  defp transfer(operation_id, pairs, opts \\ []) do
    %{
      operation_id: operation_id,
      actor_ref: Keyword.get(opts, :actor, "svc:shop"),
      reason: Keyword.get(opts, :reason, "another request"),
      postings:
        Enum.map(pairs, fn {account, units} -> %{account_id: account, amount: eur(units)} end)
    }
  end

  # A top-up with an allowance whose stale holder is held inside the grant Need while a
  # replacement takes the expired lease, is refused the grant and compensates the checkout to
  # :compensated. Returns the stale resume/3 task and the process holding the grant.
  defp stale_grant!(ctx, id) do
    short = %{ctx.b | lease_ms: 150}
    open!(short, top_up(id, grant: "g-" <> id))
    charged!(%{ctx | b: short}, id)
    Allowance.script(:grant, [{:hold, self()}, {:error, :refused}])
    stale = Task.async(fn -> resume(short, id) end)
    assert_receive {:holding_grant, holder}, 5_000
    assert holder == stale.pid
    await_lease_free!(ctx.p, id)

    assert {:ok, %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
             resume(ctx.b, id)

    refund!(ctx, id, a)
    assert resume(ctx.b, id) == {:ok, %{state: :compensated, wait: nil}}
    assert %{state: :failed, failure: :refused} = step(ctx.b, id, :allowance)
    assert %{state: :compensated} = step(ctx.b, id, :wallet)
    {stale, holder}
  end

  # A code upgrade of Elzoo.Money.Registry for the time of `fun`: its source is compiled again in
  # memory with one more extract, the held newest one at the next day's version (EUR unchanged),
  # so default/0 is a new value that still holds every earlier version. The binding's journal
  # value is not changed: it holds the earlier default, as after a hot code upgrade. The object
  # code held before is loaded again after and the upgraded code purged, so none stays.
  defp registry_upgrade(fun) do
    mods = [Money.Registry, Money.Registry.Checked]
    held = for m <- mods, do: :code.get_object_code(m)
    source = to_string(Money.Registry.module_info(:compile)[:source])
    anchor = "@default Source.build!(Enum.map(@extracts, &File.read!/1))"
    text = File.read!(source)
    assert String.contains?(text, anchor)

    earlier = Money.Registry.default()
    next = next_version(earlier)

    later = """
    @default Source.build!(
               Enum.map(@extracts, &File.read!/1) ++
                 [
                   String.replace(
                     File.read!(List.last(@extracts)),
                     "\\t" <> Path.basename(List.last(@extracts), ".tsv"),
                     "\\t#{next}"
                   )
                 ]
             )
    """

    conflict = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Code.compile_string(String.replace(text, anchor, later), source)
      refute Money.Registry.default() === earlier

      assert Money.Registry.versions(Money.Registry.default()) ==
               Money.Registry.versions(earlier) ++ [next]

      fun.()
    after
      for {m, beam, path} <- held do
        :code.purge(m)
        {:module, ^m} = :code.load_binary(m, path, beam)
        :code.purge(m)
      end

      Code.put_compiler_option(:ignore_module_conflict, conflict)
      assert Money.Registry.default() === earlier
    end
  end

  # The day after the newest version that `registry` holds, as an extract version.
  defp next_version(registry),
    do:
      registry
      |> Money.Registry.latest()
      |> Date.from_iso8601!()
      |> Date.add(1)
      |> Date.to_iso8601()

  # A registry of the held newest extract alone, at the next day's version: a valid custom
  # registry that holds no version of the compiled default.
  defp other_version_registry, do: Money.Registry.build!([newer_extract()])

  # The held newest extract as text, and the same extract at the next day's version after `edit`.
  defp extract, do: extract_file() |> File.read!()

  defp extract_file do
    latest = Money.Registry.latest(Money.Registry.default())
    dir = Money.Registry.module_info(:compile)[:source] |> to_string() |> Path.dirname()
    Path.join([dir, "iso4217", latest <> ".tsv"])
  end

  defp newer_extract(edit \\ & &1) do
    latest = Money.Registry.latest(Money.Registry.default())

    extract()
    |> String.replace("\t" <> latest, "\t" <> next_version(Money.Registry.default()))
    |> edit.()
  end

  # A binding like ctx.b whose journal value holds `registry`.
  defp rebound(ctx, registry) do
    journal = Journal.new(repo: AppRepo, prefix: ctx.p, registry: registry)
    assert Journal.valid?(journal)
    {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)
    b
  end

  # The queries the test process made since `mark`.
  defp own_queries(mark),
    do: for({:query, pid, sql} <- Enum.drop(Log.entries(), mark), pid == self(), do: sql)

  # ------------------------------------------------------------ 1

  test "1 an invoice payment completes: one charge, one application, one settle operation",
       ctx do
    invoice!(ctx, "inv-c1")
    open!(ctx.b, invoice_payment("c1"))
    assert {:ok, %{checkout_ids: ["c1"], more: false}} = list(ctx.b, :open)
    assert {_, :succeeded} = charged!(ctx, "c1")

    assert resume(ctx.b, "c1") == {:ok, %{state: :completed, wait: nil}}

    assert %{kind: :invoice_payment, state: :completed, failure: nil, steps: steps} =
             get!(ctx.b, "c1")

    assert [
             %{
               step: :charge,
               position: 1,
               state: :succeeded,
               result: :succeeded,
               compensation: %{
                 kind: :refund,
                 payment_id: "checkout.c1",
                 refund_id: "comp/charge",
                 amount: :remaining
               }
             },
             %{
               step: :invoice,
               position: 2,
               state: :succeeded,
               result: :applied,
               compensation: %{
                 kind: :reverse_payment,
                 reversal_id: "checkout/c1/c/invoice",
                 payment_ref: "checkout/c1",
                 amount: :remaining
               }
             },
             %{
               step: :settle,
               position: 3,
               state: :succeeded,
               result: :applied,
               compensation: %{
                 kind: :reverse,
                 operation_id: "checkout/c1/c/settle",
                 reverses: "checkout/c1/settle"
               }
             }
           ] = steps

    assert [_] = Script.calls(:charge)
    assert applications(ctx) == [["inv-c1", "checkout/c1"]]
    assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c1")
    assert operations(ctx) == [["checkout/c1/settle", nil]]
    assert %{"cash" => 100, "receivable" => -100} = balances(ctx)
    assert {:ok, %{checkout_ids: [], more: false}} = list(ctx.b, :open)
    assert_rows!(ctx)
  end

  # ------------------------------------------------------------ 2 and 7

  describe "2 a definite failure compensates the earlier steps in reverse order exactly once" do
    test "the charge declined: nothing to compensate", ctx do
      invoice!(ctx, "inv-c2")
      open!(ctx.b, invoice_payment("c2"))
      assert {_, :failed} = charged!(ctx, "c2", {:declined, "card_declined"})

      assert resume(ctx.b, "c2") == {:ok, %{state: :compensated, wait: nil}}
      assert %{failure: :payment_failed, steps: [charge]} = get!(ctx.b, "c2")
      assert %{state: :failed, failure: :payment_failed, compensation: nil} = charge
      assert refunds(ctx, "c2") == []
      assert applications(ctx) == []
    end

    test "the invoice refused (paid by another payment): the charge refunded", ctx do
      invoice!(ctx, "inv-c2")
      {:ok, :applied} = pay_other(ctx, "inv-c2")
      open!(ctx.b, invoice_payment("c2"))
      charged!(ctx, "c2")
      mark = Log.mark()

      assert {:ok,
              %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c2")

      assert %{state: :failed, failure: {:state, :paid}} = step(ctx.b, "c2", :invoice)
      refund!(ctx, "c2", a)
      assert resume(ctx.b, "c2") == {:ok, %{state: :compensated, wait: nil}}
      assert %{failure: {:state, :paid}} = get!(ctx.b, "c2")
      assert %{state: :compensated} = step(ctx.b, "c2", :charge)
      assert effects(mark, [:refund, :reverse_payment]) == [:refund]
      assert refunds(ctx, "c2") == [{"comp/charge", 100, :succeeded}]
      assert applications(ctx) == [["inv-c2", "other"]]
    end

    test "the settle refused (an unknown account): the application reversed, then the charge refunded; 7 the invoice back",
         ctx do
      invoice!(ctx, "inv-c2")
      before = invoice(ctx, "inv-c2")
      open!(ctx.b, invoice_payment("c2", to: "nope"))
      charged!(ctx, "c2")
      mark = Log.mark()

      assert {:ok,
              %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c2")

      assert %{state: :failed, failure: :unknown_account} = step(ctx.b, "c2", :settle)
      assert %{state: :compensated} = step(ctx.b, "c2", :invoice)
      refund!(ctx, "c2", a)
      assert resume(ctx.b, "c2") == {:ok, %{state: :compensated, wait: nil}}

      # Reverse order by the recorded order of calls.
      assert effects(mark, [:refund, :reverse_payment]) == [:reverse_payment, :refund]

      # 7: the invoice's paid and state are back, and no settle operation exists.
      after_ = invoice(ctx, "inv-c2")
      assert {after_.state, after_.paid} == {before.state, before.paid}
      assert after_.state == :open
      assert operations(ctx) == []
      assert %{"cash" => 0, "receivable" => 0} = balances(ctx)

      # Running resume/3 again after :compensated changes nothing.
      revision = get!(ctx.b, "c2").revision
      mark = Log.mark()
      assert resume(ctx.b, "c2") == {:ok, %{state: :compensated, wait: nil}}
      assert get!(ctx.b, "c2").revision == revision
      assert effects(mark, [:refund, :reverse_payment, :journal, :apply_payment]) == []
      assert Log.piece_calls(self(), mark) == []
      assert_rows!(ctx)
    end
  end

  defp pay_other(ctx, invoice_id, units \\ 100),
    do:
      Invoice.apply_payment(ctx.inv, "T1", %{
        invoice_id: invoice_id,
        payment_ref: "other",
        amount: eur(units)
      })

  # ------------------------------------------------------------ 3

  describe "3 the charge's settlement" do
    for {final, expected} <- [succeeded: :completed, failed: :compensated] do
      test "settled #{final} between get/3 and charge/3: the step reads again", ctx do
        open!(ctx.b, top_up("c3"))

        assert {:ok, %{wait: %{for: :charge_intent}}} = resume(ctx.b, "c3")

        # The host's reconciliation settles the payment after get/3 read it :pending and before
        # charge/3 locks it.
        task = held(ctx.b, "c3", [~r/FOR SHARE/, ~r/transaction_isolation/])

        assert {:ok, %{applied: true}} =
                 PL.apply_event(
                   ctx.lc,
                   "T1",
                   Script.event("ev-1", {:charge, "checkout.c3"}, unquote(final), 100, "ch_1")
                 )

        assert {:ok, %{state: unquote(expected), wait: nil}} = release(task)
        charge = step(ctx.b, "c3", :charge)

        if unquote(final) == :succeeded do
          assert %{
                   state: :succeeded,
                   result: :succeeded,
                   compensation: %{kind: :refund, refund_id: "comp/charge"}
                 } = charge
        else
          assert %{state: :failed, failure: :payment_failed, compensation: nil} = charge
          assert refunds(ctx, "c3") == []
        end

        assert Script.calls(:charge) == []
      end
    end

    test "an unknown settlement waits with nothing registered; a poll success completes", ctx do
      open!(ctx.b, top_up("c3"))
      {pid, :unknown} = charged!(ctx, "c3", {:unknown, :timeout})

      assert {:ok, %{state: :running, wait: %{step: :charge, for: :charge_intent, admission: a}}} =
               resume(ctx.b, "c3")

      assert a.identity |> List.last() == "checkout.c3/charge"
      assert %{state: :started, result: nil, compensation: nil} = step(ctx.b, "c3", :charge)
      assert refunds(ctx, "c3") == []

      Script.script(:poll, [@ok])
      advance(pid, :poll)

      assert {:ok, %{state: :succeeded}} =
               PL.record(ctx.lc, "T1", %{
                 operation: {:charge, "checkout.c3"},
                 attempt: 1,
                 fallback: nil
               })

      assert resume(ctx.b, "c3") == {:ok, %{state: :completed, wait: nil}}
      assert [_] = Script.calls(:charge)
    end

    test "an unknown settlement; a poll failure compensates with no refund", ctx do
      open!(ctx.b, top_up("c3"))
      {pid, :unknown} = charged!(ctx, "c3", {:unknown, :timeout})
      assert {:ok, %{state: :running, wait: %{for: :charge_intent}}} = resume(ctx.b, "c3")

      Script.script(:poll, [{:ok, %{provider_ref: "ch_1", state: :failed}}])
      advance(pid, :poll)

      assert {:ok, %{state: :failed}} =
               PL.record(ctx.lc, "T1", %{
                 operation: {:charge, "checkout.c3"},
                 attempt: 1,
                 fallback: nil
               })

      assert resume(ctx.b, "c3") == {:ok, %{state: :compensated, wait: nil}}
      assert refunds(ctx, "c3") == []
      assert Script.calls(:refund) == []
      assert operations(ctx) == []
    end
  end

  # ------------------------------------------------------------ 4, 5, 6

  test "4 duplicate and out-of-order provider events change nothing in the checkout's result",
       ctx do
    open!(ctx.b, top_up("c4"))
    charged!(ctx, "c4")
    assert {:ok, %{state: :completed}} = resume(ctx.b, "c4")
    before = get!(ctx.b, "c4")

    succeeded = Script.event("ev-1", {:charge, "checkout.c4"}, :succeeded, 100, "ch_1")
    assert {:ok, %{applied: false}} = PL.apply_event(ctx.lc, "T1", succeeded)
    assert {:ok, %{duplicate: true}} = PL.apply_event(ctx.lc, "T1", succeeded)

    assert {:ok, %{applied: false, state: :succeeded}} =
             PL.apply_event(
               ctx.lc,
               "T1",
               Script.event("ev-2", {:charge, "checkout.c4"}, :failed, 100, "ch_1")
             )

    assert {:ok, %{state: :completed, wait: nil}} = resume(ctx.b, "c4")
    assert get!(ctx.b, "c4") == before
    assert %{"wallet:alice" => 100, "float" => -100} = balances(ctx)
  end

  test "5 an approval drift is :approval_mismatch, a definite failure before any intent", ctx do
    open!(ctx.b, top_up("c5", units: 120))
    assert resume(ctx.b, "c5") == {:ok, %{state: :compensated, wait: nil}}

    assert %{failure: :approval_mismatch, steps: [%{step: :charge, state: :failed}]} =
             get!(ctx.b, "c5")

    assert Script.calls(:charge) == []

    assert {:ok, %{payment: %{state: :created}}} =
             PL.get(ctx.lc, "T1", %{payment_id: "checkout.c5"})
  end

  test "5 an existing payment of other terms is never adopted: :conflict or :approval_mismatch",
       ctx do
    # c5a: a succeeded payment under the checkout's ID of other approved terms (10).
    # c5b: a succeeded payment of the checkout's approved terms (100); the checkout asks 120.
    # c5c: the approved terms match; only the requested recipient differs.
    for {id, units} <- [{"c5a", 10}, {"c5b", 100}, {"c5c", 100}] do
      {:ok, :applied} =
        PL.create(ctx.lc, "T1", %{
          payment_id: "checkout." <> id,
          approved: %{amount: eur(units), recipient: "merchant-1"},
          approval_ref: "approval-" <> id
        })

      assert {:ok, %{applied: true, state: :succeeded}} =
               PL.apply_event(
                 ctx.lc,
                 "T1",
                 Script.event("ev-" <> id, {:charge, "checkout." <> id}, :succeeded, units, "ch_1")
               )
    end

    open!(ctx.b, top_up("c5a"))
    open!(ctx.b, top_up("c5b", units: 120))
    open!(ctx.b, %{top_up("c5c") | recipient: "merchant-2"})

    for {id, reason} <- [
          {"c5a", :conflict},
          {"c5b", :approval_mismatch},
          {"c5c", :approval_mismatch}
        ] do
      assert resume(ctx.b, id) == {:ok, %{state: :compensated, wait: nil}}

      assert %{
               failure: ^reason,
               steps: [%{step: :charge, state: :failed, failure: ^reason, compensation: nil}]
             } = get!(ctx.b, id)

      assert refunds(ctx, id) == []
    end

    assert Script.calls(:charge) == []
    assert Script.calls(:refund) == []
    assert operations(ctx) == []
    assert balance(ctx, "wallet:alice") == 0
  end

  test "6 a concurrent host refund: comp/charge takes only the rest, never over-refunded", ctx do
    invoice!(ctx, "inv-c6")
    {:ok, :applied} = pay_other(ctx, "inv-c6")
    open!(ctx.b, invoice_payment("c6"))
    charged!(ctx, "c6")

    # The host refunds 30 under its own refund_id; that refund stays pending.
    assert {:ok, _} =
             PL.refund(ctx.lc, "T1", %{
               payment_id: "checkout.c6",
               refund_id: "host-1",
               amount: eur(30)
             })

    assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
             resume(ctx.b, "c6")

    refund!(ctx, "c6", a)
    assert resume(ctx.b, "c6") == {:ok, %{state: :compensated, wait: nil}}
    assert refunds(ctx, "c6") == [{"comp/charge", 70, :succeeded}, {"host-1", 30, :pending}]

    assert {:ok, %{payment: %{refunded: %{minor_units: 100}, amount: %{minor_units: 100}}}} =
             PL.get(ctx.lc, "T1", %{payment_id: "checkout.c6"})
  end

  # ------------------------------------------------------------ 7 and 11 (sequential)

  test "7 a compensated top-up balances back; 11 without parallel an allowance failure reverses the wallet, then refunds",
       ctx do
    before = balances(ctx)
    Allowance.script(:grant, [{:error, :refused}])
    open!(ctx.b, top_up("c7", grant: "g7"))
    charged!(ctx, "c7")
    mark = Log.mark()

    assert {:ok, %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
             resume(ctx.b, "c7")

    refund!(ctx, "c7", a)
    assert resume(ctx.b, "c7") == {:ok, %{state: :compensated, wait: nil}}

    assert effects(mark, [:journal, :grant, :revoke, :refund]) ==
             [:journal, :grant, :journal, :refund]

    assert %{failure: :refused, steps: [charge, wallet, allowance]} = get!(ctx.b, "c7")
    assert %{state: :compensated} = charge
    assert %{state: :compensated, group: nil} = wallet
    assert %{state: :failed, failure: :refused, compensation: nil} = allowance
    assert balances(ctx) == before

    assert operations(ctx) == [
             ["checkout/c7/c/wallet", "checkout/c7/wallet"],
             ["checkout/c7/wallet", nil]
           ]

    {:ok, %{entries: entries}} =
      Journal.history(ctx.journal, "T1", %{account_id: "wallet:alice", after: nil, limit: 10})

    assert Enum.map(entries, &{&1.operation_id, &1.reverses, &1.amount.minor_units}) == [
             {"checkout/c7/wallet", nil, 100},
             {"checkout/c7/c/wallet", "checkout/c7/wallet", -100}
           ]
  end

  # ------------------------------------------------------------ 8

  describe "8 crash and resume" do
    test "each invoice-payment step after a crash: one effect (:duplicate) and one compensation",
         ctx do
      invoice!(ctx, "inv-c8")
      open!(ctx.b, invoice_payment("c8"))

      # The charge: a crashed run stored its started row; the test performs create/3 itself.
      crash_at!(ctx.b, "c8", [~r/INSERT INTO "[a-z0-9_]+"\.elzoo_payment_payments/])
      assert %{state: :started} = step(ctx.b, "c8", :charge)

      {:ok, :applied} =
        PL.create(ctx.lc, "T1", %{
          payment_id: "checkout.c8",
          approved: %{amount: eur(100), recipient: "merchant-1"},
          approval_ref: "approval-c8"
        })

      charged!(ctx, "c8")

      # The invoice application.
      crash_at!(ctx.b, "c8", [~r/FROM "[a-z0-9_]+"\.elzoo_invoices WHERE/])
      assert %{state: :started} = step(ctx.b, "c8", :invoice)

      {:ok, :applied} =
        Invoice.apply_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c8",
          payment_ref: "checkout/c8",
          amount: eur(100)
        })

      # The settle post, with the Contract's reason constant.
      crash_at!(ctx.b, "c8", [~r/INSERT INTO "[a-z0-9_]+"\.elzoo_journal_operations/])
      assert %{state: :started} = step(ctx.b, "c8", :settle)
      assert_rows!(ctx)

      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", %{
          operation_id: "checkout/c8/settle",
          actor_ref: "svc:checkout",
          reason: "elzoo.ledger-checkout settle",
          postings: [
            %{account_id: "cash", amount: eur(100)},
            %{account_id: "receivable", amount: eur(-100)}
          ]
        })

      assert resume(ctx.b, "c8") == {:ok, %{state: :completed, wait: nil}}

      assert [
               %{state: :succeeded, result: :succeeded, compensation: %{kind: :refund}},
               %{state: :succeeded, result: :duplicate, compensation: %{kind: :reverse_payment}},
               %{state: :succeeded, result: :duplicate, compensation: %{kind: :reverse}}
             ] = get!(ctx.b, "c8").steps

      assert [_] = Script.calls(:charge)
      assert applications(ctx) == [["inv-c8", "checkout/c8"]]
      assert operations(ctx) == [["checkout/c8/settle", nil]]
      assert %{"cash" => 100} = balances(ctx)
      assert_rows!(ctx)
    end

    test "the wallet post after a crash, then a resume killed inside the grant Need holding the lock",
         ctx do
      open!(ctx.b, top_up("c8", grant: "g8"))
      charged!(ctx, "c8")

      crash_at!(ctx.b, "c8", [~r/INSERT INTO "[a-z0-9_]+"\.elzoo_journal_operations/])

      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", %{
          operation_id: "checkout/c8/wallet",
          actor_ref: "svc:checkout",
          reason: "elzoo.ledger-checkout wallet",
          postings: [
            %{account_id: "wallet:alice", amount: eur(100)},
            %{account_id: "float", amount: eur(-100)}
          ]
        })

      # The grant Need decides the grant, then the resuming process is killed in it.
      Allowance.script(:grant, [:kill])
      short = %{ctx.b | lease_ms: 150}
      pid = spawn(fn -> resume(short, "c8") end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      assert Harness.advisory_locks() == 0
      await_lease_free!(ctx.p, "c8")
      assert %{state: :started} = step(ctx.b, "c8", :allowance)
      assert %{state: :succeeded, result: :duplicate} = step(ctx.b, "c8", :wallet)

      assert resume(ctx.b, "c8") == {:ok, %{state: :completed, wait: nil}}

      assert %{state: :succeeded, result: :granted, compensation: %{kind: :revoke, grant_id: "g8"}} =
               step(ctx.b, "c8", :allowance)

      assert Agent.get(Allowance, & &1.decided) == %{"g8" => :granted}
      assert operations(ctx) == [["checkout/c8/wallet", nil]]
      assert %{"wallet:alice" => 100} = balances(ctx)
      assert_rows!(ctx)
    end

    test "a crash between two recordings leaves every result with its compensation", ctx do
      open!(ctx.b, top_up("c8"))
      charged!(ctx, "c8")

      # Killed at the second step recording of the pass: the charge's, then the wallet's.
      crash_at!(ctx.b, "c8", [@steps_update, @steps_update])
      assert_rows!(ctx)
      assert %{state: :succeeded, compensation: %{kind: :refund}} = step(ctx.b, "c8", :charge)
      assert %{state: :started} = step(ctx.b, "c8", :wallet)

      assert resume(ctx.b, "c8") == {:ok, %{state: :completed, wait: nil}}
      assert %{result: :duplicate, compensation: %{kind: :reverse}} = step(ctx.b, "c8", :wallet)
      assert operations(ctx) == [["checkout/c8/wallet", nil]]
      assert_rows!(ctx)
    end

    test "an :unavailable that committed then the journal's :isolation records nothing", ctx do
      {:ok, b} =
        binding(AppRepo, ctx.p, ctx.lc, ctx.inv, Journal.new(repo: FaultRepo, prefix: ctx.p))

      open!(b, top_up("c8"))
      charged!(%{ctx | b: b}, "c8")

      Faults.script(FaultRepo, [:raise_after])

      assert {:ok, %{state: :running, wait: %{step: :wallet, for: :retry, admission: nil}}} =
               resume(b, "c8")

      assert operations(ctx) == [["checkout/c8/wallet", nil]]
      assert %{state: :started, result: nil} = step(b, "c8", :wallet)

      Harness.q!(FaultRepo, "SET default_transaction_isolation = 'repeatable read'")
      assert resume(b, "c8") == {:error, :isolation}
      assert %{state: :started, result: nil, failure: nil} = step(b, "c8", :wallet)
      assert get!(b, "c8").state == :running

      Harness.q!(FaultRepo, "SET default_transaction_isolation = 'read committed'")
      assert resume(b, "c8") == {:ok, %{state: :completed, wait: nil}}
      assert %{state: :succeeded, result: :duplicate} = step(b, "c8", :wallet)
      assert %{"wallet:alice" => 100} = balances(ctx)
    end

    test "a Need longer than the Repo's :timeout keeps the lease without holding a DB connection: a second resume/3 is :busy",
         ctx do
      {:ok, b} = binding(ShortRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal)
      open!(ctx.b, top_up("c8", grant: "g8"))
      charged!(ctx, "c8")
      Allowance.script(:grant, [{:sleep, 1_200}])

      task = Task.async(fn -> resume(b, "c8") end)
      Harness.await!(fn -> Enum.any?(Log.entries(), &match?({:grant, _, _}, &1)) end)
      Process.sleep(600)
      assert Harness.advisory_locks() == 0

      assert {:ok, %{state: :running, wait: %{step: :allowance, for: :busy, admission: nil}}} =
               resume(b, "c8")

      assert Task.await(task) == {:ok, %{state: :completed, wait: nil}}
      assert [{:grant, _, _}] = for({:grant, _, _} = e <- Log.entries(), do: e)
    end

    test "a slow Need on a pool_size: 1 Repo holds zero DB connections and does not starve other checkouts",
         ctx do
      {:ok, one} = binding(FaultRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal)
      open!(one, top_up("c-slow", grant: "g-slow"))
      charged!(%{ctx | b: one}, "c-slow")
      open!(one, top_up("c-fast"))
      charged!(%{ctx | b: one}, "c-fast")
      Allowance.script(:grant, [{:sleep, 500}])

      slow = Task.async(fn -> resume(one, "c-slow") end)
      Harness.await!(fn -> Enum.any?(Log.entries(), &match?({:grant, _, _}, &1)) end)
      assert Harness.advisory_locks() == 0

      # While c-slow sleeps inside allowance.grant, c-fast completes on the SAME 1-connection Repo.
      t0 = System.monotonic_time(:millisecond)
      assert resume(one, "c-fast") == {:ok, %{state: :completed, wait: nil}}
      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed < 350

      assert Task.await(slow, 5_000) == {:ok, %{state: :completed, wait: nil}}
      assert Harness.advisory_locks() == 0
    end

    test "a stale lease holder that wakes up after lease expiry is fenced and cannot overwrite state",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up("c-fence", grant: "g-fence"))
      charged!(%{ctx | b: short}, "c-fence")
      Allowance.script(:grant, [{:sleep, 400}, :ok])

      stale = Task.async(fn -> resume(short, "c-fence") end)
      Harness.await!(fn -> Enum.any?(Log.entries(), &match?({:grant, _, _}, &1)) end)

      # Wait for the 150ms lease to expire while holder 1 is still sleeping inside allowance.grant.
      await_lease_free!(ctx.p, "c-fence")

      # Holder 2 acquires the expired lease and completes the checkout cleanly.
      assert resume(ctx.b, "c-fence") == {:ok, %{state: :completed, wait: nil}}

      # Holder 1 wakes up and its attempt to record is fenced by lease_token.
      assert Task.await(stale, 5_000) == {:error, :unavailable}
      assert get!(ctx.b, "c-fence").state == :completed
      assert_rows!(ctx)
    end

    test "a stale holder paused after start does not apply a refunded payment to a reopened invoice",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      invoice!(ctx, "inv-c-stale-pre")
      {:ok, :applied} = pay_other(ctx, "inv-c-stale-pre")
      open!(short, invoice_payment("c-stale-pre"))
      charged!(%{ctx | b: short}, "c-stale-pre")

      # Pause stale holder right after start/5 commits the :invoice step row,
      # before verify_step_lease and Invoice.apply_payment.
      stale = held(short, "c-stale-pre", [@steps_insert, "commit"])
      await_lease_free!(ctx.p, "c-stale-pre")

      # Replacement acquires expired lease, sees {:state, :paid}, and refunds charge.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-stale-pre")

      refund!(ctx, "c-stale-pre", a)
      assert resume(ctx.b, "c-stale-pre") == {:ok, %{state: :compensated, wait: nil}}

      # Host reverses the other payment, reopening the invoice.
      {:ok, :applied} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-stale-pre",
          reversal_id: "host-rev-pre",
          payment_ref: "other",
          amount: :remaining
        })

      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-stale-pre")

      # Stale holder wakes up: pre-step lease verification rejects it before calling apply_payment.
      assert release(stale) == {:error, :unavailable}
      assert get!(ctx.b, "c-stale-pre").state == :compensated
      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-stale-pre")
      assert applications(ctx) == [["inv-c-stale-pre", "other"]]
      assert_rows!(ctx)
    end

    test "a stale holder whose late invoice application runs after replacement compensation records it and reopens the compensation; the next resume/3 reverses it",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      invoice!(ctx, "inv-c-stale-post")
      {:ok, :applied} = pay_other(ctx, "inv-c-stale-post")
      open!(short, invoice_payment("c-stale-post"))
      charged!(%{ctx | b: short}, "c-stale-post")

      # Pause stale holder right after verify_step_lease commits for :invoice (2nd @steps_insert),
      # immediately before Invoice.apply_payment enters PostgreSQL.
      stale = held(short, "c-stale-post", [@steps_insert, @steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-post")

      # Replacement acquires expired lease, sees {:state, :paid}, and refunds charge.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-stale-post")

      refund!(ctx, "c-stale-post", a)

      # A second resume/3 entered the invoice step, so the checkout waits for its confirming
      # check; that check finds no application of the checkout and ends the compensation.
      quick = %{ctx.b | lease_ms: 300}
      assert resume(quick, "c-stale-post") == confirm_wait(:invoice, 300)
      await_lease_free!(ctx.p, "c-stale-post")
      assert resume(quick, "c-stale-post") == {:ok, %{state: :compensated, wait: nil}}

      # Host reverses the other payment, reopening the invoice.
      {:ok, :applied} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-stale-post",
          reversal_id: "host-rev-post",
          payment_ref: "other",
          amount: :remaining
        })

      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-stale-post")

      # Stale holder wakes up, calls apply_payment, gets {:error, :unavailable} on record,
      # observes the :failed step on the :compensated checkout, and records its late payment
      # in one write that reopens the compensation. It reverses nothing itself.
      mark = Log.mark()
      assert release(stale) == {:error, :unavailable}
      assert effects(mark, [:apply_payment, :reverse_payment]) == [:apply_payment]
      assert ["inv-c-stale-post", "checkout/c-stale-post"] in applications(ctx)
      assert get!(ctx.b, "c-stale-post").state == :compensating
      assert %{state: :succeeded, result: :applied} = step(ctx.b, "c-stale-post", :invoice)
      assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c-stale-post")
      assert {:ok, %{checkout_ids: ["c-stale-post"]}} = list(ctx.b, :open)

      # The next resume/3 reverses it with the lease.
      assert resume(ctx.b, "c-stale-post") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :compensated} = step(ctx.b, "c-stale-post", :invoice)
      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-stale-post")
      assert_rows!(ctx)
    end

    test "a stale :charge holder waking after a failed wallet reversal (:needs_operator) does not open an unrecorded refund",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      Allowance.script(:grant, [:unavailable, {:error, :refused}])
      open!(short, top_up("c-stale-op", grant: "g-stale-op"))
      charged!(%{ctx | b: short}, "c-stale-op")

      # Pause stale holder right after verify_step_lease commits for :charge,
      # before perform(:charge) reads the succeeded payment and attempts to record it.
      stale = held(short, "c-stale-op", [@steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-op")

      # Replacement records :charge :succeeded and :wallet :succeeded, then pauses at :allowance.
      assert {:ok, %{state: :running, wait: %{step: :allowance, for: :retry, admission: nil}}} =
               resume(ctx.b, "c-stale-op")

      # Spend the credited wallet funds so wallet reversal fails and stops checkout for an operator.
      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", %{
          operation_id: "spend-stale-op",
          actor_ref: "svc:shop",
          reason: "spend",
          postings: [
            %{account_id: "wallet:alice", amount: eur(-60)},
            %{account_id: "shop", amount: eur(60)}
          ]
        })

      assert resume(ctx.b, "c-stale-op") == {:ok, %{state: :needs_operator, wait: nil}}
      assert refunds(ctx, "c-stale-op") == []

      # Stale :charge holder wakes up and is fenced on record; because :charge is :succeeded
      # (not :failed), reconcile_stale_effect must NOT open a refund behind the operator's back.
      assert release(stale) == {:error, :unavailable}

      assert %{state: :needs_operator, steps: [charge, wallet, allowance]} =
               get!(ctx.b, "c-stale-op")

      assert %{step: :charge, state: :succeeded} = charge
      assert %{step: :wallet, state: :compensation_failed} = wallet
      assert %{step: :allowance, state: :failed} = allowance
      assert refunds(ctx, "c-stale-op") == []
      assert_rows!(ctx)
    end

    test "a stale holder whose late invoice application succeeds while replacement holds a refusal before recording :failed is recorded durably and never escapes compensation",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      invoice!(ctx, "inv-c-stale-race")
      {:ok, :applied} = pay_other(ctx, "inv-c-stale-race")
      open!(short, invoice_payment("c-stale-race"))
      charged!(%{ctx | b: short}, "c-stale-race")

      # Pause stale holder right after verify_step_lease commits for :invoice (2nd @steps_insert).
      stale = held(short, "c-stale-race", [@steps_insert, @steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-race")

      # Pause replacement immediately after Invoice.apply_payment sees {:state, :paid} refusal
      # and rolls back its read transaction, before record/6 runs to write :failed.
      replacement = held(ctx.b, "c-stale-race", ["elzoo_invoices", "rollback"])

      assert %{
               state: :running,
               steps: [%{step: :charge, state: :succeeded}, %{step: :invoice, state: :started}]
             } = get!(ctx.b, "c-stale-race")

      # Host reverses the other payment, reopening the invoice.
      {:ok, :applied} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-stale-race",
          reversal_id: "host-rev-race",
          payment_ref: "other",
          amount: :remaining
        })

      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-stale-race")

      # Stale holder applies the checkout payment while :invoice is still :started,
      # gets {:error, :unavailable}, and durably records :invoice :succeeded under FOR UPDATE.
      assert release(stale) == {:error, :unavailable}
      assert ["inv-c-stale-race", "checkout/c-stale-race"] in applications(ctx)
      assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c-stale-race")

      # Replacement resumes into record/6, sees :already_succeeded, reloads, and completes :settle.
      assert release(replacement) == {:ok, %{state: :completed, wait: nil}}
      assert %{state: :completed} = get!(ctx.b, "c-stale-race")
      assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c-stale-race")
      assert refunds(ctx, "c-stale-race") == []
      assert_rows!(ctx)
    end

    test "a stale holder whose late invoice application succeeds during :compensating is reversed by backward/5 before :compensated",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      invoice!(ctx, "inv-c-stale-comp")
      {:ok, :applied} = pay_other(ctx, "inv-c-stale-comp")
      open!(short, invoice_payment("c-stale-comp"))
      charged!(%{ctx | b: short}, "c-stale-comp")

      stale = held(short, "c-stale-comp", [@steps_insert, @steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-comp")

      # Replacement records :invoice :failed, moves to :compensating, and starts charge refund.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-stale-comp")

      {:ok, :applied} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-stale-comp",
          reversal_id: "host-rev-comp",
          payment_ref: "other",
          amount: :remaining
        })

      # Stale holder applies the checkout payment while checkout is :compensating and :invoice is :failed.
      assert release(stale) == {:error, :unavailable}
      assert ["inv-c-stale-comp", "checkout/c-stale-comp"] in applications(ctx)
      assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c-stale-comp")

      # Completing the refund and resuming must reverse the stale invoice payment before :compensated.
      refund!(ctx, "c-stale-comp", a)
      assert resume(ctx.b, "c-stale-comp") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-stale-comp")
      assert_rows!(ctx)
    end

    test "a stale wallet post that lands after the checkout is :compensated is recorded with the checkout reopened, and reversed by the next resume/3",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up("c-stale-wallet", to: "wallet:bob"))
      charged!(%{ctx | b: short}, "c-stale-wallet")

      # Hold the stale holder right after verify_step_lease commits for :wallet, before the post.
      stale = held(short, "c-stale-wallet", [@steps_insert, @steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-wallet")

      # The replacement's post names no open account (:unknown_account): the charge is refunded.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-stale-wallet")

      refund!(ctx, "c-stale-wallet", a)

      # The confirming check after the stored delay finds no operation: :compensated. The
      # stale post below commits after that check.
      quick = %{ctx.b | lease_ms: 300}
      assert resume(quick, "c-stale-wallet") == confirm_wait(:wallet, 300)
      await_lease_free!(ctx.p, "c-stale-wallet")
      assert resume(quick, "c-stale-wallet") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :failed, failure: :unknown_account} = step(ctx.b, "c-stale-wallet", :wallet)
      revision = get!(ctx.b, "c-stale-wallet").revision

      # The account opens; the stale post applies, its record is fenced, and the late effect is
      # recorded on its step in one write that reopens the compensation. The holder reverses
      # nothing; the next resume/3 does, with the lease.
      {:ok, :applied} =
        Journal.open_account(ctx.journal, "T1", %{
          account_id: "wallet:bob",
          currency: eur_currency(),
          allow_negative: false
        })

      assert release(stale) == {:error, :unavailable}

      assert %{state: :compensating, failure: :unknown_account, revision: after_revision} =
               get!(ctx.b, "c-stale-wallet")

      assert after_revision == revision + 1
      assert operations(ctx) == [["checkout/c-stale-wallet/wallet", nil]]
      assert balance(ctx, "wallet:bob") == 100

      assert %{state: :succeeded, result: :applied, compensation: %{kind: :reverse}} =
               step(ctx.b, "c-stale-wallet", :wallet)

      assert {:ok, %{checkout_ids: ["c-stale-wallet"]}} = list(ctx.b, :open)
      assert resume(ctx.b, "c-stale-wallet") == {:ok, %{state: :compensated, wait: nil}}

      assert %{
               state: :compensated,
               result: :applied,
               failure: nil,
               compensation: %{
                 kind: :reverse,
                 operation_id: "checkout/c-stale-wallet/c/wallet",
                 reverses: "checkout/c-stale-wallet/wallet"
               }
             } = step(ctx.b, "c-stale-wallet", :wallet)

      assert ["checkout/c-stale-wallet/c/wallet", "checkout/c-stale-wallet/wallet"] in operations(
               ctx
             )

      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}
      settled = get!(ctx.b, "c-stale-wallet").revision
      assert resume(ctx.b, "c-stale-wallet") == {:ok, %{state: :compensated, wait: nil}}
      assert get!(ctx.b, "c-stale-wallet").revision == settled
      assert_rows!(ctx)
    end

    test "a stale wallet post whose holder dies at the commit: the checkout stays listed, busy until the stored lease runs out, then the confirming resume/3 proves the credit its own and the normal compensation reverses it",
         ctx do
      {stale, quick} = late_wallet!(ctx, "c-late-dead", 1_500)
      commit_and_die!(stale)

      # The holder is dead and reconciled nothing: the credit is in the wallet, the step failed.
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {100, -100}
      assert [["checkout/c-late-dead/wallet", nil]] = operations(ctx)
      assert %{state: :compensating, revision: revision} = get!(ctx.b, "c-late-dead")
      assert %{state: :failed, failure: :unknown_account} = step(ctx.b, "c-late-dead", :wallet)
      assert list(ctx.b, :open) == {:ok, %{checkout_ids: ["c-late-dead"], more: false}}

      # A resume/3 right after the first pass does not count: it is busy and calls nothing.
      mark = Log.mark()

      assert resume(quick, "c-late-dead") ==
               {:ok, %{state: :compensating, wait: %{step: :wallet, for: :busy, admission: nil}}}

      assert Log.piece_calls(self(), mark) == []
      assert get!(ctx.b, "c-late-dead").revision == revision
      assert balance(ctx, "wallet:bob") == 100

      # After the stored lease_until_ms the confirming check reads the operation, finds the
      # checkout's own request and records the step succeeded; backward/5 reverses it.
      await_lease_free!(ctx.p, "c-late-dead")
      assert resume(quick, "c-late-dead") == {:ok, %{state: :compensated, wait: nil}}
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}

      assert %{
               state: :compensated,
               result: :applied,
               failure: nil,
               compensation: %{
                 kind: :reverse,
                 operation_id: "checkout/c-late-dead/c/wallet",
                 reverses: "checkout/c-late-dead/wallet"
               }
             } = step(ctx.b, "c-late-dead", :wallet)

      assert %{state: :compensated, failure: :unknown_account} = get!(ctx.b, "c-late-dead")

      assert operations(ctx) == [
               ["checkout/c-late-dead/c/wallet", "checkout/c-late-dead/wallet"],
               ["checkout/c-late-dead/wallet", nil]
             ]

      assert list(ctx.b, :open) == {:ok, %{checkout_ids: [], more: false}}

      # A :compensated checkout is final: a further resume/3 calls no Piece and writes nothing.
      after_revision = get!(ctx.b, "c-late-dead").revision
      mark = Log.mark()
      assert resume(quick, "c-late-dead") == {:ok, %{state: :compensated, wait: nil}}
      assert Log.piece_calls(self(), mark) == []
      assert get!(ctx.b, "c-late-dead").revision == after_revision
      assert_rows!(ctx)
    end

    test "a stale invoice application whose holder dies at the commit is proved the checkout's own by the confirming resume/3 and reversed",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      quick = %{ctx.b | lease_ms: 400}
      invoice!(ctx, "inv-c-late-inv")
      {:ok, :applied} = pay_other(ctx, "inv-c-late-inv")
      open!(short, invoice_payment("c-late-inv"))
      charged!(%{ctx | b: short}, "c-late-inv")

      # Held right after verify_step_lease commits for :invoice, before the application.
      stale =
        held_unlinked(short, "c-late-inv", [@steps_insert, @steps_insert, "commit", "commit"])

      await_lease_free!(ctx.p, "c-late-inv")

      # The replacement is refused (the invoice is paid by another payment) and refunds.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(quick, "c-late-inv")

      refund!(ctx, "c-late-inv", a)
      assert resume(quick, "c-late-inv") == confirm_wait(:invoice, 400)
      assert %{state: :failed, failure: {:state, :paid}} = step(ctx.b, "c-late-inv", :invoice)

      # The host takes the other payment back; the stale application commits and its holder dies.
      {:ok, _} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-late-inv",
          reversal_id: "rev-other",
          payment_ref: "other",
          amount: :remaining
        })

      commit_and_die!(stale, ~r/INSERT INTO "[a-z0-9_]+"\.elzoo_invoice_applications/)
      assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c-late-inv")
      assert %{state: :failed} = step(ctx.b, "c-late-inv", :invoice)

      await_lease_free!(ctx.p, "c-late-inv")
      mark = Log.mark()
      assert resume(quick, "c-late-inv") == {:ok, %{state: :compensated, wait: nil}}

      assert effects(mark, [:reverse_payment, :apply_payment, :refund, :journal]) == [
               :reverse_payment
             ]

      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-late-inv")

      assert %{
               state: :compensated,
               result: :applied,
               compensation: %{
                 kind: :reverse_payment,
                 reversal_id: "checkout/c-late-inv/c/invoice",
                 payment_ref: "checkout/c-late-inv"
               }
             } = step(ctx.b, "c-late-inv", :invoice)

      assert operations(ctx) == []
      assert_rows!(ctx)
    end

    test "an application of another amount under the checkout's payment_ref is not the checkout's: nothing is reversed",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      quick = %{ctx.b | lease_ms: 400}
      invoice!(ctx, "inv-c-late-inv2")
      {:ok, :applied} = pay_other(ctx, "inv-c-late-inv2")
      open!(short, invoice_payment("c-late-inv2"))
      charged!(%{ctx | b: short}, "c-late-inv2")

      stale =
        held_unlinked(short, "c-late-inv2", [@steps_insert, @steps_insert, "commit", "commit"])

      await_lease_free!(ctx.p, "c-late-inv2")

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(quick, "c-late-inv2")

      refund!(ctx, "c-late-inv2", a)
      assert resume(quick, "c-late-inv2") == confirm_wait(:invoice, 400)
      Process.exit(stale, :kill)

      # Later the host applies 40 under the same payment_ref: another request.
      {:ok, _} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-late-inv2",
          reversal_id: "rev-other",
          payment_ref: "other",
          amount: :remaining
        })

      {:ok, :applied} =
        Invoice.apply_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c-late-inv2",
          payment_ref: "checkout/c-late-inv2",
          amount: eur(40)
        })

      await_lease_free!(ctx.p, "c-late-inv2")
      mark = Log.mark()
      assert resume(quick, "c-late-inv2") == {:ok, %{state: :compensated, wait: nil}}
      assert effects(mark, [:reverse_payment, :apply_payment, :refund, :journal]) == []
      assert %{state: :failed, result: nil} = step(ctx.b, "c-late-inv2", :invoice)
      assert %{state: :open, paid: %{minor_units: 40}} = invoice(ctx, "inv-c-late-inv2")
    end

    test "a stale settle post whose holder dies at the commit is proved the checkout's own by the confirming resume/3 and reversed",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      quick = %{ctx.b | lease_ms: 400}
      invoice!(ctx, "inv-c-late-settle")
      open!(short, invoice_payment("c-late-settle", to: "nope"))
      charged!(%{ctx | b: short}, "c-late-settle")

      # Held right after verify_step_lease commits for :settle, before the journal post.
      stale =
        held_unlinked(short, "c-late-settle", [
          @steps_insert,
          @steps_insert,
          @steps_insert,
          "commit",
          "commit"
        ])

      assert %{state: :succeeded} = step(ctx.b, "c-late-settle", :invoice)
      await_lease_free!(ctx.p, "c-late-settle")

      # The replacement's post names no open account: the application reversed, the charge refunded.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(quick, "c-late-settle")

      refund!(ctx, "c-late-settle", a)
      assert resume(quick, "c-late-settle") == confirm_wait(:settle, 400)
      assert %{state: :failed, failure: :unknown_account} = step(ctx.b, "c-late-settle", :settle)

      {:ok, :applied} =
        Journal.open_account(ctx.journal, "T1", %{
          account_id: "nope",
          currency: eur_currency(),
          allow_negative: true
        })

      commit_and_die!(stale)
      assert [["checkout/c-late-settle/settle", nil]] = operations(ctx)
      assert balance(ctx, "receivable") == -100

      await_lease_free!(ctx.p, "c-late-settle")
      assert resume(quick, "c-late-settle") == {:ok, %{state: :compensated, wait: nil}}
      assert %{"receivable" => 0} = balances(ctx)
      assert {:ok, %{minor_units: 0}} = Journal.balance(ctx.journal, "T1", "nope")

      assert %{state: :compensated, result: :applied, compensation: %{kind: :reverse}} =
               step(ctx.b, "c-late-settle", :settle)

      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c-late-settle")
      assert_rows!(ctx)
    end

    test "a stale wallet post that commits while the replacement holds its refusal, its holder dead at the commit, is reversed after the confirming check",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      quick = %{ctx.b | lease_ms: 400}
      open!(short, top_up("c-late-mirror", to: "wallet:bob"))
      charged!(%{ctx | b: short}, "c-late-mirror")
      stale = held_unlinked(short, "c-late-mirror", @before_wallet_post)
      await_lease_free!(ctx.p, "c-late-mirror")

      # The replacement is held with the journal's refusal (:unknown_account) not yet recorded.
      replacement = held(ctx.b, "c-late-mirror", [@journal_insert, "rollback"])
      assert %{state: :started} = step(ctx.b, "c-late-mirror", :wallet)
      open_bob!(ctx)

      # The stale post commits and its holder dies before it reconciles anything.
      commit_and_die!(stale)
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {100, -100}

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               release(replacement)

      assert %{state: :failed, failure: :unknown_account} = step(ctx.b, "c-late-mirror", :wallet)
      refund!(ctx, "c-late-mirror", a)
      assert resume(quick, "c-late-mirror") == confirm_wait(:wallet, 400)
      assert balance(ctx, "wallet:bob") == 100

      await_lease_free!(ctx.p, "c-late-mirror")
      assert resume(quick, "c-late-mirror") == {:ok, %{state: :compensated, wait: nil}}
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}

      assert %{state: :compensated, result: :applied, compensation: %{kind: :reverse}} =
               step(ctx.b, "c-late-mirror", :wallet)

      assert refunds(ctx, "c-late-mirror") == [{"comp/charge", 100, :succeeded}]
      assert_rows!(ctx)
    end

    test "a stale wallet post whose live holder returns during the delay before the confirming check is recorded :succeeded by that holder and compensated by the next resume/3",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      quick = %{ctx.b | lease_ms: 400}
      open!(short, top_up("c-late-alive", to: "wallet:bob"))
      charged!(%{ctx | b: short}, "c-late-alive")
      stale = held(short, "c-late-alive", @before_wallet_post)
      await_lease_free!(ctx.p, "c-late-alive")

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(quick, "c-late-alive")

      refund!(ctx, "c-late-alive", a)
      assert resume(quick, "c-late-alive") == confirm_wait(:wallet, 400)
      open_bob!(ctx)

      # The stale post commits; its holder's record is fenced, and under the row lock it finds
      # the checkout :compensating with the step failed: it records the effect and moves nothing.
      mark = Log.mark()
      assert release(stale) == {:error, :unavailable}
      assert effects(mark, [:journal]) == [:journal]

      assert %{state: :succeeded, result: :applied, failure: nil} =
               step(ctx.b, "c-late-alive", :wallet)

      assert %{state: :compensating} = get!(ctx.b, "c-late-alive")
      assert balance(ctx, "wallet:bob") == 100

      await_lease_free!(ctx.p, "c-late-alive")
      assert resume(quick, "c-late-alive") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :compensated, result: :applied} = step(ctx.b, "c-late-alive", :wallet)
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}
      assert_rows!(ctx)
    end

    test "a late wallet credit already spent when the confirming check proves it stops the checkout :needs_operator and listed",
         ctx do
      {stale, quick} = late_wallet!(ctx, "c-late-spent")
      commit_and_die!(stale)

      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", transfer("spend-late", [{"wallet:bob", -60}, {"shop", 60}]))

      await_lease_free!(ctx.p, "c-late-spent")
      assert resume(quick, "c-late-spent") == {:ok, %{state: :needs_operator, wait: nil}}

      assert %{
               state: :compensation_failed,
               result: :applied,
               failure: :insufficient_funds,
               compensation: %{kind: :reverse, reverses: "checkout/c-late-spent/wallet"}
             } = step(ctx.b, "c-late-spent", :wallet)

      assert list(ctx.b, :needs_operator) ==
               {:ok, %{checkout_ids: ["c-late-spent"], more: false}}

      assert balance(ctx, "wallet:bob") == 40
      assert_rows!(ctx)
    end

    # Review of d48cd898, blocker 1: the first failure cannot establish that a later operation
    # under the step's key is the checkout's. Each request below differs from the wallet post
    # in one part of it.
    for {name, pairs, opts} <- [
          {"other accounts", [{"cash", 7}, {"shop", -7}], []},
          {"another amount", [{"wallet:bob", 99}, {"float", -99}],
           [actor: "svc:checkout", reason: "elzoo.ledger-checkout wallet"]},
          {"another reason", [{"wallet:bob", 100}, {"float", -100}], [actor: "svc:checkout"]},
          {"another actor", [{"wallet:bob", 100}, {"float", -100}],
           [reason: "elzoo.ledger-checkout wallet"]},
          {"a third posting", [{"wallet:bob", 100}, {"float", -107}, {"cash", 7}],
           [actor: "svc:checkout", reason: "elzoo.ledger-checkout wallet"]}
        ] do
      test "an operation of another request (#{name}) posted under the wallet key after the refusal is never reversed",
           ctx do
        id = "c-late-foreign-#{:erlang.phash2(unquote(name))}"
        {stale, quick} = late_wallet!(ctx, id)
        Process.exit(stale, :kill)
        foreign = transfer("checkout/#{id}/wallet", unquote(pairs), unquote(opts))
        {:ok, :applied} = Journal.post(ctx.journal, "T1", foreign)
        before = balances(ctx)
        bob = balance(ctx, "wallet:bob")

        await_lease_free!(ctx.p, id)
        mark = Log.mark()
        assert resume(quick, id) == {:ok, %{state: :compensated, wait: nil}}

        # One read, no write to any Piece: nothing recorded on the step, nothing moved.
        assert effects(mark, [:journal, :refund, :reverse_payment, :apply_payment]) == []

        assert %{state: :failed, failure: :unknown_account, result: nil, compensation: nil} =
                 step(ctx.b, id, :wallet)

        assert operations(ctx) == [["checkout/#{id}/wallet", nil]]
        assert balances(ctx) == before
        assert balance(ctx, "wallet:bob") == bob
        assert list(ctx.b, :needs_operator) == {:ok, %{checkout_ids: [], more: false}}
      end
    end

    test "a step that failed :conflict has its key held by another request: no confirming check, :compensated at once and no Piece read",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up("c-late-conflict"))
      charged!(%{ctx | b: short}, "c-late-conflict")
      stale = held_unlinked(short, "c-late-conflict", @before_wallet_post)
      await_lease_free!(ctx.p, "c-late-conflict")

      {:ok, :applied} =
        Journal.post(
          ctx.journal,
          "T1",
          transfer("checkout/c-late-conflict/wallet", [{"cash", 7}, {"shop", -7}])
        )

      # The replacement enters the started step a second time and is refused :conflict.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-late-conflict")

      assert %{state: :failed, failure: :conflict} = step(ctx.b, "c-late-conflict", :wallet)
      refund!(ctx, "c-late-conflict", a)
      mark = Log.mark()
      assert resume(ctx.b, "c-late-conflict") == {:ok, %{state: :compensated, wait: nil}}
      assert effects(mark, [:journal]) == []
      refute Enum.any?(Log.entries() |> Enum.drop(mark), &match?({:query, _, "SELECT o." <> _}, &1))

      Process.exit(stale, :kill)
      assert operations(ctx) == [["checkout/c-late-conflict/wallet", nil]]
      assert %{"cash" => 7, "shop" => -7, "wallet:alice" => 0, "float" => 0} = balances(ctx)
    end

    test "review blocker 1 as reproduced: no second resume/3 entered the step, an unrelated transfer under the wallet key after :compensated is untouched and no Piece is called",
         ctx do
      open!(ctx.b, top_up("c-late-plain", to: "wallet:bob"))
      charged!(ctx, "c-late-plain")

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-late-plain")

      refund!(ctx, "c-late-plain", a)
      # Started and refused by one holder: stored data proves that no other call exists.
      assert resume(ctx.b, "c-late-plain") == {:ok, %{state: :compensated, wait: nil}}

      {:ok, :applied} =
        Journal.post(
          ctx.journal,
          "T1",
          transfer("checkout/c-late-plain/wallet", [{"cash", 7}, {"shop", -7}])
        )

      mark = Log.mark()
      assert resume(ctx.b, "c-late-plain") == {:ok, %{state: :compensated, wait: nil}}
      assert Log.piece_calls(self(), mark) == []
      assert operations(ctx) == [["checkout/c-late-plain/wallet", nil]]
      assert %{"cash" => 7, "shop" => -7} = balances(ctx)
    end

    test "review blocker 1: an operation under the reversal key alone proves no forward effect: no :needs_operator, no recorded result",
         ctx do
      {stale, quick} = late_wallet!(ctx, "c-late-revkey")
      Process.exit(stale, :kill)

      {:ok, :applied} =
        Journal.post(
          ctx.journal,
          "T1",
          transfer("checkout/c-late-revkey/c/wallet", [{"cash", 7}, {"shop", -7}])
        )

      await_lease_free!(ctx.p, "c-late-revkey")
      mark = Log.mark()
      assert resume(quick, "c-late-revkey") == {:ok, %{state: :compensated, wait: nil}}
      assert effects(mark, [:journal]) == []

      assert %{state: :failed, failure: :unknown_account, result: nil, compensation: nil} =
               step(ctx.b, "c-late-revkey", :wallet)

      assert list(ctx.b, :needs_operator) == {:ok, %{checkout_ids: [], more: false}}
      assert operations(ctx) == [["checkout/c-late-revkey/c/wallet", nil]]
      assert %{"cash" => 7, "shop" => -7} = balances(ctx)
    end

    test "review blocker 2: a resume/3 paused after it loaded the checkout, its lease expired and a replacement at :needs_operator, moves no money and writes nothing",
         ctx do
      {stale, quick} = late_wallet!(ctx, "c-late-fence")
      commit_and_die!(stale)
      await_lease_free!(ctx.p, "c-late-fence")

      # Paused right after its first load of the checkout, before the confirming check.
      short = %{ctx.b | lease_ms: 150}
      paused = held(short, "c-late-fence", [~r/SELECT c\.declaration/])
      await_lease_free!(ctx.p, "c-late-fence")

      # Part of the credit is spent; the replacement proves the credit, cannot reverse it and
      # stops for an operator.
      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", transfer("spend", [{"wallet:bob", -60}, {"shop", 60}]))

      assert resume(quick, "c-late-fence") == {:ok, %{state: :needs_operator, wait: nil}}

      # The spend returns, so a reversal would now succeed.
      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", transfer("unspend", [{"wallet:bob", 60}, {"shop", -60}]))

      assert balance(ctx, "wallet:bob") == 100
      revision = get!(ctx.b, "c-late-fence").revision
      mark = Log.mark()

      # The paused caller rechecks its lease and the states before any Piece call: fenced.
      assert release(paused) == {:error, :unavailable}
      assert Log.piece_calls(paused.pid, mark) == []
      assert balance(ctx, "wallet:bob") == 100

      assert %{state: :needs_operator, revision: ^revision} = get!(ctx.b, "c-late-fence")

      assert %{state: :compensation_failed, failure: :insufficient_funds} =
               step(ctx.b, "c-late-fence", :wallet)

      assert [_, _, _] = operations(ctx)
    end

    test "review blocker 3: the replacement killed at the write that ends its compensation leaves the checkout listed; the late credit is found after a restart with no return received",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      slow = %{ctx.b | lease_ms: 1_500}
      open!(short, top_up("c-late-restart", to: "wallet:bob"))
      charged!(%{ctx | b: short}, "c-late-restart")
      stale = held_unlinked(short, "c-late-restart", @before_wallet_post)
      await_lease_free!(ctx.p, "c-late-restart")

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(slow, "c-late-restart")

      refund!(ctx, "c-late-restart", a)

      # The host dies at the commit that records the last compensation: it gets no return.
      replacement = held_unlinked(slow, "c-late-restart", [@steps_update, "commit"])
      Process.exit(replacement, :kill)
      assert %{state: :compensated} = step(ctx.b, "c-late-restart", :charge)
      assert %{state: :compensating} = get!(ctx.b, "c-late-restart")

      # The late credit commits and its holder dies.
      open_bob!(ctx)
      commit_and_die!(stale)
      assert balance(ctx, "wallet:bob") == 100

      # After the restart the host's list names the checkout. The lease given to nobody at
      # that last write still runs: a resume/3 now is busy and calls nothing.
      assert list(ctx.b, :open) == {:ok, %{checkout_ids: ["c-late-restart"], more: false}}
      mark = Log.mark()

      assert resume(slow, "c-late-restart") ==
               {:ok, %{state: :compensating, wait: %{step: :wallet, for: :busy, admission: nil}}}

      assert Log.piece_calls(self(), mark) == []

      await_lease_free!(ctx.p, "c-late-restart")
      assert resume(slow, "c-late-restart") == {:ok, %{state: :compensated, wait: nil}}
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}
      assert %{state: :compensated, result: :applied} = step(ctx.b, "c-late-restart", :wallet)
      assert list(ctx.b, :open) == {:ok, %{checkout_ids: [], more: false}}
    end

    # Re-review of bd2d17e0, blocker 1: the journal answers under the newest held version.
    test "a late wallet credit read under a newer registry version of the same currency is the checkout's own and is reversed",
         ctx do
      # One valid journal value throughout: the default extract and a newer identical one.
      b = rebound(ctx, Money.Registry.build!([extract(), newer_extract()]))
      {stale, quick} = late_wallet!(%{ctx | b: b}, "c-late-version")
      commit_and_die!(stale)
      assert balance(ctx, "wallet:bob") == 100

      {:ok, %{postings: [%{amount: read} | _]}} =
        Journal.operation(b.journal, "T1", %{operation_id: "checkout/c-late-version/wallet"})

      assert read.currency.version == next_version(Money.Registry.default())

      await_lease_free!(ctx.p, "c-late-version")
      assert resume(quick, "c-late-version") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :compensated, result: :applied} = step(b, "c-late-version", :wallet)
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}
      assert list(b, :open) == {:ok, %{checkout_ids: [], more: false}}
    end

    # Re-review of bd2d17e0, blocker 2: a read that cannot say "absent" must not end the checkout.
    test "a confirming check whose journal registry does not hold the stored currency is resume/3's :registry: the checkout stays :compensating and listed",
         ctx do
      {stale, quick} = late_wallet!(ctx, "c-late-registry")
      commit_and_die!(stale)
      await_lease_free!(ctx.p, "c-late-registry")
      revision = get!(ctx.b, "c-late-registry").revision

      # A valid registry in which EUR has another minor unit: not the stored identity.
      other =
        Money.Registry.build!([
          newer_extract(&String.replace(&1, "\tEUR\t978\t2\t", "\tEUR\t978\t3\t"))
        ])

      wrong = %{rebound(ctx, other) | lease_ms: 400}

      assert Journal.operation(wrong.journal, "T1", %{
               operation_id: "checkout/c-late-registry/wallet"
             }) == {:error, :registry}

      mark = Log.mark()
      assert resume(wrong, "c-late-registry") == {:error, :registry}
      assert effects(mark, [:journal, :refund]) == []

      assert %{state: :compensating, revision: ^revision} = get!(ctx.b, "c-late-registry")
      assert %{state: :failed, result: nil} = step(ctx.b, "c-late-registry", :wallet)
      assert list(ctx.b, :open) == {:ok, %{checkout_ids: ["c-late-registry"], more: false}}
      assert balance(ctx, "wallet:bob") == 100

      # The binding built again with a registry that holds the currency finds and reverses it.
      assert resume(quick, "c-late-registry") == {:ok, %{state: :compensated, wait: nil}}
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}
    end

    # Re-review of bd2d17e0, blocker 3: two stale holders alive after an empty confirming check.
    test "a live stale holder whose late post lands after :compensated records it and moves no money, also when the checkout is :needs_operator by then",
         ctx do
      id = "c-late-live"
      short = %{ctx.b | lease_ms: 150}
      quick = %{ctx.b | lease_ms: 300}
      open!(short, top_up(id, to: "wallet:bob"))
      charged!(%{ctx | b: short}, id)
      first = held(short, id, @before_wallet_post)
      await_lease_free!(ctx.p, id)
      # The second finds the charge recorded: it starts the wallet row only.
      second = held(short, id, [@steps_insert, "commit", "commit"])
      assert %{state: :started} = step(ctx.b, id, :wallet)
      await_lease_free!(ctx.p, id)

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(quick, id)

      refund!(ctx, id, a)
      assert resume(quick, id) == confirm_wait(:wallet, 300)
      await_lease_free!(ctx.p, id)
      assert resume(quick, id) == {:ok, %{state: :compensated, wait: nil}}
      open_bob!(ctx)

      # The first stale post commits; its holder is held again right after the transaction in
      # which it decides, under the row lock, what to do about its fenced record.
      Log.gate!(
        [
          @journal_insert,
          "commit",
          ~r/SELECT state FROM "[a-z0-9_]+"\.elzoo_checkout_checkouts .* FOR UPDATE/,
          "commit"
        ],
        first.pid
      )

      send(first.pid, :open)
      assert_receive {:gated, pid}, 5_000
      assert pid == first.pid
      assert balance(ctx, "wallet:bob") == 100

      # That one write recorded the effect and reopened the compensation: listed, nothing moved.
      assert %{state: :compensating} = get!(ctx.b, id)

      assert %{state: :succeeded, result: :applied, compensation: %{kind: :reverse}} =
               step(ctx.b, id, :wallet)

      assert list(ctx.b, :open) == {:ok, %{checkout_ids: [id], more: false}}

      # Part of the credit is spent. The second stale holder replays the post and is fenced.
      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", transfer("spend", [{"wallet:bob", -60}, {"shop", 60}]))

      before = operations(ctx)
      assert release(second) == {:error, :unavailable}
      assert operations(ctx) == before
      assert balance(ctx, "wallet:bob") == 40
      assert %{state: :compensating} = get!(ctx.b, id)

      # The normal compensation pass cannot reverse the spent credit: an operator stop.
      assert resume(quick, id) == {:ok, %{state: :needs_operator, wait: nil}}
      assert %{state: :compensation_failed, failure: :insufficient_funds} = step(ctx.b, id, :wallet)

      # The spend returns, so a reversal would succeed now. The first holder moves nothing.
      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", transfer("unspend", [{"wallet:bob", 60}, {"shop", -60}]))

      mark = Log.mark()
      assert release(first) == {:error, :unavailable}
      assert effects(mark, [:journal]) == []
      assert balance(ctx, "wallet:bob") == 100
      assert %{state: :needs_operator} = get!(ctx.b, id)

      assert %{state: :compensation_failed, result: :applied, compensation: %{kind: :reverse}} =
               step(ctx.b, id, :wallet)

      assert list(ctx.b, :needs_operator) == {:ok, %{checkout_ids: [id], more: false}}
      assert_rows!(ctx)
    end

    test "a confirming check that the journal cannot answer waits :retry with nothing written, then settles",
         ctx do
      {:ok, b} =
        binding(AppRepo, ctx.p, ctx.lc, ctx.inv, Journal.new(repo: FaultRepo, prefix: ctx.p))

      {stale, quick} = late_wallet!(%{ctx | b: b}, "c-late-retry")
      commit_and_die!(stale)
      await_lease_free!(ctx.p, "c-late-retry")
      revision = get!(b, "c-late-retry").revision

      Faults.script(FaultRepo, [:raise_before])

      assert resume(quick, "c-late-retry") ==
               {:ok, %{state: :compensating, wait: %{step: :wallet, for: :retry, admission: nil}}}

      assert %{state: :failed} = step(b, "c-late-retry", :wallet)
      assert get!(b, "c-late-retry").state == :compensating
      assert get!(b, "c-late-retry").revision == revision
      assert balance(ctx, "wallet:bob") == 100

      assert resume(quick, "c-late-retry") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :compensated, result: :applied} = step(b, "c-late-retry", :wallet)
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {0, 0}
    end

    test "a stale wallet post that lands after the checkout reached :needs_operator is recorded :succeeded with its compensation and keeps :needs_operator",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up("c-stale-needs-op-wallet", to: "wallet:bob"))
      charged!(%{ctx | b: short}, "c-stale-needs-op-wallet")

      # Hold the stale holder right after verify_step_lease commits for :wallet, before the post.
      stale =
        held(short, "c-stale-needs-op-wallet", [@steps_insert, @steps_insert, "commit", "commit"])

      await_lease_free!(ctx.p, "c-stale-needs-op-wallet")

      # Replacement fails :wallet (:unknown_account), enters :compensating, and hits :refund_failed -> :needs_operator.
      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-stale-needs-op-wallet")

      assert {_, :failed} =
               refund!(ctx, "c-stale-needs-op-wallet", a, {:declined, "refund_declined"})

      assert resume(ctx.b, "c-stale-needs-op-wallet") == {:ok, %{state: :needs_operator, wait: nil}}

      assert %{
               state: :needs_operator,
               failure: :unknown_account,
               revision: revision,
               steps: [
                 %{step: :charge, state: :compensation_failed, failure: :refund_failed},
                 %{
                   step: :wallet,
                   state: :failed,
                   failure: :unknown_account,
                   result: nil,
                   compensation: nil
                 }
               ]
             } = get!(ctx.b, "c-stale-needs-op-wallet")

      # The account opens; the stale post commits on PostgreSQL, its record is fenced, and
      # reconcile_stale_effect/6 durably records :wallet :succeeded with result and compensation.
      {:ok, :applied} =
        Journal.open_account(ctx.journal, "T1", %{
          account_id: "wallet:bob",
          currency: eur_currency(),
          allow_negative: false
        })

      assert release(stale) == {:error, :unavailable}

      assert %{
               state: :needs_operator,
               failure: :unknown_account,
               revision: after_revision,
               steps: [
                 %{step: :charge, state: :compensation_failed, failure: :refund_failed},
                 %{
                   step: :wallet,
                   state: :succeeded,
                   result: :applied,
                   failure: nil,
                   compensation: %{
                     kind: :reverse,
                     operation_id: "checkout/c-stale-needs-op-wallet/c/wallet",
                     reverses: "checkout/c-stale-needs-op-wallet/wallet"
                   }
                 }
               ]
             } = get!(ctx.b, "c-stale-needs-op-wallet")

      assert after_revision == revision + 1
      assert [["checkout/c-stale-needs-op-wallet/wallet", nil]] = operations(ctx)
      assert {balance(ctx, "wallet:bob"), balance(ctx, "float")} == {100, -100}

      assert list(ctx.b, :needs_operator) ==
               {:ok, %{checkout_ids: ["c-stale-needs-op-wallet"], more: false}}

      assert list(ctx.b, :open) == {:ok, %{checkout_ids: [], more: false}}
      assert resume(ctx.b, "c-stale-needs-op-wallet") == {:ok, %{state: :needs_operator, wait: nil}}
      assert get!(ctx.b, "c-stale-needs-op-wallet").revision == after_revision
      assert_rows!(ctx)
    end

    test "a stale grant that lands after :wallet compensation_failed moved checkout to :needs_operator is recorded :succeeded without running further compensations",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up("c-stale-needs-op-grant", grant: "g-stale-needs-op"))
      charged!(%{ctx | b: short}, "c-stale-needs-op-grant")
      Allowance.script(:grant, [{:hold, self()}, {:error, :refused}])

      stale = Task.async(fn -> resume(short, "c-stale-needs-op-grant") end)
      assert_receive {:holding_grant, holder}, 5_000
      assert holder == stale.pid
      await_lease_free!(ctx.p, "c-stale-needs-op-grant")

      # Spend credited wallet funds so :wallet reversal fails with :insufficient_funds.
      {:ok, :applied} =
        Journal.post(ctx.journal, "T1", %{
          operation_id: "spend-stale-needs-op-grant",
          actor_ref: "svc:shop",
          reason: "spend",
          postings: [
            %{account_id: "wallet:alice", amount: eur(-60)},
            %{account_id: "shop", amount: eur(60)}
          ]
        })

      assert resume(ctx.b, "c-stale-needs-op-grant") == {:ok, %{state: :needs_operator, wait: nil}}

      assert %{
               state: :needs_operator,
               failure: :refused,
               revision: revision,
               steps: [
                 %{step: :charge, state: :succeeded},
                 %{step: :wallet, state: :compensation_failed, failure: :insufficient_funds},
                 %{
                   step: :allowance,
                   state: :failed,
                   failure: :refused,
                   result: nil,
                   compensation: nil
                 }
               ]
             } = get!(ctx.b, "c-stale-needs-op-grant")

      # The stale grant finishes with :ok, is fenced, and is recorded :succeeded with its revoke
      # compensation without revoking or refunding behind the operator's back.
      send(holder, :grant)
      assert Task.await(stale, 10_000) == {:error, :unavailable}

      assert %{
               state: :needs_operator,
               failure: :refused,
               revision: after_revision,
               steps: [
                 %{
                   step: :charge,
                   state: :succeeded,
                   compensation: %{kind: :refund, refund_id: "comp/charge"}
                 },
                 %{step: :wallet, state: :compensation_failed, failure: :insufficient_funds},
                 %{
                   step: :allowance,
                   state: :succeeded,
                   result: :granted,
                   failure: nil,
                   compensation: %{kind: :revoke, grant_id: "g-stale-needs-op"}
                 }
               ]
             } = get!(ctx.b, "c-stale-needs-op-grant")

      assert after_revision == revision + 1
      assert refunds(ctx, "c-stale-needs-op-grant") == []
      assert for({:revoke, _, %{grant_id: "g-stale-needs-op"}} <- Log.entries(), do: :revoke) == []

      assert list(ctx.b, :needs_operator) ==
               {:ok, %{checkout_ids: ["c-stale-needs-op-grant"], more: false}}

      assert list(ctx.b, :open) == {:ok, %{checkout_ids: [], more: false}}
      assert resume(ctx.b, "c-stale-needs-op-grant") == {:ok, %{state: :needs_operator, wait: nil}}
      assert get!(ctx.b, "c-stale-needs-op-grant").revision == after_revision
      assert_rows!(ctx)
    end

    test "a stale grant that lands after the checkout is :compensated is recorded with the checkout reopened, and revoked by the next resume/3",
         ctx do
      {stale, holder} = stale_grant!(ctx, "c-stale-grant")
      revision = get!(ctx.b, "c-stale-grant").revision
      send(holder, :grant)
      assert Task.await(stale, 10_000) == {:error, :unavailable}

      # One write records the grant and reopens the compensation; the holder revokes nothing.
      assert %{state: :compensating, failure: :refused, revision: after_revision} =
               get!(ctx.b, "c-stale-grant")

      assert after_revision == revision + 1
      assert for({:revoke, _, _} <- Log.entries(), do: :revoke) == []
      assert %{state: :succeeded, result: :granted} = step(ctx.b, "c-stale-grant", :allowance)
      assert resume(ctx.b, "c-stale-grant") == {:ok, %{state: :compensated, wait: nil}}

      assert %{
               state: :compensated,
               result: :granted,
               failure: nil,
               compensation: %{kind: :revoke, grant_id: "g-c-stale-grant"}
             } = step(ctx.b, "c-stale-grant", :allowance)

      assert [_] = for({:revoke, _, %{grant_id: "g-c-stale-grant"}} <- Log.entries(), do: :revoke)
      assert resume(ctx.b, "c-stale-grant") == {:ok, %{state: :compensated, wait: nil}}
      assert_rows!(ctx)
    end

    test "a stale grant recorded on a :compensated checkout whose revoke then answers :retry stays :compensating, never :needs_operator",
         ctx do
      {stale, holder} = stale_grant!(ctx, "c-stale-retry")
      Allowance.script(:revoke, [:unavailable])
      send(holder, :grant)
      assert Task.await(stale, 10_000) == {:error, :unavailable}
      assert for({:revoke, _, _} <- Log.entries(), do: :revoke) == []

      # The step holds the late grant with its compensation; the checkout is listed again.
      assert %{state: :compensating, failure: :refused} = get!(ctx.b, "c-stale-retry")

      assert %{
               state: :succeeded,
               result: :granted,
               failure: nil,
               compensation: %{kind: :revoke, grant_id: "g-c-stale-retry"}
             } = step(ctx.b, "c-stale-retry", :allowance)

      assert {:ok, %{checkout_ids: ["c-stale-retry"]}} = list(ctx.b, :open)
      assert {:ok, %{checkout_ids: []}} = list(ctx.b, :needs_operator)

      # The host's next resume/3 runs the revoke, which answers :retry; the one after settles.
      assert resume(ctx.b, "c-stale-retry") ==
               {:ok,
                %{state: :compensating, wait: %{step: :allowance, for: :retry, admission: nil}}}

      assert {:ok, %{checkout_ids: []}} = list(ctx.b, :needs_operator)
      assert resume(ctx.b, "c-stale-retry") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :compensated} = step(ctx.b, "c-stale-retry", :allowance)
      assert length(for({:revoke, _, _} <- Log.entries(), do: :revoke)) == 2
      assert_rows!(ctx)
    end

    test "a stale charge reconciled on a :compensated checkout waits for its refund intent through resume/3, never :needs_operator",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up("c-stale-refund"))
      charged!(%{ctx | b: short}, "c-stale-refund")

      # Hold the stale holder right after verify_step_lease commits for :charge, before it reads
      # the succeeded payment.
      stale = held(short, "c-stale-refund", [@steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-refund")

      # The rows a replacement leaves after it recorded the charge failed: nothing to
      # compensate, so the checkout is :compensated. The scripted provider cannot make one
      # payment read failed by the replacement and succeeded by the stale holder, so the test
      # writes these rows as the owner.
      Harness.scoped(
        "T1",
        ~s{UPDATE "#{ctx.p}".elzoo_checkout_steps SET state = 'failed', failure = 'payment_failed', revision = revision + 1 WHERE tenant = $1 AND checkout_id = $2 AND step = 'charge'},
        ["T1", "c-stale-refund"]
      )

      Harness.scoped(
        "T1",
        ~s{UPDATE "#{ctx.p}".elzoo_checkout_checkouts SET state = 'compensated', failure = 'payment_failed', revision = revision + 1 WHERE tenant = $1 AND checkout_id = $2},
        ["T1", "c-stale-refund"]
      )

      # A replacement's resume/3 takes the expired lease, finds it :compensated and clears it.
      assert resume(ctx.b, "c-stale-refund") == {:ok, %{state: :compensated, wait: nil}}

      # The stale holder reads the succeeded payment, is fenced, and records it with the
      # checkout reopened. It opens no refund itself.
      assert release(stale) == {:error, :unavailable}
      assert refunds(ctx, "c-stale-refund") == []
      assert %{state: :compensating, failure: :payment_failed} = get!(ctx.b, "c-stale-refund")

      assert %{
               state: :succeeded,
               result: :succeeded,
               failure: nil,
               compensation: %{kind: :refund, refund_id: "comp/charge"}
             } = step(ctx.b, "c-stale-refund", :charge)

      assert {:ok, %{checkout_ids: ["c-stale-refund"]}} = list(ctx.b, :open)

      # The normal drive loop opens the refund, waits for its intent and settles it.
      assert {:ok,
              %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c-stale-refund")

      refund!(ctx, "c-stale-refund", a)
      assert resume(ctx.b, "c-stale-refund") == {:ok, %{state: :compensated, wait: nil}}
      assert %{state: :compensated} = step(ctx.b, "c-stale-refund", :charge)
      assert refunds(ctx, "c-stale-refund") == [{"comp/charge", 100, :succeeded}]
      assert_rows!(ctx)
    end

    test "an active replacement observing :duplicate after a stale holder recorded :applied completes without :conflict",
         ctx do
      short = %{ctx.b | lease_ms: 150}
      invoice!(ctx, "inv-c-stale-dup")
      open!(short, invoice_payment("c-stale-dup"))
      charged!(%{ctx | b: short}, "c-stale-dup")

      # Pause stale holder right after verify_step_lease commits for :invoice.
      stale = held(short, "c-stale-dup", [@steps_insert, @steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, "c-stale-dup")

      # Pause replacement right after verify_step_lease commits for :invoice (before Invoice.apply_payment).
      replacement = held(ctx.b, "c-stale-dup", [@steps_insert, "commit", "commit"])

      # Stale holder applies the invoice payment (:applied) and durably records :succeeded (:applied).
      assert release(stale) == {:error, :unavailable}
      assert ["inv-c-stale-dup", "checkout/c-stale-dup"] in applications(ctx)

      # Replacement runs Invoice.apply_payment -> {:ok, :duplicate}, records against :applied cleanly, and settles.
      assert release(replacement) == {:ok, %{state: :completed, wait: nil}}
      assert %{state: :completed} = get!(ctx.b, "c-stale-dup")
      assert %{state: :paid, paid: %{minor_units: 100}} = invoice(ctx, "inv-c-stale-dup")
      assert_rows!(ctx)
    end

    test "list_running/3 before and after; limit bounds and more at the edge", ctx do
      for id <- ["la", "lb"], do: open!(ctx.b, top_up(id))
      assert list(ctx.b, :open) == {:ok, %{checkout_ids: ["la", "lb"], more: false}}
      assert list(ctx.b, :open, nil, 1) == {:ok, %{checkout_ids: ["la"], more: true}}
      assert list(ctx.b, :open, "la", 1) == {:ok, %{checkout_ids: ["lb"], more: false}}
      assert list(ctx.b, :open, "lb", 1) == {:ok, %{checkout_ids: [], more: false}}
      assert list(ctx.b, :open, nil, 257) == {:error, :invalid}
      assert list(ctx.b, :open, nil, 0) == {:error, :invalid}
      assert list(ctx.b, :done, nil, 1) == {:error, :invalid}

      charged!(ctx, "la")
      assert {:ok, %{state: :completed}} = resume(ctx.b, "la")
      assert list(ctx.b, :open) == {:ok, %{checkout_ids: ["lb"], more: false}}
      assert list(ctx.b, :needs_operator) == {:ok, %{checkout_ids: [], more: false}}
    end
  end

  # ------------------------------------------------------------ 9

  describe "9 two concurrent resume/3 calls" do
    test "the second caller calls nothing and waits :busy", ctx do
      invoice!(ctx, "inv-c9")
      open!(ctx.b, invoice_payment("c9"))

      task = held(ctx.b, "c9", [@steps_insert])
      mark = Log.mark()

      assert resume(ctx.b, "c9") ==
               {:ok, %{state: :running, wait: %{step: :charge, for: :busy, admission: nil}}}

      assert Log.piece_calls(self(), mark) == []
      assert {:ok, %{wait: %{for: :charge_intent, admission: a}}} = release(task)
      intent!(ctx, ChargeBinding, a, {:charge, "checkout.c9"}, :charge, @ok)

      task = held(ctx.b, "c9", [@steps_update, @steps_insert])
      mark = Log.mark()

      assert {:ok, %{state: :running, wait: %{step: :invoice, for: :busy}}} = resume(ctx.b, "c9")
      assert Log.piece_calls(self(), mark) == []
      assert release(task) == {:ok, %{state: :completed, wait: nil}}

      assert [%{idempotency_key: key}] = Script.calls(:charge)
      assert key == a.key
      assert applications(ctx) == [["inv-c9", "checkout/c9"]]
      assert operations(ctx) == [["checkout/c9/settle", nil]]

      assert Harness.scoped(
               "T1",
               ~s{SELECT step, revision FROM "#{ctx.p}".elzoo_checkout_steps ORDER BY position}
             ) == [["charge", 2], ["invoice", 2], ["settle", 2]]

      assert_rows!(ctx)
    end

    test "a refusal that changes while the lock is held is read by the holder only", ctx do
      invoice!(ctx, "inv-c9")
      {:ok, :applied} = pay_other(ctx, "inv-c9")
      open!(ctx.b, invoice_payment("c9"))
      charged!(ctx, "c9")

      # Held while it records the invoice's {:state, :paid}.
      task = held(ctx.b, "c9", [@steps_update, @steps_update])

      {:ok, :applied} =
        Invoice.reverse_payment(ctx.inv, "T1", %{
          invoice_id: "inv-c9",
          reversal_id: "host-reversal",
          payment_ref: "other",
          amount: :remaining
        })

      assert %{state: :open} = invoice(ctx, "inv-c9")
      mark = Log.mark()
      assert {:ok, %{wait: %{for: :busy}}} = resume(ctx.b, "c9")
      assert Log.piece_calls(self(), mark) == []

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               release(task)

      refund!(ctx, "c9", a)
      assert resume(ctx.b, "c9") == {:ok, %{state: :compensated, wait: nil}}
      assert applications(ctx) == [["inv-c9", "other"]]
      assert %{state: :open, paid: %{minor_units: 0}} = invoice(ctx, "inv-c9")
    end
  end

  # ------------------------------------------------------------ 10

  test "10 a failed compensation stops the checkout for an operator", ctx do
    Allowance.script(:grant, [:unavailable, {:error, :refused}])
    open!(ctx.b, top_up("c10", grant: "g10"))
    charged!(ctx, "c10")

    assert {:ok, %{state: :running, wait: %{step: :allowance, for: :retry, admission: nil}}} =
             resume(ctx.b, "c10")

    # The wallet credit is spent before the compensation runs.
    {:ok, :applied} =
      Journal.post(ctx.journal, "T1", %{
        operation_id: "spend-1",
        actor_ref: "svc:shop",
        reason: "spend",
        postings: [
          %{account_id: "wallet:alice", amount: eur(-60)},
          %{account_id: "shop", amount: eur(60)}
        ]
      })

    assert resume(ctx.b, "c10") == {:ok, %{state: :needs_operator, wait: nil}}

    assert %{state: :needs_operator, failure: :refused, steps: [charge, wallet, allowance]} =
             get!(ctx.b, "c10")

    assert %{state: :succeeded, compensation: %{kind: :refund, refund_id: "comp/charge"}} = charge
    assert %{state: :compensation_failed, failure: :insufficient_funds} = wallet
    assert %{compensation: %{kind: :reverse}} = wallet
    assert %{state: :failed, failure: :refused} = allowance
    assert refunds(ctx, "c10") == []
    assert list(ctx.b, :needs_operator) == {:ok, %{checkout_ids: ["c10"], more: false}}
    assert list(ctx.b, :open) == {:ok, %{checkout_ids: [], more: false}}

    mark = Log.mark()
    assert {:ok, %{state: :needs_operator, wait: nil}} = resume(ctx.b, "c10")
    assert Log.piece_calls(self(), mark) == []
  end

  # ------------------------------------------------------------ 11

  describe "11 a declared parallel group" do
    test "the wallet fails, the allowance succeeds: both started, revoke once, then refund", ctx do
      open!(ctx.b, top_up("c11", grant: "g11", parallel: true, to: "nope"))
      charged!(ctx, "c11")
      mark = Log.mark()

      assert {:ok,
              %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
               resume(ctx.b, "c11")

      refund!(ctx, "c11", a)
      assert resume(ctx.b, "c11") == {:ok, %{state: :compensated, wait: nil}}
      assert effects(mark, [:grant, :revoke, :refund]) == [:grant, :revoke, :refund]

      assert %{failure: :unknown_account, steps: [_, wallet, allowance]} = get!(ctx.b, "c11")
      assert %{state: :failed, failure: :unknown_account, group: 1} = wallet
      assert %{state: :compensated, group: 1} = allowance
      assert Agent.get(Allowance, & &1.decided) == %{"g11" => :revoked}
    end

    test "a wallet post waiting :retry keeps the checkout waiting with the allowance started",
         ctx do
      {:ok, b} =
        binding(AppRepo, ctx.p, ctx.lc, ctx.inv, Journal.new(repo: FaultRepo, prefix: ctx.p))

      open!(b, top_up("c11", grant: "g11", parallel: true))
      charged!(%{ctx | b: b}, "c11")
      Faults.script(FaultRepo, [:raise_before])

      assert {:ok, %{state: :running, wait: %{step: :wallet, for: :retry, admission: nil}}} =
               resume(b, "c11")

      assert %{state: :started} = step(b, "c11", :wallet)
      assert %{state: :succeeded} = step(b, "c11", :allowance)
      assert for({:revoke, _, _} = e <- Log.entries(), do: e) == []
      assert refunds(ctx, "c11") == []

      assert resume(b, "c11") == {:ok, %{state: :completed, wait: nil}}
      assert [{:grant, _, _}] = for({:grant, _, _} = e <- Log.entries(), do: e)
    end

    test "a wallet refusal is recorded before the grant Need; a crash in it keeps the refusal",
         ctx do
      open!(ctx.b, top_up("c11", grant: "g11", parallel: true, to: "later"))
      charged!(ctx, "c11")

      # The grant is decided, then the resuming process is killed inside the Need.
      Allowance.script(:grant, [:kill])
      short = %{ctx.b | lease_ms: 150}
      pid = spawn(fn -> resume(short, "c11") end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      assert Harness.advisory_locks() == 0
      await_lease_free!(ctx.p, "c11")
      assert %{state: :failed, failure: :unknown_account} = step(ctx.b, "c11", :wallet)

      # The account the journal refused is opened before recovery.
      {:ok, :applied} =
        Journal.open_account(ctx.journal, "T1", %{
          account_id: "later",
          currency: eur_currency(),
          allow_negative: true
        })

      assert {:ok, %{state: :compensating, wait: %{step: :charge, for: :refund_intent}}} =
               resume(ctx.b, "c11")

      assert %{failure: :unknown_account, steps: [_, wallet, allowance]} = get!(ctx.b, "c11")
      assert %{state: :failed, failure: :unknown_account} = wallet
      assert %{state: :compensated} = allowance
      assert operations(ctx) == []
      assert balance(ctx, "later") == 0
    end

    test "a busy caller names the member still open, not its failed sibling", ctx do
      Allowance.script(:grant, [:unavailable, :ok])
      open!(ctx.b, top_up("c11", grant: "g11", parallel: true, to: "nope"))
      charged!(ctx, "c11")

      assert {:ok, %{state: :running, wait: %{step: :allowance, for: :retry}}} =
               resume(ctx.b, "c11")

      task = held(ctx.b, "c11", [@steps_update])

      assert resume(ctx.b, "c11") ==
               {:ok, %{state: :running, wait: %{step: :allowance, for: :busy, admission: nil}}}

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent}}} = release(task)
    end

    test "both members failing records the wallet's reason", ctx do
      Allowance.script(:grant, [{:error, :refused}])
      open!(ctx.b, top_up("c11", grant: "g11", parallel: true, to: "nope"))
      charged!(ctx, "c11")

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent}}} = resume(ctx.b, "c11")

      assert %{failure: :unknown_account, steps: [_, wallet, allowance]} = get!(ctx.b, "c11")
      assert %{state: :failed, failure: :unknown_account} = wallet
      assert %{state: :failed, failure: :refused} = allowance
    end
  end

  # ------------------------------------------------------------ 12

  test "12 cross-tenant isolation as the application role", ctx do
    open!(ctx.b, top_up("c12"))
    t = ~s("#{ctx.p}".elzoo_checkout_checkouts)

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             Harness.q(AppRepo, "ALTER TABLE #{t} NO FORCE ROW LEVEL SECURITY")

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             Harness.q(AppRepo, "DELETE FROM #{t}")

    assert get(ctx.b, "c12", "T2") == {:error, :unknown_checkout}
    assert resume(ctx.b, "c12", "T2") == {:error, :unknown_checkout}

    assert LC.list_running(ctx.b, "T2", %{after: nil, limit: 10, state: :open}) ==
             {:ok, %{checkout_ids: [], more: false}}

    for {table, sql} <- [
          {t,
           "INSERT INTO #{t} (tenant, checkout_id, kind, declaration, state, revision) VALUES ('T2', 'x', 'top_up', '\\x00', 'running', 1)"},
          {:steps,
           ~s{INSERT INTO "#{ctx.p}".elzoo_checkout_steps (tenant, checkout_id, step, position, state, revision) VALUES ('T2', 'c12', 'charge', 1, 'started', 1)}}
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               TI.transact(AppRepo, %{tenant: "T1"}, fn -> Harness.q(AppRepo, sql) end),
             inspect(table)
    end

    assert Script.calls(:charge) == []
    assert %{state: :running, steps: []} = get!(ctx.b, "c12")
  end

  # ------------------------------------------------------------ the interface's bounds

  describe "a code upgrade of Elzoo.Money.Registry" do
    test "after the charge the old binding is :invalid before any query; a binding built again credits once, no refund",
         ctx do
      before = balances(ctx)
      open!(ctx.b, top_up("cu"))
      charged!(ctx, "cu")

      registry_upgrade(fn ->
        refute Journal.valid?(ctx.journal)
        mark = Log.mark()
        assert resume(ctx.b, "cu") == {:error, :invalid}
        assert LC.open(ctx.b, "T1", top_up("cu-2")) == {:error, :invalid}
        assert get(ctx.b, "cu") == {:error, :invalid}
        assert list(ctx.b, :open) == {:error, :invalid}
        assert binding(AppRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal) == {:error, :invalid}
        assert own_queries(mark) == []

        journal = Journal.new(repo: AppRepo, prefix: ctx.p)
        assert Journal.valid?(journal)
        {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)

        assert %{state: :running, failure: nil, steps: [%{step: :charge, state: :started}]} =
                 get!(b, "cu")

        assert resume(b, "cu") == {:ok, %{state: :completed, wait: nil}}

        assert %{state: :completed, failure: nil, steps: [charge, wallet]} = get!(b, "cu")
        assert %{step: :charge, state: :succeeded} = charge
        assert %{step: :wallet, state: :succeeded, result: :applied} = wallet
        assert [_] = Script.calls(:charge)
        assert Script.calls(:refund) == []
        assert refunds(ctx, "cu") == []
        assert operations(ctx) == [["checkout/cu/wallet", nil]]
        after_ = balances(%{ctx | journal: journal})
        assert after_["wallet:alice"] == before["wallet:alice"] + 100
        assert after_["float"] == before["float"] - 100
      end)
    end

    test "open/3 of an equal declaration whose amounts resolve under the newer version is a duplicate",
         ctx do
      earlier = invoice_payment("cv")
      open!(ctx.b, earlier)
      open!(ctx.b, top_up("cw"))
      stored = declarations(ctx, ["cv", "cw"])

      registry_upgrade(fn ->
        journal = Journal.new(repo: AppRepo, prefix: ctx.p)
        {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)

        later = invoice_payment("cv")
        refute later.amount.currency.version == earlier.amount.currency.version
        assert later.amount.currency.alpha == earlier.amount.currency.alpha

        assert LC.open(b, "T1", later) == {:ok, :duplicate}
        assert LC.open(b, "T1", top_up("cw")) == {:ok, :duplicate}

        # Another amount, approved amount or other field is a conflict, as under one version.
        assert LC.open(b, "T1", invoice_payment("cv", units: 99)) == {:error, :conflict}
        assert LC.open(b, "T1", top_up("cw", to: "wallet:bob")) == {:error, :conflict}

        assert LC.open(b, "T1", put_in(later.approved.amount, eur(101))) ==
                 {:error, :conflict}

        # A duplicate stores nothing: the rows keep the bytes of the first open/3.
        assert declarations(ctx, ["cv", "cw"]) == stored
      end)
    end

    test "an upgrade while resume/3 holds the wallet step: :invalid, the step left :started, no refund; a binding built again credits once",
         ctx do
      open!(ctx.b, top_up("cm"))
      charged!(ctx, "cm")
      task = held(ctx.b, "cm", [@steps_insert, @steps_insert])

      registry_upgrade(fn ->
        assert release(task) == {:error, :invalid}
        await_lease_free!(ctx.p, "cm")

        journal = Journal.new(repo: AppRepo, prefix: ctx.p)
        {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)

        assert %{state: :running, failure: nil, steps: [charge, wallet]} = get!(b, "cm")
        assert %{step: :charge, state: :succeeded} = charge
        assert %{step: :wallet, state: :started, failure: nil, result: nil} = wallet
        assert operations(ctx) == []
        assert Script.calls(:refund) == []
        assert refunds(ctx, "cm") == []

        assert resume(b, "cm") == {:ok, %{state: :completed, wait: nil}}
        assert %{state: :completed, steps: [_, %{step: :wallet, state: :succeeded}]} = get!(b, "cm")
        assert [_] = Script.calls(:charge)
        assert refunds(ctx, "cm") == []
        assert operations(ctx) == [["checkout/cm/wallet", nil]]
      end)
    end

    test "an upgrade while resume/3 compensates: the wallet reversal is :invalid, the step left :succeeded, never :needs_operator; a binding built again reverses once",
         ctx do
      Allowance.script(:grant, [{:error, :refused}])
      open!(ctx.b, top_up("cb", grant: "g-cb"))
      charged!(ctx, "cb")
      task = held(ctx.b, "cb", [@steps_update, @steps_update, @steps_update])

      registry_upgrade(fn ->
        assert release(task) == {:error, :invalid}
        await_lease_free!(ctx.p, "cb")

        journal = Journal.new(repo: AppRepo, prefix: ctx.p)
        {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)

        assert %{state: :compensating, failure: :refused, steps: [_, wallet, allowance]} =
                 get!(b, "cb")

        assert %{step: :wallet, state: :succeeded, failure: nil} = wallet
        assert %{step: :allowance, state: :failed, failure: :refused} = allowance
        assert operations(ctx) == [["checkout/cb/wallet", nil]]

        assert {:ok,
                %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
                 resume(b, "cb")

        refund!(%{ctx | b: b}, "cb", a)
        assert resume(b, "cb") == {:ok, %{state: :compensated, wait: nil}}

        assert operations(ctx) == [
                 ["checkout/cb/c/wallet", "checkout/cb/wallet"],
                 ["checkout/cb/wallet", nil]
               ]
      end)
    end

    test "an upgrade after a stale holder's late wallet post on a :compensated checkout reopens it :compensating, never :needs_operator",
         ctx do
      id = "c-stale-up"
      short = %{ctx.b | lease_ms: 150}
      open!(short, top_up(id, to: "wallet:bob"))
      charged!(%{ctx | b: short}, id)

      # Hold the stale holder right after verify_step_lease commits for :wallet, before the post.
      stale = held(short, id, [@steps_insert, @steps_insert, "commit", "commit"])
      await_lease_free!(ctx.p, id)

      assert {:ok, %{state: :compensating, wait: %{for: :refund_intent, admission: a}}} =
               resume(ctx.b, id)

      refund!(ctx, id, a)
      quick = %{ctx.b | lease_ms: 300}
      assert resume(quick, id) == confirm_wait(:wallet, 300)
      await_lease_free!(ctx.p, id)
      assert resume(quick, id) == {:ok, %{state: :compensated, wait: nil}}

      {:ok, :applied} =
        Journal.open_account(ctx.journal, "T1", %{
          account_id: "wallet:bob",
          currency: eur_currency(),
          allow_negative: false
        })

      # The stale post runs and commits; the holder is held again after that commit, before its
      # fenced record. With its journal value made stale it still records the late effect and
      # reopens the compensation, which needs no journal call.
      Log.gate!([~r/elzoo_journal_postings/, "commit"], stale.pid)
      send(stale.pid, :open)
      assert_receive {:gated, pid}, 5_000
      assert pid == stale.pid

      registry_upgrade(fn ->
        assert release(stale) == {:error, :unavailable}

        journal = Journal.new(repo: AppRepo, prefix: ctx.p)
        {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)

        assert %{state: :compensating} = get!(b, id)

        assert %{state: :succeeded, result: :applied, failure: nil} = step(b, id, :wallet)
        assert {:ok, %{checkout_ids: [^id], more: false}} = list(b, :open)

        assert {:ok, %{minor_units: 100}} = Journal.balance(journal, "T1", "wallet:bob")
        assert operations(ctx) == [["checkout/#{id}/wallet", nil]]

        assert resume(b, id) == {:ok, %{state: :compensated, wait: nil}}
        assert %{state: :compensated} = step(b, id, :wallet)

        assert operations(ctx) == [
                 ["checkout/#{id}/c/wallet", "checkout/#{id}/wallet"],
                 ["checkout/#{id}/wallet", nil]
               ]

        balances = for a <- ["wallet:bob", "float"], do: Journal.balance(journal, "T1", a)
        assert Enum.map(balances, fn {:ok, m} -> m.minor_units end) == [0, 0]
      end)
    end

    test "a valid journal value whose registry refuses the stored currency is a definite :invalid: the wallet fails and the charge is refunded",
         ctx do
      open!(ctx.b, top_up("cv"))
      charged!(ctx, "cv")

      journal = Journal.new(repo: AppRepo, prefix: ctx.p, registry: other_version_registry())
      assert Journal.valid?(journal)
      {:ok, b} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, journal)

      assert {:ok,
              %{state: :compensating, wait: %{step: :charge, for: :refund_intent, admission: a}}} =
               resume(b, "cv")

      assert %{state: :failed, failure: :invalid, result: nil} = step(b, "cv", :wallet)
      assert operations(ctx) == []

      refund!(%{ctx | b: b}, "cv", a)
      assert resume(b, "cv") == {:ok, %{state: :compensated, wait: nil}}
      assert [{"comp/charge", 100, :succeeded}] = refunds(ctx, "cv")
    end
  end

  describe "bounds" do
    test "new/1 takes exactly its keys and validates lease_ms", ctx do
      base = [
        repo: AppRepo,
        prefix: ctx.p,
        payments: ctx.lc,
        invoices: ctx.inv,
        journal: ctx.journal
      ]

      assert {:ok, %LC{allowance: nil, lease_ms: 30_000}} = LC.new(base)
      assert {:ok, %LC{lease_ms: 100}} = LC.new(base ++ [lease_ms: 100])
      assert {:ok, %LC{lease_ms: 600_000}} = LC.new(base ++ [lease_ms: 600_000])

      for bad <- [
            Keyword.delete(base, :journal),
            Keyword.put(base, :prefix, "Bad"),
            Keyword.put(base, :payments, ctx.inv),
            base ++ [allowance: %{grant: &Allowance.grant/1}],
            base ++ [allowance: nil],
            base ++ [lease_ms: 99],
            base ++ [lease_ms: 600_001],
            base ++ [lease_ms: nil],
            base ++ [lease_ms: "100"],
            base ++ [other: 1]
          ],
          do: assert(LC.new(bad) == {:error, :invalid})

      [[indexdef]] =
        Harness.q!(
          OwnerRepo,
          "SELECT indexdef FROM pg_indexes WHERE schemaname = $1 AND indexname = 'elzoo_checkout_checkouts_open_idx'",
          [ctx.p]
        )

      assert indexdef =~ "elzoo_checkout_checkouts"
      assert indexdef =~ "WHERE"
    end

    test "open/3 checks every field before it stores anything; duplicate and conflict", ctx do
      d = invoice_payment("c13")

      for bad <- [
            %{d | checkout_id: "has/slash"},
            %{d | checkout_id: String.duplicate("a", 65)},
            %{d | amount: eur(0)},
            %{d | amount: :remaining},
            %{d | recipient: String.duplicate("r", 257)},
            %{d | approved: %{amount: eur(100)}},
            %{d | approval_ref: ""},
            %{d | invoice_id: String.duplicate("i", 101)},
            %{d | settle: %{to: "cash", from: "cash"}},
            %{d | settle: %{to: String.duplicate("a", 129), from: "x"}},
            %{d | actor_ref: "bad\n"},
            Map.delete(d, :actor_ref),
            Map.put(d, :extra, 1),
            %{top_up("c13") | parallel: true},
            top_up("c13", grant: String.duplicate("g", 129)),
            %{top_up("c13") | allowance: %{grant_id: "g", other: 1}}
          ],
          do: assert(LC.open(ctx.b, "T1", bad) == {:error, :invalid})

      assert LC.open(ctx.b, "bad\u0000", d) == {:error, :invalid}
      assert {:ok, %{checkout_ids: []}} = list(ctx.b, :open)

      assert LC.open(ctx.b, "T1", d) == {:ok, :applied}
      assert LC.open(ctx.b, "T1", d) == {:ok, :duplicate}
      assert LC.open(ctx.b, "T1", %{d | actor_ref: "svc:other"}) == {:error, :conflict}
      assert LC.open(ctx.b, "T1", top_up("c13")) == {:error, :conflict}
    end

    test "an allowance needs the binding's Needs at open/3 and at resume/3", ctx do
      {:ok, plain} = binding(AppRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal, nil)
      assert LC.open(plain, "T1", top_up("c14", grant: "g")) == {:error, :invalid}
      open!(ctx.b, top_up("c14", grant: "g"))
      mark = Log.mark()
      assert resume(plain, "c14") == {:error, :invalid}
      assert Log.piece_calls(self(), mark) == []
      assert get!(ctx.b, "c14").steps == []
    end

    test "a binding that new/1 did not build is :invalid on every call with nothing called", ctx do
      open!(ctx.b, top_up("c17", grant: "g17"))
      mark = Log.mark()

      for forged <- [
            %{ctx.b | payments: ctx.inv},
            %{ctx.b | payments: nil},
            %{ctx.b | invoices: ctx.lc},
            %{ctx.b | journal: %{}},
            %{ctx.b | journal: ctx.inv},
            %{ctx.b | allowance: %{grant: &Allowance.grant/1}},
            %{ctx.b | allowance: %{grant: :grant, revoke: :revoke}},
            %{ctx.b | allowance: :none}
          ] do
        assert resume(forged, "c17") == {:error, :invalid}
        assert get(forged, "c17") == {:error, :invalid}
        assert list(forged, :open) == {:error, :invalid}
        assert LC.open(forged, "T1", top_up("c18")) == {:error, :invalid}
      end

      assert Log.entries() |> Enum.drop(mark) == []
      assert %{state: :running, steps: []} = get!(ctx.b, "c17")
      assert {:ok, %{checkout_ids: ["c17"]}} = list(ctx.b, :open)
    end

    test "a search_path that shadows current_setting does not open the isolation gate", ctx do
      {:ok, rr} = binding(RepeatableRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal)

      shadowed(ctx.p, fn ->
        assert LC.open(rr, "T1", top_up("c-shadow")) == {:error, :isolation}
      end)

      assert get(ctx.b, "c-shadow") == {:error, :unknown_checkout}
    end

    test "in_transaction, isolation, unknown checkout and bad requests", ctx do
      open!(ctx.b, top_up("c15"))

      {:ok, result} =
        AppRepo.transaction(fn ->
          [
            resume(ctx.b, "c15"),
            get(ctx.b, "c15"),
            LC.open(ctx.b, "T1", top_up("c16")),
            list(ctx.b, :open)
          ]
        end)

      assert result == List.duplicate({:error, :in_transaction}, 4)

      {:ok, rr} = binding(RepeatableRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal)
      assert LC.open(rr, "T1", top_up("c16")) == {:error, :isolation}
      assert resume(rr, "c15") == {:error, :isolation}
      assert get(rr, "c15") == {:error, :isolation}
      assert list(rr, :open) == {:error, :isolation}

      assert resume(ctx.b, "none") == {:error, :unknown_checkout}
      assert get(ctx.b, "none") == {:error, :unknown_checkout}
      assert LC.resume(ctx.b, "T1", %{checkout_id: "a/b"}) == {:error, :invalid}
      assert LC.resume(ctx.b, "T1", %{checkout_id: "c15", x: 1}) == {:error, :invalid}
      assert LC.resume(:nope, "T1", %{checkout_id: "c15"}) == {:error, :invalid}
      assert Harness.advisory_locks() == 0
    end

    test "R12-8: stopped/unstarted Repo returns {:error, :unavailable} while unrelated errors raise",
         ctx do
      defmodule UnstartedLedgerCheckoutRepo do
        use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
      end

      defmodule MidStopLedgerCheckoutRepo do
        def in_transaction?, do: false
        def transact(fun), do: UnstartedLedgerCheckoutRepo.transact(fun)
      end

      defmodule FaultLedgerCheckoutRepo do
        def in_transaction?, do: false
        def transact(_fun), do: raise(ArgumentError, "bad configuration")
      end

      defmodule PrefixSpoofLedgerCheckoutRepo do
        def in_transaction?, do: false
        def transact(_fun), do: raise(RuntimeError, "could not lookup Ecto repo unrelated failure")
      end

      stopped = %{ctx.b | repo: UnstartedLedgerCheckoutRepo}

      assert {:error, :unavailable} = LC.get(stopped, "T1", %{checkout_id: "c1"})
      assert {:error, :unavailable} = LC.resume(stopped, "T1", %{checkout_id: "c1"})

      assert {:error, :unavailable} =
               LC.get(%{ctx.b | repo: MidStopLedgerCheckoutRepo}, "T1", %{checkout_id: "c1"})

      assert_raise ArgumentError, "bad configuration", fn ->
        LC.get(%{ctx.b | repo: FaultLedgerCheckoutRepo}, "T1", %{checkout_id: "c1"})
      end

      assert_raise RuntimeError, "could not lookup Ecto repo unrelated failure", fn ->
        LC.get(%{ctx.b | repo: PrefixSpoofLedgerCheckoutRepo}, "T1", %{checkout_id: "c1"})
      end

      assert_raise UndefinedFunctionError, fn ->
        LC.get(%{ctx.b | repo: String}, "T1", %{checkout_id: "c1"})
      end
    end

    test "R13-1: row-lease acquire and renew resist CVE-2018-1058 numeric * integer shadowing",
         ctx do
      shadow = "elzoo_r13_lc_#{System.unique_integer([:positive])}"
      Harness.q!(OwnerRepo, ~s(CREATE SCHEMA "#{shadow}"))
      on_exit(fn -> Harness.q!(OwnerRepo, ~s(DROP SCHEMA IF EXISTS "#{shadow}" CASCADE)) end)

      Harness.q!(
        OwnerRepo,
        ~s|CREATE FUNCTION "#{shadow}".hijack_mul(numeric, integer) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$SELECT 7::numeric$$|
      )

      Harness.q!(
        OwnerRepo,
        ~s|CREATE OPERATOR "#{shadow}".* (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = "#{shadow}".hijack_mul)|
      )

      Harness.q!(OwnerRepo, ~s(GRANT USAGE ON SCHEMA "#{shadow}" TO "#{ctx.role}"))

      open!(ctx.b, top_up("c-r13"))

      # Seed an already-expired lease above 7 ms: a hijacked clock (7) would treat it as live
      # (:busy), whereas the real epoch clock sees it as expired and acquires it.
      Harness.scoped(
        "T1",
        ~s(UPDATE "#{ctx.p}".elzoo_checkout_checkouts SET lease_token = 'stale', lease_until_ms = 1000000000000 WHERE tenant = $1 AND checkout_id = $2),
        ["T1", "c-r13"]
      )

      {:ok, fb} = binding(FaultRepo, ctx.p, ctx.lc, ctx.inv, ctx.journal)
      Harness.q!(FaultRepo, ~s(SET search_path = pg_catalog, "#{shadow}"))

      try do
        assert [[7]] =
                 Harness.q!(
                   FaultRepo,
                   "SELECT (FLOOR(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000))::bigint"
                 )

        task = held(fb, "c-r13", [@steps_insert])

        try do
          # Inside start/5's uncommitted transaction, OwnerRepo observes acquire_lease/4's committed timestamp.
          [[acquired_until]] =
            Harness.scoped(
              "T1",
              ~s(SELECT lease_until_ms FROM "#{ctx.p}".elzoo_checkout_checkouts WHERE tenant = $1 AND checkout_id = $2),
              ["T1", "c-r13"]
            )

          assert acquired_until > 1_000_000_000_000

          # Pause right after start/5 commits locked/4's lease renewal and verify the renewed timestamp.
          Log.gate!(["commit"], task.pid)
          send(task.pid, :open)
          assert_receive {:gated, pid}, 5_000
          assert pid == task.pid

          [[renewed_until]] =
            Harness.scoped(
              "T1",
              ~s(SELECT lease_until_ms FROM "#{ctx.p}".elzoo_checkout_checkouts WHERE tenant = $1 AND checkout_id = $2),
              ["T1", "c-r13"]
            )

          assert renewed_until >= acquired_until
          assert renewed_until > 1_000_000_000_000
        after
          assert {:ok, %{state: :running}} = release(task)
        end
      after
        Harness.q!(FaultRepo, "SET search_path = DEFAULT")
      end
    end
  end

  describe "unreadable checkout data" do
    @unknown "elzoo-money/1 2000-01-01 EUR 978 2 100"

    test "either money field or a broken frame stops the run before charge", ctx do
      open!(ctx.b, top_up("old"))
      table = ~s("#{ctx.p}".elzoo_checkout_checkouts)
      [[original]] = Harness.scoped("T1", "SELECT declaration FROM #{table}")
      {:ok, encoded} = Money.Codec.encode(eur(100))
      assert [{first, size}, {second, size}] = :binary.matches(original, encoded)

      unreadable =
        for offset <- [first, second] do
          <<left::binary-size(^offset), _::binary-size(^size), right::binary>> = original
          left <> @unknown <> right
        end

      for bytes <- unreadable ++ [<<1>>] do
        Harness.scoped("T1", "UPDATE #{table} SET declaration = $1", [bytes])
        assert {:error, :unreadable} = get(ctx.b, "old")
        assert {:error, :unreadable} = resume(ctx.b, "old")
      end

      Harness.scoped("T1", "UPDATE #{table} SET declaration = $1", [original])
      assert %{state: :running, steps: []} = get!(ctx.b, "old")
    end

    test "unreadable invoice keeps the successful charge without requesting a refund", ctx do
      invoice!(ctx, "inv-old")
      open!(ctx.b, invoice_payment("old"))
      charged!(ctx, "old")
      Harness.scoped("T1", ~s{UPDATE "#{ctx.p}".elzoo_invoices SET total = $1}, [@unknown])
      assert {:error, :unreadable} = resume(ctx.b, "old")
      assert %{state: :running} = get!(ctx.b, "old")
      assert %{state: :succeeded} = step(ctx.b, "old", :charge)
      assert %{state: :started} = step(ctx.b, "old", :invoice)
      assert refunds(ctx, "old") == []
    end

    test "unreadable payment does not fail a started charge", ctx do
      open!(ctx.b, top_up("old"))
      assert {:ok, %{wait: %{for: :charge_intent}}} = resume(ctx.b, "old")

      Harness.scoped("T1", ~s{UPDATE "#{ctx.p}".elzoo_payment_payments SET amount = $1}, [
        @unknown
      ])

      assert {:error, :unreadable} = resume(ctx.b, "old")
      assert %{state: :running, steps: [%{state: :started}]} = get!(ctx.b, "old")
    end

    test "unreadable payment does not fail a pending refund", ctx do
      open!(ctx.b, top_up("old", to: "missing"))
      charged!(ctx, "old")
      assert {:ok, %{wait: %{for: :refund_intent}}} = resume(ctx.b, "old")

      Harness.scoped("T1", ~s{UPDATE "#{ctx.p}".elzoo_payment_payments SET amount = $1}, [
        @unknown
      ])

      assert {:error, :unreadable} = resume(ctx.b, "old")
      assert %{state: :compensating} = get!(ctx.b, "old")
      assert %{state: :succeeded} = step(ctx.b, "old", :charge)
    end

    test "a malformed compensation frame cannot drive a refund", ctx do
      open!(ctx.b, top_up("old", to: "missing"))
      charged!(ctx, "old")
      assert {:ok, %{wait: %{for: :refund_intent}}} = resume(ctx.b, "old")

      Harness.scoped(
        "T1",
        ~s{UPDATE "#{ctx.p}".elzoo_checkout_steps SET compensation = $1 WHERE step = 'charge'},
        [<<1>>]
      )

      assert {:error, :unreadable} = get(ctx.b, "old")
      assert {:error, :unreadable} = resume(ctx.b, "old")
    end
  end
end
