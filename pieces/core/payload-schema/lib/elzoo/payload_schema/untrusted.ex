# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.PayloadSchema.Untrusted do
  @moduledoc """
  Bounded JSON Schema checking for schemas the caller does not own, such as a
  tool schema announced by a remote server. Not bound to a Port.

  Governing rule: every schema `build/2` accepts is validated as its canonical
  copy (every `$id` removed, every `$ref` the canonical root pointer of the
  target the scan resolved), which validates every value as JSV 0.28.1 does
  against the original; where JSV would refuse the original, or its meaning is
  ambiguous, `build/2` refuses. The refusal rules are listed in the Piece
  README ("Untrusted schemas"). Building and validation run in an unlinked
  worker bounded by its reductions and heap, with the wall clock only as a
  backstop, so no schema can make the caller loop or allocate without bound,
  and a busy node does not refuse an ordinary schema.
  """

  @max_bytes 1_048_576
  @max_depth 64
  @heap_words 4_194_304
  @max_reductions 20_000_000
  @backstop_ms 30_000
  @backstop_range 1_000..600_000
  @sample_ms 5
  @dialects [
    "https://json-schema.org/draft/2020-12/schema",
    "https://json-schema.org/draft/2020-12/schema#",
    "http://json-schema.org/draft-07/schema",
    "http://json-schema.org/draft-07/schema#"
  ]
  # The https spelling of draft-07, which JSV 0.28.1 does not know, is the same
  # dialect: it is handed to JSV as the http spelling.
  @draft07_https [
    "https://json-schema.org/draft-07/schema",
    "https://json-schema.org/draft-07/schema#"
  ]
  # Refused anywhere in the document, literal data and names included: anchor
  # and dynamic-reference keys, and JSV's cast keywords, which make
  # `JSV.build/2` load the module they name and call its `__jsv__/2`.
  @reserved ~w($anchor $dynamicAnchor $dynamicRef $recursiveRef $recursiveAnchor x-jsv-cast jsv-cast)
  @in_place_lists ~w(allOf anyOf oneOf)
  @in_place_single ~w(not if then else)
  @in_place_maps ~w(dependentSchemas dependencies)
  # Keywords whose value maps names to subschemas (or, for
  # `dependentRequired`, to lists of names): its keys are names, not keywords,
  # so a property named `const` or `enum` is a schema like any other.
  @name_maps ~w(properties patternProperties $defs definitions dependentSchemas dependencies dependentRequired)

  @doc """
  The budgets of one build or check: `%{max_bytes:, max_depth:, heap_words:,
  max_reductions:, backstop_ms:}`. `backstop_ms` is the default wall-clock
  backstop; the work itself is bounded by `max_reductions` and `heap_words`.
  """
  def limits,
    do: %{
      max_bytes: @max_bytes,
      max_depth: @max_depth,
      heap_words: @heap_words,
      max_reductions: @max_reductions,
      backstop_ms: @backstop_ms
    }

  @doc """
  Compile an untrusted decoded schema object: `{:ok, checked}`,
  `{:error, :invalid_schema}`, or `{:error, :budget_exceeded}` when the worker
  hit its reduction, heap or wall-clock budget. Option `backstop_ms`
  (1,000..600,000, default 30,000) sets the wall-clock backstop.
  """
  def build(schema, opts \\ []) do
    case run(fn -> compile(schema) end, opts) do
      {:ok, {:ok, root}} -> {:ok, {__MODULE__, root}}
      {:ok, _} -> {:error, :invalid_schema}
      :overrun -> {:error, :budget_exceeded}
    end
  end

  @doc """
  Validate `value`: `:ok`, `{:error, :schema_mismatch}` or
  `{:error, :budget_exceeded}`. Takes the same `backstop_ms` option.
  """
  def check(checked, value, opts \\ [])

  def check({__MODULE__, root}, value, opts) do
    case run(fn -> validate(root, value) end, opts) do
      {:ok, result} -> result
      :overrun -> {:error, :budget_exceeded}
    end
  end

  def check(_, _, _), do: {:error, :schema_mismatch}

  @doc false
  # Runs `fun` in a worker bounded by work done, not by load: the caller
  # samples the worker's reductions every #{@sample_ms} ms and kills it past
  # `max_reductions`, the worker checks the same bound before it answers, and
  # `:max_heap_size` kills it past `heap_words`. A wall-clock backstop
  # (`backstop_ms`) is kept only for a worker that is starved or blocked. The
  # only option is `backstop_ms`; any other option raises `ArgumentError`.
  #
  # Lifecycle, by construction: the caller first starts a guard (unlinked,
  # monitored). The guard monitors the caller and only then starts the worker,
  # linked to itself, so there is no moment in which a worker has no guard. The
  # worker answers with its exit reason, so the guard can forward the answer
  # only after the worker has ended, and the guard ends after the worker in
  # every case. If the caller dies, the guard kills the worker and ends; if
  # anything raises in the caller after the guard started, the caller tells the
  # guard to stop and waits for it before the raise goes on. `run/2` returns
  # only after the guard's DOWN, so the worker and the guard have both ended;
  # it leaves no message or monitor behind. Returns `{:ok, result}` or
  # `:overrun`.
  def run(fun, opts \\ []) when is_function(fun, 0), do: run(fun, opts, %{})

  @doc false
  # Test-only entry: `hooks` may hold `:caller` (called in the caller at
  # `:guard_started`, `:worker_known` and `:sampling`) and `:guard` (called in
  # the guard at `:before_exit`, after the worker has ended and any answer was
  # forwarded). Not reachable through `build/2`, `check/3` or `run/2`.
  def run(fun, opts, hooks) when is_function(fun, 0) and is_map(hooks) do
    backstop = backstop(opts)
    step = Map.get(hooks, :caller, fn _ -> :ok end)
    guard_step = Map.get(hooks, :guard, fn _ -> :ok end)
    caller = self()
    tag = make_ref()

    {guard, guard_monitor} =
      spawn_monitor(fn -> guard(caller, tag, fun, backstop, guard_step) end)

    try do
      step.(:guard_started)

      receive do
        {^tag, :worker, worker} ->
          step.(:worker_known)
          deadline = System.monotonic_time(:millisecond) + backstop
          await(worker, guard, guard_monitor, tag, deadline, step)

        {:DOWN, ^guard_monitor, :process, ^guard, _} ->
          flush(tag)
          :overrun
      end
    catch
      kind, reason ->
        # The guard is still monitored here (its DOWN is consumed only on the
        # way out of a normal return): stop it, wait for it, then raise on.
        send(guard, {tag, :stop})
        receive do: ({:DOWN, ^guard_monitor, :process, ^guard, _} -> :ok)
        flush(tag)
        flush(tag)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp guard(caller, tag, fun, backstop, guard_step) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)

    worker =
      spawn_link(fn ->
        {:ok, timer} = :timer.kill_after(backstop, self())

        Process.flag(:max_heap_size, %{
          size: @heap_words,
          kill: true,
          error_logger: false,
          include_shared_binaries: true
        })

        result = fun.()

        # The same work bound, checked by the worker itself before it answers,
        # so work that crosses the bound between two samples is still an overrun.
        case Process.info(self(), :reductions) do
          {:reductions, n} when n > @max_reductions ->
            exit(:budget_exceeded)

          _ ->
            {:ok, :cancel} = :timer.cancel(timer)
            # The answer is the exit reason: the guard can only see it once
            # the worker has ended.
            exit({tag, :result, result})
        end
      end)

    send(caller, {tag, :worker, worker})

    receive do
      {:DOWN, ^caller_ref, :process, _, _} ->
        Process.exit(worker, :kill)
        receive do: ({:EXIT, ^worker, _} -> :ok)

      {^tag, :stop} ->
        Process.exit(worker, :kill)
        receive do: ({:EXIT, ^worker, _} -> :ok)

      {:EXIT, ^worker, {^tag, :result, result}} ->
        send(caller, {tag, :result, result})

      {:EXIT, ^worker, _} ->
        :ok
    end

    guard_step.(:before_exit)
  end

  # Returns once the guard has ended (its DOWN consumed); the worker ended first.
  defp await(worker, guard, guard_monitor, tag, deadline, step) do
    receive do
      {^tag, :result, result} ->
        receive do: ({:DOWN, ^guard_monitor, :process, ^guard, _} -> {:ok, result})

      {:DOWN, ^guard_monitor, :process, ^guard, _} ->
        :overrun
    after
      @sample_ms ->
        step.(:sampling)

        over_work =
          case Process.info(worker, :reductions) do
            {:reductions, n} -> n > @max_reductions
            nil -> false
          end

        if over_work or System.monotonic_time(:millisecond) >= deadline do
          Process.exit(worker, :kill)
          receive do: ({:DOWN, ^guard_monitor, :process, ^guard, _} -> :ok)
          flush(tag)
          :overrun
        else
          await(worker, guard, guard_monitor, tag, deadline, step)
        end
    end
  end

  defp flush(tag) do
    receive do
      {^tag, _, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp backstop(opts) do
    unless Keyword.keyword?(opts) and Keyword.keys(opts) -- [:backstop_ms] == [] do
      raise ArgumentError, "the only option is backstop_ms"
    end

    case Keyword.get(opts, :backstop_ms, @backstop_ms) do
      ms when is_integer(ms) and ms in @backstop_range -> ms
      _ -> raise ArgumentError, "backstop_ms must be an integer in 1000..600000"
    end
  end

  # Returns `{:ok, root}` or `{:error, class}`, the class naming the rule
  # (README "Untrusted schemas") that refused the schema.
  defp compile(schema, mode \\ :build) do
    with {:shape, true} <- {:shape, is_map(schema) and not is_struct(schema)},
         {:json, :ok} <- {:json, json(schema, 1)},
         {:json, {:ok, encoded}} <- {:json, Jason.encode(schema)},
         {:size, true} <- {:size, byte_size(encoded) <= @max_bytes},
         {:dialect, {:ok, schema}} <- {:dialect, dialect(schema)},
         {:dialect, :ok} <- {:dialect, draft07_keywords(schema)},
         {:refs, {:ok, refs}} <-
           {:refs, refs(schema, [], {[], false, [], false}, {draft07?(schema), false}, [])},
         {:ids, :ok} <- {:ids, unique_ids(schema)},
         {:targets, {:ok, targets}} <- {:targets, resolve_all(schema, refs)},
         {:cycle, :ok} <- {:cycle, acyclic(schema, targets)} do
      # JSV gets a copy in which every `$ref` is the canonical root pointer of
      # the target the scan resolved and no `$id` is left, so the validator
      # follows exactly the edges the cycle scan checked.
      jsv_schema = canonical(schema, [], targets, false)

      case JSV.build(jsv_schema, resolver: [], formats: false, atoms: false, warnings: :silence) do
        {:ok, _root} when mode == :scan -> {:ok, jsv_schema, targets}
        {:ok, root} -> {:ok, root}
        _ -> {:error, :jsv_copy}
      end
    else
      {class, _} -> {:error, class}
    end
  rescue
    _ -> {:error, :exception}
  catch
    _, _ -> {:error, :exception}
  end

  @doc false
  # For tests: `{:ok, copy, targets}` for a schema `build/1` accepts, where
  # `copy` is the canonical copy JSV builds and `targets` maps the path of
  # each `$ref` (reversed segments) to the target path the scan resolved; or
  # `{:error, class}` as `explain/1` names it.
  def scan(schema) do
    case run(fn -> compile(schema, :scan) end) do
      {:ok, {:ok, copy, targets}} -> {:ok, copy, targets}
      {:ok, {:error, class}} -> {:error, class}
      :overrun -> {:error, :budget}
    end
  end

  @doc false
  # The refusal class of `build/1` for tests: `:accepted`, `:budget` or one of
  # `:shape`, `:json`, `:size`, `:dialect`, `:refs`, `:ids`, `:targets`,
  # `:cycle` (the README's refusal rules), `:jsv_copy` (a schema that passes
  # every rule and that `JSV.build/2` still refuses: an intended library-side
  # refusal, for example a 2020-12 list-valued `items`) or `:exception` (an
  # unexpected raise inside the scan or JSV). All of them but `:accepted` and
  # `:budget` are refusals (`:invalid_schema`), not overruns.
  def explain(schema, opts \\ []) do
    case run(fn -> compile(schema) end, opts) do
      {:ok, {:ok, _}} -> :accepted
      {:ok, {:error, class}} -> class
      :overrun -> :budget
    end
  end

  defp dialect(%{"$schema" => d} = schema) when d in @draft07_https,
    do: {:ok, Map.put(schema, "$schema", "http://json-schema.org/draft-07/schema#")}

  defp dialect(schema) do
    if Map.get(schema, "$schema", hd(@dialects)) in @dialects, do: {:ok, schema}, else: :error
  end

  defp validate(root, value) do
    case JSV.validate(value, root, cast: false) do
      {:ok, _discarded} -> :ok
      _ -> {:error, :schema_mismatch}
    end
  rescue
    _ -> {:error, :schema_mismatch}
  catch
    _, _ -> {:error, :schema_mismatch}
  end

  # Plain JSON data with UTF-8 string keys, container depth at most @max_depth.
  # Only maps and lists count: a scalar inside the deepest container is fine.
  defp json(value, depth) when depth > @max_depth and (is_map(value) or is_list(value)),
    do: :error

  defp json(%{} = map, depth) when not is_struct(map) do
    Enum.reduce_while(map, :ok, fn
      {key, value}, :ok when is_binary(key) ->
        if String.valid?(key) and json(value, depth + 1) == :ok,
          do: {:cont, :ok},
          else: {:halt, :error}

      _, _ ->
        {:halt, :error}
    end)
  end

  defp json(list, depth) when is_list(list) do
    if Enum.all?(list, &(json(&1, depth + 1) == :ok)), do: :ok, else: :error
  end

  defp json(value, _) when is_binary(value), do: if(String.valid?(value), do: :ok, else: :error)
  defp json(value, _) when is_number(value) or value in [nil, true, false], do: :ok
  defp json(_, _), do: :error

  defp draft07?(schema), do: Map.get(schema, "$schema", "") =~ "draft-07"

  # Draft-07 has no `prefixItems`, but JSV 0.28.1 lets its draft-07
  # vocabulary fall back to the 2020-12 one: a list-valued `prefixItems`
  # beside `items` replaces the draft-07 array check
  # (`JSV.Vocabulary.V202012.Applicator` `finalize_items/1`), which then
  # validates no element. So a draft-07 subschema with both is refused; a
  # `prefixItems` alone, or one that is not a list (JSV registers no validator
  # for it), is ignored, as draft-07 reads it. Literal data (`const`, `enum`,
  # `default`, `examples`) is not walked, and no pointer may target it.
  defp draft07_keywords(schema) do
    if draft07?(schema) and prefix_beside_items?(schema, false), do: :error, else: :ok
  end

  defp prefix_beside_items?(%{} = map, names) do
    (not names and is_list(map["prefixItems"]) and is_map_key(map, "items")) or
      Enum.any?(map, fn
        {key, _} when key in ["const", "enum", "default", "examples"] and not names -> false
        {key, value} -> prefix_beside_items?(value, not names and key in @name_maps)
      end)
  end

  defp prefix_beside_items?(list, _names) when is_list(list),
    do: Enum.any?(list, &prefix_beside_items?(&1, false))

  defp prefix_beside_items?(_, _), do: false

  # Every `$ref` in the document (conservatively, also inside literal data),
  # as `{holder path, resource base path, parsed local JSON Pointer}`. A map
  # with a `$id` starts a new resource: `#...` references below it resolve
  # inside it. `bases` is `{this resource, enclosing resource}`: in draft-07 a
  # `$ref` beside a `$id` resolves against the enclosing resource, as JSV
  # 0.28.1 does (`JSV.Vocabulary.V7.Core`). Paths are reversed segment lists.
  # Refused: a `$schema` below the root, and a `$ref` or `$id` inside `const`
  # or `enum` data (JSV gets a rewritten copy, which must not change literals).
  # `mode` is `{draft07, names}`: `names` is true for the value of a name-map
  # keyword (`@name_maps`), whose keys are names rather than keywords.
  # `bases` is `{resource, resource has $id, enclosing, enclosing has $id}`.
  defp refs(%{} = map, path, {base, base_id, _, _} = bases, {draft07, names}, acc) do
    inner =
      case Map.fetch(map, "$id") do
        # In a name map (`properties`, `$defs`, `dependentRequired`, ...) `$id`
        # and `$ref` are names. A member named either is refused (a reserved-name
        # policy), rather than read as an identity or a reference: a string
        # `$id` there was read as the map's identity and dropped from the copy,
        # which disagrees with JSV wherever JSV uses the member.
        _ when names and (is_map_key(map, "$id") or is_map_key(map, "$ref")) ->
          :error

        {:ok, id} when is_binary(id) ->
          if String.contains?(id, "#"), do: :error, else: {path, true, base, base_id}

        {:ok, _} ->
          :error

        :error ->
          bases
      end

    # Draft-07 in JSV 0.28.1: a `$ref` beside a nested `$id` resolves against
    # the enclosing resource when that resource has a `$id` of its own, and
    # against the sibling `$id` otherwise.
    ref_base =
      case inner do
        {^path, true, outer, true} when draft07 and path != [] and is_map_key(map, "$ref") ->
          outer

        {own, _, _, _} ->
          own

        :error ->
          :error
      end

    if inner == :error do
      :error
    else
      Enum.reduce_while(map, {:ok, acc}, fn
        {key, _}, _ when key in @reserved ->
          {:halt, :error}

        {"$schema", _}, _ when path != [] ->
          {:halt, :error}

        {key, value}, {:ok, acc} when key in ["const", "enum"] and not names ->
          if literal?(value), do: {:cont, {:ok, acc}}, else: {:halt, :error}

        # JSV 0.28.1 does not register a `$id` inside `examples` data, but a
        # pointer into that data takes its namespace from the `$id`, so
        # `JSV.build/2` refuses such a schema: a `$id` there is refused.
        {"examples", value}, {:ok, acc} when not names ->
          if has_id?(value) do
            {:halt, :error}
          else
            case refs(value, ["examples" | path], inner, {draft07, false}, acc) do
              {:ok, acc} -> {:cont, {:ok, acc}}
              :error -> {:halt, :error}
            end
          end

        {"$ref", "#" <> fragment}, {:ok, acc} ->
          with {:ok, target} <- pointer(fragment),
               false <- into_literal?(Enum.reverse(ref_base) ++ target) do
            {:cont, {:ok, [{path, ref_base, target} | acc]}}
          else
            _ -> {:halt, :error}
          end

        {"$ref", _}, _ ->
          {:halt, :error}

        {key, value}, {:ok, acc} ->
          child = {draft07, not names and key in @name_maps}

          case refs(value, [key | path], inner, child, acc) do
            {:ok, acc} -> {:cont, {:ok, acc}}
            :error -> {:halt, :error}
          end
      end)
    end
  end

  defp refs(list, path, bases, {draft07, _}, acc) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, acc}, fn {value, index}, {:ok, acc} ->
      case refs(value, [index | path], bases, {draft07, false}, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp refs(_, _, _, _, acc), do: {:ok, acc}

  # Two subschemas may register the same resource URI only with equal content
  # (a bundler can inline one `$id` definition twice; JSV 0.28.1 accepts that and
  # refuses different content; the canonical copy has no `$id`, so the check is
  # made here).
  # Each `$id` is resolved against its enclosing resource: with `URI.merge/2`
  # when that base is absolute, otherwise kept under the enclosing raw chain.
  # Runs after `refs/5`, so every `$id` is a string without `#`.
  defp unique_ids(schema) do
    case ids(schema, :root, false, %{draft07: draft07?(schema), seen: %{}}) do
      {:ok, _} -> :ok
      :error -> :error
    end
  end

  # `state` is `%{draft07: boolean, seen: %{uri => subschema}}`. In draft-07
  # an equal copy with a sibling `$ref` is refused too: JSV keeps one cached
  # copy, whose `$ref` resolves against only one of the enclosing resources.
  defp ids(%{} = map, base, names, state) do
    {base, state} =
      case map do
        %{"$id" => id} when not names ->
          uri = resolve_id(base, id)

          case uri != :error and Map.fetch(state.seen, uri) do
            false -> {:error, state}
            {:ok, ^map} when state.draft07 and is_map_key(map, "$ref") -> {:error, state}
            {:ok, ^map} -> {uri, state}
            {:ok, _different} -> {:error, state}
            :error -> {uri, %{state | seen: Map.put(state.seen, uri, map)}}
          end

        _ when base == :root ->
          {nil, state}

        _ ->
          {base, state}
      end

    cond do
      base == :error ->
        :error

      # Draft-07 in JSV 0.28.1: beside a list-valued `items`, an
      # `additionalItems` with a `$id` is built as an alias, and JSV then
      # validates no element of the array (`JSV.Vocabulary.V7.Applicator`).
      state.draft07 and not names and is_list(Map.get(map, "items")) and
        is_map(Map.get(map, "additionalItems")) and
          is_map_key(Map.get(map, "additionalItems"), "$id") ->
        :error

      true ->
        ids_children(map, base, names, state)
    end
  end

  defp ids(list, base, _names, state) when is_list(list) do
    Enum.reduce_while(list, {:ok, state}, fn value, {:ok, state} ->
      case ids(value, base, false, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp ids(_, _, _, state), do: {:ok, state}

  defp ids_children(map, base, names, state) do
    Enum.reduce_while(map, {:ok, state}, fn
      {key, _}, acc when key in ["const", "enum"] and not names ->
        {:cont, acc}

      {key, value}, {:ok, state} ->
        case ids(value, base, not names and key in @name_maps, state) do
          {:ok, state} -> {:cont, {:ok, state}}
          :error -> {:halt, :error}
        end
    end)
  end

  # A relative root `$id` (for example `CreateIssueInput`) is an opaque key, as
  # JSV 0.28.1 builds it. A relative `$id` below the root needs an enclosing
  # base with an authority (`https://...`, `file://...`), as JSV requires: it
  # refuses the merge under no base, under a relative root `$id`, or under a
  # base such as `urn:` or `tag:`. An absolute `$id` must already be
  # in the form JSV registers it in (parsed and reserialised: scheme
  # lowercased); JSV 0.28.1 registers some other spellings raw and resolves
  # through the normalised one, so another spelling (`HTTPS://...`) is
  # ambiguous and refused.
  defp resolve_id(base, id) do
    cond do
      URI.parse(id).scheme != nil -> if URI.to_string(URI.parse(id)) == id, do: id, else: :error
      # A root name with no authority is opaque; a network-path root id
      # (`//host/...`, an authority without a scheme) makes JSV's own merge fail.
      base == :root -> if URI.parse(id).host == nil, do: {:relative_root, id}, else: :error
      is_binary(base) and URI.parse(base).host != nil -> URI.to_string(URI.merge(base, id))
      true -> :error
    end
  rescue
    _ -> :error
  end

  # True when the (forward) path passes through the value of a `const`,
  # `enum`, `default` or `examples` keyword (not a property of that name): a
  # pointer into annotation or literal data. JSV builds such a target as a
  # schema, but the scan's other rules do not walk that data as one, so the
  # pointer is refused.
  defp into_literal?(path) do
    path
    |> Enum.reduce_while(false, fn
      segment, names when is_binary(segment) ->
        if not names and segment in ["const", "enum", "default", "examples"],
          do: {:halt, :literal},
          else: {:cont, not names and segment in @name_maps}

      _index, _names ->
        {:cont, false}
    end)
    |> Kernel.==(:literal)
  end

  defp has_id?(%{} = map), do: is_map_key(map, "$id") or Enum.any?(Map.values(map), &has_id?/1)
  defp has_id?(list) when is_list(list), do: Enum.any?(list, &has_id?/1)
  defp has_id?(_), do: false

  # Literal data with no key that the rewritten copy would change.
  defp literal?(%{} = map),
    do:
      not Enum.any?(["$ref", "$id", "$schema" | @reserved], &is_map_key(map, &1)) and
        Enum.all?(Map.values(map), &literal?/1)

  defp literal?(list) when is_list(list), do: Enum.all?(list, &literal?/1)
  defp literal?(_), do: true

  # RFC 6901 pointer in its URI fragment form (section 6): percent-decode the
  # fragment, split on `/`, then `~1` -> `/` and `~0` -> `~`. JSV 0.28.1 splits
  # first and percent-decodes last, so a pointer that the two orders read
  # differently (a percent-encoded `~` or `/`) is ambiguous and refused, as are
  # a `~` not followed by `0` or `1` and `#/` (the member named "", which JSV
  # reads as the root). JSV never parses these strings: it gets the canonical
  # pointer of the resolved target (`canonical/4`).
  defp pointer(""), do: {:ok, []}
  defp pointer("/"), do: :error

  defp pointer("/" <> rest) do
    decoded = URI.decode(rest)
    segments = String.split(decoded, "/")
    unescape = &(&1 |> String.replace("~1", "/") |> String.replace("~0", "~"))
    rfc = Enum.map(segments, unescape)
    jsv = rest |> String.split("/") |> Enum.map(&(&1 |> unescape.() |> URI.decode()))

    if String.valid?(decoded) and rfc == jsv and
         not Enum.any?(segments, &Regex.match?(~r/~(?![01])/, &1)) do
      {:ok, rfc}
    else
      :error
    end
  rescue
    _ -> :error
  end

  defp pointer(_), do: :error

  # The copy for JSV: `$id` removed and each `$ref` replaced by the canonical
  # root pointer of its resolved target. Each segment is `~`/`/`-escaped and
  # then percent-encoded except unreserved characters, which JSV decodes back
  # in its own order (split, `~1`, `~0`, percent) to the same segment.
  defp canonical(%{} = map, path, targets, names) do
    map
    |> Map.delete("$id")
    |> Map.new(fn
      {"$ref", _} ->
        {"$ref", ref_to(Map.fetch!(targets, path))}

      {key, value} when key in ["const", "enum"] and not names ->
        {key, value}

      {key, value} ->
        {key, canonical(value, [key | path], targets, not names and key in @name_maps)}
    end)
  end

  defp canonical(list, path, targets, _names) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.map(fn {v, i} -> canonical(v, [i | path], targets, false) end)
  end

  defp canonical(value, _, _, _), do: value

  defp ref_to(target) do
    "#" <>
      (target
       |> Enum.reverse()
       |> Enum.map_join(fn
         index when is_integer(index) ->
           "/" <> Integer.to_string(index)

         segment ->
           escaped = segment |> String.replace("~", "~0") |> String.replace("/", "~1")
           "/" <> URI.encode(escaped, &URI.char_unreserved?/1)
       end))
  end

  # Map of referring schema path (reversed segments) => resolved target path.
  defp resolve_all(schema, refs) do
    Enum.reduce_while(refs, {:ok, %{}}, fn {from, base, segments}, {:ok, acc} ->
      with {:ok, target} <- locate(get_in_path(schema, Enum.reverse(base)), segments, base),
           false <- name_map?(target),
           # The root member named "": its only pointer, `#/`, is the root to
           # JSV 0.28.1 (`JSV.Ref`), so no canonical copy can name it.
           false <- target == [""] do
        {:cont, {:ok, Map.put(acc, from, target)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  # True when the (reversed) path names the value of a name-map keyword, such as
  # `#/properties` or `#/$defs`: a map of names, not a schema. A `$ref` to it
  # would make the validator read its names (`const`, `enum`, ...) as keywords.
  defp name_map?(path) do
    path
    |> Enum.reverse()
    |> Enum.reduce(false, fn
      segment, names when is_binary(segment) -> not names and segment in @name_maps
      _index, _names -> false
    end)
  end

  defp locate(node, [], path) when is_map(node) or is_boolean(node), do: {:ok, path}
  defp locate(_, [], _), do: :error

  defp locate(%{} = map, [segment | rest], path) do
    case Map.fetch(map, segment) do
      {:ok, child} -> locate(child, rest, [segment | path])
      :error -> :error
    end
  end

  defp locate(list, [segment | rest], path) when is_list(list) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 and index < length(list) ->
        if Integer.to_string(index) == segment,
          do: locate(Enum.at(list, index), rest, [index | path]),
          else: :error

      _ ->
        :error
    end
  end

  defp locate(_, _, _), do: :error

  # An in-place cycle must pass through a `$ref` edge (every other in-place
  # edge goes strictly deeper), so a depth-first search from each reference
  # target finds every such cycle.
  defp acyclic(schema, targets) do
    starts = targets |> Map.values() |> Enum.uniq()

    result =
      Enum.reduce_while(starts, %{}, fn start, colours ->
        case visit(schema, targets, start, colours) do
          {:ok, colours} -> {:cont, colours}
          :cycle -> {:halt, :cycle}
        end
      end)

    if result == :cycle, do: :error, else: :ok
  end

  defp visit(schema, targets, path, colours) do
    case Map.get(colours, path) do
      :done ->
        {:ok, colours}

      :open ->
        :cycle

      nil ->
        colours = Map.put(colours, path, :open)

        path
        |> successors(schema, targets)
        |> Enum.reduce_while({:ok, colours}, fn next, {:ok, colours} ->
          case visit(schema, targets, next, colours) do
            {:ok, colours} -> {:cont, {:ok, colours}}
            :cycle -> {:halt, :cycle}
          end
        end)
        |> case do
          {:ok, colours} -> {:ok, Map.put(colours, path, :done)}
          :cycle -> :cycle
        end
    end
  end

  # Subschemas applied to the same instance as the schema at `path`.
  defp successors(path, schema, targets) do
    case get_in_path(schema, Enum.reverse(path)) do
      %{} = node ->
        ref = if Map.has_key?(targets, path), do: [Map.fetch!(targets, path)], else: []

        lists =
          for key <- @in_place_lists,
              items = Map.get(node, key),
              is_list(items),
              {item, index} <- Enum.with_index(items),
              is_map(item),
              do: [index, key | path]

        singles =
          for key <- @in_place_single, is_map(Map.get(node, key)), do: [key | path]

        maps =
          for key <- @in_place_maps,
              entries = Map.get(node, key),
              is_map(entries),
              {name, value} <- entries,
              is_map(value),
              do: [name, key | path]

        ref ++ lists ++ singles ++ maps

      _ ->
        []
    end
  end

  defp get_in_path(node, []), do: node
  defp get_in_path(%{} = map, [key | rest]), do: get_in_path(Map.get(map, key), rest)

  defp get_in_path(list, [index | rest]) when is_list(list) and is_integer(index),
    do: get_in_path(Enum.at(list, index), rest)

  defp get_in_path(_, _), do: nil
end
