# SPDX-License-Identifier: Apache-2.0
# Every position where a schema can sit, in each dialect, for one cast key `c`
# (a map holding only that key): `{label, schema, JSV calls the recorder when
# it builds the original}`. Positions in literal data are refused too (README:
# reserved keys are refused anywhere): JSV builds such data when a `$ref`
# points into it.
defmodule Elzoo.PayloadSchema.UntrustedTest.CastPositions do
  def cast("x-jsv-cast", module), do: %{"x-jsv-cast" => module}
  def cast("jsv-cast", module), do: %{"jsv-cast" => [module, "tag"]}

  def table(c) do
    d7 = "http://json-schema.org/draft-07/schema#"
    d2020 = "https://json-schema.org/draft/2020-12/schema"

    for {dialect, root} <- [
          {"none", %{}},
          {"2020-12", %{"$schema" => d2020}},
          {"draft-07", %{"$schema" => d7}}
        ],
        {label, schema, jsv_calls} <-
          [
            {"root", c, true},
            {"properties", %{"properties" => %{"p" => c}}, true},
            {"patternProperties", %{"patternProperties" => %{"^p" => c}}, true},
            {"additionalProperties", %{"additionalProperties" => c}, true},
            {"propertyNames", %{"propertyNames" => c}, true},
            {"items (schema)", %{"items" => c}, true},
            {"contains", %{"contains" => c}, true},
            {"allOf", %{"allOf" => [c]}, true},
            {"anyOf", %{"anyOf" => [c]}, true},
            {"oneOf", %{"oneOf" => [c]}, true},
            {"not", %{"not" => c}, true},
            {"if", %{"if" => c}, true},
            {"then", %{"if" => true, "then" => c}, true},
            {"else", %{"if" => true, "else" => c}, true},
            {"$defs, as a $ref target", %{"$defs" => %{"d" => c}, "$ref" => "#/$defs/d"}, true},
            {"definitions, as a $ref target",
             %{"definitions" => %{"d" => c}, "$ref" => "#/definitions/d"}, true},
            {"$defs, unreferenced", %{"$defs" => %{"d" => c}}, false},
            {"end of a $ref chain",
             %{"$defs" => %{"a" => %{"$ref" => "#/$defs/b"}, "b" => c}, "$ref" => "#/$defs/a"},
             true},
            {"a definition named after the key",
             %{
               "$defs" => %{Enum.at(Map.keys(c), 0) => %{"type" => "string"}},
               "$ref" => "#/$defs/#{Enum.at(Map.keys(c), 0)}"
             }, false},
            {"enum data", %{"enum" => [c]}, false},
            {"const data", %{"const" => c}, false},
            {"default data", %{"default" => c}, false},
            {"examples data", %{"examples" => [c]}, false},
            {"$ref into const data", %{"const" => c, "$ref" => "#/const"}, true},
            {"$ref into enum data", %{"enum" => [c], "$ref" => "#/enum/0"}, true},
            {"$ref into default data", %{"default" => c, "$ref" => "#/default"}, true},
            {"$ref into examples data", %{"examples" => [c], "$ref" => "#/examples/0"}, true}
          ] ++
            if(dialect == "draft-07",
              do: [
                {"items (list)", %{"items" => [c]}, true},
                {"additionalItems", %{"items" => [true], "additionalItems" => c}, true},
                {"dependencies", %{"dependencies" => %{"a" => c}}, true}
              ],
              else: [
                {"prefixItems", %{"prefixItems" => [c]}, true},
                {"dependentSchemas", %{"dependentSchemas" => %{"a" => c}}, true},
                {"unevaluatedProperties", %{"unevaluatedProperties" => c}, true},
                {"unevaluatedItems", %{"unevaluatedItems" => c}, true}
              ]
            ) do
      {"#{dialect}: #{label}", Map.merge(root, schema), jsv_calls}
    end
  end
