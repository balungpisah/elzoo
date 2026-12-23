# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/invoice_test_helper.exs", __DIR__)

defmodule Elzoo.InvoiceTest do
  # The cases share one database server and hold row locks across connections: not async.
  use ExUnit.Case, async: false
  alias Elzoo.Invoice

  alias Elzoo.InvoiceTest.{
    AppRepo,
    FaultRepo,
    Harness,
    OwnerRepo,
    PgTempRepo,
    RepeatableRepo,
    ShadowRepo
  }

  alias Elzoo.Money
  alias Elzoo.Money.{Codec, Registry}
  alias Elzoo.Pricing
  alias Elzoo.TenantIsolation, as: TI

  @moduletag :capture_log
  @denied :insufficient_privilege
  @repos [OwnerRepo, AppRepo, FaultRepo, RepeatableRepo]

  setup_all do
    if Enum.any?(@repos, &Process.whereis/1),
      do: raise("the invoice test Repos are already running")

    role = Harness.start_repos!()
    on_exit(fn -> Enum.each(@repos, &Harness.stop!/1) end)
    {:ok, role: role}
  end

  setup %{role: role} do
    p = Harness.install!(role)
    # on_exit runs last-registered first: the invariants, then the drop.
    on_exit(fn -> Harness.drop!(p) end)
    on_exit(fn -> Harness.assert_invariants!(p) end)
    {:ok, inv} = Invoice.new(repo: AppRepo, prefix: p)
    {:ok, p: p, inv: inv}
  end

  # ------------------------------------------------------------ fixtures

  defp currency(alpha) do
    {:ok, c} = Money.parse(alpha)
    c
  end

  defp money(minor, alpha \\ "EUR") do
    {:ok, a} = Money.from_minor_units(currency(alpha), minor)
    a
  end

  defp create(inv, id, opts \\ []) do
    Invoice.create(inv, Keyword.get(opts, :tenant, "T1"), %{
      invoice_id: id,
      billing_account: Keyword.get(opts, :account, "acct-1"),
      currency: currency(Keyword.get(opts, :alpha, "EUR")),
      series: Keyword.get(opts, :series, "S")
    })
  end

  defp adj(line_id, minor, alpha \\ "EUR"),
    do: {:adjustment, line_id, money(minor, alpha), "adjustment #{line_id}", "ref/#{line_id}"}

  defp add(inv, id, line, tenant \\ "T1"),
    do: Invoice.add_line(inv, tenant, %{invoice_id: id, line: line})

  defp finalize(inv, id, tenant \\ "T1"),
    do: Invoice.finalize(inv, tenant, %{invoice_id: id, issued_at_ms: 1_000, due_at_ms: 2_000})

  defp pay(inv, id, ref, minor, alpha \\ "EUR"),
    do:
      Invoice.apply_payment(inv, "T1", %{
        invoice_id: id,
        payment_ref: ref,
        amount: money(minor, alpha)
      })

  defp reverse(inv, id, rid, ref, amount) do
    amount = if is_integer(amount), do: money(amount), else: amount

    Invoice.reverse_payment(inv, "T1", %{
      invoice_id: id,
      reversal_id: rid,
      payment_ref: ref,
      amount: amount
    })
  end

  defp credit(inv, id, corrects, lines),
    do: Invoice.credit_note(inv, "T1", %{invoice_id: id, corrects: corrects, lines: lines})

  defp void(inv, id) do
    {:ok, %{revision: rev}} = get(inv, id)
    Invoice.void(inv, "T1", %{invoice_id: id, expected_revision: rev})
  end

  defp get(inv, id, tenant \\ "T1"), do: Invoice.get(inv, tenant, %{invoice_id: id})

  defp get!(inv, id) do
    {:ok, d} = get(inv, id)
    d
  end

  # An open invoice of one adjustment line of `minor`.
  defp open!(inv, id, minor, opts \\ []) do
    assert create(inv, id, opts) == {:ok, :applied}
    assert add(inv, id, adj("l1", minor)) == {:ok, :applied}
    assert {:ok, %{duplicate: false}} = finalize(inv, id)
    get!(inv, id)
  end

  # A refusal with this reason that commits nothing.
  defp refused(p, reason, fun) do
    before = Harness.truth(p)
    assert fun.() == {:error, reason}
    assert Harness.truth(p) == before
  end

  # A domain/pricing charge of 250 output tokens at 0.01 EUR each (2.50 EUR); `unknown` adds an
  # observation of unknown amount, which makes it incomplete.
  defp charge(opts \\ []) do
    body = %{
      card_id: "retail",
      version: 1,
      kind: :price,
      currency: currency(Keyword.get(opts, :alpha, "EUR")),
      rounding: :half_up,
      lines: [
        %{
          provider_id: "anthropic",
          model_id: "claude-a",
          unit: :output_tokens,
          rate: "0.01",
          per: 1,
          minimum: nil
        }
      ]
    }

    {:ok, hash} = Pricing.content_hash(body)
    row = &Map.merge(%{provider_id: "anthropic", model_id: "claude-a", unit: :output_tokens}, &1)

    rows =
      [row.(%{source: :provider_reported, known: 250, unknown_count: 0, count: 1})] ++
        if Keyword.get(opts, :unknown, false),
          do: [row.(%{source: :unknown, known: 0, unknown_count: 1, count: 1})],
          else: []

    {:ok, charge} =
      Pricing.price(Map.put(body, :content_hash, hash), %{
        tenant: "T1",
        period: "2026-11",
        rows: rows
      })

    charge
  end

  # A domain/plan fee line, built as data.
  defp fee(minor, alpha \\ "EUR"),
    do: %{
      subscription_id: "sub-1",
      period: %{index: 3, start_ms: 0, end_ms: 10},
      plan: %{plan_id: "pro", version: 2},
      amount: money(minor, alpha)
    }

  # Two calls started while another connection holds the invoice row `id`, released once both
  # wait in pg_locks: the results, sorted.
  defp behind_row(p, id, calls) do
    holder = Harness.hold_invoice!(p, "T1", id)
    tasks = Enum.map(calls, &Task.async/1)
    Harness.await_waiting!(length(calls))
    Harness.release!(holder)
    Enum.sort(Enum.map(tasks, &Task.await(&1, 20_000)))
  end

  # ------------------------------------------------------------ 1 numbering

  test "1 two concurrent finalizations of one series behind the series lock get 1 and 2",
       %{inv: inv, p: p} do
    for id <- ["a", "b"] do
      assert create(inv, id) == {:ok, :applied}
      assert add(inv, id, adj("l1", 100)) == {:ok, :applied}
    end

    # The series row exists, unused, so both finalizations meet it at its lock.
    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "INSERT INTO #{Harness.table(p, "elzoo_invoice_series")} VALUES ('T1', 'S', 0)"
         )}
      end)

    holder = Harness.hold_series!(p, "T1", "S")
    tasks = for id <- ["a", "b"], do: Task.async(fn -> finalize(inv, id) end)
    Harness.await_waiting!(2)
    Harness.release!(holder)

    results = Enum.map(tasks, &Task.await(&1, 20_000))
    assert Enum.sort(Enum.map(results, fn {:ok, r} -> r.number end)) == [1, 2]
    assert Enum.sort([get!(inv, "a").number, get!(inv, "b").number]) == [1, 2]
  end

  test "1 a finalization that fails after taking its number uses none", %{inv: inv, p: p} do
    {:ok, fault} = Invoice.new(repo: FaultRepo, prefix: p)
    assert create(inv, "f") == {:ok, :applied}
    assert add(inv, "f", adj("l1", 100)) == {:ok, :applied}

    FaultRepo.arm()
    refused(p, :unavailable, fn -> finalize(fault, "f") end)
    # The function had taken number 1 inside the transaction that the forced error rolled back.
    assert_received {:fault_after, {:ok, %{number: 1}}}
    assert get!(inv, "f").state == :draft

    assert {:ok, %{number: 1}} = finalize(inv, "f")
    assert open!(inv, "g", 5).number == 2
  end

  test "1 series are independent and a void keeps its number", %{inv: inv} do
    assert open!(inv, "s1", 100).number == 1
    assert open!(inv, "s2", 100).number == 2
    assert open!(inv, "o1", 100, series: "other").number == 1

    assert void(inv, "s2") == {:ok, :applied}
    assert %{state: :void, number: 2} = get!(inv, "s2")
    assert open!(inv, "s3", 100).number == 3
    assert open!(inv, "o2", 100, series: "other").number == 2
  end

  # ------------------------------------------------------------ 2 lines

  test "2 charge, fee and adjustment lines in the invoice's currency", %{inv: inv, p: p} do
    assert create(inv, "i") == {:ok, :applied}

    refused(p, :incomplete_charge, fn ->
      add(inv, "i", {:charge, "c0", charge(unknown: true), "usage"})
    end)

    c = charge()
    assert c.total == money(250)
    assert add(inv, "i", {:charge, "c1", c, "November usage"}) == {:ok, :applied}
    assert add(inv, "i", {:fee, "f1", fee(1_000), "Pro plan"}) == {:ok, :applied}
    assert add(inv, "i", {:fee, "f0", fee(0), "Free add-on"}) == {:ok, :applied}
    assert add(inv, "i", adj("a1", -50)) == {:error, :invalid}
    assert add(inv, "i", adj("a1", 50)) == {:ok, :applied}

    refused(p, :currency, fn -> add(inv, "i", adj("x", 50, "USD")) end)
    refused(p, :currency, fn -> add(inv, "i", {:charge, "x", charge(alpha: "JPY"), "usage"}) end)
    refused(p, :currency, fn -> add(inv, "i", {:fee, "x", fee(5, "USD"), "fee"}) end)

    # A repeated line_id: equal line duplicate, another line conflict.
    assert add(inv, "i", {:fee, "f1", fee(1_000), "Pro plan"}) == {:ok, :duplicate}
    refused(p, :conflict, fn -> add(inv, "i", {:fee, "f1", fee(1_001), "Pro plan"}) end)

    d = get!(inv, "i")
    assert d.total == money(1_300)

    assert [
             %{line_id: "c1", kind: :usage, amount: usage, source_ref: "retail/1/2026-11"},
             %{line_id: "f1", kind: :fee, amount: plan, source_ref: "sub-1/3"},
             %{line_id: "f0", kind: :fee, source_ref: "sub-1/3"},
             %{line_id: "a1", kind: :adjustment, description: "adjustment a1"}
           ] = d.lines

    assert usage == money(250) and plan == money(1_000)

    assert {:ok, %{number: 1}} = finalize(inv, "i")
    refused(p, {:state, :open}, fn -> add(inv, "i", adj("late", 5)) end)
  end

  # ------------------------------------------------------------ 3 finalize and posting

  test "3 a repeated finalize and mark_posted", %{inv: inv, p: p} do
    assert create(inv, "inv-1") == {:ok, :applied}
    assert create(inv, "inv-1") == {:ok, :duplicate}
    refused(p, :conflict, fn -> create(inv, "inv-1", account: "acct-2") end)
    refused(p, :conflict, fn -> create(inv, "inv-1", series: "T") end)
    refused(p, :conflict, fn -> create(inv, "inv-1", alpha: "USD") end)
    refused(p, :unknown_invoice, fn -> finalize(inv, "none") end)
    refused(p, :invalid, fn -> finalize(inv, "inv-1") end)
    assert add(inv, "inv-1", adj("l1", 100)) == {:ok, :applied}

    refused(p, :invalid, fn ->
      Invoice.finalize(inv, "T1", %{invoice_id: "inv-1", issued_at_ms: 2, due_at_ms: 1})
    end)

    first = %{number: 1, operation_id: "invoice/inv-1/issue", total: money(100), duplicate: false}
    assert finalize(inv, "inv-1") == {:ok, first}
    assert finalize(inv, "inv-1") == {:ok, %{first | duplicate: true}}

    assert %{state: :open, posting: %{operation_id: "invoice/inv-1/issue", state: :pending}} =
             get!(inv, "inv-1")

    mark = fn op, result ->
      Invoice.mark_posted(inv, "T1", %{invoice_id: "inv-1", operation_id: op, result: result})
    end

    assert mark.("invoice/inv-1/issue", :applied) == {:ok, :applied}
    assert get!(inv, "inv-1").posting.state == :posted
    assert mark.("invoice/inv-1/issue", :duplicate) == {:ok, :duplicate}
    refused(p, :conflict, fn -> mark.("invoice/other/issue", :applied) end)
    assert get!(inv, "inv-1").posting.state == :posted
  end

  # ------------------------------------------------------------ 4 payments

  test "4 partial, full, over and repeated payments", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    refused(p, :currency, fn -> pay(inv, "i", "usd", 10, "USD") end)
    assert pay(inv, "i", "p1", 30) == {:ok, :applied}
    assert %{state: :open, paid: paid} = get!(inv, "i")
    assert paid == money(30)

    refused(p, :over_payment, fn -> pay(inv, "i", "p2", 71) end)
    assert pay(inv, "i", "p2", 70) == {:ok, :applied}
    assert %{state: :paid} = get!(inv, "i")

    assert pay(inv, "i", "p1", 30) == {:ok, :duplicate}
    refused(p, :conflict, fn -> pay(inv, "i", "p1", 31) end)
    refused(p, {:state, :paid}, fn -> pay(inv, "i", "p3", 1) end)

    assert create(inv, "d") == {:ok, :applied}
    refused(p, {:state, :draft}, fn -> pay(inv, "d", "p1", 1) end)
  end

  test "4 two concurrent payments that together pass the payable: one over_payment",
       %{inv: inv, p: p} do
    open!(inv, "i", 100)

    assert behind_row(p, "i", [fn -> pay(inv, "i", "a", 60) end, fn -> pay(inv, "i", "b", 60) end]) ==
             [{:error, :over_payment}, {:ok, :applied}]

    assert %{state: :open, paid: paid} = get!(inv, "i")
    assert paid == money(60)
  end

  # ------------------------------------------------------------ 5 reversals

  test "5 reversal by amount and by the remaining amount", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    assert pay(inv, "i", "p1", 100) == {:ok, :applied}
    assert get!(inv, "i").state == :paid
    refused(p, :unknown_payment, fn -> reverse(inv, "i", "r0", "nope", 1) end)

    # The host's call after a partial refund of 30; a reversal_id equal to a payment_ref is
    # its own key.
    assert reverse(inv, "i", "p1", "p1", 30) == {:ok, :applied}
    assert %{state: :open, paid: paid} = get!(inv, "i")
    assert paid == money(70)
    assert reverse(inv, "i", "p1", "p1", 30) == {:ok, :duplicate}
    assert get!(inv, "i").paid == money(70)
    refused(p, :conflict, fn -> reverse(inv, "i", "p1", "p1", 31) end)
    refused(p, :conflict, fn -> reverse(inv, "i", "p1", "p1", :remaining) end)

    refused(p, :over_reversal, fn -> reverse(inv, "i", "big", "p1", 71) end)

    # The checkout's compensation takes back what remains, once.
    assert reverse(inv, "i", "checkout-1", "p1", :remaining) == {:ok, :applied}
    assert get!(inv, "i").paid == money(0)
    assert reverse(inv, "i", "checkout-1", "p1", :remaining) == {:ok, :duplicate}
    refused(p, :nothing_applied, fn -> reverse(inv, "i", "checkout-2", "p1", :remaining) end)
    refused(p, :over_reversal, fn -> reverse(inv, "i", "r9", "p1", 1) end)

    t = Harness.truth(p)
    assert Enum.map(t.reversals, &{&1.reversal_id, &1.amount}) == [{"checkout-1", 70}, {"p1", 30}]

    # Paid again by a new payment, the invoice is :paid again.
    assert pay(inv, "i", "p2", 100) == {:ok, :applied}
    assert get!(inv, "i").state == :paid
  end

  test "5 two concurrent reversals that together pass the applied amount: one over_reversal",
       %{inv: inv, p: p} do
    open!(inv, "i", 100)
    assert pay(inv, "i", "p1", 100) == {:ok, :applied}

    assert behind_row(p, "i", [
             fn -> reverse(inv, "i", "r1", "p1", 60) end,
             fn -> reverse(inv, "i", "r2", "p1", 60) end
           ]) == [{:error, :over_reversal}, {:ok, :applied}]

    assert %{state: :open, paid: paid} = get!(inv, "i")
    assert paid == money(40)
  end

  # ------------------------------------------------------------ 6 void and credit notes

  defp application(inv, id, ref, tenant \\ "T1"),
    do: Invoice.application(inv, tenant, %{invoice_id: id, payment_ref: ref})

  defp reversal(inv, id, rid, tenant \\ "T1"),
    do: Invoice.reversal(inv, tenant, %{invoice_id: id, reversal_id: rid})

  @doc false
  def forward(_event, _measurements, metadata, pid), do: send(pid, {:app_query, metadata.query})

  # The statements `fun` sent to AppRepo that name an invoice table, from the Repo's query
  # telemetry: without transaction control and the tenant scope of TenantIsolation.transact/3.
  defp reads(fun) do
    :ok =
      :telemetry.attach(
        "invoice-reads",
        [:elzoo, :invoice_test, :app_repo, :query],
        &__MODULE__.forward/4,
        self()
      )

    try do
      fun.()
    after
      :telemetry.detach("invoice-reads")
    end

    Stream.repeatedly(fn ->
      receive do
        {:app_query, sql} -> sql
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.filter(&(&1 =~ "elzoo_invoice"))
  end

  test "5 application/3 reads one application by its key", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    open!(inv, "other", 100)
    assert create(inv, "d") == {:ok, :applied}
    assert pay(inv, "i", "p1", 60) == {:ok, :applied}
    assert pay(inv, "i", "p2", 40) == {:ok, :applied}
    assert pay(inv, "other", "p1", 5) == {:ok, :applied}

    assert application(inv, "i", "p1") ==
             {:ok, %{invoice_id: "i", payment_ref: "p1", amount: money(60)}}

    # The same payment_ref on another invoice is another application.
    assert application(inv, "other", "p1") ==
             {:ok, %{invoice_id: "other", payment_ref: "p1", amount: money(5)}}

    # Absent keys: no invoice, a draft or open invoice without that application, exact bytes.
    assert application(inv, "nope", "p1") == {:error, :unknown_invoice}
    assert application(inv, "i", "p3") == {:error, :unknown_payment}
    assert application(inv, "i", "P1") == {:error, :unknown_payment}
    assert application(inv, "d", "p1") == {:error, :unknown_payment}

    # A reversal does not change what the application read answers: the amount applied.
    assert reverse(inv, "i", "r-b", "p1", 20) == {:ok, :applied}
    assert reverse(inv, "i", "r-a", "p1", :remaining) == {:ok, :applied}

    assert application(inv, "i", "p1") ==
             {:ok, %{invoice_id: "i", payment_ref: "p1", amount: money(60)}}

    # A key of another kind: a reversal_id is no payment_ref, and a refused payment left none.
    assert application(inv, "i", "r-a") == {:error, :unknown_payment}
    refused(p, :over_payment, fn -> pay(inv, "i", "big", 1000) end)
    assert application(inv, "i", "big") == {:error, :unknown_payment}

    # Read-only.
    before = Harness.truth(p)
    assert {:ok, _} = application(inv, "i", "p2")
    assert Harness.truth(p) == before
  end

  test "5 reversal/3 reads one reversal by its key with what was requested", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    open!(inv, "other", 100)
    assert pay(inv, "i", "p1", 60) == {:ok, :applied}
    assert pay(inv, "i", "p2", 40) == {:ok, :applied}
    assert pay(inv, "other", "p1", 5) == {:ok, :applied}
    assert reversal(inv, "i", "r-b") == {:error, :unknown_reversal}

    assert reverse(inv, "i", "r-b", "p1", 20) == {:ok, :applied}
    assert reverse(inv, "i", "r-other", "p2", 1) == {:ok, :applied}
    assert reverse(inv, "other", "r-b", "p1", 5) == {:ok, :applied}

    assert reversal(inv, "i", "r-b") ==
             {:ok,
              %{
                invoice_id: "i",
                reversal_id: "r-b",
                payment_ref: "p1",
                requested: money(20),
                amount: money(20)
              }}

    # An explicit 40 and :remaining with 40 left take back the same amount; `requested` tells
    # them apart.
    assert reverse(inv, "i", "r-a", "p1", :remaining) == {:ok, :applied}

    assert reversal(inv, "i", "r-a") ==
             {:ok,
              %{
                invoice_id: "i",
                reversal_id: "r-a",
                payment_ref: "p1",
                requested: :remaining,
                amount: money(40)
              }}

    # The same reversal_id on another invoice is another reversal; another payment's too.
    assert {:ok, %{payment_ref: "p1", amount: five}} = reversal(inv, "other", "r-b")
    assert five == money(5)
    assert {:ok, %{payment_ref: "p2"}} = reversal(inv, "i", "r-other")

    # Absent keys: no invoice, another case, a payment_ref used as a reversal_id, a refused
    # reversal.
    assert reversal(inv, "nope", "r-a") == {:error, :unknown_invoice}
    assert reversal(inv, "i", "R-a") == {:error, :unknown_reversal}
    assert reversal(inv, "i", "p1") == {:error, :unknown_reversal}
    refused(p, :over_reversal, fn -> reverse(inv, "i", "r-late", "p1", 1) end)
    assert reversal(inv, "i", "r-late") == {:error, :unknown_reversal}

    # Read-only.
    before = Harness.truth(p)
    assert {:ok, _} = reversal(inv, "i", "r-a")
    assert Harness.truth(p) == before
  end

  # Review of the first revision: a read that loads a payment's reversals has no row bound.
  test "5 application/3 and reversal/3 read at most one row each, whatever the invoice holds",
       %{inv: inv, p: p} do
    open!(inv, "i", 1000)
    assert pay(inv, "i", "p1", 500) == {:ok, :applied}
    assert pay(inv, "i", "p2", 300) == {:ok, :applied}
    for n <- 1..300, do: assert(reverse(inv, "i", "r#{n}", "p1", 1) == {:ok, :applied})
    for n <- 1..50, do: assert(reverse(inv, "i", "q#{n}", "p2", 1) == {:ok, :applied})

    # One statement each on the invoice tables, with every column of the invoice's and of the
    # application's or reversal's primary key bound by equality, and no other table read.
    assert [app_sql] = reads(fn -> assert {:ok, %{amount: _}} = application(inv, "i", "p1") end)
    assert app_sql =~ "a.tenant = i.tenant AND a.invoice_id = i.invoice_id AND a.payment_ref = $3"
    assert app_sql =~ "WHERE i.tenant = $1 AND i.invoice_id = $2"
    refute app_sql =~ "elzoo_invoice_reversals"

    assert [rev_sql] = reads(fn -> assert {:ok, %{amount: _}} = reversal(inv, "i", "r7") end)
    assert rev_sql =~ "r.tenant = i.tenant AND r.invoice_id = i.invoice_id AND r.reversal_id = $3"
    assert rev_sql =~ "WHERE i.tenant = $1 AND i.invoice_id = $2"
    refute rev_sql =~ "elzoo_invoice_applications"

    # Those columns are the primary keys, so each result has at most one row by the keys
    # alone, with no dependence on a plan, and the lookup needs no scan of other rows.
    for {table, key} <- [
          {"elzoo_invoices", ["tenant", "invoice_id"]},
          {"elzoo_invoice_applications", ["tenant", "invoice_id", "payment_ref"]},
          {"elzoo_invoice_reversals", ["tenant", "invoice_id", "reversal_id"]}
        ] do
      assert Harness.q!(
               OwnerRepo,
               "SELECT a.attname::text FROM pg_catalog.pg_index x JOIN pg_catalog.pg_attribute a ON a.attrelid = x.indrelid AND a.attnum = ANY(x.indkey) WHERE x.indrelid = pg_catalog.to_regclass($1) AND x.indisprimary ORDER BY pg_catalog.array_position(x.indkey::int2[], a.attnum)",
               [~s("#{p}".#{table})]
             ) == Enum.map(key, &[&1])
    end
  end

  test "5 application/3 and reversal/3 bounds, tenant isolation and a caller transaction",
       %{inv: inv} do
    open!(inv, "i", 100)
    assert pay(inv, "i", "p1", 60) == {:ok, :applied}
    assert reverse(inv, "i", "r1", "p1", 10) == {:ok, :applied}
    assert create(inv, "t2", tenant: "T2") == {:ok, :applied}

    # Another tenant sees neither the invoice nor its application nor its reversal.
    assert application(inv, "i", "p1", "T2") == {:error, :unknown_invoice}
    assert application(inv, "t2", "p1") == {:error, :unknown_invoice}
    assert reversal(inv, "i", "r1", "T2") == {:error, :unknown_invoice}
    assert reversal(inv, "t2", "r1") == {:error, :unknown_invoice}

    for {fun, key} <- [{&Invoice.application/3, :payment_ref}, {&Invoice.reversal/3, :reversal_id}] do
      for bad <- [
            %{},
            %{invoice_id: "i"},
            %{:invoice_id => "i", key => "k", :extra => 1},
            %{:invoice_id => "", key => "k"},
            %{:invoice_id => String.duplicate("x", 101), key => "k"},
            %{:invoice_id => "i", key => ""},
            %{:invoice_id => "i", key => String.duplicate("x", 257)},
            %{:invoice_id => "i", key => <<0xFF>>},
            %{:invoice_id => "i", key => :k},
            nil
          ],
          do: assert(fun.(inv, "T1", bad) == {:error, :invalid})

      assert fun.(inv, "", %{:invoice_id => "i", key => "k"}) == {:error, :invalid}

      assert fun.(%{inv | prefix: "Bad"}, "T1", %{:invoice_id => "i", key => "k"}) ==
               {:error, :invalid}
    end

    # The other function's request is not this one's.
    assert Invoice.application(inv, "T1", %{invoice_id: "i", reversal_id: "r1"}) ==
             {:error, :invalid}

    assert Invoice.reversal(inv, "T1", %{invoice_id: "i", payment_ref: "p1"}) == {:error, :invalid}

    assert {:ok, {:error, :in_transaction}} =
             AppRepo.transaction(fn -> application(inv, "i", "p1") end)

    assert {:ok, {:error, :in_transaction}} =
             AppRepo.transaction(fn -> reversal(inv, "i", "r1") end)
  end

  test "6 void with nothing paid, with a payment and after a credit note", %{inv: inv, p: p} do
    assert create(inv, "d") == {:ok, :applied}
    assert void(inv, "d") == {:ok, :applied}
    assert %{state: :void, number: nil} = get!(inv, "d")

    open!(inv, "o", 100)
    {:ok, %{revision: rev}} = get(inv, "o")

    refused(p, :stale_revision, fn ->
      Invoice.void(inv, "T1", %{invoice_id: "o", expected_revision: rev - 1})
    end)

    assert void(inv, "o") == {:ok, :applied}
    assert %{state: :void, number: 1, posting: %{state: :pending}} = get!(inv, "o")

    # The host records its post of the voided invoice's operation before it reverses it.
    assert Invoice.mark_posted(inv, "T1", %{
             invoice_id: "o",
             operation_id: "invoice/o/issue",
             result: :duplicate
           }) == {:ok, :applied}

    assert %{state: :void, posting: %{state: :posted}} = get!(inv, "o")

    open!(inv, "paid", 100)
    assert pay(inv, "paid", "p1", 10) == {:ok, :applied}
    refused(p, :paid_amount, fn -> void(inv, "paid") end)

    open!(inv, "cr", 100)
    assert credit(inv, "cn", "cr", [adj("c1", -40)]) == {:ok, :applied}
    assert {:ok, %{number: 4}} = finalize(inv, "cn")
    refused(p, :credited, fn -> void(inv, "cr") end)
    refused(p, {:state, :issued}, fn -> void(inv, "cn") end)

    # A draft credit note may be voided.
    assert credit(inv, "cn2", "cr", [adj("c1", -10)]) == {:ok, :applied}
    assert void(inv, "cn2") == {:ok, :applied}
    refused(p, {:state, :void}, fn -> finalize(inv, "cn2") end)
  end

  test "6 a draft credit note of an invoice voided meanwhile is never issued", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    assert credit(inv, "cn", "i", [adj("c1", -40)]) == {:ok, :applied}
    assert void(inv, "i") == {:ok, :applied}
    refused(p, {:state, :void}, fn -> finalize(inv, "cn") end)
    refused(p, {:state, :void}, fn -> credit(inv, "cn3", "i", [adj("c1", -1)]) end)
  end

  test "6 credit notes within the payable", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    refused(p, :over_credit, fn -> credit(inv, "cn0", "i", [adj("c1", -60), adj("c2", -41)]) end)
    refused(p, :invalid, fn -> credit(inv, "cn0", "i", [adj("c1", 10)]) end)
    refused(p, :currency, fn -> credit(inv, "cn0", "i", [adj("c1", -1, "USD")]) end)

    assert credit(inv, "cn1", "i", [adj("c1", -25), adj("c2", -15)]) == {:ok, :applied}
    assert credit(inv, "cn1", "i", [adj("c1", -25), adj("c2", -15)]) == {:ok, :duplicate}
    refused(p, :conflict, fn -> credit(inv, "cn1", "i", [adj("c1", -25)]) end)
    assert %{kind: :credit_note, state: :draft, corrects: "i", number: nil} = get!(inv, "cn1")

    assert {:ok, %{number: 2, operation_id: "invoice/cn1/issue", total: total}} =
             finalize(inv, "cn1")

    assert total == money(-40)

    assert %{state: :issued, series: "S", billing_account: "acct-1", posting: %{state: :pending}} =
             get!(inv, "cn1")

    assert %{state: :open, credited: credited, payable: payable} = get!(inv, "i")
    assert credited == money(40) and payable == money(60)

    refused(p, :over_payment, fn -> pay(inv, "i", "p1", 61) end)
    assert pay(inv, "i", "p1", 60) == {:ok, :applied}
    assert get!(inv, "i").state == :paid
  end

  test "6 two drafts that each fit but together pass the payable", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    assert credit(inv, "a", "i", [adj("c1", -60)]) == {:ok, :applied}
    assert credit(inv, "b", "i", [adj("c1", -50)]) == {:ok, :applied}
    assert {:ok, %{number: 2}} = finalize(inv, "a")
    refused(p, :over_credit, fn -> finalize(inv, "b") end)
    assert get!(inv, "i").credited == money(60)
  end

  test "6 two concurrent finalizations of drafts that together pass the payable", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    assert credit(inv, "a", "i", [adj("c1", -60)]) == {:ok, :applied}
    assert credit(inv, "b", "i", [adj("c1", -50)]) == {:ok, :applied}

    # Both wait on the corrected invoice's row, which each finalize/3 locks first.
    assert [{:error, :over_credit}, {:ok, %{number: 2}}] =
             behind_row(p, "i", [fn -> finalize(inv, "a") end, fn -> finalize(inv, "b") end])

    assert get!(inv, "i").credited in [money(60), money(50)]
  end

  test "6 a repeated credit_note/3 that waited while its first call was created and finalized",
       %{inv: inv} do
    open!(inv, "i", 100)
    me = self()
    handler = "elz367-pause-#{System.unique_integer()}"

    # The repeat pauses right after its plain read of the credit note (not yet created), before it
    # locks the corrected invoice's row.
    :telemetry.attach(
      handler,
      [:elzoo, :invoice_test, :app_repo, :query],
      fn _, _, meta, _ ->
        if Process.get(:pause_after_read) == true and meta.params == ["T1", "cn"] and
             not String.contains?(meta.query, "FOR ") do
          Process.delete(:pause_after_read)
          send(me, {:paused, self()})

          receive do
            :go -> :ok
          end
        end
      end,
      nil
    )

    repeat =
      Task.async(fn ->
        Process.put(:pause_after_read, true)
        credit(inv, "cn", "i", [adj("c1", -60)])
      end)

    assert_receive {:paused, pid}, 10_000
    assert credit(inv, "cn", "i", [adj("c1", -60)]) == {:ok, :applied}
    assert {:ok, %{number: 2}} = finalize(inv, "cn")
    send(pid, :go)
    result = Task.await(repeat, 20_000)
    :telemetry.detach(handler)

    # Its payable is now 40, but the existing credit note decides: the same request duplicate.
    assert result == {:ok, :duplicate}
    assert get!(inv, "i").credited == money(60)
  end

  test "6 a credit note on a paid invoice shows a credit balance", %{inv: inv} do
    open!(inv, "i", 100)
    assert pay(inv, "i", "p1", 100) == {:ok, :applied}
    assert credit(inv, "cn", "i", [adj("c1", -40)]) == {:ok, :applied}
    assert {:ok, %{number: 2}} = finalize(inv, "cn")
    assert %{state: :paid, credit_balance: balance, paid: paid} = get!(inv, "i")
    assert balance == money(40) and paid == money(100)

    # A credit note that leaves paid equal to the payable makes an open invoice :paid.
    open!(inv, "j", 100)
    assert pay(inv, "j", "p1", 70) == {:ok, :applied}
    assert credit(inv, "cnj", "j", [adj("c1", -30)]) == {:ok, :applied}
    assert {:ok, %{number: 4}} = finalize(inv, "cnj")
    assert %{state: :paid, credit_balance: zero} = get!(inv, "j")
    assert zero == money(0)
  end

  test "6 a zero-total invoice finalizes :paid with no posting", %{inv: inv, p: p} do
    assert create(inv, "z") == {:ok, :applied}
    assert add(inv, "z", {:fee, "f0", fee(0), "Free plan"}) == {:ok, :applied}

    assert finalize(inv, "z") ==
             {:ok, %{number: 1, operation_id: nil, total: money(0), duplicate: false}}

    assert %{state: :paid, posting: nil} = get!(inv, "z")

    refused(p, :conflict, fn ->
      Invoice.mark_posted(inv, "T1", %{
        invoice_id: "z",
        operation_id: "invoice/z/issue",
        result: :applied
      })
    end)

    # An invoice takes no negative line; a credit note whose total is not negative is
    # :invalid_total at its finalize/3.
    assert create(inv, "n") == {:ok, :applied}
    assert add(inv, "n", adj("l1", -11)) == {:error, :invalid}
    assert add(inv, "n", adj("l1", 10)) == {:ok, :applied}
    assert {:ok, _} = finalize(inv, "n")
    assert credit(inv, "cn", "n", [adj("c1", -5)]) == {:ok, :applied}
    assert add(inv, "cn", adj("c2", 5)) == {:ok, :applied}
    refused(p, :invalid_total, fn -> finalize(inv, "cn") end)
  end

  # ------------------------------------------------------------ 7 row security and Needs

  test "7 row security as the application role", %{inv: inv, p: p, role: role} do
    Harness.role_guard!(role)
    assert Invoice.verify(inv) == :ok

    assert create(inv, "t2", tenant: "T2") == {:ok, :applied}
    assert add(inv, "t2", adj("l1", 100), "T2") == {:ok, :applied}
    assert {:ok, %{number: 1}} = finalize(inv, "t2", "T2")

    refused(p, :unknown_invoice, fn -> get(inv, "t2") end)
    refused(p, :unknown_invoice, fn -> pay(inv, "t2", "p1", 1) end)
    refused(p, :unknown_invoice, fn -> finalize(inv, "t2") end)
    refused(p, :unknown_invoice, fn -> credit(inv, "cn", "t2", [adj("c1", -1)]) end)

    # T1's series S starts at 1, independent of T2's.
    assert open!(inv, "t1", 100).number == 1
    assert pay(inv, "t1", "p1", 40) == {:ok, :applied}
    assert reverse(inv, "t1", "r1", "p1", 10) == {:ok, :applied}

    probe = fn sql ->
      {:error, {:probe, result}} =
        TI.transact(AppRepo, %{tenant: "T1"}, fn -> {:error, {:probe, Harness.q(AppRepo, sql)}} end)

      result
    end

    for t <- Harness.tables() do
      assert {:ok, %{rows: [["T1"]]}} = probe.("SELECT DISTINCT tenant FROM #{Harness.table(p, t)}")
    end

    zero = "'" <> elem(Money.Codec.encode(money(0)), 1) <> "'"

    for sql <- [
          "INSERT INTO #{Harness.table(p, "elzoo_invoices")} (tenant, invoice_id, kind, billing_account, currency, series, state, total, paid, credited, revision, request_digest) VALUES ('T2', 'x', 'invoice', 'a', #{zero}, 'S', 'draft', #{zero}, #{zero}, #{zero}, 1, decode(repeat('00', 32), 'hex'))",
          "INSERT INTO #{Harness.table(p, "elzoo_invoice_lines")} VALUES ('T2', 't2', 'x', 2, 'fee', 'd', #{zero}, 'r')",
          "INSERT INTO #{Harness.table(p, "elzoo_invoice_applications")} VALUES ('T2', 't2', 'x', #{zero})",
          "INSERT INTO #{Harness.table(p, "elzoo_invoice_reversals")} VALUES ('T2', 't2', 'x', 'p', 'remaining', #{zero})",
          "INSERT INTO #{Harness.table(p, "elzoo_invoice_series")} VALUES ('T2', 'other', 0)"
        ],
        do: assert({:error, %Postgrex.Error{postgres: %{code: @denied}}} = probe.(sql))

    for t <- Harness.tables(),
        do:
          assert(
            {:error, %Postgrex.Error{postgres: %{code: @denied}}} =
              probe.("DELETE FROM #{Harness.table(p, t)}")
          )
  end

  # A search_path that names a schema with its own current_setting(text) ahead of pg_catalog:
  # inside a REPEATABLE READ transaction the unqualified call reads that schema's answer. The
  # isolation check reads pg_catalog.current_setting and still refuses the write.
  test "7 a current_setting ahead of pg_catalog does not pass the isolation check", %{
    p: p,
    role: role
  } do
    shadow = "elzoo_shadow_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    Harness.q!(OwnerRepo, ~s(CREATE SCHEMA "#{shadow}"))
    on_exit(fn -> Harness.q!(OwnerRepo, ~s(DROP SCHEMA "#{shadow}" CASCADE)) end)

    Harness.q!(
      OwnerRepo,
      ~s|CREATE FUNCTION "#{shadow}".current_setting(text) RETURNS text LANGUAGE sql AS $$SELECT 'read committed'::text$$|
    )

    Harness.q!(OwnerRepo, ~s(GRANT USAGE ON SCHEMA "#{shadow}" TO "#{role}"))

    {:ok, pid} =
      ShadowRepo.start_link(
        url: Harness.url!(),
        log: false,
        pool_size: 1,
        parameters: [search_path: ~s("#{shadow}", pg_catalog)],
        after_connect: {Harness, :connect, [role, "repeatable read"]}
      )

    Process.unlink(pid)
    on_exit(fn -> Harness.stop!(ShadowRepo) end)

    levels =
      "SELECT current_setting('transaction_isolation'), pg_catalog.current_setting('transaction_isolation')"

    # The control: the shadow answers the unqualified call; the level is REPEATABLE READ.
    assert {:ok, [["read committed", "repeatable read"]]} =
             ShadowRepo.transaction(fn -> Harness.q!(ShadowRepo, levels) end)

    {:ok, sr} = Invoice.new(repo: ShadowRepo, prefix: p)
    before = Harness.truth(p)
    assert create(sr, "n") == {:error, :isolation}
    assert Harness.truth(p) == before
  end

  test "7 a caller transaction, a repeatable read Repo and a missing schema", %{inv: inv, p: p} do
    open!(inv, "i", 100)
    assert pay(inv, "i", "p1", 10) == {:ok, :applied}
    assert create(inv, "d") == {:ok, :applied}
    me = self()
    handler = "elz367-#{System.unique_integer()}"

    calls = fn b ->
      [
        Invoice.create(b, "T1", %{
          invoice_id: "n",
          billing_account: "a",
          currency: currency("EUR"),
          series: "S"
        }),
        Invoice.add_line(b, "T1", %{invoice_id: "d", line: adj("l1", 1)}),
        Invoice.finalize(b, "T1", %{invoice_id: "d", issued_at_ms: 1, due_at_ms: 1}),
        Invoice.mark_posted(b, "T1", %{
          invoice_id: "i",
          operation_id: "invoice/i/issue",
          result: :applied
        }),
        Invoice.apply_payment(b, "T1", %{invoice_id: "i", payment_ref: "p2", amount: money(1)}),
        Invoice.reverse_payment(b, "T1", %{
          invoice_id: "i",
          reversal_id: "r",
          payment_ref: "p1",
          amount: :remaining
        }),
        Invoice.void(b, "T1", %{invoice_id: "d", expected_revision: 1}),
        Invoice.credit_note(b, "T1", %{invoice_id: "cn", corrects: "i", lines: [adj("c", -1)]})
      ]
    end

    {:ok, results} =
      AppRepo.transaction(fn ->
        :telemetry.attach(
          handler,
          [:elzoo, :invoice_test, :app_repo, :query],
          fn _, _, meta, _ -> send(me, {:query, meta.query}) end,
          nil
        )

        results = calls.(inv) ++ [get(inv, "i")]
        :telemetry.detach(handler)
        results
      end)

    assert results == List.duplicate({:error, :in_transaction}, 9)
    refute_received {:query, _}

    {:ok, rr} = Invoice.new(repo: RepeatableRepo, prefix: p)
    before = Harness.truth(p)
    assert calls.(rr) == List.duplicate({:error, :isolation}, 8)
    assert Harness.truth(p) == before
    assert {:ok, %{paid: paid}} = get(rr, "i")
    assert paid == money(10)

    {:ok, missing} = Invoice.new(repo: AppRepo, prefix: "elz367_missing")
    assert calls.(missing) ++ [get(missing, "i")] == List.duplicate({:error, :unavailable}, 9)
    assert {:error, _} = Invoice.verify(missing)
    assert Harness.truth(p) == before
  end

  # ------------------------------------------------------------ bounds

  test "bounds of new/1, the migration and request texts", %{inv: inv, p: p} do
    for opts <- [
          [],
          [repo: AppRepo],
          [repo: AppRepo, prefix: "Bad"],
          [repo: nil, prefix: "x"],
          [repo: AppRepo, prefix: "x", extra: 1],
          %{repo: AppRepo, prefix: "x"}
        ],
        do: assert(Invoice.new(opts) == {:error, :invalid})

    assert_raise ArgumentError, fn -> Elzoo.Invoice.Migration.install("bad-prefix") end

    id100 = String.duplicate("i", 100)

    assert create(inv, id100,
             account: String.duplicate("a", 128),
             series: String.duplicate("s", 128)
           ) == {:ok, :applied}

    assert add(
             inv,
             id100,
             {:adjustment, String.duplicate("l", 128), money(1), String.duplicate("é", 512),
              String.duplicate("r", 256)}
           ) == {:ok, :applied}

    assert {:ok, %{operation_id: op}} = finalize(inv, id100)
    assert byte_size(op) == 114

    refused(p, :invalid, fn -> create(inv, id100 <> "i") end)
    refused(p, :invalid, fn -> create(inv, "x", account: String.duplicate("a", 129)) end)
    refused(p, :invalid, fn -> create(inv, "x", series: String.duplicate("s", 129)) end)
    refused(p, :invalid, fn -> create(inv, "x", series: "s\n") end)
    refused(p, :invalid, fn -> create(inv, "x", tenant: String.duplicate("t", 129)) end)

    assert create(inv, "d") == {:ok, :applied}

    for line <- [
          {:adjustment, String.duplicate("l", 129), money(1), "d", "r"},
          {:adjustment, "l", money(1), String.duplicate("d", 1025), "r"},
          {:adjustment, "l", money(1), "", "r"},
          {:adjustment, "l", money(1), "d", String.duplicate("r", 257)},
          {:adjustment, "l", money(0), "d", "r"},
          {:fee, "l", %{fee(1) | subscription_id: 1}, "d"},
          {:charge, "l",
           %{
             charge()
             | card: %{card_id: String.duplicate("c", 128), version: 1},
               period: String.duplicate("p", 128)
           }, "d"},
          {:other, "l"}
        ],
        do: refused(p, :invalid, fn -> add(inv, "d", line) end)

    for n <- 1..256, do: assert(add(inv, "d", adj("l#{n}", 1)) == {:ok, :applied})
    refused(p, :invalid, fn -> add(inv, "d", adj("l257", 1)) end)
    assert length(get!(inv, "d").lines) == 256

    open!(inv, "c", 300)
    refused(p, :invalid, fn -> credit(inv, "cn", "c", []) end)
    refused(p, :invalid, fn -> credit(inv, "cn", "c", Enum.map(1..257, &adj("c#{&1}", -1))) end)
    refused(p, :invalid, fn -> credit(inv, "cn", "c", [adj("c1", -1), adj("c1", -1)]) end)
    refused(p, :invalid, fn -> credit(inv, "cn", "c", [{:fee, "f", fee(1), "d"}]) end)
    assert credit(inv, "cn", "c", Enum.map(1..256, &adj("c#{&1}", -1))) == {:ok, :applied}
    refused(p, :invalid, fn -> pay(inv, "c", String.duplicate("p", 257), 1) end)
    refused(p, :invalid, fn -> reverse(inv, "c", String.duplicate("r", 257), "p", 1) end)
    refused(p, :invalid, fn -> reverse(inv, "c", "r", "p", money(0)) end)
    refused(p, :invalid, fn -> Invoice.get(inv, "T1", %{invoice_id: "c", extra: 1}) end)
  end

  test "R12-8: stopped/unstarted Repo returns {:error, :unavailable} while unrelated errors raise" do
    defmodule UnstartedInvoiceRepo do
      use Ecto.Repo, otp_app: :elzoo, adapter: Ecto.Adapters.Postgres
    end

    defmodule MidStopInvoiceRepo do
      def in_transaction?, do: false

      def transact(fun), do: UnstartedInvoiceRepo.transact(fun)
    end

    defmodule FaultInvoiceRepo do
      def in_transaction?, do: false
      def transact(_fun), do: raise(ArgumentError, "bad configuration")
    end

    defmodule PrefixSpoofInvoiceRepo do
      def in_transaction?, do: false
      def transact(_fun), do: raise(RuntimeError, "could not lookup Ecto repo unrelated failure")
    end

    {:ok, stopped} = Elzoo.Invoice.new(repo: UnstartedInvoiceRepo, prefix: "public")

    assert {:error, :unavailable} =
             Elzoo.Invoice.get(stopped, "T1", %{invoice_id: "inv-1"})

    assert {:error, :unavailable} = Elzoo.Invoice.verify(stopped)

    assert {:error, :unavailable} =
             Elzoo.Invoice.get(%{stopped | repo: MidStopInvoiceRepo}, "T1", %{invoice_id: "inv-1"})

    assert_raise ArgumentError, "bad configuration", fn ->
      Elzoo.Invoice.get(%{stopped | repo: FaultInvoiceRepo}, "T1", %{invoice_id: "inv-1"})
    end

    assert_raise RuntimeError, "could not lookup Ecto repo unrelated failure", fn ->
      Elzoo.Invoice.get(%{stopped | repo: PrefixSpoofInvoiceRepo}, "T1", %{invoice_id: "inv-1"})
    end

    assert_raise UndefinedFunctionError, fn ->
      Elzoo.Invoice.get(%{stopped | repo: String}, "T1", %{invoice_id: "inv-1"})
    end
  end

  defp extract(version) do
    held = Registry.latest(Registry.default())
    dir = Registry.module_info(:compile)[:source] |> to_string() |> Path.dirname()

    Path.join([dir, "iso4217", held <> ".tsv"])
    |> File.read!()
    |> String.replace("# version\t#{held}", "# version\t#{version}")
    |> String.replace("# current_published\t#{held}", "# current_published\t#{version}")
  end

  defp digest(fields),
    do: :crypto.hash(:sha256, Enum.map(fields, &[<<byte_size(&1)::32>>, &1]))

  defp start_pg_temp_repo!(role) do
    {:ok, pid} =
      PgTempRepo.start_link(
        url: Harness.url!(),
        log: false,
        pool_size: 1,
        after_connect: {Harness, :connect, [role, nil]}
      )

    Process.unlink(pid)
    on_exit(fn -> Harness.stop!(PgTempRepo) end)

    Harness.q!(PgTempRepo, "CREATE DOMAIN pg_temp.text AS pg_catalog.text CHECK (false)")
    Harness.q!(PgTempRepo, "CREATE DOMAIN pg_temp.int4 AS pg_catalog.int4 CHECK (false)")
    :ok
  end

  test "pg_temp domain shadowing on default search_path does not break invoice writes", %{
    p: p,
    role: role
  } do
    start_pg_temp_repo!(role)

    # Live control on default search_path: unqualified array casts hit pg_temp domains.
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Harness.q(PgTempRepo, "SELECT * FROM unnest($1::text[])", [["l1"]])

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Harness.q(PgTempRepo, "SELECT * FROM unnest($1::int4[])", [[1]])

    {:ok, pt} = Invoice.new(repo: PgTempRepo, prefix: p)
    assert create(pt, "i-pt") == {:ok, :applied}
    assert add(pt, "i-pt", adj("l1", 100)) == {:ok, :applied}
    assert {:ok, %{number: 1}} = finalize(pt, "i-pt")
    assert pay(pt, "i-pt", "p1", 60) == {:ok, :applied}
    assert reverse(pt, "i-pt", "r1", "p1", 20) == {:ok, :applied}
    assert credit(pt, "cn-pt", "i-pt", [adj("c1", -30), adj("c2", -10)]) == {:ok, :applied}
    assert {:ok, %{number: 2}} = finalize(pt, "cn-pt")
    assert %{state: :open, paid: paid, credited: credited} = get!(pt, "i-pt")
    assert paid == money(40) and credited == money(40)
  end

  test "cross-registry-version idempotency uses version-free value_bytes while retaining Codec.encode columns",
       %{role: role} do
    # Use an isolated schema so stored pre-bump snapshot rows are not decoded against the
    # single-snapshot default registry by setup's on_exit Harness.assert_invariants!/1.
    p2 = Harness.install!(role)
    on_exit(fn -> Harness.drop!(p2) end)
    {:ok, inv2} = Invoice.new(repo: AppRepo, prefix: p2)

    held = Registry.latest(Registry.default())
    old = "2026-06-01"
    registry = Registry.build!([extract(old), extract(held)])
    assert registry.versions == [old, held]

    old_encode = fn minor, alpha ->
      {:ok, c} = Money.parse(alpha, registry: registry, version: old)
      {:ok, a} = Money.from_minor_units(c, minor, registry: registry)
      {:ok, bytes} = Codec.encode(a, registry: registry)

      assert bytes ==
               "elzoo-money/1 #{old} #{c.alpha} #{String.pad_leading(Integer.to_string(c.numeric), 3, "0")} #{c.minor_unit} #{minor}"

      {a, bytes}
    end

    # 1. create/3 stores a version-free v2 digest and retains Codec.encode bytes in currency.
    {old_zero_eur, old_zero_eur_bytes} = old_encode.(0, "EUR")
    {:ok, old_zero_value} = Codec.value_bytes(old_zero_eur, registry: registry)
    assert old_zero_value == "elzoo-money-value/1 EUR 978 2 0"

    assert create(inv2, "inv-v2") == {:ok, :applied}

    {:ok, [[stored_currency, stored_digest]]} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "SELECT currency, request_digest FROM #{Harness.table(p2, "elzoo_invoices")} WHERE tenant = 'T1' AND invoice_id = 'inv-v2'"
         )}
      end)

    assert stored_currency == "elzoo-money/1 #{held} EUR 978 2 0"

    assert stored_digest ==
             digest(["elzoo-invoice/create/2", "inv-v2", "acct-1", old_zero_value, "S"])

    # Simulate an invoice written under the earlier snapshot with the v2 digest.
    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "UPDATE #{Harness.table(p2, "elzoo_invoices")} SET currency = $1, total = $1, paid = $1, credited = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-v2'",
           [old_zero_eur_bytes]
         )}
      end)

    assert create(inv2, "inv-v2") == {:ok, :duplicate}
    assert create(inv2, "inv-v2", alpha: "USD") == {:error, :conflict}
    assert create(inv2, "inv-v2", series: "OTHER") == {:error, :conflict}

    # 2. Legacy v1 create/3 row written under an earlier snapshot still deduplicates across bump.
    v1_create_digest =
      digest(["elzoo-invoice/create/1", "inv-v1", "acct-1", old_zero_eur_bytes, "S"])

    assert create(inv2, "inv-v1") == {:ok, :applied}

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "UPDATE #{Harness.table(p2, "elzoo_invoices")} SET currency = $1, total = $1, paid = $1, credited = $1, request_digest = $2 WHERE tenant = 'T1' AND invoice_id = 'inv-v1'",
           [old_zero_eur_bytes, v1_create_digest]
         )}
      end)

    assert create(inv2, "inv-v1") == {:ok, :duplicate}
    assert create(inv2, "inv-v1", alpha: "USD") == {:error, :conflict}
    assert create(inv2, "inv-v1", account: "acct-2") == {:error, :conflict}

    # Malformed non-date version token in legacy create row is rejected as :conflict.
    bad_zero = String.replace(old_zero_eur_bytes, " #{old} ", " 2026-6-1 ")
    bad_v1_digest = digest(["elzoo-invoice/create/1", "inv-v1", "acct-1", bad_zero, "S"])

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "UPDATE #{Harness.table(p2, "elzoo_invoices")} SET currency = $1, request_digest = $2 WHERE tenant = 'T1' AND invoice_id = 'inv-v1'",
           [bad_zero, bad_v1_digest]
         )}
      end)

    assert create(inv2, "inv-v1") == {:error, :conflict}

    # 3. add_line/3 deduplicates against earlier-snapshot stored line amount.
    {_old_100, old_100_bytes} = old_encode.(100, "EUR")
    assert create(inv2, "inv-line") == {:ok, :applied}
    assert add(inv2, "inv-line", adj("l1", 100)) == {:ok, :applied}

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "UPDATE #{Harness.table(p2, "elzoo_invoice_lines")} SET amount = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-line' AND line_id = 'l1'",
           [old_100_bytes]
         )}
      end)

    assert add(inv2, "inv-line", adj("l1", 100)) == {:ok, :duplicate}
    assert add(inv2, "inv-line", adj("l1", 101)) == {:error, :conflict}
    assert add(inv2, "inv-line", adj("l1", 100, "USD")) == {:error, :conflict}

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "UPDATE #{Harness.table(p2, "elzoo_invoice_lines")} SET amount = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-line' AND line_id = 'l1'",
           [String.replace(old_100_bytes, " #{old} ", " 2026-6-1 ")]
         )}
      end)

    assert add(inv2, "inv-line", adj("l1", 100)) == {:error, :conflict}

    # 4. apply_payment/3 and reverse_payment/3 deduplicate against earlier-snapshot rows.
    {_old_60, old_60_bytes} = old_encode.(60, "EUR")
    {_old_30, old_30_bytes} = old_encode.(30, "EUR")
    open!(inv2, "inv-pay", 100)
    assert pay(inv2, "inv-pay", "p1", 60) == {:ok, :applied}
    assert reverse(inv2, "inv-pay", "r1", "p1", 30) == {:ok, :applied}

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoice_applications")} SET amount = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-pay' AND payment_ref = 'p1'",
          [old_60_bytes]
        )

        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoice_reversals")} SET requested = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-pay' AND reversal_id = 'r1'",
          [old_30_bytes]
        )

        {:ok, :updated}
      end)

    assert pay(inv2, "inv-pay", "p1", 60) == {:ok, :duplicate}
    assert pay(inv2, "inv-pay", "p1", 61) == {:error, :conflict}
    assert pay(inv2, "inv-pay", "p1", 60, "USD") == {:error, :conflict}

    assert reverse(inv2, "inv-pay", "r1", "p1", 30) == {:ok, :duplicate}
    assert reverse(inv2, "inv-pay", "r1", "p1", 31) == {:error, :conflict}
    assert reverse(inv2, "inv-pay", "r1", "p1", :remaining) == {:error, :conflict}
    assert reverse(inv2, "inv-pay", "r1", "p2", 30) == {:error, :conflict}

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoice_applications")} SET amount = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-pay' AND payment_ref = 'p1'",
          [String.replace(old_60_bytes, " #{old} ", " 2026-6-1 ")]
        )

        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoice_reversals")} SET requested = $1 WHERE tenant = 'T1' AND invoice_id = 'inv-pay' AND reversal_id = 'r1'",
          [String.replace(old_30_bytes, " #{old} ", " 2026-6-1 ")]
        )

        {:ok, :updated}
      end)

    assert pay(inv2, "inv-pay", "p1", 60) == {:error, :conflict}
    assert reverse(inv2, "inv-pay", "r1", "p1", 30) == {:error, :conflict}

    # 5. credit_note/3 stores a version-free v2 digest and still matches legacy v1 rows.
    {old_neg25, old_neg25_bytes} = old_encode.(-25, "EUR")
    {old_neg15, old_neg15_bytes} = old_encode.(-15, "EUR")
    {:ok, old_neg25_value} = Codec.value_bytes(old_neg25, registry: registry)
    {:ok, old_neg15_value} = Codec.value_bytes(old_neg15, registry: registry)

    cn_lines = [adj("c1", -25), adj("c2", -15)]
    assert credit(inv2, "cn-v2", "inv-pay", cn_lines) == {:ok, :applied}

    {:ok, [[stored_cn_digest]]} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        {:ok,
         Harness.q!(
           OwnerRepo,
           "SELECT request_digest FROM #{Harness.table(p2, "elzoo_invoices")} WHERE tenant = 'T1' AND invoice_id = 'cn-v2'"
         )}
      end)

    assert stored_cn_digest ==
             digest([
               "elzoo-invoice/credit-note/2",
               "cn-v2",
               "inv-pay",
               "c1",
               "adjustment c1",
               old_neg25_value,
               "ref/c1",
               "c2",
               "adjustment c2",
               old_neg15_value,
               "ref/c2"
             ])

    # Rewrite cn-v2 to simulate a legacy v1 credit note stored under the earlier snapshot.
    v1_cn_digest =
      digest([
        "elzoo-invoice/credit-note/1",
        "cn-v2",
        "inv-pay",
        "c1",
        "adjustment c1",
        old_neg25_bytes,
        "ref/c1",
        "c2",
        "adjustment c2",
        old_neg15_bytes,
        "ref/c2"
      ])

    {:ok, _} =
      TI.transact(OwnerRepo, %{tenant: "T1"}, fn ->
        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoices")} SET request_digest = $1 WHERE tenant = 'T1' AND invoice_id = 'cn-v2'",
          [v1_cn_digest]
        )

        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoice_lines")} SET amount = $1 WHERE tenant = 'T1' AND invoice_id = 'cn-v2' AND line_id = 'c1'",
          [old_neg25_bytes]
        )

        Harness.q!(
          OwnerRepo,
          "UPDATE #{Harness.table(p2, "elzoo_invoice_lines")} SET amount = $1 WHERE tenant = 'T1' AND invoice_id = 'cn-v2' AND line_id = 'c2'",
          [old_neg15_bytes]
        )

        {:ok, :updated}
      end)

    start_pg_temp_repo!(role)
    {:ok, pt2} = Invoice.new(repo: PgTempRepo, prefix: p2)

    # Legacy v1 credit note retry succeeds even under pg_temp.text domain shadowing.
    assert credit(pt2, "cn-v2", "inv-pay", cn_lines) == {:ok, :duplicate}
    assert credit(inv2, "cn-v2", "inv-pay", Enum.reverse(cn_lines)) == {:error, :conflict}
    assert credit(inv2, "cn-v2", "inv-pay", [adj("c1", -25)]) == {:error, :conflict}
    assert credit(inv2, "cn-v2", "inv-pay", [adj("c1", -26), adj("c2", -15)]) == {:error, :conflict}
  end
end
