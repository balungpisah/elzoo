# SPDX-License-Identifier: Apache-2.0
Code.require_file("../support/checked_command_test_helper.exs", __DIR__)

defmodule Elzoo.CheckedCommandPendingApprovalPostgresTest do
  use ExUnit.Case, async: false

  import Elzoo.CheckedCommandTest.Support

  @limits Elzoo.CheckedCommandTest.Support.limits()

  setup_all do
    setup_repo!()
  end

  setup do
    setup_postgres!()
  end

  @tag :postgres
  @tag timeout: 600_000
  test "PostgreSQL: 65,535 pending ASKs leave room to release and refuse the 65,536th", ctx do
    exercise_pending_approval_room(
      probe_postgres(ctx, %{@limits | max_checkpoint_bytes: 536_870_912})
    )
  end
end