end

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

  defp eventually(message, fun) do
    eventually(message, fun, System.monotonic_time(:millisecond) + 5_000)
  end

  defp eventually(message, fun, deadline) do
    result = fun.()

    if result do
      result
    else
      assert System.monotonic_time(:millisecond) < deadline, message
      Process.sleep(1)
      eventually(message, fun, deadline)
    end
  end

  defp guard_and_worker(caller, worker) do
    eventually("caller did not monitor a linked guard and worker", fn ->
      with {:monitors, monitors} <- Process.info(caller, :monitors),
           {:process, guard} <- Enum.find(monitors, &(&1 != {:process, worker})),
           {:links, links} <- Process.info(guard, :links),
           true <- worker in links do
        {guard, worker}
      else
        _ -> false
      end
    end)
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
      assert {{:error, :invalid_schema}, _} = within(3_000, fn -> Untrusted.build(schema) end)
      assert {:cycle, _} = within(3_000, fn -> Untrusted.explain(schema) end)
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
    # RFC 6901 fragment form: percent-decode, split, then ~1 and ~0. Where JSV's
    # order (split, ~1, ~0, then percent-decode) reads the same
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

    assert {{:error, :invalid_schema}, _} = within(3_000, fn -> Untrusted.build(cyclic) end)
    assert {:cycle, _} = within(3_000, fn -> Untrusted.explain(cyclic) end)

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
          %{"enum" => [%{"a" => %{"$id" => "urn:x"}}]},
          # A property named `$schema`, and a `$schema` inside const or enum data.
          %{"type" => "object", "properties" => %{"$schema" => %{"type" => "string"}}},
          %{"const" => %{"$schema" => "https://json-schema.org/draft/2020-12/schema"}},
          %{"enum" => [%{"a" => %{"$schema" => "x"}}]}
        ] do
      assert {:error, :invalid_schema} = build(schema), inspect(schema)
      assert Untrusted.explain(schema) == :refs, inspect(schema)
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
      assert Untrusted.explain(schema) == :targets, ref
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
    # as JSV accepts it.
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
      assert Untrusted.explain(schema) == :ids, inspect(schema)
    end

    # A relative root $id is an opaque key (tool schemas use names such as
    # `CreateIssueInput`), as JSV builds it; a relative $id below it
    # has no base and is refused, an absolute one below it is fine.
    named = %{
      "$id" => "CreateIssueInput",
      "$defs" => %{"t" => %{"type" => "string"}},
      "type" => "object",
      "properties" => %{"title" => %{"$ref" => "#/$defs/t"}}
    }

    assert :ok = check(named, %{"title" => "x"})
    assert {:error, :schema_mismatch} = check(named, %{"title" => 1})

    below = put_in(named, ["properties", "body"], %{"$id" => "v", "type" => "string"})
    assert {:error, :invalid_schema} = build(below)
    assert Untrusted.explain(below) == :ids

    assert {:ok, _} =
             build(put_in(named, ["properties", "body"], %{"$id" => "https://example.invalid/b"}))

    # A network-path root id (an authority without a scheme) is not opaque:
    # JSV's own namespace merge fails on it.
    network_path = Map.put(named, "$id", "//example.invalid/tool")
    assert {:error, :invalid_schema} = build(network_path)
    assert Untrusted.explain(network_path) == :ids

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
    assert Untrusted.explain(bundle) == :ids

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

  test "exponential in-place fan-out is stopped by the work budget, not the caller" do
    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    assert {:ok, checked} = build(%{"$defs" => defs, "$ref" => "#/$defs/a0"})
    %{backstop_ms: backstop} = Untrusted.limits()

    logs =
      capture_log(fn ->
        # Stopped by reductions long before the wall-clock backstop, and no
        # process the check started is left.
        {micros, result} =
          :timer.tc(fn -> traced(fn -> Untrusted.check(checked, %{}) end) end)

        assert result == {:error, :budget_exceeded}
        assert div(micros, 1_000) < backstop / 3
      end)

    assert logs == ""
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

  defp fan_out_schema do
    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    %{"$defs" => defs, "$ref" => "#/$defs/a0"}
  end

  defp idle do
    receive do: (:finished -> :ok)
  end

  defp burn(limit) do
    Stream.repeatedly(fn -> Process.info(self(), :reductions) end)
    |> Enum.find(fn {:reductions, n} -> n > limit end)

    :done
  end

  defp trace(caller, action \\ fn _, _ -> :ok end, extra_flags \\ []) do
    collector =
      spawn(fn ->
        collect = fn collect, acc ->
          receive do
            {:report, to} ->
              send(to, {:events, self(), Enum.sort_by(acc, &elem(&1, tuple_size(&1) - 1))})
              collect.(collect, acc)

            event ->
              action.(event, acc)
              collect.(collect, [event | acc])
          end
        end

        collect.(collect, [])
      end)

    flags = [:procs, :send, :receive, :set_on_spawn, :strict_monotonic_timestamp]
    1 = :erlang.trace(caller, true, flags ++ [{:tracer, collector} | extra_flags])
    collector
  end

  defp events(collector) do
    delivered = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^delivered}, 5_000
    send(collector, {:report, self()})
    assert_receive {:events, ^collector, events}, 5_000
    events
  end

  defp spawned(events, caller) do
    for {:trace_ts, ^caller, :spawn, pid, _, _} <- events, do: pid
  end

  defp exit_reason(events, pid) do
    assert {:trace_ts, ^pid, :exit, reason, _} =
             Enum.find(events, &match?({:trace_ts, ^pid, :exit, _, _}, &1))

    reason
  end

  defp traced(fun, opts \\ []) do
    caller = self()
    before = Process.info(caller, [:monitors, :messages, :links, :trap_exit])
    Code.ensure_loaded!(Untrusted)
    entry = {Untrusted, :run, 3}
    assert :erlang.trace_pattern(entry, [{:_, [], [{:exception_trace}]}], [:local]) == 1
    collector = trace(caller, opts[:action] || fn _, _ -> :ok end, [:call])

    try do
      result =
        try do
          fun.()
        after
          :erlang.trace(caller, false, [:all])
        end

      events = events(collector)
      children = spawned(events, caller)
      alive = Enum.filter(children, &Process.alive?/1)
      Enum.each(alive, &Process.exit(&1, :kill))

      refute Enum.any?(events, fn
               {:trace_ts, from, op, to, _} when op in [:link, :getting_linked] ->
                 caller in [from, to]

               _ ->
                 false
             end),
             "the call linked a child to the caller"

      assert alive == [], "the call left processes running: #{inspect(alive)}"
      assert Process.info(caller, :links) == {:links, before[:links]}
      assert Process.info(caller, :trap_exit) == {:trap_exit, before[:trap_exit]}
      assert Process.info(caller, :monitors) == {:monitors, before[:monitors]}
      assert Process.info(caller, :messages) == {:messages, before[:messages]}

      assert length(children) == Keyword.get(opts, :children, 2)

      assert_exits_before_return(events, caller, entry)

      for [worker, guard] <- Enum.chunk_every(children, 2),
          {:trace_ts, ^guard, :send, {_, :result, _} = answer, ^caller, _} <- events do
        assert exit_reason(events, worker) == answer

        assert Enum.any?(
                 events,
                 &match?({:trace_ts, ^guard, :receive, {:EXIT, ^worker, ^answer}, _}, &1)
               )
      end

      if check = opts[:events], do: check.(events, children)
      result
    after
      :erlang.trace_pattern(entry, false, [:local])
      Process.exit(collector, :kill)
    end
  end

  defp assert_exits_before_return(events, caller, entry) do
    {pending, _exited} =
      Enum.reduce(events, {[], MapSet.new()}, fn
        {:trace_ts, ^caller, :spawn, pid, _, _}, {pending, exited} ->
          {[pid | pending], exited}

        {:trace_ts, pid, :exit, _, _}, {pending, exited} ->
          {pending, MapSet.put(exited, pid)}

        {:trace_ts, ^caller, kind, ^entry, _, _}, {pending, exited}
        when kind in [:return_from, :exception_from] ->
          assert pending != []

          for pid <- pending do
            assert MapSet.member?(exited, pid),
                   "#{inspect(pid)} had no exit event before the call returned"
          end

          {[], exited}

        _, state ->
          state
      end)

    assert pending == [], "no return or exception trace for children #{inspect(pending)}"
  end

  test "the worker's copy counts toward the heap cap" do
    assert {:ok, checked} = build(%{"type" => "array"})

    for size <- [100_000, 650_000] do
      assert {:ok, _} = within(5_000, fn -> Untrusted.check(checked, List.duplicate(0, size)) end)
    end

    huge = List.duplicate(0, 3_000_000)
    assert {{:error, :budget_exceeded}, _} = within(5_000, fn -> Untrusted.check(checked, huge) end)

    assert {:overrun, _} =
             within(5_000, fn -> Untrusted.run(fn -> if length(huge) > 0, do: :held end) end)

    caller = self()
    held = List.duplicate(0, 500_000)

    work = fn ->
      send(caller, {:working, self()})
      idle()
      length(held)
    end

    hook = fn
      :worker_known ->
        assert_receive {:working, worker}, 5_000
        {guard, ^worker} = guard_and_worker(caller, worker)

        eventually("worker heap never held the input", fn ->
          {:total_heap_size, words} = Process.info(worker, :total_heap_size)
          words > 1_000_000
        end)

        assert {:total_heap_size, words} = Process.info(guard, :total_heap_size)
        assert words < 10_000
        send(worker, :finished)

      _ ->
        :ok
    end

    assert {:ok, 500_000} = Untrusted.run(work, [], %{caller: hook})
  end

  test "the lifecycle leaves the caller as it was", do: lifecycle_paths()

  test "the lifecycle leaves the caller as it was when trapping exits" do
    Process.flag(:trap_exit, true)
    lifecycle_paths()
    assert Process.info(self(), :trap_exit) == {:trap_exit, true}
    refute_received {:EXIT, _, _}
  end

  defp lifecycle_paths do
    %{max_reductions: max, heap_words: heap_words} = Untrusted.limits()

    capture_log(fn ->
      assert {:ok, 3} = traced(fn -> Untrusted.run(fn -> 1 + 2 end) end)

      over_work = fn ->
        burn(max + 1_000_000)
        idle()
      end

      assert :overrun =
               traced(fn -> Untrusted.run(over_work) end,
                 events: fn events, [worker, guard] ->
                   assert exit_reason(events, worker) == :killed

                   refute Enum.any?(
                            events,
                            &match?({:trace_ts, ^guard, :receive, {_, :backstop}, _}, &1)
                          )
                 end
               )

      assert_worker_budget(max)

      assert :overrun = traced(fn -> Untrusted.run(&idle/0, backstop_ms: 1_000) end)

      assert :overrun =
               traced(fn -> Untrusted.run(fn -> Enum.to_list(1..(heap_words * 2)) end) end)

      assert :overrun = traced(fn -> Untrusted.run(fn -> exit(:boom) end) end)
    end)
  end

  defp assert_worker_budget(max) do
    caller = self()

    work = fn ->
      burn(max + 1_000_000)
      send(caller, {:worked, self()})
      :done
    end

    hook = fn
      :worker_known ->
        assert_receive {:worked, worker}, 30_000
        ref = Process.monitor(worker)
        assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5_000

      _ ->
        :ok
    end

    assert :overrun =
             traced(fn -> Untrusted.run(work, [], %{caller: hook}) end,
               events: fn events, [worker, _] ->
                 assert exit_reason(events, worker) == :budget_exceeded
               end
             )
  end

  defp held_guard(fun, waiting_functions, finish \\ fn _ -> :ok end) do
    test = self()

    hold = fn
      :before_link ->
        :ok

      :before_exit ->
        send(test, {:held, self()})
        receive do: (:release -> :ok)
    end

    caller =
      spawn(fn ->
        result = traced(fn -> Untrusted.run(fun, [], %{guard: hold}) end)
        send(test, {:returned, result})
      end)

    assert_receive {:held, guard}, 30_000

    try do
      eventually("caller did not wait for the guard", fn ->
        case Process.info(caller, [:status, :current_function, :monitors]) do
          [
            status: :waiting,
            current_function: {Untrusted, function, _},
            monitors: [{:process, ^guard}]
          ] ->
            function in waiting_functions

          nil ->
            flunk("caller returned while guard was held")

          _ ->
            false
        end
      end)

      refute_received {:returned, _}
      assert Process.alive?(guard)
      finish.(guard)
    after
      send(guard, :release)
    end

    assert_receive {:returned, result}, 5_000
    refute Process.alive?(guard)
    result
  end

  test "run/2 does not return while its guard is alive, on the answer and on the overrun path" do
    %{max_reductions: max} = Untrusted.limits()

    assert {:ok, 3} = held_guard(fn -> 1 + 2 end, [:wait_down])
    assert :overrun = held_guard(fn -> burn(max * 2) end, [:wait_down, :await])
    assert :overrun = held_guard(fn -> exit(:boom) end, [:wait_down, :await])
  end

  test "a guard killed after forwarding a reply still causes an overrun" do
    kill = fn guard ->
      Process.exit(guard, :kill)
      refute Process.alive?(guard)
    end

    assert :overrun = held_guard(fn -> :done end, [:wait_down], kill)
  end

  test "options other than backstop_ms are refused, so no test hook is reachable through them" do
    {:ok, checked} = Untrusted.build(%{"type" => "object"})

    for opts <- [[on_step: fn _ -> :ok end], [hooks: %{}], [backstop_ms: 1_000, extra: 1], [:bad]] do
      assert_raise ArgumentError, fn -> Untrusted.build(%{"type" => "object"}, opts) end
      assert_raise ArgumentError, fn -> Untrusted.check(checked, %{}, opts) end
      assert_raise ArgumentError, fn -> Untrusted.run(fn -> :ok end, opts) end
    end
  end

  test "raise, throw and exit in the caller clean up" do
    aborts = [error: fn reason -> raise reason end, throw: &throw/1, exit: &exit/1]

    for {kind, abort} <- aborts,
        step <- [:worker_spawned, :guard_started, :worker_known, :sampling] do
      reason = if kind == :error, do: %RuntimeError{message: "hook at #{step}"}, else: step
      hook = fn s -> if s == step, do: abort.(reason), else: :ok end

      assert {^kind, ^reason} =
               traced(
                 fn ->
                   try do
                     Untrusted.run(&idle/0, [], %{caller: hook})
                   catch
                     kind, reason -> {kind, reason}
                   end
                 end,
                 children: if(step == :worker_spawned, do: 1, else: 2)
               )
    end

    hook = fn
      :worker_known ->
        eventually("the answer and both DOWNs did not reach the caller", fn ->
          {:messages, messages} = Process.info(self(), :messages)

          Enum.any?(messages, &match?({_, :result, :ok}, &1)) and
            Enum.count(messages, &match?({:DOWN, _, :process, _, _}, &1)) == 2
        end)

        raise "queued answer"

      _ ->
        :ok
    end

    traced(fn ->
      assert_raise RuntimeError, "queued answer", fn ->
        Untrusted.run(fn -> :ok end, [], %{caller: hook})
      end
    end)
  end

  test "an answer that crosses the overrun kill is flushed" do
    caller = self()

    work = fn ->
      send(caller, {:working, self()})
      receive do: (:answer -> :ok)
    end

    hook = fn
      :sampling ->
        assert_receive {:working, worker}, 5_000
        send(worker, :answer)

        eventually("the answer did not reach the caller", fn ->
          {:messages, messages} = Process.info(caller, :messages)
          Enum.any?(messages, &match?({_, :result, :ok}, &1))
        end)

        Process.sleep(1_001)

      _ ->
        :ok
    end

    assert :overrun = traced(fn -> Untrusted.run(work, [backstop_ms: 1_000], %{caller: hook}) end)
  end

  test "a caller killed at any step leaves neither guard nor worker running" do
    for step <- [:worker_spawned, :guard_started, :worker_known, :sampling] do
      test = self()
      kill_at = fn s -> if s == step, do: Process.exit(self(), :kill), else: :ok end

      {caller, caller_ref} =
        spawn_monitor(fn ->
          receive do: (:go -> :ok)
          Untrusted.run(&idle/0, [], %{caller: kill_at})
          send(test, :returned)
        end)

      collector = trace(caller)
      send(caller, :go)

      try do
        assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 5_000
        children = spawned(events(collector), caller)
        assert length(children) == if(step == :worker_spawned, do: 1, else: 2)

        for pid <- children do
          ref = Process.monitor(pid)

          try do
            assert_receive {:DOWN, ^ref, :process, ^pid, _}, 30_000
          after
            Process.exit(pid, :kill)
          end
        end

        refute_received :returned
      after
        Process.exit(collector, :kill)
      end
    end
  end

  test "a caller that dies during work is observed by the guard, which kills the worker" do
    test = self()

    report = fn
      :worker_known ->
        send(test, {:known, self()})
        idle()

      _ ->
        :ok
    end

    caller =
      spawn(fn ->
        receive do: (:go -> :ok)

        Untrusted.run(
          fn ->
            send(test, {:working, self()})
            idle()
          end,
          [],
          %{caller: report}
        )
      end)

    collector = trace(caller)
    send(caller, :go)

    try do
      assert_receive {:known, ^caller}, 5_000
      assert_receive {:working, worker}, 5_000
      {guard, ^worker} = guard_and_worker(caller, worker)
      worker_ref = Process.monitor(worker)
      guard_ref = Process.monitor(guard)
      Process.exit(caller, :kill)
      refute Process.alive?(caller)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 5_000
      assert_receive {:DOWN, ^guard_ref, :process, ^guard, :normal}, 5_000
      events = events(collector)

      {_, [_down | after_down]} =
        Enum.split_while(events, fn
          {:trace_ts, ^guard, :receive, {:DOWN, _, :process, ^caller, :killed}, _} -> false
          _ -> true
        end)

      assert exit_reason(after_down, worker) == :killed
    after
      Process.exit(caller, :kill)
      Process.exit(collector, :kill)
    end
  end

  test "external kills during check are budget_exceeded" do
    {:ok, checked} = build(fan_out_schema())
    caller = self()
    evidence = make_ref()
    %{max_reductions: max} = Untrusted.limits()

    for target <- [:worker, :guard] do
      kill_on_work = fn
        {:trace_ts, ^caller, :send, {_, :work, _}, worker, _}, acc ->
          case target do
            :worker ->
              kill_suspended_worker(worker, caller, evidence)

            :guard ->
              [guard, ^worker] = spawned(acc, caller)
              Process.exit(guard, :kill)
          end

        _, _ ->
          :ok
      end

      check = fn ->
        result = Untrusted.check(checked, %{}, backstop_ms: 600_000)

        if target == :worker do
          assert_receive {^evidence, [status: :suspended, reductions: reductions], false}, 5_000
          assert reductions < max
        end

        result
      end

      assert {:error, :budget_exceeded} =
               traced(check,
                 action: kill_on_work,
                 events: fn events, [worker, guard] ->
                   assert exit_reason(events, if(target == :worker, do: worker, else: guard)) ==
                            :killed
                 end
               )
    end
  end

  # Freeze the worker below the caller's reduction threshold. The liveness
  # query after the kill delivers the tracer's earlier signals to the worker.
  defp kill_suspended_worker(worker, caller, evidence) do
    :erlang.suspend_process(worker)

    try do
      state = Process.info(worker, [:status, :reductions])
      Process.exit(worker, :kill)
      send(caller, {evidence, state, Process.alive?(worker)})
    after
      if Process.alive?(worker), do: :erlang.resume_process(worker)
    end
  end

  test "external guard kill stops even an exit-trapping worker" do
    marker = make_ref()

    work = fn ->
      Process.flag(:trap_exit, true)
      send(self(), marker)
      idle()
    end

    kill_guard = fn
      {:trace_ts, worker, :send, ^marker, worker, _}, _ ->
        assert {:links, [guard]} = Process.info(worker, :links)
        Process.exit(guard, :kill)

      _, _ ->
        :ok
    end

    assert :overrun =
             traced(fn -> Untrusted.run(work) end,
               action: kill_guard,
               events: fn events, [worker, guard] ->
                 assert exit_reason(events, guard) == :killed
                 assert exit_reason(events, worker) == :killed
               end
             )
  end

  test "external guard kill before linking still stops the worker" do
    caller = self()

    hold = fn :before_link ->
      send(caller, {:held, self()})
      idle()
    end

    hook = fn
      :guard_started ->
        assert_receive {:held, guard}, 5_000
        Process.exit(guard, :kill)

      _ ->
        :ok
    end

    assert :overrun = traced(fn -> Untrusted.run(&idle/0, [], %{caller: hook, guard: hold}) end)
  end

  test "aborted calls leave no timer server entry and call no timer function" do
    {:ok, checked} = build(fan_out_schema())
    :ok = :timer.start()
    entries = timer_entries()
    assert is_integer(entries)

    :erlang.trace_pattern({:timer, :_, :_}, true, [:local])

    try do
      traced(
        fn ->
          for _ <- 1..25 do
            assert :overrun = Untrusted.run(fn -> exit(:boom) end, backstop_ms: 600_000)
          end

          for _ <- 1..10 do
            assert {:error, :budget_exceeded} =
                     Untrusted.check(checked, %{}, backstop_ms: 600_000)
          end
        end,
        children: 70,
        events: fn events, _ ->
          timer_calls = Enum.filter(events, &match?({:trace_ts, _, :call, {:timer, _, _}, _}, &1))
          assert {timer_entries(), timer_calls} == {entries, []}
        end
      )
    after
      :erlang.trace_pattern({:timer, :_, :_}, false, [:local])
    end
  end

  defp timer_entries do
    table = :sys.get_state(:timer_server)
    :ets.info(table, :size)
  end

  test "the heap budget kills a worker that allocates too much and the caller survives" do
    %{heap_words: heap_words} = Untrusted.limits()

    logs =
      capture_log(fn ->
        {result, _ms} =
          within(10_000, fn ->
            Untrusted.run(fn -> Enum.to_list(1..(heap_words * 2)) |> length() end)
          end)

        assert result == :overrun
      end)

    assert logs == ""
    # Neither the worker nor the guard is left when run/2 returns.
    assert {:ok, 3} = traced(fn -> Untrusted.run(fn -> 1 + 2 end) end)
    refute_received _
  end

  ## Differential: the checker against JSV on the original schema.

  # Fixed-seed generator of small schemas over draft-07 and 2020-12 that
  # combine `$id` (absolute, relative, a relative root id, differing only in
  # spelling, duplicated equal and unequal, and the RFC 3986 reference forms:
  # network-path `//host/...`, absolute-path, query-only, fragment-only and
  # empty), `$ref` (root, pointer, escaped,
  # array index, beside `$id`, into name maps), `definitions` and `$defs`, the
  # in-place keywords (`allOf`, `anyOf`, `oneOf`, `not`, `if`/`then`/`else`,
  # `dependentSchemas`), the descending keywords (`properties`,
  # `patternProperties`, `items`, `additionalProperties`, `contains`,
  # `propertyNames`) and `const`/`enum` data. The suite keeps a small count;
  # set ELZOO_UNTRUSTED_DIFF_COUNT to run more locally.
  @diff_seed {470, 1113, 2026}
  @ids [
    "https://example.invalid/v",
    "HTTPS://example.invalid/v",
    "https://example.invalid:443/v",
    "v",
    "w",
    "https://example.invalid/root/v",
    "urn:x:v",
    "./v",
    "x/../v",
    "//example.invalid/v",
    "?q=1",
    "#frag",
    "",
    "/abs/v",
    "v?x=1"
  ]
  @root_ids [
    "https://example.invalid/root/",
    "CreateIssueInput",
    "urn:x:root",
    "https://example.invalid/v",
    "//example.invalid/tool",
    "?q=1",
    "#root",
    "",
    "/abs/root/"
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
    "#/$defs/const",
    "#/allOf/0",
    "#/anyOf/1",
    "#/allOf/01",
    "#/properties/p/items",
    "#/$defs/a/not",
    "#/enum/0"
  ]
  @good_refs ["#/$defs/a", "#/definitions/a", "#/definitions/value", "#/$defs/value", "#/allOf/0"]
  @leaves [
    %{"type" => "integer"},
    %{"type" => "string"},
    %{"minimum" => 0},
    %{"type" => "object", "required" => ["p"]},
    %{"const" => 1},
    %{"enum" => ["s", 1]},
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
    [1],
    [1, "s"],
    %{"x1" => 1}
  ]

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp gen_schema(0), do: pick(@leaves)

  defp gen_schema(depth) do
    sub = fn -> gen_schema(depth - 1) end

    case :rand.uniform(26) do
      n when n <= 7 ->
        pick(@leaves)

      8 ->
        %{"$ref" => pick(@refs)}

      9 ->
        %{"$ref" => pick(@good_refs)}

      10 ->
        %{"$id" => pick(@ids), "$ref" => pick(@refs)}

      11 ->
        Map.merge(%{"$id" => pick(@ids)}, gen_object(depth - 1))

      12 ->
        %{"allOf" => [sub.(), sub.()]}

      13 ->
        %{"anyOf" => [sub.(), sub.()]}

      14 ->
        %{"oneOf" => [sub.(), sub.()]}

      15 ->
        %{"not" => sub.()}

      16 ->
        %{"if" => sub.(), "then" => sub.(), "else" => sub.()}

      17 ->
        %{"dependentSchemas" => %{"p" => sub.()}}

      18 ->
        %{"type" => "array", "items" => sub.(), "contains" => sub.()}

      19 ->
        %{"type" => "object", "additionalProperties" => sub.(), "propertyNames" => sub.()}

      20 ->
        %{"patternProperties" => %{"^x" => sub.()}}

      21 ->
        %{"const" => pick([%{"$ref" => "#"}, %{"a" => 1}, [1], %{"$id" => "urn:x:c"}])}

      # Draft-07 tuple items with additionalItems, with and without a $id
      # (ELZ-539); under 2020-12 a list-valued items is refused by JSV.
      22 when depth == 2 ->
        tuple_items(sub)

      23 when depth == 2 ->
        %{"examples" => [maybe_id(sub.())]}

      _ ->
        gen_object(depth - 1)
    end
  end

  # The scanner's name-map keywords: the keys of their values are names.
  @name_maps ~w(properties patternProperties $defs definitions dependentSchemas dependencies dependentRequired)

  # The ELZ-539 placements a final generated schema really contains, found
  # with the predicates of the rules (draft-07 from the root `$schema`, the
  # scanner's name-map rule): a draft-07 list `items` beside an
  # `additionalItems` with and without a `$id`; a `$id` inside `examples` data;
  # a `$ref` into `examples`; a `$id` resource at the root key `""`; a `$ref`
  # through the root member `""`.
  defp placements(schema) do
    draft07 = Map.get(schema, "$schema", "") =~ "draft-07"
    found = walk_placements(schema, false, draft07, MapSet.new())

    case schema do
      %{"" => %{"$id" => _}} -> MapSet.put(found, :empty_member_id)
      _ -> found
    end
  end

  defp walk_placements(%{} = map, names, draft07, found) do
    found =
      if names do
        found
      else
        tuple = draft07 and is_list(map["items"]) and is_map(map["additionalItems"])
        ref = if is_binary(map["$ref"]), do: map["$ref"], else: ""

        found
        |> put_if(
          tuple and is_map_key(map["additionalItems"] || %{}, "$id"),
          :d7_additional_items_id
        )
        |> put_if(
          tuple and not is_map_key(map["additionalItems"] || %{}, "$id"),
          :d7_additional_items_plain
        )
        |> put_if(Map.has_key?(map, "examples") and contains_id?(map["examples"]), :examples_id)
        |> put_if(String.starts_with?(ref, "#/examples/"), :examples_ref)
        |> put_if(String.starts_with?(ref, "#//"), :empty_member_ref)
        |> put_if(
          draft07 and is_list(map["prefixItems"]) and is_map_key(map, "items"),
          :d7_prefix_beside_items
        )
        |> put_if(
          Enum.any?(@name_maps, fn k ->
            is_map(map[k]) and (is_map_key(map[k], "$id") or is_map_key(map[k], "$ref"))
          end),
          :name_map_member
        )
      end

    Enum.reduce(map, found, fn
      {key, _}, found when key in ["const", "enum", "examples"] and not names -> found
      {key, value}, found -> walk_placements(value, not names and key in @name_maps, draft07, found)
    end)
  end

  defp walk_placements(list, _names, draft07, found) when is_list(list),
    do: Enum.reduce(list, found, &walk_placements(&1, false, draft07, &2))

  defp walk_placements(_, _, _, found), do: found

  defp put_if(set, true, item), do: MapSet.put(set, item)
  defp put_if(set, false, _item), do: set

  defp contains_id?(%{} = map),
    do: is_map_key(map, "$id") or Enum.any?(Map.values(map), &contains_id?/1)

  defp contains_id?(list) when is_list(list), do: Enum.any?(list, &contains_id?/1)
  defp contains_id?(_), do: false

  @placements [
    :d7_additional_items_id,
    :d7_additional_items_plain,
    :examples_id,
    :examples_ref,
    :empty_member_id,
    :empty_member_ref,
    :d7_prefix_beside_items,
    :name_map_member
  ]

  defp maybe_id(%{} = schema),
    do:
      if(:rand.uniform(3) == 1,
        do: Map.put(schema, "$id", pick(["https://example.invalid/v", "urn:x:v", "w"])),
        else: schema
      )

  defp maybe_id(schema), do: schema

  defp tuple_items(sub) do
    extra = maybe_id(pick([%{"type" => "string"}, %{"type" => "integer"}, sub.()]))
    %{"type" => "array", "items" => [sub.(), pick(@leaves)], "additionalItems" => extra}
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

    object = %{defs_key => defs, "type" => "object", "properties" => props}

    if :rand.uniform(4) == 1,
      do: Map.put(object, "allOf", [gen_schema(max(depth - 1, 0)), gen_schema(0)]),
      else: object
  end

  defp gen_root do
    root = gen_object(3)

    root =
      case :rand.uniform(4) do
        1 -> Map.put(root, "$id", pick(@ids))
        2 -> Map.put(root, "$id", pick(@root_ids))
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

    # A schema under `examples`, with or without a $id, and a $ref into it
    # (ELZ-539), sometimes. Such a $ref is always refused, so only a third of
    # the draws apply it (chosen by a hash, so the random stream, and with it
    # every other generated schema, stays as it was).
    root =
      if :rand.uniform(10) == 1 do
        example = maybe_id(gen_schema(1))
        ref = %{"$ref" => "#/examples/0"}

        if rem(:erlang.phash2(root), 3) == 0 do
          root
          |> Map.put("examples", [example])
          |> Map.update("allOf", [ref], &[ref | &1])
        else
          root
        end
      else
        root
      end

    # A $id resource at the root key "" with references of #, #/... and
    # #//... (ELZ-539), sometimes.
    root =
      if :rand.uniform(10) == 1 do
        inner = %{
          "type" => pick(["integer", "array", "object"]),
          "x" => %{"type" => "array", "items" => %{"$ref" => pick(["#", "#/x", "#/"])}}
        }

        ref = %{"$ref" => pick(["#//x", "#//x", "#/"])}

        root
        |> Map.put("", maybe_id(inner))
        |> Map.update("allOf", [ref], &[ref | &1])
      else
        root
      end

    # A member named $id or $ref of a name map, and (under draft-07) a
    # prefixItems beside items, sometimes. Chosen from a hash of the schema,
    # not from the random stream, so the other generated schemas stay as they
    # were.
    h = :erlang.phash2(root)
    at = fn list, salt -> Enum.at(list, rem(:erlang.phash2({h, salt}), length(list))) end

    root =
      case rem(h, 30) do
        0 ->
          map = at.(["properties", "dependentRequired", "$defs", "patternProperties"], 1)
          member = at.([{"$id", at.(@ids, 2)}, {"$ref", "#"}], 3)
          Map.update(root, map, Map.new([member]), &Map.new([member | Map.to_list(&1)]))

        1 ->
          items = at.([%{"type" => "integer"}, [%{"type" => "integer"}]], 4)
          Map.merge(root, %{"items" => items, "prefixItems" => [true]})

        _ ->
          root
      end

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

  @jsv_opts [resolver: [], formats: false, atoms: false, warnings: :silence]

  # JSV on the original schema, bounded by the same worker budget. A raise of
  # the validator on the original (for example a merge onto a relative base)
  # counts as the validator refusing that schema, and as nothing else: in the
  # comparison below a refusal of a schema the checker accepts fails the test.
  defp jsv_original(schema, builder) do
    build = fn ->
      try do
        builder.(schema, @jsv_opts)
      rescue
        _ -> :raised
      end
    end

    case Untrusted.run(build) do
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

  # The refusal classes the README names ("Untrusted schemas").
  @named_classes [:shape, :json, :size, :dialect, :refs, :ids, :targets, :cycle, :budget]

  # One differential case: fails the test on any disagreement, else returns
  # the updated tally.
  defp diff_case(i, schema, tally, builder \\ &JSV.build/2) do
    original = jsv_original(schema, builder)

    case Untrusted.build(schema) do
      {:ok, checked} ->
        root =
          case original do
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

        assert_refs_read_back(checked, i, schema)
        %{tally | accepted: tally.accepted + 1}

      {:error, _} ->
        over =
          case original do
            {:ok, _} ->
              class = Untrusted.explain(schema)

              assert class in @named_classes,
                     "case #{i}: refused as #{inspect(class)}, which no README rule names, while JSV builds it: #{inspect(schema)}"

              Map.update(tally.over, class, 1, &(&1 + 1))

            :refused ->
              tally.over
          end

        %{tally | refused: tally.refused + 1, over: over}
    end
  end

  # Every `$ref` in the copy JSV builds reads, in JSV's own parser, as the
  # target the scan resolved for that `$ref`'s source path: `:top` exactly for
  # the root, else the target's segments (indices as decimal strings). The
  # copy is the one the checked root holds, and every `$ref` in it (found with
  # the scanner's name-map rule: a property named `const` is a schema) has a
  # scan target.
  defp assert_refs_read_back({Untrusted, %JSV.Root{raw: built}}, i, schema) do
    assert {:ok, copy, targets} = Untrusted.scan(schema)
    assert copy == built, "case #{i}: the scanned copy is not the built copy"

    assert Enum.sort(copy_ref_paths(copy, [], false)) == Enum.sort(Map.keys(targets)),
           "case #{i}: the copy's $refs and the scan's targets differ: #{inspect(schema)}"

    for {from, target} <- targets do
      ref = path_get(copy, Enum.reverse(from))["$ref"]
      expected = target |> Enum.reverse() |> Enum.map(&to_string/1)
      assert {:ok, %JSV.Ref{kind: kind, arg: arg}} = JSV.Ref.parse(ref, :root)

      assert (kind == :top and target == []) or (kind == :pointer and arg == expected),
             "case #{i}: #{ref} at #{inspect(Enum.reverse(from))} is #{inspect({kind, arg})} to JSV, " <>
               "the scan's target is #{inspect(expected)}: #{inspect(schema)}"
    end
  end

  # Reversed paths of the `$ref`s in `data`, skipping only the value of a
  # `const` or `enum` keyword (not a schema named `const` or `enum`).
  defp copy_ref_paths(%{} = map, path, names) do
    own = if not names and is_binary(map["$ref"]), do: [path], else: []

    own ++
      Enum.flat_map(map, fn
        {key, _} when key in ["const", "enum"] and not names -> []
        {key, value} -> copy_ref_paths(value, [key | path], not names and key in @name_maps)
      end)
  end

  defp copy_ref_paths(list, path, _names) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {v, i} -> copy_ref_paths(v, [i | path], false) end)
  end

  defp copy_ref_paths(_, _, _), do: []

  defp path_get(data, []), do: data
  defp path_get(%{} = map, [key | rest]), do: path_get(Map.fetch!(map, key), rest)
  defp path_get(list, [index | rest]) when is_list(list), do: path_get(Enum.at(list, index), rest)

  test "differential: the checker and JSV agree on every accepted schema; every over-refusal is a named class" do
    count = String.to_integer(System.get_env("ELZOO_UNTRUSTED_DIFF_COUNT", "1000"))
    :rand.seed(:exsss, @diff_seed)

    tally =
      Enum.reduce(1..count, %{accepted: 0, refused: 0, over: %{}, placements: %{}}, fn i, tally ->
        schema = gen_root()

        placed =
          Enum.reduce(placements(schema), tally.placements, fn p, acc ->
            Map.update(acc, p, 1, &(&1 + 1))
          end)

        diff_case(i, schema, %{tally | placements: placed})
      end)

    if System.get_env("ELZOO_UNTRUSTED_DIFF_TALLY"), do: IO.puts("DIFF TALLY #{inspect(tally)}")

    # Each ELZ-539 placement occurs in the final generated schemas.
    for p <- @placements do
      assert Map.get(tally.placements, p, 0) > 0,
             "no generated schema contains #{p}: #{inspect(tally)}"
    end

    # The generator must exercise both outcomes.
    assert tally.accepted > count / 10, inspect(tally)
    assert tally.refused > count / 10, inspect(tally)
  end

  test "differential: a validator raise is a refusal of that schema and cannot hide a disagreement" do
    empty = %{accepted: 0, refused: 0, over: %{}}
    raising = fn _schema, _opts -> raise ArgumentError, "validator raised" end

    # The checker accepts this schema; a raise of the validator on it is a
    # disagreement and fails the comparison.
    assert_raise ExUnit.AssertionError, ~r/accepted, but JSV refuses the original/, fn ->
      diff_case(1, %{"type" => "object"}, empty, raising)
    end

    # On a schema the checker refuses too, the raise is the validator refusing
    # it: no over-refusal is counted.
    assert %{refused: 1, over: over} = diff_case(2, %{"$ref" => "#"}, empty, raising)
    assert over == %{}
  end

  ## Load independence: the work bound does not depend on how busy the node is.

  defp saturate(fun) do
    hogs =
      for _ <- 1..(System.schedulers_online() * 4) do
        spawn(fn -> Stream.repeatedly(fn -> :erlang.phash2(make_ref()) end) |> Stream.run() end)
      end

    try do
      fun.()
    after
      Enum.each(hogs, &Process.exit(&1, :kill))
    end
  end

  # A few hundred nested properties and references: an ordinary, larger schema.
  defp ordinary_schema do
    props =
      Map.new(1..300, fn i ->
        {"p#{i}",
         %{
           "type" => "object",
           "properties" => %{"n" => %{"$ref" => "#/$defs/count"}, "s" => %{"type" => "string"}},
           "required" => ["n"]
         }}
      end)

    %{
      "$defs" => %{"count" => %{"type" => "integer", "minimum" => 0}},
      "type" => "object",
      "properties" => props
    }
  end

  test "an ordinary schema builds and checks while every scheduler is saturated" do
    schema = ordinary_schema()
    value = %{"p1" => %{"n" => 1, "s" => "x"}, "p300" => %{"n" => 2}}

    {{built, checked_result}, ms} =
      within(60_000, fn ->
        saturate(fn ->
          case Untrusted.build(schema) do
            {:ok, checked} -> {:ok, Untrusted.check(checked, value)}
            other -> {other, nil}
          end
        end)
      end)

    assert built == :ok, "build under saturation took #{ms} ms and returned #{inspect(built)}"
    assert checked_result == :ok

    # The exponential schema is still cut off by work under the same load.
    levels = 30

    defs =
      for i <- 0..(levels - 1), into: %{"a#{levels}" => %{"type" => "object"}} do
        next = %{"$ref" => "#/$defs/a#{i + 1}"}
        {"a#{i}", %{"allOf" => [next, next]}}
      end

    {:ok, fan} = build(%{"$defs" => defs, "$ref" => "#/$defs/a0"})
    %{backstop_ms: backstop} = Untrusted.limits()

    assert {{:error, :budget_exceeded}, _} =
             within(backstop + 5_000, fn -> saturate(fn -> Untrusted.check(fan, %{}) end) end)
  end

  test "work that crosses the bound between two samples is still an overrun" do
    %{max_reductions: max} = Untrusted.limits()
    assert_worker_budget(max)
    assert {:ok, :done} = Untrusted.run(fn -> burn(div(max, 4)) end)
  end

  test "explain/1 names the refusal class of each rule" do
    long = String.duplicate("a", 1_100_000)

    heavy =
      Map.new(1..20_000, fn i ->
        {"p#{i}", %{"type" => "object", "properties" => %{"a" => %{"minimum" => i}}}}
      end)

    for {class, schema} <- [
          shape: [],
          json: %{"enum" => [{:not, :json}]},
          size: %{"description" => long},
          dialect: %{"$schema" => "http://json-schema.org/draft-04/schema#"},
          refs: %{"$anchor" => "a"},
          ids: %{
            "properties" => %{
              "a" => %{"$id" => "https://example.invalid/v", "type" => "integer"},
              "b" => %{"$id" => "https://example.invalid/v", "type" => "string"}
            }
          },
          targets: %{"$ref" => "#/$defs/none"},
          cycle: %{"$ref" => "#"},
          budget: %{"type" => "object", "properties" => heavy}
        ] do
      assert Untrusted.explain(schema) == class, inspect(class)
    end

    assert Untrusted.explain(%{"type" => "object"}) == :accepted
  end

  test "the default backstop is 30,000 ms" do
    assert %{backstop_ms: 30_000} = Untrusted.limits()
    :erlang.trace_pattern({:erlang, :send_after, 3}, true, [:local])

    try do
      assert {:ok, :done} =
               traced(fn -> Untrusted.run(fn -> :done end) end,
                 events: fn events, [_, guard] ->
                   assert Enum.any?(events, fn
                            {:trace_ts, ^guard, :call,
                             {:erlang, :send_after, [30_000, ^guard, {_, :backstop}]}, _} ->
                              true

                            _ ->
                              false
                          end)
                 end
               )
    after
      :erlang.trace_pattern({:erlang, :send_after, 3}, false, [:local])
    end
  end

  test "backstop_ms accepts 1,000..600,000 and raises ArgumentError otherwise" do
    for ms <- [1_000, 600_000] do
      assert {:ok, _} = Untrusted.build(%{"type" => "object"}, backstop_ms: ms)
      assert {:ok, :done} = Untrusted.run(fn -> :done end, backstop_ms: ms)
    end

    {:ok, checked} = Untrusted.build(%{"type" => "object"})

    for ms <- [999, 600_001, 1_000.0, "1000", nil] do
      assert_raise ArgumentError, fn -> Untrusted.build(%{"type" => "object"}, backstop_ms: ms) end
      assert_raise ArgumentError, fn -> Untrusted.check(checked, %{}, backstop_ms: ms) end
    end
  end

  test "the canonical copy JSV builds has no $id, canonical root pointers, unchanged const and enum" do
    schema = %{
      "$id" => "https://example.invalid/root/",
      "$defs" => %{"a/b" => %{"type" => "integer"}, "x y" => %{"type" => "string"}},
      "type" => "object",
      "properties" => %{
        "p" => %{
          "$id" => "https://example.invalid/inner",
          "$defs" => %{"n" => %{"minimum" => 0}},
          "properties" => %{"q" => %{"$ref" => "#/$defs/n"}}
        },
        "r" => %{"$ref" => "#/$defs/a~1b"},
        "s" => %{"allOf" => [%{"$ref" => "#/$defs/x%20y"}, %{"$ref" => "#"}]},
        "c" => %{"const" => %{"k" => ["#", 1]}},
        "e" => %{"enum" => ["$ref", %{"z" => 1}]},
        "d" => %{"default" => %{"$ref" => "#/$defs/x%20y"}}
      }
    }

    assert {:ok, {Untrusted, %JSV.Root{raw: copy}}} = build(schema)

    ids = fn ids, data ->
      case data do
        %{} = map ->
          Enum.flat_map(map, fn {k, v} -> if(k == "$id", do: [v], else: []) ++ ids.(ids, v) end)

        list when is_list(list) ->
          Enum.flat_map(list, &ids.(ids, &1))

        _ ->
          []
      end
    end

    assert ids.(ids, copy) == []

    # Every $ref is the canonical root pointer of the target the scan resolved:
    # segments ~0/~1-escaped, then percent-encoded except unreserved characters.
    assert get_in(copy, ["properties", "p", "properties", "q", "$ref"]) ==
             "#/properties/p/%24defs/n"

    assert get_in(copy, ["properties", "r", "$ref"]) == "#/%24defs/a~1b"

    assert get_in(copy, ["properties", "s", "allOf"]) ==
             [%{"$ref" => "#/%24defs/x%20y"}, %{"$ref" => "#"}]

    assert get_in(copy, ["properties", "d", "default", "$ref"]) == "#/%24defs/x%20y"
    assert get_in(copy, ["properties", "c", "const"]) == %{"k" => ["#", 1]}
    assert get_in(copy, ["properties", "e", "enum"]) == ["$ref", %{"z" => 1}]

    # And the copy validates as the original reads.
    {:ok, checked} = build(schema)

    assert :ok =
             Untrusted.check(checked, %{
               "p" => %{"q" => 1},
               "r" => 2,
               "c" => %{"k" => ["#", 1]},
               "e" => "$ref"
             })

    assert {:error, :schema_mismatch} = Untrusted.check(checked, %{"p" => %{"q" => -1}})
  end

  test "the wall-clock backstop stops a worker that does no work, and is configurable" do
    {result, ms} =
      within(5_000, fn ->
        caller = self()

        hook = fn
          :worker_known ->
            assert_receive {:working, worker}, 5_000
            ref = Process.monitor(worker)
            assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5_000

          _ ->
            :ok
        end

        traced(
          fn ->
            Untrusted.run(
              fn ->
                send(caller, {:working, self()})
                idle()
              end,
              [backstop_ms: 1_000],
              %{caller: hook}
            )
          end,
          events: fn events, [worker, guard] ->
            assert Enum.any?(events, &match?({:trace_ts, ^guard, :receive, {_, :backstop}, _}, &1))
            assert exit_reason(events, worker) == :killed
          end
        )
      end)

    assert result == :overrun
    assert ms >= 1_000
    assert_raise ArgumentError, fn -> Untrusted.build(%{}, backstop_ms: 10) end
    assert_raise ArgumentError, fn -> Untrusted.build(%{}, backstop_ms: 600_001) end
  end

  # Records each call of its `__jsv__/2` (from the worker, another process) in
  # a `:persistent_term` key, and asks JSV for no cast.
  defmodule CastRecorder do
    def __jsv__(call, builder) do
      :persistent_term.put({__MODULE__, :called}, call)
      {:nocast, builder}
    end
  end

  defp recorder_called, do: :persistent_term.get({CastRecorder, :called}, nil)
  defp reset_recorder, do: :persistent_term.erase({CastRecorder, :called})

  defp fresh_names(prefix),
    do: for(i <- 1..20, do: "#{prefix}_#{System.unique_integer([:positive])}_#{i}")

  defp atom?(name) do
    String.to_existing_atom(name)
    true
  rescue
    ArgumentError -> false
  end

  defp aprops_schema(names) do
    %{
      "type" => "object",
      "properties" => Map.new(names, &{&1, %{"type" => "integer"}}),
      "x-jsv-cast" => [["Elixir.JSV.Cast", "aprops"]]
    }
  end

  test "cast keywords are refused before JSV sees the schema" do
    rec = Atom.to_string(CastRecorder)
    cast = %{"x-jsv-cast" => rec}

    schemas = [
      %{"x-jsv-cast" => rec},
      %{"type" => "string", "x-jsv-cast" => [[rec, "tag", 42]]},
      %{"type" => "string", "jsv-cast" => [rec, "tag"]},
      %{"type" => "object", "properties" => %{"x" => cast}},
      %{"type" => "object", "properties" => %{"x" => %{"jsv-cast" => [rec, "tag"]}}},
      %{"allOf" => [cast]},
      %{"$defs" => %{"d" => cast}, "$ref" => "#/$defs/d"},
      %{"type" => "array", "items" => cast},
      %{"examples" => [cast]},
      %{"default" => cast},
      %{"const" => cast},
      %{"enum" => [cast]},
      %{"type" => "object", "properties" => %{"x-jsv-cast" => %{"type" => "string"}}}
    ]

    for schema <- schemas do
      reset_recorder()
      assert build(schema) == {:error, :invalid_schema}, inspect(schema)
      assert Untrusted.explain(schema) == :refs, inspect(schema)
      assert recorder_called() == nil, "#{inspect(schema)} called the recorder"
    end

    # JSV's own aprops cast: no property name becomes an atom.
    names = fresh_names("elz538_refused")
    refute Enum.any?(names, &atom?/1)
    assert build(aprops_schema(names)) == {:error, :invalid_schema}
    assert Untrusted.explain(aprops_schema(names)) == :refs
    refute Enum.any?(names, &atom?/1), "a property name became an atom"
  end

  test "JSV would call the recorder and create the aprops atoms" do
    reset_recorder()
    rec = Atom.to_string(CastRecorder)
    jsv_opts = [resolver: [], formats: false, atoms: false, warnings: :silence]

    assert {:ok, _} = JSV.build(%{"x-jsv-cast" => rec}, jsv_opts)
    assert {:cast, [], %{"x-jsv-cast" => ^rec}} = recorder_called()
    reset_recorder()

    names = fresh_names("elz538_control")
    refute Enum.any?(names, &atom?/1)
    assert {:ok, _} = JSV.build(aprops_schema(names), Keyword.put(jsv_opts, :atoms, true))
    assert Enum.all?(names, &atom?/1)
  end

  # The positions are in `CastPositions` (top of this file): every place a
  # schema can sit, in each dialect, for both cast keys. Positions in literal
  # data are refused too (README: reserved keys are refused anywhere); JSV
  # builds such data when a `$ref` points into it, and then calls the recorder.
  alias Elzoo.PayloadSchema.UntrustedTest.CastPositions

  # One named test per cast key and position, so a failing case cannot hide
  # another.
  for key <- ["x-jsv-cast", "jsv-cast"],
      {label, _schema, _jsv_calls} <- CastPositions.table(CastPositions.cast(key, "m")) do
    @tag cast_key: key, cast_label: label
    test "cast key #{key} is refused with no call: #{label}", %{cast_key: key, cast_label: label} do
      rec = Atom.to_string(CastRecorder)
      table = CastPositions.table(CastPositions.cast(key, rec))
      {^label, schema, jsv_calls} = List.keyfind(table, label, 0)

      reset_recorder()
      assert build(schema) == {:error, :invalid_schema}
      assert Untrusted.explain(schema) == :refs
      assert recorder_called() == nil, "the checker called the recorder"

      # The position is real: JSV, given the original, calls the recorder
      # exactly where it builds a schema.
      reset_recorder()
      jsv_opts = [resolver: [], formats: false, atoms: false, warnings: :silence]
      _ = JSV.build(schema, jsv_opts)
      assert recorder_called() != nil == jsv_calls, "JSV call: #{inspect(recorder_called())}"
    end
  end

  test "a cast key with a scalar value is refused; the key names as scalar data are accepted" do
    jsv_opts = [resolver: [], formats: false, atoms: false, warnings: :silence]

    for key <- ["x-jsv-cast", "jsv-cast"] do
      for value <- [1, "s", true, nil] do
        assert build(%{key => value}) == {:error, :invalid_schema}
        assert Untrusted.explain(%{key => value}) == :refs
      end

      # The key's name as data is not a key: accepted, and it agrees with JSV.
      data = %{
        "enum" => [key, "other"],
        "const" => key,
        "default" => key,
        "examples" => [key],
        "description" => key
      }

      assert {:ok, checked} = build(data)
      assert {:ok, root} = JSV.build(data, jsv_opts)
      assert Untrusted.check(checked, key) == :ok
      assert match?({:ok, _}, JSV.validate(key, root, cast: false))
      assert Untrusted.check(checked, "other") == {:error, :schema_mismatch}
      refute match?({:ok, _}, JSV.validate("other", root, cast: false))
    end
  end

  # A module on the code path, not loaded, whose name is an existing atom:
  # `Code.ensure_compiled!/1` in JSV's cast path would load it.
  defp unloaded_module do
    :code.all_available()
    |> Enum.filter(fn {_, _, loaded} -> loaded == false end)
    |> Enum.map(fn {name, _, _} -> to_string(name) end)
    |> Enum.filter(&String.starts_with?(&1, "Elixir."))
    |> Enum.sort()
    |> Enum.find(&atom?/1)
  end

  test "a module named by a cast key stays unloaded" do
    name = unloaded_module() || flunk("no unloaded module with an existing atom on the code path")
    module = String.to_existing_atom(name)
    jsv_opts = [resolver: [], formats: false, atoms: false, warnings: :silence]

    for schema <- [%{"x-jsv-cast" => name}, %{"type" => "string", "jsv-cast" => [name, "t"]}] do
      assert build(schema) == {:error, :invalid_schema}
      assert :code.is_loaded(module) == false, "#{name} was loaded by #{inspect(schema)}"
    end

    # The control: JSV, given the same schema, loads the module.
    _ = JSV.build(%{"x-jsv-cast" => name}, jsv_opts)
    assert {:file, _} = :code.is_loaded(module)
  end

  # Builds `schema` in the checker and in JSV and asserts that both accept it
  # and agree on each value.
  defp agrees(schema, values) do
    assert {:ok, checked} = build(schema)
    assert {:ok, root} = JSV.build(schema, @jsv_opts)

    for value <- values do
      assert Untrusted.check(checked, value) == :ok == jsv_valid?(root, value),
             "#{inspect(value)} on #{inspect(schema)}"
    end
  end

  test "a reference to the root member \"\" is refused" do
    r = %{"$id" => "https://example.invalid/inner", "type" => "integer"}
    items = %{"type" => "array", "items" => %{"$ref" => "#"}}
    cycle = %{"allOf" => [%{"$ref" => "#"}]}

    for {inner, top} <- [
          {Map.put(r, "x", items), %{"$ref" => "#//x"}},
          {Map.put(r, "x", cycle), %{"allOf" => [%{"$ref" => "#//x"}]}}
        ] do
      schema = Map.put(top, "", inner)
      assert build(schema) == {:error, :invalid_schema}
      assert Untrusted.explain(schema) == :targets

      # The same resource under the key "r" is a schema JSV reads as we do.
      control =
        Map.put(
          (Map.has_key?(top, "$ref") && %{"$ref" => "#/r/x"}) ||
            %{"allOf" => [%{"$ref" => "#/r/x"}]},
          "r",
          inner
        )

      agrees(control, [[1], [[]], ["s"], "not_an_int", 5])
    end
  end

  test "draft-07 additionalItems with a $id beside list items is refused" do
    d7 = "http://json-schema.org/draft-07/schema#"
    extra = %{"$id" => "https://example.invalid/extra", "type" => "string"}

    schema = %{
      "$schema" => d7,
      "type" => "array",
      "items" => [%{"type" => "integer"}],
      "additionalItems" => extra
    }

    assert build(schema) == {:error, :invalid_schema}
    assert Untrusted.explain(schema) == :ids

    values = [["wrong"], [1, 2], [1, "a"], [1]]
    agrees(Map.put(schema, "additionalItems", Map.delete(extra, "$id")), values)
    agrees(Map.put(schema, "items", %{"type" => "integer"}), values)
  end

  test "a $id inside examples data is refused" do
    referenced = %{
      "examples" => [%{"$id" => "https://example.invalid/inner", "type" => "integer"}],
      "$ref" => "#/examples/0"
    }

    nested = %{
      "type" => "object",
      "examples" => [%{"a" => [%{"b" => %{"$id" => "https://example.invalid/deep"}}]}]
    }

    for schema <- [referenced, nested] do
      assert build(schema) == {:error, :invalid_schema}
      assert Untrusted.explain(schema) == :refs
    end

    # Without the $id, JSV builds the pointer into examples data, but no
    # pointer may target annotation or literal data: refused, class :refs.
    no_id = %{"examples" => [%{"type" => "integer"}], "$ref" => "#/examples/0"}
    assert {:ok, _} = JSV.build(no_id, @jsv_opts)
    assert Untrusted.explain(no_id) == :refs

    # A property named `examples` is a schema: its relative $id under an
    # absolute root $id is an ordinary resource.
    agrees(
      %{
        "$id" => "https://example.invalid/root/",
        "type" => "object",
        "properties" => %{
          "examples" => %{"$id" => "ex", "type" => "integer"}
        }
      },
      [%{"examples" => 1}, %{"examples" => "s"}, %{}]
    )
  end

  test "a member named $id or $ref of a name map is refused, not read as an identity" do
    d7 = "http://json-schema.org/draft-07/schema#"

    # A string there is no schema: JSV refuses it, and the copy must not drop
    # it (before, the checker took a string `$id` there as an identity and the
    # copy deleted the member).
    for {name, value} <- [
          {"$id", "https://example.invalid/inner"},
          {"$ref", "#"},
          {"$id", "urn:x:v"}
        ],
        {dialect, keyword} <- [
          {nil, "properties"},
          {nil, "patternProperties"},
          {nil, "$defs"},
          {nil, "definitions"},
          {nil, "dependentSchemas"},
          {nil, "dependencies"},
          {d7, "dependencies"},
          {nil, "dependentRequired"}
        ] do
      schema = %{"type" => "object", keyword => %{name => value, "a" => %{"type" => "integer"}}}
      schema = if dialect, do: Map.put(schema, "$schema", dialect), else: schema
      assert build(schema) == {:error, :invalid_schema}, inspect(schema)
      assert Untrusted.explain(schema) == :refs, inspect(schema)
    end

    # JSV refuses the original where the member's value must be a schema.
    for keyword <- ["properties", "patternProperties", "dependentSchemas"] do
      schema = %{keyword => %{"$id" => "https://example.invalid/inner"}}
      assert {:error, _} = JSV.build(schema, @jsv_opts), keyword
    end

    # A schema-valued member named $id or $ref is a schema JSV builds; the
    # checker refuses it as well (README: a property named $id or $ref is
    # refused), in the named class :refs.
    schema = %{"properties" => %{"$id" => %{"type" => "string"}}}
    assert {:ok, _} = JSV.build(schema, @jsv_opts)
    assert Untrusted.explain(schema) == :refs
  end

  test "a 2020-12 list-valued items is refused by JSV's own build, as :jsv_copy" do
    # The rules do not model the shape of every keyword: a schema that passes
    # them and that JSV still refuses is refused as :jsv_copy, and JSV refuses
    # the original too, so nothing is accepted that JSV would refuse.
    for schema <- [
          %{"type" => "array", "items" => [%{"type" => "integer"}]},
          %{
            "$schema" => "https://json-schema.org/draft/2020-12/schema",
            "items" => [%{"type" => "integer"}],
            "additionalItems" => %{"type" => "string"}
          }
        ] do
      assert build(schema) == {:error, :invalid_schema}
      assert Untrusted.explain(schema) == :jsv_copy
      assert {:error, _} = JSV.build(schema, @jsv_opts)
    end
  end

  test "draft-07 prefixItems beside items is refused; prefixItems alone is ignored" do
    d7 = "http://json-schema.org/draft-07/schema#"
    # JSV lets draft-07 fall back to the 2020-12 prefixItems, which
    # replaces the draft-07 array check: ["wrong"] passes against items
    # of type integer.
    for items <- [%{"type" => "integer"}, [%{"type" => "integer"}]],
        schema <- [
          %{
            "$schema" => d7,
            "type" => "array",
            "items" => items,
            "prefixItems" => [%{"type" => "integer"}]
          },
          %{
            "$schema" => d7,
            "properties" => %{
              "a" => %{"type" => "array", "items" => items, "prefixItems" => [true]}
            }
          }
        ] do
      assert build(schema) == {:error, :invalid_schema}, inspect(schema)
      assert Untrusted.explain(schema) == :dialect, inspect(schema)
    end

    # The library's own reading, which the refusal keeps out.
    {:ok, root} =
      JSV.build(
        %{
          "$schema" => d7,
          "type" => "array",
          "items" => %{"type" => "integer"},
          "prefixItems" => [true]
        },
        @jsv_opts
      )

    assert jsv_valid?(root, ["wrong"])

    # Accepted: draft-07 items alone, prefixItems alone (ignored, as draft-07
    # reads it), and 2020-12 prefixItems beside items.
    agrees(%{"$schema" => d7, "type" => "array", "items" => %{"type" => "integer"}}, [
      ["wrong"],
      [1]
    ])

    agrees(%{"$schema" => d7, "type" => "array", "prefixItems" => [%{"type" => "integer"}]}, [
      ["wrong"],
      [1]
    ])

    # A prefixItems that is not a list registers no validator in JSV: draft-07
    # reads items alone, and so does the copy.
    agrees(
      %{
        "$schema" => d7,
        "type" => "array",
        "items" => %{"type" => "integer"},
        "prefixItems" => %{"note" => "metadata"}
      },
      [["wrong"], [1]]
    )

    agrees(
      %{
        "type" => "array",
        "prefixItems" => [%{"type" => "integer"}],
        "items" => %{"type" => "string"}
      },
      [["wrong"], [1], [1, "s"], [1, 2]]
    )
  end

  test "dependentRequired: a string $id member was dropped from the copy while JSV raises on it" do
    schema = %{"dependentRequired" => %{"$id" => "https://example.invalid/inner"}}
    # JSV builds the original, and its validation raises on an object with
    # the property `$id`; the checker refuses the schema instead.
    assert {:ok, root} = JSV.build(schema, @jsv_opts)
    assert_raise ArgumentError, fn -> JSV.validate(%{"$id" => "marker"}, root, cast: false) end
    assert build(schema) == {:error, :invalid_schema}
    assert Untrusted.explain(schema) == :refs
  end

  test "the read-back covers $refs under properties named const and enum" do
    schema = %{
      "$defs" => %{"n" => %{"type" => "integer"}},
      "type" => "object",
      "properties" => %{
        "const" => %{"$ref" => "#/$defs/n"},
        "enum" => %{"allOf" => [%{"$ref" => "#/$defs/n"}]}
      }
    }

    assert {:ok, checked} = build(schema)
    assert {:ok, _copy, targets} = Untrusted.scan(schema)

    assert Enum.sort(Map.keys(targets)) ==
             Enum.sort([["const", "properties"], [0, "allOf", "enum", "properties"]])

    assert_refs_read_back(checked, 0, schema)
  end

  test "no pointer may target const, enum, default or examples data" do
    d7 = "http://json-schema.org/draft-07/schema#"

    # Data that one of this task's guards refuses where it is a schema, placed
    # in literal data and reached by a pointer: JSV builds the target as a
    # schema, so the pointer is refused whatever the data holds.
    contents = [
      {d7, %{"type" => "array", "items" => %{"type" => "integer"}, "prefixItems" => [true]}},
      {nil, %{"properties" => %{"$id" => "https://example.invalid/inner"}}},
      {d7, %{"items" => [true], "additionalItems" => %{"$id" => "https://example.invalid/x"}}},
      {nil, %{"type" => "integer"}}
    ]

    for {dialect, data} <- contents,
        {keyword, value, pointer} <- [
          {"default", data, "#/default"},
          {"examples", [data], "#/examples/0"},
          {"const", data, "#/const"},
          {"enum", [data], "#/enum/0"}
        ] do
      schema = %{keyword => value, "$ref" => pointer}
      schema = if dialect, do: Map.put(schema, "$schema", dialect), else: schema
      assert build(schema) == {:error, :invalid_schema}, inspect(schema)
      assert Untrusted.explain(schema) == :refs, inspect(schema)
    end

    # What the first case would admit: JSV builds it and passes ["wrong"].
    reached = %{
      "$schema" => d7,
      "default" => %{"type" => "array", "items" => %{"type" => "integer"}, "prefixItems" => [true]},
      "$ref" => "#/default"
    }

    assert {:ok, root} = JSV.build(reached, @jsv_opts)
    assert jsv_valid?(root, ["wrong"])

    # A property named default is a schema, and a pointer to it is fine.
    agrees(
      %{
        "type" => "object",
        "properties" => %{
          "default" => %{"type" => "integer"},
          "x" => %{"$ref" => "#/properties/default"}
        }
      },
      [%{"x" => 1}, %{"x" => "s"}]
    )
  end

  test "a guarded shape inside a value JSV ignores is refused (a deliberate over-refusal)" do
    d7 = "http://json-schema.org/draft-07/schema#"
    pair = %{"items" => false, "prefixItems" => [true]}

    # JSV ignores both outer values and enforces items of type integer, but
    # the rules look into every value except literal data, so the pair inside
    # is refused as a draft-07 prefixItems beside items.
    for schema <- [
          %{
            "$schema" => d7,
            "type" => "array",
            "items" => %{"type" => "integer"},
            "prefixItems" => pair
          },
          %{
            "$schema" => d7,
            "type" => "array",
            "items" => %{"type" => "integer"},
            "x-metadata" => pair
          }
        ] do
      assert {:ok, root} = JSV.build(schema, @jsv_opts)
      assert jsv_valid?(root, [1])
      refute jsv_valid?(root, ["wrong"])
      assert build(schema) == {:error, :invalid_schema}, inspect(schema)
      assert Untrusted.explain(schema) == :dialect, inspect(schema)
    end

    # The same values without the guarded shape are accepted and agree.
    agrees(
      %{
        "$schema" => d7,
        "type" => "array",
        "items" => %{"type" => "integer"},
        "x-metadata" => %{"note" => "ignored"}
      },
      [[1], ["wrong"]]
    )
  end

  test "Untrusted.check/3 validates backstop_ms and option keys even when handle is invalid" do
    for handle <- [:forged, nil, {:other, :handle}, {Untrusted, :forged}] do
      assert {:error, :schema_mismatch} = Untrusted.check(handle, %{})
      assert {:error, :schema_mismatch} = Untrusted.check(handle, %{}, backstop_ms: 1_000)

      for bad_opts <- [
            [backstop_ms: 0],
            [backstop_ms: 999],
            [backstop_ms: 600_001],
            [backstop_ms: "1000"],
            [backstop_ms: nil],
            [bad_opt: 1],
            [backstop_ms: 1_000, extra: 1],
            [backstop_ms: 1_000, backstop_ms: 2_000],
            [:bad],
            :not_a_list
          ] do
        assert_raise ArgumentError, fn -> Untrusted.check(handle, %{}, bad_opts) end
      end
    end
  end

  test "improper lists in untrusted schemas classify as :json rather than :exception" do
    for schema <- [
          %{"enum" => [1 | 2]},
          %{"const" => [1 | 2]},
          %{"allOf" => [%{"type" => "string"} | :tail]},
          %{"properties" => %{"a" => %{"enum" => ["x" | "y"]}}}
        ] do
      assert Untrusted.explain(schema) == :json
      assert {:error, :invalid_schema} = Untrusted.build(schema)
    end
  end
end
