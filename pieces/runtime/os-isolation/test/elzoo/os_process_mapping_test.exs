# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.OsProcessMappingTest do
  @moduledoc "Every Adapter result row maps to a validated core/envelope delivery result with the sidecar."
  use ExUnit.Case, async: true
  alias Elzoo.OsProcess.Result

  @request %{"message_id" => "m-1", "attempt_id" => "a-1", "deadline_unix_ms" => 1_700_000_000_000}

  defp rows do
    [
      {Result.completed(7, "out", false, :none, 100), "completed", "dispatched", nil},
      {Result.rejected(:queue_full), "rejected", "not_dispatched", "unavailable"},
      {Result.rejected(:queue_timeout), "rejected", "not_dispatched", "unavailable"},
      {Result.rejected(:spawn_failed), "rejected", "not_dispatched", "permanent"},
      {Result.rejected(:cancelled), "rejected", "not_dispatched", "permanent"},
      {Result.expired(%{deadline_unix_ms: 1}), "timed_out", "not_dispatched", "unclassified"},
      {Result.terminated(:kill, :sigkill, "", false, 100), "timed_out", "dispatched",
       "unclassified"},
      {Result.unknown(:provider_masked_stop, %{cause: :cancel}), "unknown", "dispatched",
       "unclassified"},
      {Result.unknown(:group_alive, %{members: [1, 2]}), "unknown", "dispatched", "unclassified"}
    ]
  end

  test "each row validates through Elzoo.Envelope.validate_result/1 and returns the sidecar unchanged" do
    for {result, outcome, dispatch, class} <- rows() do
      assert {:ok, map, ^result} = Result.to_delivery_result(result, @request)
      assert {:ok, _} = Elzoo.Envelope.validate_result(map)
      assert map["outcome"] == outcome and map["dispatch"] == dispatch
      assert map["message_id"] == "m-1" and map["correlation_id"] == "m-1"
      assert map["attempt_id"] == "a-1" and map["deadline_unix_ms"] == 1_700_000_000_000

      if class do
        assert map["error_class"] == class
        refute Map.has_key?(map, "value")
      else
        assert map["value"] == %{"exit_code" => 7, "output" => "out", "truncated" => false}

        assert map["value_schema_id"] == "elzoo/os-process-completed" and
                 map["value_schema_version"] == 1

        refute Map.has_key?(map, "error_class")
      end

      refute Map.has_key?(map, "stage")
    end
  end

  test "correlation_id is echoed when present and falls back to the message id otherwise" do
    {:ok, map, _} =
      Result.to_delivery_result(Result.rejected(:queue_full), %{
        "message_id" => "m",
        "correlation_id" => "c"
      })

    assert map["correlation_id"] == "c"
    {:ok, map, _} = Result.to_delivery_result(Result.rejected(:queue_full), %{"message_id" => "m"})
    assert map["correlation_id"] == "m"

    assert {:error, :missing_message_id} =
             Result.to_delivery_result(Result.rejected(:queue_full), %{})
  end

  test "wait status decoding follows wait(2): exit code in the high byte, signal in the low 7 bits" do
    assert {:exit, 7} = Result.decode_wait_status(1792)
    assert {:exit, 0} = Result.decode_wait_status(0)
    assert {:signal, 15} = Result.decode_wait_status(15)
    assert {:signal, 9} = Result.decode_wait_status(9)
  end

  test "R9-13 validate_request, to_delivery_result, and Config.validate refuse improper lists and structs without crashing" do
    base_spec = %{executable: "/bin/sh"}
    base_opts = [max_run_ms: 1_000]

    assert {:error, {:invalid_spec, :spec}} = Result.validate_request(%URI{}, base_opts)

    assert {:error, {:invalid_spec, :args}} =
             Result.validate_request(Map.put(base_spec, :args, ["-c" | "echo"]), base_opts)

    assert {:error, {:invalid_spec, :env}} =
             Result.validate_request(Map.put(base_spec, :env, %URI{}), base_opts)

    assert {:error, {:invalid_spec, :env}} =
             Result.validate_request(
               Map.put(base_spec, :env, %{inherit: ["PATH" | "HOME"]}),
               base_opts
             )

    assert {:error, {:invalid_spec, :env}} =
             Result.validate_request(
               Map.put(base_spec, :env, %{set: [{"A", "1"} | {"B", "2"}]}),
               base_opts
             )

    assert {:error, {:invalid_spec, :request}} =
             Result.validate_request(base_spec, max_run_ms: 1_000, request: %URI{})

    assert {:error, :missing_message_id} =
             Result.to_delivery_result(Result.rejected(:queue_full), %URI{})

    assert {:error, {:invalid_config, :test_hooks}} =
             Elzoo.OsProcess.Config.validate(
               max_concurrent: 1,
               queue_limit: 1,
               queue_timeout_ms: 1_000,
               grace_s: 1,
               observe_timeout_ms: 1_000,
               test_hooks: %URI{}
             )

    for bad_name <- ["bad", 123, {:via, nil, :k}, {:via, true, :k}, {:local, :k}] do
      assert {:error, {:invalid_config, :name}} =
               Elzoo.OsProcess.Config.validate(
                 max_concurrent: 1,
                 queue_limit: 1,
                 queue_timeout_ms: 1_000,
                 grace_s: 1,
                 observe_timeout_ms: 1_000,
                 name: bad_name
               )
    end
  end

  test "R12-15.3: Result.to_delivery_result/2 returns structured errors for non-map request or malformed result" do
    alias Elzoo.OsProcess.Result

    valid_res = %{status: :expired}
    valid_req = %{"message_id" => "m1"}

    assert {:error, :missing_message_id} = Result.to_delivery_result(valid_res, nil)
    assert {:error, :missing_message_id} = Result.to_delivery_result(valid_res, :bad)
    assert {:error, :missing_message_id} = Result.to_delivery_result(valid_res, %URI{})

    assert {:error, :invalid_result} = Result.to_delivery_result(nil, valid_req)
    assert {:error, :invalid_result} = Result.to_delivery_result(%URI{}, valid_req)
    assert {:error, :invalid_result} = Result.to_delivery_result(%{}, valid_req)
    assert {:error, :invalid_result} = Result.to_delivery_result(%{status: :bogus}, valid_req)
    assert {:error, :invalid_result} = Result.to_delivery_result(%{status: :completed}, valid_req)
    assert {:error, :invalid_result} = Result.to_delivery_result(%{status: :rejected}, valid_req)
  end

  test "#1763 Config.validate/1 rejects unknown/duplicate keys, boolean names, non-UTF-8/NUL provider_user, and non-executable pgrep_path" do
    alias Elzoo.OsProcess.Config

    base = [
      max_concurrent: 1,
      queue_limit: 1,
      queue_timeout_ms: 1_000,
      grace_s: 1,
      observe_timeout_ms: 1_000
    ]

    assert {:error, {:invalid_config, :options}} = Config.validate(base ++ [unknown_opt: 1])
    assert {:error, {:invalid_config, :options}} = Config.validate([max_concurrent: 2] ++ base)

    for bad_name <- [true, false] do
      assert {:error, {:invalid_config, :name}} = Config.validate(base ++ [name: bad_name])
    end

    for bad_user <- [<<0xFF, 0xFE>>, "nobody\0root"] do
      assert {:error, {:invalid_config, :provider_user}} =
               Config.validate(base ++ [provider_user: bad_user])
    end

    for bad_pgrep <- [<<0x2F, 0xFF>>, "/bin/pgrep\0evil"] do
      assert {:error, {:tool_unavailable, :pgrep}} =
               Config.validate(base ++ [pgrep_path: bad_pgrep])
    end

    tmp_dir = Path.join(System.tmp_dir!(), "elzoo_os_proc_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    non_exec = Path.join(tmp_dir, "fake_pgrep")

    try do
      File.write!(non_exec, "#!/bin/sh\nexit 1\n")
      File.chmod!(non_exec, 0o644)

      assert {:error, {:tool_unavailable, :pgrep}} =
               Config.validate(base ++ [pgrep_path: non_exec])
    after
      File.rm_rf!(tmp_dir)
    end
  end

  test "#1763 Result.validate_request/2 rejects unknown/duplicate keys and enforces args/env bounds" do
    base_spec = %{executable: "/bin/sh"}
    base_opts = [max_run_ms: 1_000]

    assert {:error, {:invalid_spec, :spec}} =
             Result.validate_request(Map.put(base_spec, :unknown_field, 1), base_opts)

    assert {:error, {:invalid_spec, :options}} =
             Result.validate_request(base_spec, max_run_ms: 1_000, unknown_opt: 1)

    assert {:error, {:invalid_spec, :options}} =
             Result.validate_request(base_spec, max_run_ms: 1_000, max_run_ms: 2_000)

    # Args count and total byte bounds
    assert {:ok, _} =
             Result.validate_request(Map.put(base_spec, :args, List.duplicate("a", 256)), base_opts)

    assert {:error, {:invalid_spec, :args}} =
             Result.validate_request(Map.put(base_spec, :args, List.duplicate("a", 257)), base_opts)

    assert {:error, {:invalid_spec, :args}} =
             Result.validate_request(
               Map.put(base_spec, :args, [String.duplicate("x", 65_537)]),
               base_opts
             )

    # Env inherit/set counts and total byte bounds
    assert {:error, {:invalid_spec, :env}} =
             Result.validate_request(
               Map.put(base_spec, :env, %{inherit: Enum.map(1..129, &"VAR_#{&1}")}),
               base_opts
             )

    assert {:error, {:invalid_spec, :env}} =
             Result.validate_request(
               Map.put(base_spec, :env, %{set: Enum.map(1..129, &{"VAR_#{&1}", "1"})}),
               base_opts
             )

    assert {:error, {:invalid_spec, :env}} =
             Result.validate_request(
               Map.put(base_spec, :env, %{set: [{"BIG", String.duplicate("v", 65_536)}]}),
               base_opts
             )
  end

  test "#1763 Provider.detect_root/1 reads /proc status, falls back to fixed id paths, and fails closed" do
    alias Elzoo.OsProcess.Provider

    tmp_dir = Path.join(System.tmp_dir!(), "elzoo_root_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    try do
      root_status = Path.join(tmp_dir, "status_root")
      euid_root_status = Path.join(tmp_dir, "status_euid_root")
      user_status = Path.join(tmp_dir, "status_user")
      fake_id_root = Path.join(tmp_dir, "id_root")
      fake_id_user = Path.join(tmp_dir, "id_user")
      missing = Path.join(tmp_dir, "missing")

      File.write!(root_status, "Name:\tbeam.smp\nUid:\t0\t0\t0\t0\n")
      File.write!(euid_root_status, "Name:\tbeam.smp\nUid:\t1000\t0\t0\t0\n")
      File.write!(user_status, "Name:\tbeam.smp\nUid:\t1000\t1000\t1000\t1000\n")

      File.write!(fake_id_root, "#!/bin/sh\necho 0\n")
      File.chmod!(fake_id_root, 0o755)
      File.write!(fake_id_user, "#!/bin/sh\necho 1000\n")
      File.chmod!(fake_id_user, 0o755)

      assert {:ok, true} == Provider.detect_root(proc_status_path: root_status, id_paths: [])
      assert true == Provider.root?(proc_status_path: root_status, id_paths: [])

      assert {:ok, true} == Provider.detect_root(proc_status_path: euid_root_status, id_paths: [])
      assert {:ok, false} == Provider.detect_root(proc_status_path: user_status, id_paths: [])
      assert false == Provider.root?(proc_status_path: user_status, id_paths: [])

      assert {:ok, true} ==
               Provider.detect_root(proc_status_path: missing, id_paths: [fake_id_root])

      assert {:ok, false} ==
               Provider.detect_root(proc_status_path: missing, id_paths: [fake_id_user])

      # Fail closed when neither /proc/self/status nor fixed id paths work.
      assert {:error, :root_detection_failed} ==
               Provider.detect_root(proc_status_path: missing, id_paths: [missing])

      assert true == Provider.root?(proc_status_path: missing, id_paths: [missing])
    after
      File.rm_rf!(tmp_dir)
    end
  end
end
