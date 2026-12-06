# SPDX-License-Identifier: Apache-2.0
# Compare two separately compiled, independently locked Mix projects.
# See docs/dependencies/forks/yamerl.md for preparing those projects.
defmodule Elz601Differential do
  # The orchestrator deliberately has neither parser on its code path.
  @compile {:no_warn_undefined, [YamlElixir, :yamerl_parser]}
  def run([stock, fork]) do
    stock = Path.expand(stock)
    fork = Path.expand(fork)
    unless stock != fork, do: raise("pin projects must be distinct")

    for {project, pin} <- [{stock, :stock}, {fork, :fork}] do
      lock_file = Path.join(project, "mix.lock")
      lock = Mix.Dep.Lock.read(lock_file)
      assert_pin!(pin, project, lock)

      path = Path.join(project, "elz601-outcomes.etf")
      ebin = Path.join(project, "_build/dev/lib")

      args =
        [
          "-pa",
          Path.join(ebin, "yaml_elixir/ebin"),
          "-pa",
          Path.join(ebin, "yamerl/ebin"),
          __ENV__.file,
          "capture",
          ebin,
          path
        ]

      {_, 0} = System.cmd("elixir", args, into: IO.stream(:stdio, :line))
    end

    left = File.read!(Path.join(stock, "elz601-outcomes.etf"))
    right = File.read!(Path.join(fork, "elz601-outcomes.etf"))
    a = :erlang.binary_to_term(left)
    b = :erlang.binary_to_term(right)

    unless length(a) == length(b), do: raise("different outcome counts")

    for {x, y} <- Enum.zip(a, b) do
      unless encode(x) == encode(y) do
        raise "different case: #{inspect(x, limit: 30)} vs #{inspect(y, limit: 30)}"
      end
    end

    IO.puts("#{length(a)} identical ordered outcomes; SHA-256 #{digest(left)}")
  end

  def run(["capture", ebin, output]) do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)
    started = Application.started_applications() |> Enum.map(&elem(&1, 0))
    unless :yaml_elixir in started and :yamerl in started, do: raise("provider not started")

    for {mod, app} <- [
          {YamlElixir, "yaml_elixir"},
          {:yamerl_parser, "yamerl"},
          {:yamerl_node_float, "yamerl"},
          {:yamerl_node_int, "yamerl"}
        ] do
      {:module, ^mod} = :code.ensure_loaded(mod)
      origin = :code.which(mod) |> to_string() |> Path.expand()
      expected = Path.expand(Path.join([ebin, app, "ebin", Atom.to_string(mod) <> ".beam"]))
      unless origin == expected, do: raise("unexpected module origin: #{origin}")
      IO.puts("#{mod}: #{origin}")
    end

    unless Application.spec(:yaml_elixir, :vsn) == ~c"2.12.2", do: raise("wrong yaml_elixir")
    unless Application.spec(:yamerl, :vsn) == ~c"0.10.0", do: raise("wrong yamerl version")
    outcomes = outcomes()

    seed_results =
      outcomes |> Enum.take(1690) |> Enum.map(fn {:provider, _, _, result} -> result end)

    IO.puts("1690 seed results; SHA-256 #{digest(encode(seed_results))}")
    bytes = encode(outcomes)
    File.write!(output, bytes)
    IO.puts("#{length(outcomes)} outcomes; SHA-256 #{digest(bytes)}")
  end

  defp assert_pin!(:stock, _, lock) do
    unless lock.yamerl ==
             {:hex, :yamerl, "0.10.0",
              "4ff81fee2f1f6a46f1700c0d880b24d193ddb74bd14ef42cb0bcf46e81ef2f8e", [:rebar3], [],
              "hexpm", "346adb2963f1051dc837a2364e4acf6eb7d80097c0f53cbdc3046ec8ec4b4e6e"} do
      raise "not the stock Hex lock"
    end

    assert_yaml!(lock)
  end

  defp assert_pin!(:fork, project, lock) do
    {:git, url, revision, _} = lock.yamerl
    current = Path.expand("../../mix.lock", __DIR__)
    root_lock = Mix.Dep.Lock.read(current)
    unless lock.yamerl == root_lock.yamerl, do: raise("not adopted fork lock")
    {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: Path.join(project, "deps/yamerl"))
    unless String.trim(head) == revision, do: raise("wrong fork checkout")
    IO.puts("#{url} #{revision}")
    assert_yaml!(lock)
  end

  defp assert_yaml!(lock) do
    unless lock.yaml_elixir ==
             {:hex, :yaml_elixir, "2.12.2",
              "9dd1330fb4cd9a36a7b0f502e5b12486eff632792ee4a5f0eba52a4d4ec32c9c", [:mix],
              [{:yamerl, "~> 0.10", [hex: :yamerl, repo: "hexpm", optional: false]}], "hexpm",
              "e7c1b10122f973e6558462d51c39026ba0e14afbc6745318e990ea82cfe9e159"},
           do: raise("wrong yaml_elixir lock")
  end

  defp encode(term), do: :erlang.term_to_binary(term, [:deterministic])
  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp outcomes do
    scalars = [
      "",
      "plain",
      "a9",
      "9a",
      "0",
      "01",
      "+",
      "-",
      "+1",
      "-1",
      "0x10",
      "0o7",
      "0x",
      "0o",
      ".0",
      "0.",
      "-.1",
      "+.1",
      ".inf",
      ".Inf",
      "-.INF",
      ".nan",
      ".NAN",
      "1e3",
      "1E-3",
      "1.0e+3",
      "1_2",
      "true",
      "True",
      "FALSE",
      "null",
      "Null",
      "~",
      "2026-11-14",
      "é",
      "☃",
      "١٢",
      "x.1",
      "a: b",
      "[]",
      "{}"
    ]

    docs =
      for scalar <- scalars, style <- 0..7 do
        case style do
          0 -> "k: #{scalar}\n"
          1 -> "k: '#{scalar}'\n"
          2 -> "k: \"#{scalar}\"\n"
          3 -> "k: [#{scalar}, v]\n"
          4 -> "k: !!float #{scalar}\n"
          5 -> "k: !!int #{scalar}\n"
          6 -> "a:\n  b:\n    k: #{scalar}\n"
          7 -> "k: #{scalar}\nk: replacement\n"
        end
      end

    docs =
      docs ++
        [
          "{a: {b: [1, 2, {c: 3}]}, d: e}",
          "{[a, b]: 1}",
          "a: [\n",
          "a:\n\tb: 1\n",
          "a: x" <> <<255, 254>> <> "y",
          <<255, 254>> <> "a: 1\n",
          "---\na: 1\n---\nb: 2\n",
          "a: |\n  x\n  y\n",
          "a: >\n  x\n  y\n",
          "x:\n  - a\n  - b: c\n    d:\n      - e"
        ]

    options = [[], [schema: :core], [schema: :json], [schema: :yaml11], [maps_as_keywords: true]]
    unless length(docs) * length(options) == 1690, do: raise("seed changed")

    seed =
      for doc <- docs,
          opts <- options,
          do: {:provider, doc, opts, YamlElixir.read_from_string(doc, opts)}

    zeros = ["-0.0", "+0.0", "-0e0", "!!float -0.0", "!!float +0.0"]
    zero_docs = for zero <- zeros, doc <- [zero, "z: #{zero}\n", "z: [#{zero}, +0.0]\n"], do: doc

    signed =
      for doc <- zero_docs,
          opts <- options,
          do: {:provider, doc, opts, YamlElixir.read_from_string(doc, opts)}

    for [minus, plus] <- [["-0.0", "+0.0"], ["!!float -0.0", "!!float +0.0"]] do
      {:ok, negative} = YamlElixir.read_from_string(minus, [])
      {:ok, positive} = YamlElixir.read_from_string(plus, [])

      unless <<negative::float-64>> == <<0x8000000000000000::64>> and
               <<positive::float-64>> == <<0::64>>,
             do: raise("signed-zero bits changed")
    end

    chunks = [
      ["a: &", "base ", "{b: ", "[]", ", c: {", "}}\n", "use: *", "base\n"],
      ["outer:\n  ", "inner", ":\n    ", "leaf", ": ", "!!str ", "value\n"],
      ["{[a,", " b]", ": ", "{}", ", c: [", "]", "}"],
      ["---", "\n", "...", "\n", "---\n", "[]\n"],
      ["a: [", ""],
      ["", "", ""],
      ["a: !", "unknown ", "x\n"]
    ]

    tokens = for doc <- docs ++ zero_docs, do: {:tokens, doc, scan([doc])}

    streamed =
      for parts <- chunks do
        doc = Enum.join(parts)
        complete = scan([doc])
        chunked = scan(parts)

        unless List.last(complete) == List.last(chunked),
          do: raise("chunk/whole mismatch for #{inspect(parts)}")

        {:stream, parts, chunked, YamlElixir.read_from_string(doc, [])}
      end

    merge = "base: &b\n  x: 1\nuse:\n  <<: *b\n  y: 2\n"
    {:ok, %{"base" => %{"x" => 1}, "use" => use} = value} = YamlElixir.read_from_string(merge, [])
    [{marker, %{"x" => 1}}] = Enum.filter(use, fn {key, _} -> key =~ ~r/\A<<\d+\z/ end)
    # Only this documented unique-integer key varies between fresh VMs.
    # Preserve the value, the exact remaining map, and the marker's relation to the anchor.
    relation = Map.put(value, "use", Map.put(Map.delete(use, marker), :merge_marker, use[marker]))

    merge_cases = [
      {:merge_marker, merge, relation},
      {:provider, merge, [merge_anchors: true],
       YamlElixir.read_from_string(merge, merge_anchors: true)}
    ]

    seed ++ signed ++ tokens ++ streamed ++ merge_cases
  end

  defp scan(chunks) do
    Process.put(:tokens, [])

    callback = fn token ->
      Process.put(:tokens, [token | Process.get(:tokens)])
      :ok
    end

    parser = :yamerl_parser.new(:string, token_fun: callback)
    last = length(chunks) - 1

    try do
      {_, results} =
        chunks
        |> Enum.with_index()
        |> Enum.reduce_while({parser, []}, fn {chunk, i}, {state, results} ->
          status =
            try do
              case if(i == last,
                     do: :yamerl_parser.last_chunk(state, chunk),
                     else: :yamerl_parser.next_chunk(state, chunk)
                   ) do
                {:continue, next} -> {:continue, next}
                completed when elem(completed, 0) == :yamerl_parser -> {:complete, completed}
              end
            catch
              kind, reason -> {:error, {kind, reason}}
            end

          {tag, value} = status
          outcome = if tag == :error, do: status, else: tag
          results = results ++ [{outcome, Enum.reverse(Process.get(:tokens))}]
          if tag == :continue, do: {:cont, {value, results}}, else: {:halt, {value, results}}
        end)

      results
    after
      Process.delete(:tokens)
    end
  end
end

Elz601Differential.run(System.argv())
