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

  test "the validator follows the target the scan resolved, for escaped pointers" do
    # RFC 6901 fragment form: percent-decode, split, then ~1 and ~0. Where JSV
    # 0.28.1's order (split, ~1, ~0, then percent-decode) reads the same
    # segments, the validator follows that target.
    defs = %{"a/b" => %{"type" => "integer"}, "a~1b" => %{"type" => "string"}}

    for {ref, good, bad} <- [
          {"#/$defs/a~1b", 1, "s"},
          {"#/$defs/a~01b", "s", 1}
        ] do
      schema = %{"$defs" => defs, "allOf" => [%{"$ref" => ref}]}
      assert :ok = check(schema, good), ref
      assert {:error, :schema_mismatch} = check(schema, bad), ref
    end

    spaced = %{
      "$defs" => %{"x y" => %{"type" => "integer"}},
      "allOf" => [%{"$ref" => "#/$defs/x%20y"}]
    }

    assert :ok = check(spaced, 1)
    assert {:error, :schema_mismatch} = check(spaced, "s")

    # A percent-encoded `~` or `/` is read differently by the two orders
    # (`a%7E1b` is `a/b` in RFC 6901 and `a~1b` in JSV): ambiguous, refused,
    # with both definitions present.
    for ref <- ["#/$defs/a%7E1b", "#/$defs/a%7E01b", "#/$defs/a%2Fb"] do
      assert {:error, :invalid_schema} = build(%{"$defs" => defs, "allOf" => [%{"$ref" => ref}]}),
             ref
    end

    # A cycle through an escaped target is found.
    cyclic = %{
      "$defs" => %{
        "a/b" => %{"allOf" => [%{"$ref" => "#/$defs/a~1b"}]},
        "a~1b" => %{"type" => "string"}
      },
      "$ref" => "#/$defs/a~1b"
    }

    assert {:error, :invalid_schema} = build(cyclic)

    # `#/` names the member "" in RFC 6901 but the root in JSV; a `~` that is
    # not `~0` or `~1` is not an escape. Both are refused, even with a match.
    assert {:error, :invalid_schema} = build(%{"" => %{"type" => "string"}, "$ref" => "#/"})

    assert {:error, :invalid_schema} =
             build(%{"$defs" => %{"a~2b" => %{"type" => "string"}}, "$ref" => "#/$defs/a~2b"})
  end

  test "draft-07: a $ref beside a nested $id resolves against the enclosing resource" do
    d07 = "http://json-schema.org/draft-07/schema#"

    scoped = %{
      "$schema" => d07,
      "$id" => "https://example.invalid/root",
      "definitions" => %{"count" => %{"type" => "integer"}},
      "type" => "object",
      "properties" => %{
        "p" => %{"$id" => "https://example.invalid/child", "$ref" => "#/definitions/count"}
      }
    }

    assert :ok = check(scoped, %{"p" => 1})
    assert {:error, :schema_mismatch} = check(scoped, %{"p" => "x"})

    # In 2020-12 the sibling $id is the base, which has no `definitions/count`.
    assert {:error, :invalid_schema} = build(Map.delete(scoped, "$schema"))

    # A cycle that only the enclosing-resource reading finds: p -> root loop -> p.
    # Reading p's $ref against p itself would reach the acyclic child `loop`.
    cyclic = %{
      "$schema" => d07,
      "$id" => "https://example.invalid/root",
      "definitions" => %{"loop" => %{"$ref" => "#/properties/p"}},
      "properties" => %{
        "p" => %{
          "$id" => "https://example.invalid/child",
          "$ref" => "#/definitions/loop",
          "definitions" => %{"loop" => %{"type" => "string"}}
        }
      }
    }

    assert {{:error, :invalid_schema}, ms} = within(3_000, fn -> Untrusted.build(cyclic) end)
    assert ms < 500

    # Without a root $id, JSV resolves that $ref against the sibling $id: the
    # child's own string `loop`, no cycle.
    sibling = Map.delete(cyclic, "$id")
    assert :ok = check(sibling, %{"p" => "s"})
    assert {:error, :schema_mismatch} = check(sibling, %{"p" => 1})
  end

  test "a nested $schema and a $ref or $id inside const or enum data are refused" do
    for schema <- [
          %{
            "properties" => %{"x" => %{"$schema" => "https://json-schema.org/draft/2019-09/schema"}}
          },
          %{
            "properties" => %{
              "x" => %{"$id" => "https://x.invalid/", "$schema" => "https://example.invalid/d"}
            }
          },
          %{"const" => %{"$ref" => "#"}},
          %{"enum" => [%{"a" => %{"$id" => "urn:x"}}]}
        ] do
      assert {:error, :invalid_schema} = build(schema), inspect(schema)
    end

    # A property or definition merely named `const` or `enum` is a schema, not
    # literal data: its $ref is resolved and followed like any other.
    named = %{
      "$defs" => %{"n" => %{"type" => "integer"}, "const" => %{"type" => "string"}},
      "type" => "object",
      "properties" => %{
        "const" => %{"$ref" => "#/$defs/n"},
        "enum" => %{"$ref" => "#/$defs/const"}
      }
    }

    assert :ok = check(named, %{"const" => 1, "enum" => "s"})
    assert {:error, :schema_mismatch} = check(named, %{"const" => "x"})
    assert {:error, :schema_mismatch} = check(named, %{"enum" => 1})

    # A property named `const` whose schema is an in-place cycle is still found.
    assert {:error, :invalid_schema} =
             build(%{
               "properties" => %{"const" => %{"allOf" => [%{"$ref" => "#/properties/const"}]}}
             })

    # A $ref to a name map itself (not to one of its schemas) is refused: the
    # validator would read the names `const`/`enum` as keywords.
    for ref <- ["#/properties", "#/$defs", "#/properties/p/properties", "#/definitions"] do
      schema = %{
        "$defs" => %{"d" => %{"type" => "string"}},
        "definitions" => %{"e" => %{"type" => "string"}},
        "properties" => %{
          "const" => %{"type" => "string"},
          "p" => %{"properties" => %{"enum" => %{"type" => "integer"}}}
        },
        "allOf" => [%{"$ref" => ref}]
      }

      assert {:error, :invalid_schema} = build(schema), ref
    end

    # A property literally named `properties` is a schema, so a $ref to it is fine.
    assert :ok =
             check(
               %{
                 "properties" => %{"properties" => %{"type" => "integer"}},
                 "allOf" => [%{"$ref" => "#/properties/properties"}]
               },
               1
             )

    # The keyword `const` inside such a property is still literal data.
    assert {:error, :invalid_schema} =
             build(%{"properties" => %{"enum" => %{"const" => %{"$ref" => "#"}}}})

    # Literal data without those keys is kept as it is.
    schema = %{"const" => %{"a" => ["#", %{"b" => 1}]}}
    assert :ok = check(schema, %{"a" => ["#", %{"b" => 1}]})
    assert {:error, :schema_mismatch} = check(schema, %{"a" => []})
  end

  test "two subschemas that register the same resolved $id with different content are refused" do
    same = %{
      "type" => "object",
      "properties" => %{
        "a" => %{"$id" => "https://example.invalid/value", "type" => "integer"},
        "b" => %{"$id" => "https://example.invalid/value", "type" => "string"}
      }
    }

    assert {:error, :invalid_schema} = build(same)

    # A relative $id that resolves against its enclosing resource to the same URI.
    relative = %{
      "$id" => "https://example.invalid/root/",
      "properties" => %{
        "a" => %{"$id" => "https://example.invalid/root/v", "type" => "integer"},
        "b" => %{"$id" => "v", "type" => "string"}
      }
    }

    assert {:error, :invalid_schema} = build(relative)

    # A bundler can inline one $id definition twice: equal content is accepted,
    # as JSV 0.28.1 accepts it.
    inlined = %{"$id" => "https://example.invalid/count", "type" => "integer", "minimum" => 0}

    bundled = %{
      "type" => "object",
      "properties" => %{"a" => inlined, "b" => inlined}
    }

    assert :ok = check(bundled, %{"a" => 1, "b" => 2})
    assert {:error, :schema_mismatch} = check(bundled, %{"b" => -1})

    # Equal $id, content differing only in one keyword: refused.
    assert {:error, :invalid_schema} =
             build(put_in(bundled, ["properties", "b", "minimum"], 1))

    # The same relative $id under two different resources resolves differently.
    distinct = %{
      "type" => "object",
      "properties" => %{
        "x" => %{
          "$id" => "https://example.invalid/x/",
          "properties" => %{"p" => %{"$id" => "v", "type" => "integer"}}
        },
        "y" => %{
          "$id" => "https://example.invalid/y/",
          "properties" => %{"p" => %{"$id" => "v", "type" => "string"}}
        }
      }
    }

    assert :ok = check(distinct, %{"x" => %{"p" => 1}, "y" => %{"p" => "s"}})
    assert {:error, :schema_mismatch} = check(distinct, %{"x" => %{"p" => "s"}})
  end

  test "an $id is refused where JSV would refuse it or register another spelling" do
    integer = %{"type" => "integer"}

    for schema <- [
          # A relative $id with no base, or under a base without an authority.
          %{"properties" => %{"p" => Map.put(integer, "$id", "v")}},
          %{"$id" => "urn:x:root", "properties" => %{"p" => Map.put(integer, "$id", "v")}},
          %{"$id" => "tag:x,2020:a/", "properties" => %{"p" => Map.put(integer, "$id", "v")}},
          # Another spelling of an absolute URI, alone or as a hidden duplicate.
          %{
            "$id" => "HTTPS://example.invalid/v",
            "$ref" => "#/properties/q",
            "properties" => %{"q" => true}
          },
          %{
            "properties" => %{
              "a" => %{"$id" => "HTTPS://example.invalid/value", "type" => "integer"},
              "b" => %{"$id" => "https://example.invalid/value", "type" => "string"}
            }
          }
        ] do
      assert {:error, :invalid_schema} = build(schema), inspect(schema)
    end

    for base <- ["https://example.invalid/root/", "file:///schemas/"] do
      schema = %{"$id" => base, "properties" => %{"p" => Map.put(integer, "$id", "v")}}
      assert :ok = check(schema, %{"p" => 1}), base
    end
  end

  test "draft-07: equal duplicate $id copies with a sibling $ref are refused" do
    d07 = "http://json-schema.org/draft-07/schema#"
    shared = %{"$id" => "https://example.invalid/shared", "$ref" => "#/definitions/value"}

    resource = fn id, type ->
      %{
        "$id" => id,
        "definitions" => %{"value" => %{"type" => type}},
        "properties" => %{"value" => shared}
      }
    end

    bundle = %{
      "$schema" => d07,
      "type" => "object",
      "properties" => %{
        "r1" => resource.("https://example.invalid/r1", "integer"),
        "r2" => resource.("https://example.invalid/r2", "string")
      }
    }

    assert {:error, :invalid_schema} = build(bundle)

    # Equal copies without a sibling $ref stay acceptable.
    plain = %{"$id" => "https://example.invalid/shared", "type" => "integer"}
    ok = %{"$schema" => d07, "properties" => %{"a" => plain, "b" => plain}}
    assert :ok = check(ok, %{"a" => 1, "b" => 2})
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

  ## Differential: the checker against JSV 0.28.1 on the original schema.

  # Fixed-seed generator of small schemas that combine `$id` (absolute,
  # relative, differing only in spelling, duplicated equal and unequal), `$ref`
  # (root, pointer, escaped, beside `$id`, into name maps), `definitions` and
  # `$defs`, in draft-07 and 2020-12. The suite keeps a small count; set
  # ELZOO_UNTRUSTED_DIFF_COUNT to run more locally.
  @diff_seed {470, 1113, 2026}
  @ids [
    "https://example.invalid/v",
    "HTTPS://example.invalid/v",
    "v",
    "w",
    "https://example.invalid/root/v",
    "urn:x:v",
    "./v",
    "x/../v"
  ]
  @names ["a", "b", "a/b", "a~1b", "x y", "properties", "const", "value"]
  @refs [
    "#",
    "#/$defs/a",
    "#/definitions/a",
    "#/$defs/a~1b",
    "#/$defs/a%7E1b",
    "#/$defs/a~01b",
    "#/$defs/x%20y",
    "#/definitions/value",
    "#/$defs/value",
    "#/properties",
    "#/$defs",
    "#/properties/p",
    "#/properties/q",
    "#/properties/p/definitions/value",
    "#/",
    "#/$defs/const"
  ]
  @leaves [
    %{"type" => "integer"},
    %{"type" => "string"},
    %{"minimum" => 0},
    %{"type" => "object", "required" => ["p"]},
    true,
    %{}
  ]
  @instances [
    1,
    -1,
    "s",
    nil,
    %{},
    %{"p" => 1},
    %{"p" => "s"},
    %{"p" => 1, "q" => "s"},
    %{"p" => %{"value" => 1}},
    %{"q" => -2},
    [1]
  ]

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp gen_schema(0), do: pick(@leaves)

  defp gen_schema(depth) do
    case :rand.uniform(14) do
      n when n <= 6 ->
        pick(@leaves)

      7 ->
        %{"$ref" => pick(@refs)}

      8 ->
        %{"$ref" => pick(["#/$defs/a", "#/definitions/a", "#/definitions/value", "#/$defs/value"])}

      9 ->
        %{"$id" => pick(@ids), "$ref" => pick(@refs)}

      10 ->
        Map.merge(%{"$id" => pick(@ids)}, gen_object(depth - 1))

      11 ->
        %{"allOf" => [gen_schema(depth - 1), gen_schema(depth - 1)]}

      _ ->
        gen_object(depth - 1)
    end
  end

  defp gen_object(depth) do
    defs_key = pick(["$defs", "definitions"])

    # Usually define `a` and `value`, so that the common references resolve.
    defs =
      for name <- ["a", "value" | Enum.take_random(@names, :rand.uniform(2))],
          into: %{},
          do: {name, gen_schema(max(depth - 1, 0))}

    props =
      for name <- Enum.take_random(["p", "q"], :rand.uniform(2)),
          into: %{},
          do: {name, gen_schema(depth)}

    %{defs_key => defs, "type" => "object", "properties" => props}
  end

  defp gen_root do
    root = gen_object(3)

    root =
      case :rand.uniform(3) do
        1 -> Map.put(root, "$id", pick(@ids))
        2 -> Map.put(root, "$id", "https://example.invalid/root/")
        _ -> root
      end

    root =
      if :rand.uniform(4) == 1,
        do:
          Map.put(
            root,
            "$ref",
            pick(["#/$defs/a", "#/definitions/value", "#/properties/p" | @refs])
          ),
        else: root

    # Duplicate an existing subschema (equal copy) under another property, sometimes.
    root =
      case {:rand.uniform(3), root["properties"]} do
        {1, %{"p" => p}} -> put_in(root, ["properties", "q"], p)
        _ -> root
      end

    if :rand.uniform(2) == 1,
      do: Map.put(root, "$schema", "http://json-schema.org/draft-07/schema#"),
      else: root
  end

  # JSV on the original schema, bounded by the same worker budget.
  defp jsv_original(schema) do
    opts = [resolver: [], formats: false, atoms: false, warnings: :silence]

    case Untrusted.run(fn -> JSV.build(schema, opts) end) do
      {:ok, {:ok, root}} -> {:ok, root}
      _ -> :refused
    end
  end

  defp jsv_valid?(root, value) do
    case Untrusted.run(fn -> match?({:ok, _}, JSV.validate(value, root, cast: false)) end) do
      {:ok, result} -> result
      :overrun -> :overrun
    end
  end

  test "differential: an accepted schema is one JSV builds, and every instance agrees" do
    count = String.to_integer(System.get_env("ELZOO_UNTRUSTED_DIFF_COUNT", "1000"))
    :rand.seed(:exsss, @diff_seed)

    tally =
      Enum.reduce(1..count, %{accepted: 0, refused: 0}, fn i, tally ->
        schema = gen_root()

        case Untrusted.build(schema) do
          {:ok, checked} ->
            root =
              case jsv_original(schema) do
                {:ok, root} ->
                  root

                :refused ->
                  flunk("case #{i}: accepted, but JSV refuses the original: #{inspect(schema)}")
              end

            for value <- @instances do
              ours = Untrusted.check(checked, value) == :ok
              theirs = jsv_valid?(root, value)

              assert ours == theirs,
                     "case #{i}: #{inspect(value)} is #{ours} here, #{inspect(theirs)} in JSV: #{inspect(schema)}"
            end

            %{tally | accepted: tally.accepted + 1}

          {:error, _} ->
            %{tally | refused: tally.refused + 1}
        end
      end)

    # The generator must exercise both outcomes.
    assert tally.accepted > count / 10, inspect(tally)
    assert tally.refused > count / 10, inspect(tally)
  end
end
