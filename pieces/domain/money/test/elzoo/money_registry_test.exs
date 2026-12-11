# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.MoneyRegistryTest do
  use ExUnit.Case, async: true
  alias Elzoo.Money, as: M
  alias Elzoo.Money.{Amount, Codec, Currency, Registry}
  alias Elzoo.Money.Registry.Source

  @extract_path Path.expand("../../lib/elzoo/money/iso4217/2026-09-17.tsv", __DIR__)
  @extract File.read!(@extract_path)
  @v1 "2026-09-17"
  @v2 "2027-01-01"

  # Independent reading of the extract (not the registry's loader).
  defp rows(text) do
    for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "#") do
      [table, alpha, numeric, minor, withdrawal, fund] = String.split(line, "\t")

      %{
        table: table,
        alpha: alpha,
        numeric: numeric,
        minor: minor,
        withdrawal: withdrawal,
        fund: fund
      }
    end
  end

  defp header(text) do
    for "# " <> line <- String.split(text, "\n"),
        [k, v] <- [String.split(line, "\t", parts: 2)],
        into: %{},
        do: {k, v}
  end

  describe "dated extract" do
    test "the header records sources, publication dates, download date and SHA-256" do
      h = header(@extract)
      assert h["version"] == @v1 and h["current_published"] == @v1
      assert h["historic_published"] == "2026-01-01"
      assert h["downloaded"] == "2026-11-08"

      assert h["current_sha256"] ==
               "33139b438657d1cee116ba737807ea71d19d6de4b90f799a09c56f0cc6a1b0ff"

      assert h["historic_sha256"] ==
               "98fde2423cdb916dd59dcf5fe96222edad8fa198d865c1c83dbc464b9cc52387"

      assert h["current_source"] =~ ~r{^https://www\.six-group\.com/.+/list-one\.xml$}
      assert h["historic_source"] =~ ~r{^https://www\.six-group\.com/.+/list-three\.xml$}
      assert Registry.default().versions == [@v1]
    end

    test "row counts match the pinned sources" do
      rows = rows(@extract)
      current = Enum.filter(rows, &(&1.table == "current"))
      historic = Enum.filter(rows, &(&1.table == "historic"))
      assert {length(current), length(historic)} == {280, 169}

      assert current
             |> Enum.reject(&(&1.alpha == ""))
             |> Enum.map(& &1.alpha)
             |> Enum.uniq()
             |> length() == 178

      assert historic |> Enum.map(& &1.alpha) |> Enum.uniq() |> length() == 137
      snapshot = Registry.default().snapshots[@v1]
      assert map_size(snapshot) == 307
      assert Enum.count(snapshot, fn {_, e} -> e.status == :active end) == 178
    end
  end

  describe "dataset law, both directions" do
    test "every currency-bearing current row resolves by alpha and numeric to the same canonical value" do
      for %{table: "current", alpha: alpha} = row <- rows(@extract), alpha != "" do
        minor = if row.minor == "N.A.", do: :not_applicable, else: String.to_integer(row.minor)
        numeric = String.to_integer(row.numeric)
        assert {:ok, by_alpha} = M.parse(alpha)
        assert {:ok, by_numeric} = M.parse_numeric(row.numeric)
        assert by_alpha == by_numeric, alpha

        assert %Currency{alpha: ^alpha, numeric: ^numeric, minor_unit: ^minor, status: :active} =
                 by_alpha

        assert {:ok, ^by_alpha} = M.parse(String.downcase(alpha))
      end
    end

    test "each other current row contains no alpha, numeric or minor unit" do
      empty = for %{table: "current", alpha: ""} = row <- rows(@extract), do: row
      assert length(empty) == 3
      for row <- empty, do: assert({row.numeric, row.minor, row.withdrawal} == {"", "", ""})
    end

    test "every historic row is retained and resolves by alpha with its numeric code or absence" do
      registry = Registry.default()

      for %{table: "historic"} = row <- rows(@extract) do
        assert {:ok, c} = M.parse(row.alpha)
        entry = Registry.entry(registry, @v1, row.alpha)
        numeric = if row.numeric == "", do: nil, else: String.to_integer(row.numeric)

        assert Enum.any?(
                 entry.rows,
                 &(&1.table == :historic and &1.numeric == numeric and
                     &1.withdrawal == row.withdrawal)
               ),
               "#{row.alpha} lacks its historic row"

        case c.status do
          :active ->
            assert numeric == c.numeric

          {:retired, latest} ->
            assert c.numeric == numeric
            assert c.minor_unit == :not_recorded
            assert latest in Enum.map(entry.rows, & &1.withdrawal)
        end

        if numeric do
          assert {:ok, candidates} = M.numeric_candidates(row.numeric)
          assert Enum.any?(candidates, &(&1.alpha == row.alpha))
        end
      end
    end

    test "every registry entry is represented by a source row" do
      rows = rows(@extract)

      for {alpha, entry} <- Registry.default().snapshots[@v1] do
        table = if entry.status == :active, do: "current", else: "historic"
        assert Enum.any?(rows, &(&1.table == table and &1.alpha == alpha)), alpha
        refute entry.retained
      end
    end

    test "N.A., missing numeric, reused numeric codes and retired codes are explicit" do
      for code <- ~w(XAU XXX XTS XDR) do
        assert {:ok, %Currency{minor_unit: :not_applicable, status: :active} = c} = M.parse(code)
        assert M.from_minor_units(c, 1) == {:error, {:no_minor_unit, code}}
      end

      for code <- ~w(XFO XFU XRE),
          do: assert({:ok, %Currency{numeric: nil, minor_unit: :not_recorded}} = M.parse(code))

      assert {:ok,
              %Currency{status: {:retired, "2023-01"}, numeric: 191, minor_unit: :not_recorded} =
                hrk} =
               M.parse("HRK")

      assert M.from_minor_units(hrk, 100) == {:error, {:retired_currency, "HRK"}}
      assert {:ok, %Currency{status: {:retired, "1985-07"}}} = M.parse("ARP")
      assert {:ok, %Currency{status: {:retired, "1989 to 1990"}}} = M.parse("ARY")
      assert {:ok, %Currency{status: {:retired, "1989-1990"}}} = M.parse("VNC")
      assert M.parse_numeric("191") == {:error, {:unknown_currency, "191"}}

      assert M.numeric_candidates("191") ==
               {:ok, [%{alpha: "HRD", versions: [@v1]}, %{alpha: "HRK", versions: [@v1]}]}

      assert {:ok, peru} = M.numeric_candidates("604")
      assert Enum.map(peru, & &1.alpha) == ~w(PEH PEI PEN PES)
      assert {:ok, %Currency{alpha: "PEN"}} = M.parse_numeric("604")
    end

    test "parse distinguishes malformed from unknown" do
      for bad <- [" EUR", "EUR ", "EU", "EURO", "E$R", "", "€UR", "eu1", nil, :EUR, 978],
          do: assert(M.parse(bad) == {:error, {:malformed_code, bad}}, inspect(bad))

      assert M.parse("XYZ") == {:error, {:unknown_currency, "XYZ"}}
      assert M.parse("qqq") == {:error, {:unknown_currency, "QQQ"}}

      for bad <- ["97", "9780", " 978", "97a", 978, nil],
          do: assert(M.parse_numeric(bad) == {:error, {:malformed_code, bad}})

      assert M.parse_numeric("000") == {:error, {:unknown_currency, "000"}}
      assert {:ok, %Currency{alpha: "XXX", minor_unit: :not_applicable}} = M.parse_numeric("999")
    end
  end

  # A synthetic next version: EUR leaves the current list, ISK changes its
  # exponent, XQQ takes the retired numeric code 191, FIM is absent from both.
  defp next_version do
    lines = String.split(@extract, "\n")

    lines =
      for line <- lines,
          not String.starts_with?(line, "current\tEUR\t"),
          not String.starts_with?(line, "historic\tFIM\t") do
        line
        |> String.replace("# version\t#{@v1}", "# version\t#{@v2}")
        |> String.replace("# current_published\t#{@v1}", "# current_published\t#{@v2}")
        |> String.replace("current\tISK\t352\t0\t", "current\tISK\t352\t2\t")
      end

    lines
    |> List.insert_at(13, "current\tXQQ\t191\t2\t\tfalse")
    |> Enum.join("\n")
  end

  defp folded, do: Registry.build!([next_version(), @extract])

  describe "update rule (synthetic next version)" do
    test "previously admitted codes are retained with their identity and exponent" do
      r = folded()
      assert r.versions == [@v1, @v2]
      assert {:ok, eur2} = M.parse("EUR", registry: r)

      assert %Currency{minor_unit: 2, numeric: 978, status: {:retired, :not_recorded}, version: @v2} =
               eur2

      assert {:ok, %Amount{minor_units: 100}} = M.from_minor_units(eur2, 100, registry: r)

      assert {:ok, %Currency{status: {:retired, "2002-03"}}} = M.parse("FIM", registry: r)
      assert Registry.entry(r, @v2, "FIM").retained
      assert Map.keys(r.snapshots[@v1]) -- Map.keys(r.snapshots[@v2]) == []
    end

    test "old bytes decode to their original identity and version status after the update" do
      r = folded()
      {:ok, eur1} = M.parse("EUR", version: @v1, registry: r)
      {:ok, amount} = M.from_minor_units(eur1, 12345, registry: r)
      {:ok, bytes} = Codec.encode(amount, registry: r)
      assert bytes == "elzoo-money/1 2026-09-17 EUR 978 2 12345"
      assert Codec.decode(bytes, registry: r) == {:ok, amount}
      assert Codec.decode(bytes) == {:ok, amount}
      assert M.current_status(eur1, registry: r) == {:ok, {:retired, :not_recorded}}

      {:ok, isk1} = M.parse("ISK", version: @v1, registry: r)
      {:ok, isk2} = M.parse("ISK", version: @v2, registry: r)
      assert {isk1.minor_unit, isk2.minor_unit} == {0, 2}
      {:ok, old} = M.from_minor_units(isk1, 500, registry: r)
      {:ok, new} = M.from_minor_units(isk2, 500, registry: r)
      {:ok, old_bytes} = Codec.encode(old, registry: r)
      assert Codec.decode(old_bytes, registry: r) == {:ok, old}
      assert M.to_decimal_string(old, registry: r) == {:ok, "500"}
      assert M.to_decimal_string(new, registry: r) == {:ok, "5.00"}

      assert M.add(old, new, registry: r) ==
               {:error, {:currency_mismatch, %{left: "ISK", right: "ISK"}}}

      {:ok, eur2} = M.parse("EUR", registry: r)
      {:ok, later} = M.from_minor_units(eur2, 5, registry: r)
      assert {:ok, %Amount{minor_units: 12350}} = M.add(amount, later, registry: r)

      # Version-free value_bytes and equal?/3 stay stable across registry updates
      # when ISO currency identity {alpha, numeric, minor_unit} is unchanged, and
      # reject amounts whose minor unit changed between snapshots.
      {:ok, same_eur2} = M.from_minor_units(eur2, 12345, registry: r)
      assert {:ok, vb1} = Codec.value_bytes(amount, registry: r)
      assert {:ok, vb2} = Codec.value_bytes(same_eur2, registry: r)
      assert vb1 == "elzoo-money-value/1 EUR 978 2 12345"
      assert vb1 == vb2
      assert M.equal?(amount, same_eur2, registry: r) == {:ok, true}
      assert M.equal?(amount, later, registry: r) == {:ok, false}
      assert M.equal?(old, new, registry: r) == {:ok, false}
      assert {:ok, vb_old} = Codec.value_bytes(old, registry: r)
      assert {:ok, vb_new} = Codec.value_bytes(new, registry: r)
      refute vb_old == vb_new
    end

    test "a newly retired code takes its withdrawal only from new historic rows" do
      r = folded()
      # EUR's only historic row (a country-level withdrawal) was already held
      # while EUR was active; it is not the code's retirement date.
      assert Registry.entry(r, @v1, "EUR").status == :active
      assert {:ok, %Currency{status: {:retired, :not_recorded}}} = M.parse("EUR", registry: r)

      with_row =
        next_version() <> "\nhistoric\tEUR\t978\t\t2026-12\tfalse\n"

      r2 = Registry.build!([with_row, @extract])
      assert {:ok, %Currency{status: {:retired, "2026-12"}}} = M.parse("EUR", registry: r2)
      # A code already retired keeps the latest of all its rows.
      assert {:ok, %Currency{status: {:retired, "2023-01"}}} = M.parse("HRK", registry: r2)
    end

    test "a three-version fold keeps :not_recorded until new retirement evidence appears" do
      v3 = String.replace(next_version(), "\t#{@v2}", "\t2027-06-01")
      r = Registry.build!([@extract, next_version(), v3])
      assert r.versions == [@v1, @v2, "2027-06-01"]

      for version <- [@v2, "2027-06-01"],
          do: assert(Registry.entry(r, version, "EUR").status == {:retired, :not_recorded}, version)

      v3_row = v3 <> "\nhistoric\tEUR\t978\t\t2027-05\tfalse\n"
      r2 = Registry.build!([@extract, next_version(), v3_row])
      assert Registry.entry(r2, @v2, "EUR").status == {:retired, :not_recorded}
      assert Registry.entry(r2, "2027-06-01", "EUR").status == {:retired, "2027-05"}

      # A code retired before the first held version keeps its latest row across versions.
      for version <- r.versions,
          do: assert(Registry.entry(r, version, "HRK").status == {:retired, "2023-01"})
    end

    test "an explicit version option is validated by every value function" do
      r = folded()
      {:ok, eur1} = M.parse("EUR", version: @v1, registry: r)
      {:ok, amount} = M.from_minor_units(eur1, 100, registry: r)
      {:ok, bytes} = Codec.encode(amount, registry: r)
      unheld = [registry: r, version: "2030-01-01"]
      other = [registry: r, version: @v2]
      same = [registry: r, version: @v1]

      for opts <- [unheld, [registry: r, version: nil]] do
        expected = {:error, {:unknown_registry_version, Keyword.fetch!(opts, :version)}}
        assert M.from_minor_units(eur1, 100, opts) == expected
        assert M.from_decimal_string(eur1, "1.00", opts) == expected
        assert M.from_decimal(eur1, Decimal.new(1, 1, 0), :down, opts) == expected
        assert M.add(amount, amount, opts) == expected
        assert M.subtract(amount, amount, opts) == expected
        assert M.compare(amount, amount, opts) == expected
        assert M.negate(amount, opts) == expected
        assert M.allocate(amount, [1, 1], :first, opts) == expected
        assert M.round(amount, 0, :down, opts) == expected
        assert M.to_decimal(amount, opts) == expected
        assert M.to_decimal_string(amount, opts) == expected
        assert M.current_status(eur1, opts) == expected
        assert M.numeric_candidates("978", opts) == expected
        assert Codec.encode(amount, opts) == expected
        assert Codec.decode(bytes, opts) == expected
        assert Codec.decode("bad", opts) == expected
      end

      forged = {:error, {:forged_currency, eur1}}
      assert M.from_minor_units(eur1, 100, other) == forged
      assert M.add(amount, amount, other) == forged
      assert M.allocate(amount, [1, 1], :first, other) == forged
      assert M.round(amount, 0, :down, other) == forged
      assert M.to_decimal_string(amount, other) == forged
      assert M.current_status(eur1, other) == forged
      assert Codec.encode(amount, other) == forged
      assert {:error, {:forged_currency, %{version: @v1}}} = Codec.decode(bytes, other)

      assert {:ok, %Amount{minor_units: 200}} = M.add(amount, amount, same)
      assert Codec.decode(bytes, same) == {:ok, amount}
      assert {:ok, ^bytes} = Codec.encode(amount, same)

      assert M.numeric_candidates("191", registry: r, version: @v1) ==
               {:ok, [%{alpha: "HRD", versions: [@v1]}, %{alpha: "HRK", versions: [@v1]}]}
    end

    test "version-qualified active lookup distinguishes reused numeric codes" do
      r = folded()
      assert {:ok, %Currency{alpha: "XQQ"}} = M.parse_numeric("191", version: @v2, registry: r)

      assert M.parse_numeric("191", version: @v1, registry: r) ==
               {:error, {:unknown_currency, "191"}}

      assert M.numeric_candidates("191", registry: r) ==
               {:ok,
                [
                  %{alpha: "HRD", versions: [@v1, @v2]},
                  %{alpha: "HRK", versions: [@v1, @v2]},
                  %{alpha: "XQQ", versions: [@v2]}
                ]}
    end

    test "negative control: a fold that deletes is caught by the retention check" do
      retains? = fn r ->
        Map.keys(r.snapshots[@v1]) -- Map.keys(r.snapshots[List.last(r.versions)]) == []
      end

      deleting = Registry.build!([next_version()])

      deleting = %{
        deleting
        | snapshots: Map.put(deleting.snapshots, @v1, Registry.default().snapshots[@v1]),
          versions: [@v1, @v2]
      }

      assert retains?.(folded())
      refute retains?.(deleting)
    end

    test "build rejects duplicate versions, disagreeing rows and repeated active numerics" do
      assert_raise ArgumentError, ~r/duplicate extract version/, fn ->
        Registry.build!([@extract, @extract])
      end

      disagree =
        String.replace(
          @extract,
          "current\tEUR\t978\t2\t\tfalse\ncurrent\tALL",
          "current\tEUR\t978\t3\t\tfalse\ncurrent\tALL"
        )

      assert disagree != @extract
      assert_raise ArgumentError, ~r/rows of EUR disagree/, fn -> Registry.build!([disagree]) end

      repeat = @extract <> "current\tXQQ\t978\t2\t\tfalse\n"

      assert_raise ArgumentError, ~r/active numeric codes repeat/, fn ->
        Registry.build!([repeat])
      end

      assert_raise ArgumentError, ~r/lacks current_sha256/, fn ->
        @extract
        |> String.replace(~r/# current_sha256\t[0-9a-f]+\n/, "")
        |> then(&Registry.build!([&1]))
      end
    end
  end

  describe "version-specific membership and forgery" do
    test "values not in effect at their stated version are forged_currency" do
      r = folded()
      {:ok, xqq2} = M.parse("XQQ", registry: r)
      {:ok, isk1} = M.parse("ISK", version: @v1, registry: r)
      {:ok, isk2} = M.parse("ISK", version: @v2, registry: r)
      {:ok, eur1} = M.parse("EUR", version: @v1, registry: r)
      {:ok, eur2} = M.parse("EUR", version: @v2, registry: r)

      forged = [
        %{xqq2 | version: @v1},
        %{isk2 | version: @v1},
        %{isk1 | version: @v2},
        %{eur2 | status: :active},
        %{eur1 | status: {:retired, :not_recorded}},
        %{eur1 | numeric: 999},
        %{eur1 | minor_unit: 3},
        %{eur1 | alpha: "USD"}
      ]

      for c <- forged do
        assert M.from_minor_units(c, 1, registry: r) == {:error, {:forged_currency, c}}, inspect(c)
        assert M.current_status(c, registry: r) == {:error, {:forged_currency, c}}
      end

      assert M.from_minor_units(%{eur1 | version: "2030-01-01"}, 1, registry: r) ==
               {:error, {:unknown_registry_version, "2030-01-01"}}

      for other <- ["EUR", :EUR, {:MoneyCurrency, {:String, ~c"EUR"}, 978, 2}, %{alpha: "EUR"}],
          do: assert(M.from_minor_units(other, 1) == {:error, {:forged_currency, other}})

      {:ok, good} = M.from_minor_units(eur1, 1, registry: r)
      hand_built = %Amount{currency: %{eur1 | minor_unit: 0}, minor_units: 1}
      assert {:error, {:forged_currency, _}} = M.add(good, hand_built, registry: r)
      assert {:error, {:forged_currency, _}} = Codec.encode(hand_built, registry: r)
    end

    test "decode refuses identities from another version, unknown versions and non-canonical bytes" do
      r = folded()

      assert {:error, {:forged_currency, _}} =
               Codec.decode("elzoo-money/1 2026-09-17 XQQ 191 2 100", registry: r)

      assert {:error, {:forged_currency, _}} =
               Codec.decode("elzoo-money/1 2026-09-17 ISK 352 2 100", registry: r)

      assert {:error, {:forged_currency, _}} =
               Codec.decode("elzoo-money/1 2027-01-01 ISK 352 0 100", registry: r)

      assert {:error, {:forged_currency, _}} =
               Codec.decode("elzoo-money/1 2026-09-17 EUR 978 3 100")

      assert {:error, {:forged_currency, _}} =
               Codec.decode("elzoo-money/1 2026-09-17 HRK 191 2 100")

      assert Codec.decode("elzoo-money/1 2030-01-01 EUR 978 2 1") ==
               {:error, {:unknown_registry_version, "2030-01-01"}}

      assert Codec.decode("elzoo-money/1 2026-09-17 QQQ 001 2 1") ==
               {:error, {:unknown_currency, "QQQ"}}

      for bad <- [
            "elzoo-money/1 2026-09-17 EUR 978 2 -0",
            "elzoo-money/1 2026-09-17 EUR 978 2 007",
            "elzoo-money/1 2026-09-17 EUR 978 2 +7",
            "elzoo-money/1 2026-09-17 EUR 978 2 1.5",
            "elzoo-money/1 2026-09-17 eur 978 2 1",
            "elzoo-money/1 2026-09-17 EUR 978 02 1",
            "elzoo-money/1  2026-09-17 EUR 978 2 1",
            "elzoo-money/1 2026-09-17 EUR 978 2 1 ",
            "elzoo-money/2 2026-09-17 EUR 978 2 1",
            "elzoo-money/1 2026-09-17 EUR 978 2 " <> String.duplicate("9", 120),
            :bytes,
            nil
          ],
          do: assert(Codec.decode(bad) == {:error, {:malformed_amount, bad}}, inspect(bad))
    end

    test "codec round trip for JPY, BHD, EUR, CLF and negative amounts" do
      for {code, minor, text} <- [
            {"JPY", 1000, "1000"},
            {"BHD", 1234, "1.234"},
            {"EUR", -5, "-0.05"},
            {"CLF", 12345, "1.2345"}
          ] do
        {:ok, c} = M.parse(code)
        {:ok, a} = M.from_minor_units(c, minor)
        assert {:ok, bytes} = Codec.encode(a)

        assert bytes ==
                 "elzoo-money/1 #{@v1} #{code} #{String.pad_leading(Integer.to_string(c.numeric), 3, "0")} #{c.minor_unit} #{minor}"

        assert Codec.decode(bytes) == {:ok, a}
        assert M.to_decimal_string(a) == {:ok, text}
      end
    end
  end

  @forged %{versions: ["bogus"], snapshots: %{}, active_numeric: %{}, sources: %{}}

  # The default with every entry's numeric and minor_unit as a float: == to
  # the default (== equates 978.0 and 978), but not ===.
  defp float_copy do
    r = Registry.default()

    float = fn
      n when is_integer(n) -> n * 1.0
      other -> other
    end

    snapshots =
      Map.new(r.snapshots, fn {v, s} ->
        {v,
         Map.new(s, fn {alpha, e} ->
           {alpha, %{e | numeric: float.(e.numeric), minor_unit: float.(e.minor_unit)}}
         end)}
      end)

    %{r | snapshots: snapshots}
  end

  # The same registry with version `from` renamed to `to` in every field.
  defp renamed(r, from, to) do
    rename = fn map -> map |> Map.delete(from) |> Map.put(to, map[from]) end

    %{
      versions: Enum.map(r.versions, &if(&1 == from, do: to, else: &1)),
      snapshots: rename.(r.snapshots),
      active_numeric: rename.(r.active_numeric),
      sources: rename.(r.sources)
    }
  end

  defp put_entry(r, alpha, fun), do: update_in(r, [:snapshots, @v1, alpha], fun)

  # Values of the checked struct's shape that check/1 did not return. The
  # closures of this test module would return a valid registry and report a
  # call, so a refusal is not a walk of what they return.
  defp forged_checked do
    test = self()

    reads = fn ->
      send(test, :forged_closure_called)
      Registry.default()
    end

    {:ok, genuine} = Registry.check(folded())

    [
      test_module_closure: %Registry.Checked{read: reads},
      other_index: %Registry.Checked{read: other_index(genuine.read)},
      external_capture: %Registry.Checked{read: &Registry.default/0},
      plain_map:
        Map.new(__struct__: Registry.Checked, read: fn _ -> send(test, :forged_closure_called) end)
    ]
  end

  # The genuine closure with its index edited in the external term format
  # (NEW_FUN_EXT): module, type and arity come from the bytes, the name not.
  defp other_index(read) do
    <<131, 112, size::32, arity, uniq::binary-16, index::32, rest::binary>> =
      :erlang.term_to_binary(read)

    :erlang.binary_to_term(
      <<131, 112, size::32, arity, uniq::binary-16, index + 1::32, rest::binary>>
    )
  end

  # Every function taking registry:, called with `opts` (inputs resolved under
  # the default at #{@v1}, which every registry of these tests holds).
  defp registry_calls(opts) do
    {:ok, eur} = M.parse("EUR", version: @v1)
    {:ok, a} = M.from_minor_units(eur, 1234)
    {:ok, b} = M.from_minor_units(eur, -5)
    {:ok, bytes} = Codec.encode(a)

    [
      M.parse("EUR", opts),
      M.parse("ISK", opts),
      M.parse("bad!", opts),
      M.parse_numeric("978", opts),
      M.parse_numeric("191", opts),
      M.numeric_candidates("191", opts),
      M.current_status(eur, opts),
      M.from_minor_units(eur, 100, opts),
      M.from_decimal_string(eur, "1.25", opts),
      M.from_decimal(eur, Decimal.new(1, 1255, -3), :half_even, opts),
      M.add(a, b, opts),
      M.subtract(a, b, opts),
      M.compare(a, b, opts),
      M.negate(a, opts),
      M.allocate(a, [1, 2], :spread, opts),
      M.round(a, 1, :half_up, opts),
      M.to_decimal(a, opts),
      M.to_decimal_string(a, opts),
      Codec.encode(a, opts),
      Codec.decode(bytes, opts),
      Codec.decode("bad", opts)
    ]
  end

  describe "registry check" do
    test "valid?/1 accepts the default and values build!/1 returns" do
      assert Registry.valid?(Registry.default())
      assert Registry.valid?(folded())
      assert Registry.valid?(Registry.build!([@extract]))
      assert Registry.valid?(Registry.build!([@extract, next_version()]))
      # The renaming helper of the refusal cases keeps a valid registry valid.
      assert Registry.valid?(renamed(folded(), @v2, "2027-02-01"))
    end

    test "valid?/1 refuses one value per failure" do
      d = Registry.default()
      r = folded()
      eur = d.snapshots[@v1]["EUR"]
      usd = d.snapshots[@v1]["USD"]
      # A retired entry with a numeric code: not in the active index.
      hrk = d.snapshots[@v1]["HRK"]
      assert {hrk.numeric, elem(hrk.status, 0)} == {191, :retired}

      refused = [
        # not a map with exactly the four keys
        forged: @forged,
        not_map: :none,
        list: Map.to_list(d),
        missing_key: Map.delete(d, :sources),
        extra_key: Map.put(d, :extra, %{}),
        struct: Map.put(d, :__struct__, Registry),
        # versions
        empty_versions: %{d | versions: []},
        versions_not_list: %{d | versions: @v1},
        improper_versions: %{r | versions: [@v1 | @v2]},
        non_binary_version: %{d | versions: [:v]},
        malformed_version: renamed(d, @v1, "2026-9-17"),
        duplicate_versions: %{r | versions: [@v1, @v1, @v2]},
        descending_versions: %{r | versions: [@v2, @v1]},
        # maps keyed by exactly the versions
        snapshots_not_map: %{d | snapshots: [{@v1, d.snapshots[@v1]}]},
        snapshots_missing_version: %{r | snapshots: Map.delete(r.snapshots, @v2)},
        snapshots_extra_version: put_in(d, [:snapshots, @v2], d.snapshots[@v1]),
        active_numeric_missing_version: %{r | active_numeric: Map.delete(r.active_numeric, @v1)},
        active_numeric_extra_version: put_in(d, [:active_numeric, @v2], %{}),
        sources_missing_version: %{d | sources: %{}},
        sources_extra_version: put_in(d, [:sources, @v2], %{}),
        sources_not_map: %{d | sources: nil},
        # snapshot entries
        snapshot_not_map: put_in(d, [:snapshots, @v1], []),
        snapshot_struct:
          put_in(d, [:snapshots, @v1], %M.Currency{
            alpha: "EUR",
            numeric: 978,
            minor_unit: 2,
            status: :active,
            version: @v1
          }),
        # an older member absent from a later version (build!/1 never deletes)
        older_alpha_dropped: update_in(r, [:snapshots, @v2], &Map.delete(&1, "EUR")),
        alpha_key_not_code: put_in(d, [:snapshots, @v1, "eur"], %{hrk | alpha: "eur"}),
        alpha_differs_from_key: put_entry(d, "EUR", &%{&1 | alpha: "USD"}),
        entry_struct: put_entry(d, "EUR", &Map.put(&1, :__struct__, M.Currency)),
        entry_not_map: put_in(d, [:snapshots, @v1, "EUR"], {"EUR", 978, 2}),
        missing_numeric: put_entry(d, "HRK", &Map.delete(&1, :numeric)),
        missing_minor_unit: put_entry(d, "EUR", &Map.delete(&1, :minor_unit)),
        missing_status: put_entry(d, "HRK", &Map.delete(&1, :status)),
        missing_rows: put_entry(d, "EUR", &Map.delete(&1, :rows)),
        float_numeric: put_entry(d, "HRK", &%{&1 | numeric: 191.0}),
        string_numeric: put_entry(d, "HRK", &%{&1 | numeric: "191"}),
        numeric_out_of_range: put_entry(d, "HRK", &%{&1 | numeric: 1000}),
        float_minor_unit: put_entry(d, "EUR", &%{&1 | minor_unit: 2.0}),
        string_minor_unit: put_entry(d, "EUR", &%{&1 | minor_unit: "2"}),
        minor_unit_out_of_range: put_entry(d, "EUR", &%{&1 | minor_unit: 100}),
        bad_status: put_entry(d, "HRK", &%{&1 | status: :retired}),
        rows_not_list: put_entry(d, "EUR", &%{&1 | rows: %{}}),
        improper_rows: put_entry(d, "EUR", &%{&1 | rows: [hd(&1.rows) | :tail]}),
        row_without_numeric: put_entry(d, "EUR", &%{&1 | rows: [%{table: :current}]}),
        row_float_numeric: put_entry(d, "EUR", &%{&1 | rows: [%{numeric: 978.0}]}),
        # active numeric index
        active_entry_missing_from_index:
          update_in(d, [:active_numeric, @v1], &Map.delete(&1, eur.numeric)),
        index_extra_code: put_in(d, [:active_numeric, @v1, 999], "EUR"),
        index_wrong_alpha: put_in(d, [:active_numeric, @v1, eur.numeric], "USD"),
        index_float_key:
          update_in(d, [:active_numeric, @v1], fn index ->
            index |> Map.delete(eur.numeric) |> Map.put(978.0, "EUR")
          end),
        index_not_map: put_in(d, [:active_numeric, @v1], []),
        # two active entries share a numeric code; the rebuilt index hides it
        shared_active_numeric:
          (fn ->
             shared = put_entry(d, "EUR", &%{&1 | numeric: usd.numeric})

             index =
               for {a, %{status: :active, numeric: n}} <- shared.snapshots[@v1],
                   is_integer(n),
                   into: %{},
                   do: {n, a}

             put_in(shared, [:active_numeric, @v1], index)
           end).(),
        float_copy: float_copy()
      ]

      for {name, value} <- refused, do: refute(Registry.valid?(value), inspect(name))

      # Without the append-only rule current_status/2 raised on this value.
      {:ok, eur1} = M.parse("EUR", version: @v1)
      dropped = refused[:older_alpha_dropped]
      assert M.current_status(eur1, registry: dropped) == {:error, {:invalid_registry, nil}}

      # The float copy is == to the default, so only === may skip the walk.
      assert float_copy() == d and float_copy() !== d
    end

    test "every function taking registry: refuses an invalid explicit registry first" do
      {:ok, eur} = M.parse("EUR")
      {:ok, amount} = M.from_minor_units(eur, 100)
      {:ok, bytes} = Codec.encode(amount)
      expected = {:error, {:invalid_registry, nil}}

      for registry <- [@forged, float_copy() | Keyword.values(forged_checked())],
          extra <- [[], [version: "2030-01-01"], [version: @v1]] do
        opts = [registry: registry] ++ extra
        assert M.parse("EUR", opts) == expected
        assert M.parse("bad!", opts) == expected
        assert M.parse_numeric("978", opts) == expected
        assert M.numeric_candidates("978", opts) == expected
        assert M.current_status(eur, opts) == expected
        assert M.from_minor_units(eur, 100, opts) == expected
        assert M.from_decimal_string(eur, "1.00", opts) == expected
        assert M.from_decimal(eur, Decimal.new(1, 1, 0), :down, opts) == expected
        assert M.add(amount, amount, opts) == expected
        assert M.subtract(amount, amount, opts) == expected
        assert M.compare(amount, amount, opts) == expected
        assert M.negate(amount, opts) == expected
        assert M.allocate(amount, [1, 1], :first, opts) == expected
        assert M.round(amount, 0, :down, opts) == expected
        assert M.to_decimal(amount, opts) == expected
        assert M.to_decimal_string(amount, opts) == expected
        assert Codec.encode(amount, opts) == expected
        assert Codec.decode(bytes, opts) == expected
        assert Codec.decode("bad", opts) == expected
      end

      refute_received :forged_closure_called

      # A valid explicit registry, equal to the default but built again, still works.
      rebuilt = Registry.build!([@extract])
      assert Codec.decode(bytes, registry: rebuilt) == {:ok, amount}
      assert M.add(amount, amount, registry: folded()) == M.add(amount, amount)
    end
  end

  describe "checked registry" do
    test "check/1 seals a valid registry once and refuses the forged map" do
      raw = folded()
      assert {:ok, %Registry.Checked{read: read} = checked} = Registry.check(raw)
      # No field holds the registry as data.
      assert Map.keys(checked) |> Enum.sort() == [:__struct__, :read]
      assert read.() === raw

      # The literal the constant-time test compares is the compiler's name.
      assert :erlang.fun_info(read, :module) == {:module, Registry}
      assert :erlang.fun_info(read, :type) == {:type, :local}
      assert :erlang.fun_info(read, :arity) == {:arity, 0}
      assert :erlang.fun_info(read, :name) == {:name, :"-seal/1-fun-0-"}

      assert Registry.check(@forged) == {:error, {:invalid_registry, nil}}
      assert Registry.check(float_copy()) == {:error, {:invalid_registry, nil}}
      # Either form to either function.
      assert Registry.valid?(checked)
      assert Registry.check(checked) == {:ok, checked}
      # The compiled default gives a checked value too.
      assert {:ok, %Registry.Checked{read: default_read}} = Registry.check(Registry.default())
      assert default_read.() === Registry.default()
    end

    test "every function gives the same results with a checked value as with the raw registry" do
      raw = folded()
      {:ok, checked} = Registry.check(raw)
      {:ok, checked_default} = Registry.check(Registry.default())

      for extra <- [[], [version: @v1], [version: @v2], [version: "2030-01-01"]] do
        assert registry_calls([registry: checked] ++ extra) ==
                 registry_calls([registry: raw] ++ extra),
               inspect(extra)

        assert registry_calls([registry: checked_default] ++ extra) == registry_calls(extra)
      end

      # The checked registry is the one used, not the default: ISK has exponent 2 at #{@v2}.
      assert {:ok, %Currency{minor_unit: 2, version: @v2}} = M.parse("ISK", registry: checked)
      assert {:ok, %Currency{minor_unit: 0, version: @v1}} = M.parse("ISK")

      {:ok, eur1} = M.parse("EUR", version: @v1)
      {:ok, isk2} = M.parse("ISK", registry: raw)

      for {r, c} <- [{raw, checked}, {Registry.default(), checked_default}] do
        assert Registry.versions(c) == r.versions
        assert Registry.versions(c) == Registry.versions(r)
        assert Registry.latest(c) == Registry.latest(r)

        for v <- [@v1, @v2, "2030-01-01"], alpha <- ["EUR", "ISK", "ZZZ"] do
          assert Registry.entry(c, v, alpha) == Registry.entry(r, v, alpha)
          assert Registry.held?(c, v) == Registry.held?(r, v)
        end

        for currency <- [eur1, isk2, :not_a_currency], requested <- [nil, @v1, @v2] do
          assert M.member(c, currency, requested) == M.member(r, currency, requested)
        end

        assert M.member(c, eur1) == M.member(r, eur1)
        assert Registry.valid?(c) and Registry.valid?(r)
      end

      assert Registry.versions(raw) == [@v1, @v2]
      assert M.member(checked, isk2) == :ok
      assert M.member(checked_default, isk2) == {:error, {:unknown_registry_version, @v2}}
    end

    test "a forged checked value is refused, and positional functions read it as any other value" do
      {:ok, genuine} = Registry.check(folded())
      edited = forged_checked()[:other_index].read
      # Only the name tells the edited closure from the genuine one.
      for key <- [:module, :type, :arity],
          do: assert(:erlang.fun_info(edited, key) == :erlang.fun_info(genuine.read, key))

      refute :erlang.fun_info(edited, :name) == :erlang.fun_info(genuine.read, :name)

      {:ok, eur1} = M.parse("EUR", version: @v1)

      for {name, forged} <- forged_checked() do
        refute Registry.valid?(forged), inspect(name)
        assert Registry.check(forged) == {:error, {:invalid_registry, nil}}, inspect(name)

        # Unchecked, as any map without the registry keys (README, Interface).
        assert_raise FunctionClauseError, fn -> Registry.versions(forged) end
        assert_raise FunctionClauseError, fn -> Registry.latest(forged) end
        assert_raise UndefinedFunctionError, fn -> Registry.entry(forged, @v1, "EUR") end
        assert_raise KeyError, fn -> Registry.held?(forged, @v1) end
        assert_raise KeyError, fn -> M.member(forged, eur1) end
        assert M.member(forged, eur1, @v2) == {:error, {:forged_currency, eur1}}
        assert M.member(forged, :other) == {:error, {:forged_currency, :other}}
      end

      refute_received :forged_closure_called
    end
  end

  test "Source.latest_withdrawal keeps the verbatim text of the latest date" do
    rows =
      for w <- ["1989 to 1990", "1990-07 to 1990-09", "1989-1990", "1978 to 1981"],
          do: %{withdrawal: w}

    assert Source.latest_withdrawal(rows) == "1990-07 to 1990-09"
  end
end
