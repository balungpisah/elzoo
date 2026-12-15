# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CureJsonTest do
  use ExUnit.Case, async: false
  @adapter_path Path.expand("../../cure/elzoo/adapter.cure", __DIR__)
  @source File.read!(@adapter_path)
  @roots Mix.Project.config() |> Keyword.get(:cure_paths, ["cure"]) |> Enum.map(&Path.expand/1)

  defmodule FailingLibrary do
    def encode(_), do: raise("external failure")
  end

  defmodule RawBinaryAdapter do
    def encode({:String, _codepoints}), do: "\"raw\""
  end

  defmodule InvalidCodepointsAdapter do
    def encode({:String, _codepoints}), do: {:String, [0xD800]}
  end

  defmodule ImproperCodepointsAdapter do
    def encode({:String, _codepoints}), do: {:String, [97 | :bad]}
  end

  test "Elzoo.JsonBoundary bridges Elixir UTF-8 binaries across the Cure String ABI" do
    for value <- ["hello", "quotes: \"", "日本語 🌿", "", "\\", "é", "e\u0301"] do
      assert {:ok, json} = Elzoo.JsonBoundary.encode(value)
      assert Jason.decode!(json) == value
    end

    assert Elzoo.JsonBoundary.encode(123) == {:error, :invalid_type}
    assert Elzoo.JsonBoundary.encode(<<255>>) == {:error, :invalid_utf8}
    assert Elzoo.JsonBoundary.encode(FailingLibrary, "valid") == {:error, {:library, RuntimeError}}
    assert Elzoo.JsonBoundary.encode(RawBinaryAdapter, "valid") == {:error, :invalid_type}

    assert Elzoo.JsonBoundary.encode(InvalidCodepointsAdapter, "valid") ==
             {:error, :invalid_utf8}

    assert Elzoo.JsonBoundary.encode(ImproperCodepointsAdapter, "valid") ==
             {:error, :invalid_type}

    assert Elzoo.JsonBoundary.encode(nil, "valid") == {:error, :invalid_type}
    assert Elzoo.JsonBoundary.encode(true, "valid") == {:error, :invalid_type}
  end

  test "compiled Cure callers pass Cure String literals to Elzoo.Adapter.encode/1 and receive Cure String" do
    caller_source = """
    mod Elzoo.CureJsonCallerExample
      use Elzoo.Adapter

      fn encode_hello() -> String = Elzoo.Adapter.encode("hello")
      fn encode_empty() -> String = Elzoo.Adapter.encode("")
      fn encode_escaped() -> String = Elzoo.Adapter.encode("quotes: \\" \\\\")
      fn encode_unicode() -> String = Elzoo.Adapter.encode("日本語 🌿")
      fn encode_nfc() -> String = Elzoo.Adapter.encode("é")
      fn encode_nfd() -> String = Elzoo.Adapter.encode("e\u0301")
    end
    """

    assert {:ok, module} = Cure.Compiler.compile_and_load(caller_source, source_roots: @roots)

    for {fun, expected_text} <- [
          {:encode_hello, "hello"},
          {:encode_empty, ""},
          {:encode_escaped, "quotes: \" \\"},
          {:encode_unicode, "日本語 🌿"},
          {:encode_nfc, "é"},
          {:encode_nfd, "e\u0301"}
        ] do
      assert {:String, codepoints} = apply(module, fun, [])
      assert is_list(codepoints)
      expected_json = Jason.encode!(expected_text)
      assert codepoints == String.to_charlist(expected_json)
      assert Jason.decode!(List.to_string(codepoints)) == expected_text
    end
  end

  test "Cure ABI translation helper rejects raw binaries and malformed Cure String payloads" do
    for invalid <- [
          "raw binary",
          123,
          {:String, ["a"]},
          {:String, [97 | :bad]},
          {:String, [0xD800]},
          {:String, [-1]},
          {:String, [0x110000]}
        ] do
      assert_raise ArgumentError, fn ->
        Elzoo.JsonBoundary.encode_cure_string!(invalid)
      end

      assert_raise ArgumentError, fn ->
        apply(:"Cure.Elzoo.Adapter", :encode, [invalid])
      end
    end
  end

  test "the foreign implementation is an explicit assumption" do
    report = Cure.Audit.Ledger.audit_source(@source, "Elzoo.Adapter")
    assert report.unaudited == []
    assert report.unresolved == []
    assert report.holes == []
    assert report.opaque == []
    assert report.not_proven_total == []
    assert report.absurd == 0
    assert Enum.map(report.axioms, & &1.mfa) == [{Elzoo.JsonBoundary, :encode_cure_string!, 1}]

    assert {:ok, env} =
             Cure.Compiler.check_source(@source, file: @adapter_path, source_roots: @roots)

    assert {:ok, expanded, _paths} =
             Cure.Audit.TrustClosure.expand(env, @adapter_path, source_roots: @roots)

    expanded_report = Cure.Audit.Ledger.audit_env(expanded)
    assert expanded_report.unaudited == []
    assert expanded_report.unresolved == []
    assert expanded_report.holes == []
    assert expanded_report.opaque == []
    assert expanded_report.not_proven_total == []
    assert expanded_report.absurd == 0

    assert Enum.map(expanded_report.axioms, & &1.mfa) == [
             {Elzoo.JsonBoundary, :encode_cure_string!, 1}
           ]
  end
end
