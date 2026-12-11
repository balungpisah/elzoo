defmodule Elzoo.SkillDifferentialTest do
  # The group `scan_agrees_with_the_reader`: the frontmatter scan of
  # `Elzoo.Skill.read/4` against the token stream of the pinned YAML parser.
  #
  # Test-only oracle: `:yamerl_parser.string/2` (exported, on hexdocs for the
  # v0.10.0 base of the exact ELZ-601 Git pin) with the option `token_fun`, which the docs do
  # not expand (it is defined in an internal header). The test therefore opens
  # with a positive control: the oracle must report each forbidden token in a
  # fixed text, and none in a plain map. No file under `lib/` names the parser.
  #
  # A generated text is `accepted` when `read/4` gives `{:ok, _}`: a refused text
  # gives no entry, so nothing of it reaches a package. A forbidden token in the
  # token stream of an accepted text is a disagreement. The sample is finite: it
  # is not a proof.
  use ExUnit.Case, async: true

  alias Elzoo.Skill

  # Indicator bytes, quotes, blanks, line breaks and a few letters. No CR, no `.`.
  @alphabet String.to_charlist("-?:,[]{}#&*!|>'\"%@`<=~\\ \t\nabk")
  # A smaller alphabet that reaches deeper structures within 24 bytes.
  @dense String.to_charlist("-?:[]{}&*!'\" ,\t\na<")
  # The alphabet of the exhaustive part.
  @exhaustive "?:[{&*' \na" |> String.to_charlist() |> List.to_tuple()

  @allowed_tags Enum.map(
                  ["str", "int", "float", "bool", "null", "binary", "seq", "map"],
                  &String.to_charlist("tag:yaml.org,2002:" <> &1)
                )

  @max_length 24

  # The directed part: a fixed list built from templates, not from random bytes.
  # The scalars are each spelling of an escape that decodes to `<`, each ordered
  # pair of two spellings and four ordinary escapes; `S` of a template is a
  # scalar. The random alphabets cannot spell these escapes.
  @spellings ["\\x3c", "\\x3C", "\\u003c", "\\u003C", "\\U0000003c", "\\U0000003C"]
  @ordinary ["a\\tb", "\\x41", "\\u00e9", "\\\\x3c\\\\x3c"]
  @keyed_templates [
    "\"S\": x",
    "k:\n  \"S\": x",
    "- \"S\": x",
    "k: {\"S\": x}",
    "{\"S\": x}",
    "k: {a: b,\n  \"S\": x}"
  ]
  @templates @keyed_templates ++ ["k: [\"S\"]", "k: \"S\""]
  @tag_and_tab_directed [
    "a: !!seq[&x 1, *x]",
    "a: !<tag:yaml.org,2002:seq>[&x 1, *x]",
    "a: ![&x 1, *x]",
    "a: !!map{<<:{x:1}}",
    "a: !{<<:{x:1}}",
    "a: !<tag:yaml.org,2002:map>{<<:{x:1}}",
    "a: !!map{\"k\":&x 1,\"m\":*x}",
    "a: !<tag:yaml.org,2002:str>&x\nb: *x",
    "a:\n-\t&x 1\n-\t*x",
    "a:\n-\t[&x 1, *x]",
    "a:\n- \t[&x 1, *x]",
    "a:\n  -\t!!seq[&x 1, *x]"
  ]

  defp directed_texts do
    scalars = @spellings ++ for(a <- @spellings, b <- @spellings, do: a <> b) ++ @ordinary

    escapes =
      for scalar <- scalars, template <- @templates do
        template |> String.split("S") |> Enum.join(scalar)
      end

    escapes ++ @tag_and_tab_directed
  end

  # The default run is a seeded sample. The full run, the sample of the Contract,
  # is `ELZOO_SCAN_DIFFERENTIAL=full mix test <this file>`. A skipped or excluded
  # test would lie outside every part of the full check (the partition test of
  # the root suite), so the opt-in run adds cases when this file is compiled.
  @run if System.get_env("ELZOO_SCAN_DIFFERENTIAL") == "full",
         do: %{random: 200_000, exhaustive_length: 6},
         else: %{random: 20_000, exhaustive_length: 5}
  @case_limit_ms 60_000

  @seeded_parts [
    {"random", List.to_tuple(@alphabet), {1, 2, 3}, 5_000},
    {"dense", List.to_tuple(@dense), {4, 5, 6}, 10_000}
  ]
  @seeded_ranges (for {part, symbols, seed, width} <- @seeded_parts do
                    ranges =
                      for first <- 1..@run.random//width do
                        first..min(first + width - 1, @run.random)
                      end

                    {part, symbols, seed, ranges}
                  end)
  @exhaustive_range_width 10_000

  setup_all do
    # A checkpoint is the original generator state just before the first draw
    # of a range. Each test takes its own state and draws only its own range.
    checkpoints =
      for {part, symbols, seed, ranges} <- @seeded_ranges,
          {first, state} <- seed_checkpoints(symbols, seed, ranges),
          into: %{},
          do: {{part, first}, state}

    {:ok, checkpoints: checkpoints}
  end

  # The oracle: the tokens that the parser emits for `text`, in order, and
  # whether it raised. The `yamerl` application must be started.
  defp oracle(text) do
    Process.put(:differential_tokens, [])

    collect = fn token ->
      Process.put(:differential_tokens, [token | Process.get(:differential_tokens)])
      :ok
    end

    status =
      try do
        :yamerl_parser.string(text, [{:token_fun, collect}])
        :ok
      catch
        _kind, _reason -> :raised
      end

    {status, Enum.reverse(Process.delete(:differential_tokens))}
  end

  # The forbidden tokens of a token stream, each as an atom.
  defp forbidden(tokens, text) do
    lines = String.split(text, "\n")

    {found, _previous} =
      Enum.reduce(tokens, {[], nil}, fn token, {found, previous} ->
        {found ++ findings(token, previous, lines), token}
      end)

    found
  end

  defp findings({:yamerl_anchor, _, _, _}, _previous, _lines), do: [:anchor]
  defp findings({:yamerl_alias, _, _, _}, _previous, _lines), do: [:alias]
  defp findings({:yamerl_tag, _, _, uri}, _previous, _lines), do: tag_findings(uri)

  defp findings({:yamerl_scalar, _, _, {:yamerl_tag, _, _, uri}, _, _, text}, previous, _lines) do
    merge_key =
      if text == ~c"<<" and match?({:yamerl_mapping_key, _, _}, previous),
        do: [:merge_key],
        else: []

    tag_findings(uri) ++ merge_key
  end

  defp findings({:yamerl_collection_start, _, _, {:yamerl_tag, _, _, uri}, _, _}, _prev, _lines),
    do: tag_findings(uri)

  # An explicit key: a mapping key whose position is a `?` byte of the text and
  # that a space, a tab, a line break or the end of the text follows. Lines and
  # columns start at 1.
  defp findings({:yamerl_mapping_key, line, column}, _previous, lines) do
    case lines |> Enum.at(line - 1, "") |> binary_part_from(column - 1) do
      <<??>> -> [:explicit_key]
      <<??, c, _::binary>> when c in [?\s, ?\t] -> [:explicit_key]
      _ -> []
    end
  end

  defp findings(_token, _previous, _lines), do: []

  defp binary_part_from(line, offset) when offset <= byte_size(line),
    do: binary_part(line, offset, byte_size(line) - offset)

  defp binary_part_from(_line, _offset), do: ""

  # The non-specific tags `!` and `?` (an untagged node) and the listed core tags
  # are allowed; every other tag is forbidden.
  defp tag_findings({:non_specific, _}), do: []
  defp tag_findings(uri) when uri in @allowed_tags, do: []
  defp tag_findings(_uri), do: [:tag]

  # The folder of a generated text: the frontmatter is `text` and a line break.
  defp accepted?(text) do
    match?({:ok, _}, Skill.read("s", "1", [], %{"SKILL.md" => "---\n" <> text <> "\n---\nbody\n"}))
  end

  # `nil` when the oracle and the scan agree, else the forbidden tokens or the
  # reason. A text that the oracle raises on counts as refused by the reader only
  # when the pinned reader itself gives `{:error, _}`.
  defp disagreement(text) do
    frontmatter = text <> "\n"

    case oracle(frontmatter) do
      {:ok, tokens} ->
        case forbidden(tokens, frontmatter) do
          [] -> nil
          found -> {text, found}
        end

      {:raised, tokens} ->
        case YamlElixir.read_from_string(frontmatter, []) do
          {:error, _error} -> nil
          _other -> {text, [:oracle_raised | forbidden(tokens, frontmatter)]}
        end
    end
  end

  defp skip?(text), do: text |> String.split("\n") |> Enum.any?(&String.starts_with?(&1, "---"))

  # Counts `{generated, accepted, disagreements}` over `texts`, in chunks that run
  # on all schedulers; the counts do not depend on the order of the chunks.
  defp compare(texts) do
    texts
    |> Stream.chunk_every(1_000)
    |> Task.async_stream(&compare_chunk/1,
      max_concurrency: System.schedulers_online(),
      ordered: false,
      # The stream's linked tasks end with the owning ExUnit test process.
      timeout: :infinity
    )
    |> Enum.reduce({0, 0, []}, fn {:ok, {g, a, f}}, {gs, as, fs} -> {gs + g, as + a, f ++ fs} end)
  end

  defp compare_chunk(texts) do
    Enum.reduce(texts, {0, 0, []}, fn text, {generated, accepted, found} ->
      cond do
        skip?(text) ->
          {generated, accepted, found}

        accepted?(text) ->
          case disagreement(text) do
            nil -> {generated + 1, accepted + 1, found}
            one -> {generated + 1, accepted + 1, [one | found]}
          end

        true ->
          {generated + 1, accepted, found}
      end
    end)
  end

  defp seed_checkpoints(symbols, seed, ranges) do
    initial = :rand.seed_s(:exsss, seed)

    later =
      Enum.scan(Enum.drop(ranges, -1), initial, fn range, state ->
        Enum.reduce(range, state, fn _, state ->
          {_text, next} = random_text(symbols, state)
          next
        end)
      end)

    Enum.zip(Enum.map(ranges, & &1.first), [initial | later])
  end

  defp random_texts(symbols, range, state) do
    Stream.transform(range, state, fn _index, state ->
      {text, next} = random_text(symbols, state)
      {[text], next}
    end)
  end

  defp random_text(symbols, state) do
    {length, state} = :rand.uniform_s(@max_length, state)
    size = tuple_size(symbols)

    {bytes, state} =
      Enum.map_reduce(1..length, state, fn _position, state ->
        {at, state} = :rand.uniform_s(size, state)
        {elem(symbols, at - 1), state}
      end)

    {List.to_string(bytes), state}
  end

  defp digits(index, size, symbols) do
    base = tuple_size(symbols)

    {bytes, _rest} =
      Enum.map_reduce(1..size, index, fn _position, rest ->
        {elem(symbols, rem(rest, base)), div(rest, base)}
      end)

    List.to_string(bytes)
  end

  describe "scan_agrees_with_the_reader" do
    @tag timeout: @case_limit_ms
    test "positive control: the oracle sees each forbidden token and none in a plain map" do
      assert {:ok, tokens} = oracle("a: b\nc: d\n")
      assert forbidden(tokens, "a: b\nc: d\n") == []

      controls = [
        {"a: &x b\n", :anchor},
        {"a: &x b\nc: *x\n", :alias},
        {"a: !foo b\n", :tag},
        {"a: !<tag:example.org,2000:t> b\n", :tag},
        {"<<: x\n", :merge_key},
        {"a: {<<: x}\n", :merge_key},
        {"? a\n: b\n", :explicit_key},
        {"- ? a\n", :explicit_key},
        {"a: [? b]\n", :explicit_key}
      ]

      for {text, kind} <- controls do
        {_status, tokens} = oracle(text)
        assert kind in forbidden(tokens, text), "the oracle misses #{kind} in #{inspect(text)}"
      end

      # The allowed tags and an untagged plain scalar that begins with ? are
      # not reported.
      for text <- ["a: !!str b\n", "a: !!binary //4=\n", "a: ?x\n", "?x: y\n", "a: !!map {}\n"] do
        assert {:ok, tokens} = oracle(text)
        assert forbidden(tokens, text) == [], "the oracle reports a token in #{inspect(text)}"
      end
    end

    for {part, symbols, _seed, ranges} <- @seeded_ranges, range <- ranges do
      @seeded_case {part, symbols, range}
      @tag timeout: @case_limit_ms
      test "#{part} draws #{range.first}..#{range.last}", %{checkpoints: checkpoints} do
        {part, symbols, range} = @seeded_case
        state = Map.fetch!(checkpoints, {part, range.first})

        assert_agreement(
          part,
          "draws #{range.first}..#{range.last}",
          random_texts(symbols, range, state)
        )
      end
    end

    for length <- 1..@run.exhaustive_length,
        last = Integer.pow(tuple_size(@exhaustive), length) - 1,
        first <- 0..last//@exhaustive_range_width do
      range = first..min(first + @exhaustive_range_width - 1, last)
      @exhaustive_case {length, range}

      @tag timeout: @case_limit_ms
      test "exhaustive length #{length} indices #{range.first}..#{range.last}" do
        {length, range} = @exhaustive_case
        texts = Stream.map(range, &digits(&1, length, @exhaustive))

        assert_agreement(
          "exhaustive",
          "length #{length} indices #{range.first}..#{range.last}",
          texts
        )
      end
    end

    @tag timeout: @case_limit_ms
    test "directed escape templates" do
      assert {:ok, tokens} = oracle("a: &x b\n")
      assert :anchor in forbidden(tokens, "a: &x b\n")

      # In each template with a key, the oracle must see `<<` behind the escapes.
      for template <- @keyed_templates do
        text = (template |> String.split("S") |> Enum.join("\\x3c\\x3c")) <> "\n"
        assert {_status, tokens} = oracle(text)

        assert :merge_key in forbidden(tokens, text),
               "the oracle misses the merge key in #{inspect(text)}"
      end

      assert_agreement("directed", "escape templates", directed_texts())
    end
  end

  defp assert_agreement(part, range, texts) do
    {time, {generated, accepted, found}} = :timer.tc(fn -> compare(texts) end)

    IO.puts(
      "scan_agrees_with_the_reader #{part} #{range}: generated #{generated}, accepted #{accepted}, " <>
        "disagreed #{length(found)}, compare #{div(time, 1000)} ms"
    )

    assert Enum.take(Enum.sort(found), 60) == []
  end
end
