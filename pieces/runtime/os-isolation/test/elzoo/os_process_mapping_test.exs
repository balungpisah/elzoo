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
end
