# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.PayloadSchema.UntrustedTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Elzoo.PayloadSchema.Untrusted

  # Each call runs in a monitored process with a deadline, so a regression to
  # an unbounded validator fails the test instead of hanging the suite.
  defp within(ms, fun) do
    task = Task.async(fn -> {:timer.tc(fun), Process.info(self(), :message_queue_len)} end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {{micros, result}, {:message_queue_len, 0}}} -> {result, div(micros, 1_000)}
      {:ok, {_, queue}} -> flunk("messages left in the caller: #{inspect(queue)}")
      nil -> flunk("no result within #{ms} ms")
    end
  end

  defp build(schema), do: within(3_000, fn -> Untrusted.build(schema) end) |> elem(0)

  defp check(schema, value) do
    {:ok, checked} = build(schema)
    within(3_000, fn -> Untrusted.check(checked, value) end) |> elem(0)
  end

  @definitions_cycle %{
    "definitions" => %{
      "a" => %{"$ref" => "#/definitions/b"},
      "b" => %{"$ref" => "#/definitions/a"}
    },
    "$ref" => "#/definitions/a"
  }

  test "in-place reference cycles are refused promptly" do
    for schema <- [
          %{"$ref" => "#"},
          %{"allOf" => [%{"$ref" => "#"}]},
          %{"anyOf" => [%{"type" => "string"}, %{"$ref" => "#"}]},
          %{"oneOf" => [%{"$ref" => "#"}]},
          %{"not" => %{"$ref" => "#"}},
          %{"if" => %{"type" => "object"}, "then" => %{"$ref" => "#"}},
          %{"if" => %{"$ref" => "#"}},
          %{"else" => %{"$ref" => "#"}},
          %{"dependentSchemas" => %{"x" => %{"$ref" => "#"}}},
          %{
            "$schema" => "http://json-schema.org/draft-07/schema#",
            "dependencies" => %{"x" => %{"$ref" => "#"}}
          },
          @definitions_cycle,
          %{
            "$defs" => %{
              "a" => %{"$ref" => "#/$defs/b"},
              "b" => %{"allOf" => [%{"$ref" => "#/$defs/a"}]}
            },
            "type" => "object",
            "properties" => %{"x" => %{"$ref" => "#/$defs/a"}}
          },
          %{
            "type" => "object",
            "properties" => %{"x" => %{"allOf" => [%{"$ref" => "#/properties/x"}]}}
          }
        ] do
      assert {{:error, :invalid_schema}, ms} = within(3_000, fn -> Untrusted.build(schema) end)
      assert ms < 500, "#{inspect(schema)} took #{ms} ms"
    end
  end

  test "recursion that descends into the instance is accepted and validates" do
    self_property = %{
      "type" => "object",
      "properties" => %{"child" => %{"$ref" => "#"}, "n" => %{"type" => "integer"}}
    }

    assert :ok = check(self_property, %{"child" => %{"child" => %{"n" => 1}}})
    assert {:error, :schema_mismatch} = check(self_property, %{"child" => %{"n" => "one"}})

    tree = %{
      "$defs" => %{
        "node" => %{
          "type" => "object",
          "required" => ["v"],
          "properties" => %{
            "v" => %{"type" => "integer"},
            "kids" => %{"type" => "array", "items" => %{"$ref" => "#/$defs/node"}}
          }
        }
      },
      "$ref" => "#/$defs/node"
    }

    assert :ok = check(tree, %{"v" => 1, "kids" => [%{"v" => 2, "kids" => []}]})
    assert {:error, :schema_mismatch} = check(tree, %{"v" => 1, "kids" => [%{}]})

    # A non-cyclic in-place DAG (two references to one definition) is fine.
    shared = %{
      "$defs" => %{"o" => %{"type" => "object"}},
      "allOf" => [%{"$ref" => "#/$defs/o"}, %{"$ref" => "#/$defs/o"}]
    }

    assert :ok = check(shared, %{})
    assert {:error, :schema_mismatch} = check(shared, [])
  end

  test "ordinary schemas behave as JSV and keep the caller's value" do
    schema = %{
      "type" => "object",
      "required" => ["x"],
      "properties" => %{"x" => %{"type" => "string"}, "n" => %{"type" => "integer"}},
      "additionalProperties" => false
    }

    value = %{"x" => "a", "n" => 3.0}
    assert :ok = check(schema, value)
    assert value == %{"x" => "a", "n" => 3.0}

    for bad <- [%{}, %{"x" => 1}, %{"x" => "a", "y" => 2}, [1], "x"] do
      assert {:error, :schema_mismatch} = check(schema, bad)
    end

    assert {:error, :schema_mismatch} = Untrusted.check(:forged, %{})
    assert {:error, :schema_mismatch} = Untrusted.check({Untrusted, :forged}, %{})
  end

  test "references must be local JSON Pointers to a schema" do
    for schema <- [
          %{"$ref" => "http://127.0.0.1:1/schema.json"},
          %{"$ref" => "other.json#/a"},
          %{"$ref" => "#foo"},
          %{"$ref" => "jsv:module:Elixir.Kernel"},
          %{"$ref" => 1},
          %{"$ref" => "#/$defs/none"},
          %{"$defs" => %{"a" => %{"enum" => [1]}}, "$ref" => "#/$defs/a/enum"},
          %{"$defs" => %{"a" => [%{}]}, "$ref" => "#/$defs/a/01"},
          %{"$id" => "#foo", "type" => "object"},
          %{"$id" => "urn:example:x#", "type" => "object"},
          %{"$id" => 1, "type" => "object"},
          %{"$anchor" => "foo"},
          %{"$dynamicRef" => "#"},
          %{"$dynamicAnchor" => "x"},
          %{"$recursiveRef" => "#"},
          %{"$recursiveAnchor" => true},
          # Inside a nested `$id` resource, `#/$defs/a` means that resource's
          # own `$defs`, which does not exist here.
          %{
            "$defs" => %{"a" => %{"type" => "string"}},
            "properties" => %{"x" => %{"$id" => "http://x/", "$ref" => "#/$defs/a"}}
          }
        ] do
      assert {:error, :invalid_schema} = build(schema), inspect(schema)
    end

    escaped = %{
      "$defs" => %{
        "a/b" => %{"type" => "integer"},
        "c~d" => %{"minimum" => 1},
        "e f" => %{"maximum" => 5}
      },
      "allOf" => [
        %{"$ref" => "#/$defs/a~1b"},
        %{"$ref" => "#/$defs/c~0d"},
        %{"$ref" => "#/$defs/e%20f"}
      ]
    }

    assert :ok = check(escaped, 3)
    assert {:error, :schema_mismatch} = check(escaped, 9)

    # `$id` starts a resource: references inside it resolve against it, and a
    # cycle through it is found by the same rule.
    scoped = %{
      "$defs" => %{"a" => %{"type" => "string"}},
      "type" => "object",
      "properties" => %{
        "p" => %{
          "$id" => "https://example.invalid/inner",
          "$defs" => %{"a" => %{"type" => "integer"}},
          "type" => "object",
          "properties" => %{"q" => %{"$ref" => "#/$defs/a"}}
        },
        "r" => %{"$ref" => "#/$defs/a"}
      }
    }

    assert :ok = check(scoped, %{"p" => %{"q" => 1}, "r" => "s"})
    assert {:error, :schema_mismatch} = check(scoped, %{"p" => %{"q" => "s"}})
    assert {:error, :schema_mismatch} = check(scoped, %{"r" => 1})
    assert {:ok, _} = build(%{"$id" => "urn:example:root", "type" => "object"})

    scoped_cycle = %{
      "properties" => %{
        "p" => %{
          "$id" => "https://example.invalid/inner",
          "$defs" => %{"a" => %{"allOf" => [%{"$ref" => "#"}]}},
          "$ref" => "#/$defs/a"
        }
      }
    }

    assert {:error, :invalid_schema} = build(scoped_cycle)

    indexed = %{"$defs" => %{"a" => [%{"type" => "integer"}]}, "$ref" => "#/$defs/a/0"}
    assert :ok = check(indexed, 1)
    assert {:error, :schema_mismatch} = check(indexed, "1")
  end

  test "absent, 2020-12 and draft-07 dialects build; others are refused" do
    for dialect <- [
          nil,
          "https://json-schema.org/draft/2020-12/schema",
          "https://json-schema.org/draft/2020-12/schema#",
          "http://json-schema.org/draft-07/schema",
          "http://json-schema.org/draft-07/schema#",
          "https://json-schema.org/draft-07/schema",
          "https://json-schema.org/draft-07/schema#"
        ] do
      schema = %{"type" => "object", "required" => ["x"]}
      schema = if dialect, do: Map.put(schema, "$schema", dialect), else: schema
      assert :ok = check(schema, %{"x" => 1}), inspect(dialect)
      assert {:error, :schema_mismatch} = check(schema, %{}), inspect(dialect)
    end

    for dialect <- [
          "http://json-schema.org/draft-04/schema#",
          "http://json-schema.org/draft-06/schema#",
          "https://json-schema.org/draft/2019-09/schema",
          "http://json-schema.org/schema#",
          "https://json-schema.org/schema",
          "http://json-schema.org/draft-07/schemaXYZ",
          "https://example.com/my-dialect",
          1
        ] do
      assert {:error, :invalid_schema} = build(%{"$schema" => dialect, "type" => "object"}),
             inspect(dialect)
    end
  end

  test "non-JSON schema data, size and depth bounds" do
    for schema <- [
          nil,
          [],
          "{}",
          %{type: "object"},
          %{"type" => :object},
          %{"enum" => [{1, 2}]},
          %{"const" => <<255>>},
          %{<<255>> => 1},
          %{"minimum" => :infinity},
          URI.parse("http://x")
        ] do
      assert {:error, :invalid_schema} = build(schema), inspect(schema)
    end

    %{max_bytes: max_bytes, max_depth: max_depth} = Untrusted.limits()
    pad = fn n -> %{"description" => String.duplicate("a", n - 18)} end
    assert byte_size(Jason.encode!(pad.(max_bytes))) == max_bytes
    assert {:ok, _} = build(pad.(max_bytes))
    assert {:error, :invalid_schema} = build(pad.(max_bytes + 1))

    # `depth` containers, the innermost holding a scalar: only containers count.
    nest = fn depth ->
      Enum.reduce(2..depth//1, %{"type" => "string"}, fn _, inner -> %{"not" => inner} end)
    end

    assert {:ok, at_bound} = build(nest.(max_depth))

    assert {:error, :schema_mismatch} =
             within(3_000, fn -> Untrusted.check(at_bound, "s") end) |> elem(0)

    assert :ok = within(3_000, fn -> Untrusted.check(at_bound, 1) end) |> elem(0)
    assert {:error, :invalid_schema} = build(nest.(max_depth + 1))
  end

  test "exponential in-place fan-out is stopped by the time budget, not the caller" do
    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    assert {:ok, checked} = build(%{"$defs" => defs, "$ref" => "#/$defs/a0"})
    %{time_ms: time_ms} = Untrusted.limits()
    processes = Process.list() |> length()

    logs =
      capture_log(fn ->
        assert {{:error, :budget_exceeded}, ms} =
                 within(time_ms + 2_000, fn -> Untrusted.check(checked, %{}) end)

        assert ms >= time_ms and ms < time_ms + 1_000
      end)

    assert logs == ""
    assert Process.list() |> length() <= processes
  end

  test "a build that exceeds the heap budget is budget_exceeded, not invalid_schema" do
    # About 1.6 MB encoded: the copy and scan alone pass the heap budget before
    # the byte bound is even checked.
    props =
      Map.new(1..20_000, fn i ->
        {"p#{i}", %{"type" => "object", "properties" => %{"a" => %{"minimum" => i}}}}
      end)

    assert {{:error, :budget_exceeded}, _} =
             within(3_000, fn -> Untrusted.build(%{"type" => "object", "properties" => props}) end)
  end

  test "a caller that dies during a check leaves no worker running past the budget" do
    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    assert {:ok, checked} = build(%{"$defs" => defs, "$ref" => "#/$defs/a0"})
    %{time_ms: time_ms} = Untrusted.limits()
    caller = spawn(fn -> Untrusted.check(checked, %{}) end)

    # The caller monitors exactly one process: the worker.
    worker =
      Enum.find_value(1..100, fn _ ->
        case Process.info(caller, :monitors) do
          {:monitors, [{:process, pid}]} -> pid
          _ -> Process.sleep(5) && nil
        end
      end)

    assert is_pid(worker)
    worker_ref = Process.monitor(worker)
    Process.sleep(200)
    Process.exit(caller, :kill)
    refute Process.alive?(caller)
    assert Process.alive?(worker)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, time_ms
  end

  test "the heap budget kills a worker that allocates too much and the caller survives" do
    %{heap_words: heap_words, time_ms: time_ms} = Untrusted.limits()

    logs =
      capture_log(fn ->
        {result, ms} =
          within(time_ms + 2_000, fn ->
            Untrusted.run(fn -> Enum.to_list(1..(heap_words * 2)) |> length() end)
          end)

        assert result == :overrun
        assert ms < time_ms
      end)

    assert logs == ""
    assert {:ok, 3} = Untrusted.run(fn -> 1 + 2 end)
    refute_received _
  end
end
