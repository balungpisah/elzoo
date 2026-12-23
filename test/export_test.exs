defmodule Elzoo.ExportTest do
  use Elzoo.CureConsumerCase, async: false

  test "planning is read-only; copies are idempotent and carry exact hashes", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    assert File.ls!(ctx.destination) == ["mix.exs"]
    refute Map.has_key?(plan.providers, "cure")
    refute Map.has_key?(plan.files, "lib/mix/tasks/compile_cure.ex")
    :ok = Elzoo.Export.write!(plan)
    :ok = Elzoo.Export.write!(plan)
    receipt = Path.join(ctx.destination, plan.receipt) |> File.read!() |> Jason.decode!()
    assert receipt["providers"]["jason"]["version"] == "1.4.5"

    for {relative, expected} <- receipt["sha256"] do
      actual =
        Path.join(ctx.destination, relative)
        |> File.read!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      assert actual == expected
    end

    assert File.read!(Path.join(ctx.destination, "mix.exs")) == project([], false)
  end

  test "a destination inside the Elzoo checkout is refused; a sibling with the same name prefix is not",
       ctx do
    inside = Path.join(ctx.destination, "nested/app")
    File.mkdir_p!(inside)
    File.write!(Path.join(inside, "mix.exs"), project([], false))
    checkout = %{ctx.registry | root: ctx.destination}

    for {registry, destination} <- [
          {ctx.registry, ctx.registry.root},
          {ctx.registry, "."},
          {checkout, ctx.destination},
          {checkout, inside},
          {checkout, Path.join(inside, "..")},
          # A regular file in the checkout, and a path under it, start the walk at its directory.
          {ctx.registry, Path.join(ctx.registry.root, "mix.exs")},
          {ctx.registry, Path.join(ctx.registry.root, "mix.exs/nested")}
        ] do
      assert_raise ArgumentError, ~r/destination must be outside the Elzoo checkout/, fn ->
        Elzoo.Export.plan!(registry, ["integration/json"], destination)
      end
    end

    # The checkout reached as parent/elzoo, the consumer as parent/elzoo-consumer: a string prefix, not a
    # path prefix.
    parent = Path.join(ctx.destination, "parent")
    File.mkdir_p!(parent)
    elzoo = Path.join(parent, "elzoo")
    File.ln_s!(ctx.registry.root, elzoo)
    on_exit(fn -> File.rm(elzoo) end)
    sibling = Path.join(parent, "elzoo-consumer")
    File.mkdir!(sibling)
    File.write!(Path.join(sibling, "mix.exs"), project([], false))
    plan = Elzoo.Export.plan!(%{ctx.registry | root: elzoo}, ["integration/json"], sibling)
    assert plan.destination == sibling
    assert Map.has_key?(plan.files, plan.receipt)

    # A regular file outside the checkout, or a path under it, is not a destination directory.
    file = Path.join(sibling, "mix.exs")

    for destination <- [file, Path.join(file, "nested")] do
      assert_raise ArgumentError,
                   ~r/destination must be an existing directory created with mix new/,
                   fn ->
                     Elzoo.Export.plan!(ctx.registry, ["integration/json"], destination)
                   end
    end
  end

  # OTP reports inode 0 on Windows, with only the drive number set. Directories on one drive must
  # still differ, and two spellings of one directory must still match.
  test "without inodes, directory identity is the expanded path, compared without case" do
    stat = %File.Stat{type: :directory, major_device: 2, minor_device: 0, inode: 0}
    id = &Elzoo.Export.directory_identity(stat, &1)
    assert id.("/projects/elzoo") != id.("/projects/my_app")
    assert id.("/projects/elzoo") == id.("/Projects/ELZOO/lib/..")
    assert id.("/") == id.("/..")
    posix = %File.Stat{type: :directory, major_device: 2, minor_device: 1, inode: 77}

    assert Elzoo.Export.directory_identity(posix, "/a") ==
             Elzoo.Export.directory_identity(posix, "/b")
  end

  # Path text does not decide containment: a symlink in the destination path, a symlinked root, or
  # another spelling on a case-insensitive file system must not let a directory inside the checkout
  # pass. spikes/ash_foundation is a real directory with mix.exs inside the checkout.
  test "a destination inside the checkout is refused when a symlink or spelling hides it", ctx do
    root = ctx.registry.root
    spike = Path.join(root, "spikes/ash_foundation")
    assert File.regular?(Path.join(spike, "mix.exs"))
    link = Path.join(ctx.destination, "checkout")
    File.ln_s!(root, link)
    on_exit(fn -> File.rm(link) end)
    linked = %{ctx.registry | root: link}
    through_link = Path.join(link, "spikes/ash_foundation")
    upcased = String.upcase(spike)

    cases =
      [{ctx.registry, through_link}, {linked, spike}, {linked, through_link}] ++
        if upcased != spike and File.dir?(upcased), do: [{ctx.registry, upcased}], else: []

    for {registry, destination} <- cases do
      assert_raise ArgumentError, ~r/destination must be outside the Elzoo checkout/, fn ->
        Elzoo.Export.plan!(registry, ["integration/json"], destination)
      end
    end
  end

  test "a git provider honours runtime: false from its manifest, as a Hex provider does", ctx do
    cure = ctx.registry.providers["cure"]
    assert cure["runtime"] == false
    cure_line = ~s({:cure, git: "#{cure["url"]}", ref: "#{cure["revision"]}", depth: 1)
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/cure-json"], ctx.destination)
    assert plan.files[plan.instructions] =~ cure_line <> ", runtime: false}"

    yamerl = ctx.registry.providers["yamerl"]
    refute Map.has_key?(yamerl, "runtime")
    changed = put_in(ctx.registry, [:providers, "yamerl", "runtime"], false)
    plan = Elzoo.Export.plan!(changed, ["workflow/skill"], ctx.destination)

    assert plan.files[plan.instructions] =~
             ~s({:yamerl, git: "#{yamerl["url"]}", ref: "#{yamerl["revision"]}", depth: 1, runtime: false, override: true})

    # The flag is data, not a rule for the cure ID: without it the line has no runtime option.
    plain = update_in(ctx.registry, [:providers, "cure"], &Map.delete(&1, "runtime"))
    plan = Elzoo.Export.plan!(plain, ["integration/cure-json"], ctx.destination)
    assert plan.files[plan.instructions] =~ cure_line <> "}"
  end

  test "install guidance takes Elixir and OTP versions from the registry's platform providers",
       ctx do
    registry =
      ctx.registry
      |> put_in([:providers, "elixir", "version"], "9.8.7")
      |> put_in([:providers, "otp", "version"], "65.4")

    plan = Elzoo.Export.plan!(registry, ["integration/cure-json"], ctx.destination)
    # The selection does not declare the platform providers; the guide still names them.
    refute Map.has_key?(plan.providers, "elixir")
    refute Map.has_key?(plan.providers, "otp")
    assert plan.files[plan.instructions] =~ "Elixir 9.8.7 / OTP 65.4 for the recorded"

    %{"elixir" => %{"version" => elixir}, "otp" => %{"version" => otp}} = ctx.registry.providers
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/cure-json"], ctx.destination)
    assert plan.files[plan.instructions] =~ "Elixir #{elixir} / OTP #{otp} for the recorded"
  end

  test "the receipt records the revision of the checkout's own work tree", ctx do
    root = ctx.registry.root

    expected =
      case System.cmd("git", ["-C", root, "rev-parse", "HEAD"], stderr_to_stdout: true) do
        {sha, 0} -> String.trim(sha)
        _ -> nil
      end

    link = Path.join(ctx.destination, "checkout")
    File.ln_s!(root, link)
    on_exit(fn -> File.rm(link) end)

    for registry <- [ctx.registry, %{ctx.registry | root: link}] do
      assert receipt(registry, ctx.destination)["revision"] == expected
    end
  end

  # An extracted checkout placed inside an unrelated repository must not record that repository's
  # revision as its origin.
  test "a checkout inside an unrelated Git repository records no revision", ctx do
    outer = Path.join(System.tmp_dir!(), "elzoo-outer-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outer)
    on_exit(fn -> File.rm_rf!(outer) end)
    {_, 0} = System.cmd("git", ["-C", outer, "init", "-q"], stderr_to_stdout: true)

    {_, 0} =
      System.cmd(
        "git",
        ~w(-c user.name=elzoo-test -c user.email=elzoo-test@example.invalid -c commit.gpgsign=false) ++
          ["-C", outer, "commit", "-q", "--allow-empty", "-m", "outer"],
        stderr_to_stdout: true
      )

    copy = Path.join(outer, "elzoo")
    directory = ctx.registry.entries["integration/json"]["directory"]
    File.mkdir_p!(Path.join(copy, Path.dirname(directory)))
    File.cp_r!(Path.join(ctx.registry.root, directory), Path.join(copy, directory))

    for file <- ~w(LICENSE NOTICE docs/consuming.md) do
      File.mkdir_p!(Path.dirname(Path.join(copy, file)))
      File.cp!(Path.join(ctx.registry.root, file), Path.join(copy, file))
    end

    receipt = receipt(%{ctx.registry | root: copy}, ctx.destination)
    assert receipt["revision"] == nil
    assert receipt["uncommitted_changes"] == true
  end

  test "an export without a git executable records no revision", ctx do
    path = System.get_env("PATH")
    empty = Path.join(ctx.destination, "no-git")
    File.mkdir!(empty)
    System.put_env("PATH", empty)

    receipt =
      try do
        receipt(ctx.registry, ctx.destination)
      after
        if path, do: System.put_env("PATH", path), else: System.delete_env("PATH")
      end

    assert receipt["revision"] == nil
    assert receipt["uncommitted_changes"] == true
  end

  test "plan!/4 accepts a precomputed provenance tuple and rejects malformed provenance", ctx do
    prov = Elzoo.Export.provenance(ctx.registry.root)
    plan3 = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)

    plan4 =
      Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination, provenance: prov)

    assert plan4.files == plan3.files

    for bad <- [:bad, {"abc", :not_bool}, {123, false}, {"abc", true, :extra}] do
      assert_raise ArgumentError, ~r/invalid provenance option/, fn ->
        Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination, provenance: bad)
      end
    end
  end

  test "provenance keeps git stderr separate, validates 40-char hex sha, isolates git env, and detects untracked/submodule dirtiness",
       ctx do
    repo = Path.join(ctx.destination, "prov-repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["-C", repo, "init", "-q"])

    git_commit = fn dir, msg ->
      {_, 0} =
        System.cmd(
          "git",
          ~w(-c user.name=elzoo-test -c user.email=elzoo-test@example.invalid -c commit.gpgsign=false) ++
            ["-C", dir, "commit", "-q", "--allow-empty", "-m", msg]
        )
    end

    File.write!(Path.join(repo, "tracked.txt"), "ok\n")
    {_, 0} = System.cmd("git", ["-C", repo, "add", "tracked.txt"])
    git_commit.(repo, "initial")
    {raw_sha, 0} = System.cmd("git", ["-C", repo, "rev-parse", "HEAD"])
    expected_sha = String.trim(raw_sha)
    assert Elzoo.Export.provenance(repo) == {expected_sha, false}

    # Inherited GIT_INDEX_FILE / GIT_COMMON_DIR / GIT_OBJECT_DIRECTORY / GIT_ALTERNATE_OBJECT_DIRECTORIES
    # pointing at bogus paths must not corrupt provenance.
    bogus_vars = ~w(
      GIT_INDEX_FILE
      GIT_COMMON_DIR
      GIT_OBJECT_DIRECTORY
      GIT_ALTERNATE_OBJECT_DIRECTORIES
    )

    saved = Map.new(bogus_vars, &{&1, System.get_env(&1)})

    try do
      for var <- bogus_vars, do: System.put_env(var, Path.join(ctx.destination, "bogus-#{var}"))
      assert Elzoo.Export.provenance(repo) == {expected_sha, false}
    after
      for {var, val} <- saved do
        if val, do: System.put_env(var, val), else: System.delete_env(var)
      end
    end

    # Even when repo config disables untracked files and ignores submodules, provenance still detects them.
    {_, 0} = System.cmd("git", ["-C", repo, "config", "status.showUntrackedFiles", "no"])
    {_, 0} = System.cmd("git", ["-C", repo, "config", "diff.ignoreSubmodules", "all"])
    untracked = Path.join(repo, "untracked.txt")
    File.write!(untracked, "dirty\n")
    assert Elzoo.Export.provenance(repo) == {expected_sha, true}
    File.rm!(untracked)
    assert Elzoo.Export.provenance(repo) == {expected_sha, false}

    # A nested repository registered as a gitlink with dirty state must mark provenance dirty.
    sub = Path.join(repo, "sub")
    File.mkdir_p!(sub)
    {_, 0} = System.cmd("git", ["-C", sub, "init", "-q"])
    git_commit.(sub, "sub-init")
    {_, 0} = System.cmd("git", ["-C", repo, "add", "sub"])
    git_commit.(repo, "add-sub")
    {raw_sha2, 0} = System.cmd("git", ["-C", repo, "rev-parse", "HEAD"])
    sha2 = String.trim(raw_sha2)
    assert Elzoo.Export.provenance(repo) == {sha2, false}
    File.write!(Path.join(sub, "dirty.txt"), "x\n")
    assert Elzoo.Export.provenance(repo) == {sha2, true}
    File.rm!(Path.join(sub, "dirty.txt"))
    assert Elzoo.Export.provenance(repo) == {sha2, false}

    # Stderr warnings from git must not corrupt sha or flip uncommitted_changes, and non-40-hex sha is refused.
    orig_path = System.get_env("PATH")
    real_git = System.find_executable("git")
    wrapper_dir = Path.join(ctx.destination, "git-wrapper")
    File.mkdir_p!(wrapper_dir)
    wrapper = Path.join(wrapper_dir, "git")

    try do
      File.write!(
        wrapper,
        "#!/bin/sh\necho 'warning: simulated git stderr noise' >&2\nexec #{inspect(real_git)} \"$@\"\n"
      )

      File.chmod!(wrapper, 0o755)
      System.put_env("PATH", "#{wrapper_dir}:#{orig_path}")
      assert Elzoo.Export.provenance(repo) == {sha2, false}

      File.write!(
        wrapper,
        "#!/bin/sh\nprintf '%s\\nnot-a-40-hex-sha\\n' #{inspect(repo)}\n"
      )

      File.chmod!(wrapper, 0o755)
      assert Elzoo.Export.provenance(repo) == {nil, true}
    after
      if orig_path, do: System.put_env("PATH", orig_path), else: System.delete_env("PATH")
    end
  end

  defp receipt(registry, destination) do
    plan = Elzoo.Export.plan!(registry, ["integration/json"], destination)
    Jason.decode!(plan.files[plan.receipt])
  end

  test "install guidance separates compiler lifecycle from tested library versions", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/cure-json"], ctx.destination)
    instructions = plan.files[plan.instructions]
    assert instructions =~ "runtime: false"
    assert instructions =~ "23592b0e6c6b00f60e219424c80b72b70d4cb5e5"
    assert instructions =~ ~s({:jason, "== 1.4.5"})
    assert instructions =~ "untested releases are outside the\nrecorded evidence"
    receipt = Jason.decode!(plan.files[plan.receipt])
    assert receipt["providers"]["jason"]["version"] == "1.4.5"
  end

  test "install guidance emits provider runtime policy while retaining the default", ctx do
    erlexec = Elzoo.Export.plan!(ctx.registry, ["runtime/os-isolation"], ctx.destination)
    erlexec_instructions = erlexec.files[erlexec.instructions]

    assert erlexec_instructions =~
             ~s({:erlexec, "== 2.6.8", runtime: false, system_env: [{"REBUILD_ERLEXEC", "1"}]})

    jason = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    jason_instructions = jason.files[jason.instructions]

    assert jason_instructions =~ ~s({:jason, "== 1.4.5"})
    refute jason_instructions =~ ~s({:jason, "== 1.4.5", runtime: false})
  end

  test "install guidance retains explicit compile and app flags", ctx do
    registry =
      put_in(ctx.registry, [:entries, "integration/json", "providers"], ["lua_source"])

    plan = Elzoo.Export.plan!(registry, ["integration/json"], ctx.destination)
    provider = registry.providers["lua_source"]

    assert plan.files[plan.instructions] =~
             ~s({:lua_source, git: "#{provider["url"]}", ref: "#{provider["revision"]}", compile: false, app: false})

    refute plan.files[plan.instructions] =~ "depth:"

    assert Jason.decode!(plan.files[plan.receipt])["providers"]["lua_source"] ==
             Map.put(provider, "reference", Elzoo.Registry.docs_root(provider))

    ordinary = Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    refute ordinary.files[ordinary.instructions] =~ "lua_source"

    hex = put_in(ctx.registry, [:providers, "jason", "compile"], false)
    hex = put_in(hex, [:providers, "jason", "app"], false)
    hex_plan = Elzoo.Export.plan!(hex, ["integration/json"], ctx.destination)

    assert hex_plan.files[hex_plan.instructions] =~
             ~s({:jason, "== 1.4.5", compile: false, app: false})

    for flags <- [%{}, %{"compile" => true}, %{"app" => false}] do
      changed =
        put_in(
          registry,
          [:providers, "lua_source"],
          Map.merge(Map.drop(provider, ~w(compile app)), flags)
        )

      rendered = Elzoo.Export.plan!(changed, ["integration/json"], ctx.destination)
      text = rendered.files[rendered.instructions]
      assert text =~ "depth: 1"
      for {option, value} <- flags, do: assert(text =~ "#{option}: #{value}")
    end
  end

  test "skill export retains the Git YAML override and immutable provider receipt", ctx do
    provider = ctx.registry.providers["yamerl"]
    assert provider["override"] == true

    for flag <- [:absent, true, false] do
      changed =
        update_in(ctx.registry, [:providers, "yamerl"], fn row ->
          if flag == :absent, do: Map.delete(row, "override"), else: Map.put(row, "override", flag)
        end)

      plan = Elzoo.Export.plan!(changed, ["workflow/skill"], ctx.destination)
      instructions = plan.files[plan.instructions]
      suffix = if flag == :absent, do: "", else: ", override: #{flag}"

      assert instructions =~
               ~s({:yamerl, git: "#{provider["url"]}", ref: "#{provider["revision"]}", depth: 1#{suffix}})

      assert instructions =~ ~s({:yaml_elixir, "== 2.13.0"})
      receipt = Jason.decode!(plan.files[plan.receipt])

      assert receipt["providers"]["yamerl"] ==
               Map.put(
                 changed.providers["yamerl"],
                 "reference",
                 Elzoo.Registry.docs_root(changed.providers["yamerl"])
               )
    end
  end

  test "receipt resolves derived provider roots and upstream grounding URLs", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["integration/sql"], ctx.destination)
    receipt = Jason.decode!(plan.files[plan.receipt])

    assert receipt["providers"]["postgresql"]["reference"] ==
             "https://www.postgresql.org/docs/#{ctx.registry.providers["postgresql"]["version"]}/"

    assert receipt["providers"]["ecto_sql"]["reference"] ==
             "https://hexdocs.pm/ecto_sql/#{ctx.registry.providers["ecto_sql"]["version"]}/"

    sql = Enum.find(receipt["pieces"], &(&1["id"] == "integration/sql"))
    upstreams = Enum.filter(sql["grounding"], &(&1["kind"] == "upstream"))
    assert upstreams != []

    for claim <- upstreams do
      refute Map.has_key?(claim, "page")
      assert String.starts_with?(claim["reference"], "https://")
    end

    assert Enum.any?(
             upstreams,
             &(&1["provider"] == "postgresql" and
                 &1["reference"] ==
                   "https://www.postgresql.org/docs/#{ctx.registry.providers["postgresql"]["version"]}/wal.html")
           )
  end

  test "a conflict found late in the selection writes nothing", ctx do
    file = Path.join(ctx.destination, "test/elzoo/json_recipe_test.exs")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "application-owned changes")

    assert_raise ArgumentError, ~r/refusing to overwrite/, fn ->
      Elzoo.Export.plan!(ctx.registry, ["integration/json"], ctx.destination)
    end

    refute File.exists?(Path.join(ctx.destination, ".elzoo"))
    refute File.exists?(Path.join(ctx.destination, "licenses"))
    assert File.read!(file) == "application-owned changes"
  end

  test "intra-plan file-vs-directory path prefix collisions are refused during plan!", ctx do
    unit = ctx.registry.entries["runtime/unit"]

    fake_piece = %{
      unit
      | "id" => "test/prefix-collision",
        "files" => ["lib/elzoo"],
        "directory" => "pieces/test/prefix-collision",
        "dependencies" => ["runtime/unit"]
    }

    # Build a tiny temporary root with a regular file at pieces/test/prefix-collision/lib/elzoo
    root =
      Path.join(System.tmp_dir!(), "elzoo-export-prefix-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(root, "pieces/test/prefix-collision/lib"))
    on_exit(fn -> File.rm_rf!(root) end)
    File.write!(Path.join(root, "pieces/test/prefix-collision/lib/elzoo"), "collision\n")

    # Copy runtime/unit directory + metadata needed by plan! into root
    unit_dst = Path.join(root, unit["directory"])
    File.mkdir_p!(Path.dirname(unit_dst))
    File.cp_r!(Path.join(ctx.registry.root, unit["directory"]), unit_dst)

    File.write!(Path.join(root, "pieces/test/prefix-collision/README.md"), "# collision\n")
    File.write!(Path.join(root, "pieces/test/prefix-collision/piece.json"), "{}\n")

    for file <- ~w(LICENSE NOTICE) do
      File.cp!(Path.join(ctx.registry.root, file), Path.join(root, file))
    end

    guide = Path.join(root, "docs/consuming.md")
    File.mkdir_p!(Path.dirname(guide))
    File.write!(guide, "# Synthetic consumer guide\n")

    fake_registry = %{
      ctx.registry
      | root: root,
        entries: Map.put(ctx.registry.entries, "test/prefix-collision", fake_piece)
    }

    assert_raise ArgumentError, ~r/file\/directory path prefix: lib\/elzoo/, fn ->
      Elzoo.Export.plan!(fake_registry, ["test/prefix-collision"], ctx.destination)
    end

    refute File.exists?(Path.join(ctx.destination, ".elzoo"))
    refute File.exists?(Path.join(ctx.destination, "lib"))
  end

  test "destination symlinks and changes after planning are refused", ctx do
    outside = Path.join(ctx.destination, "outside")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(ctx.destination, "lib"))

    assert_raise ArgumentError, ~r/destination symlink/, fn ->
      Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    end

    File.rm!(Path.join(ctx.destination, "lib"))
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    source = Path.join(ctx.destination, "lib/elzoo/unit.ex")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "new application changes")
    assert_raise ArgumentError, ~r/refusing to overwrite/, fn -> Elzoo.Export.write!(plan) end
    refute File.exists?(Path.join(ctx.destination, ".elzoo"))
  end

  test "replacing the destination root with a symlink invalidates a plan", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    moved = ctx.destination <> "-moved"
    File.rename!(ctx.destination, moved)
    on_exit(fn -> File.rm_rf!(moved) end)
    File.ln_s!(moved, ctx.destination)
    assert_raise ArgumentError, ~r/destination must remain/, fn -> Elzoo.Export.write!(plan) end
    refute File.exists?(Path.join(moved, ".elzoo"))
  end

  test "a write that fails part-way leaves no receipt, and the retake completes the copy", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    # A directory that passes the preflight and then refuses a new entry, so the failure
    # happens in the middle of the write, after the first files exist.
    blocked = Path.join(ctx.destination, "lib")
    File.mkdir_p!(blocked)
    File.chmod!(blocked, 0o555)
    on_exit(fn -> File.chmod(blocked, 0o755) end)

    # A superuser ignores the mode; the failure cannot be injected there.
    if File.mkdir(Path.join(blocked, "probe")) == :ok do
      File.rmdir!(Path.join(blocked, "probe"))
    else
      assert_raise File.Error, fn -> Elzoo.Export.write!(plan) end
      # The write had begun: the copied contracts are there, the receipt is not.
      assert File.dir?(Path.join(ctx.destination, ".elzoo/pieces/runtime/unit"))
      refute File.exists?(Path.join(ctx.destination, plan.receipt))
      refute File.exists?(Path.join(ctx.destination, plan.instructions))

      File.chmod!(blocked, 0o755)
      :ok = Elzoo.Export.write!(plan)

      for {path, bytes} <- plan.files do
        assert File.read!(Path.join(ctx.destination, path)) == bytes
      end
    end
  end

  test "a failed install file leaves no receipt, and the retake completes the copy", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    # Every source can be written; the install file, the last file before the receipt, cannot.
    blocked = Path.join(ctx.destination, Path.dirname(plan.instructions))
    File.mkdir_p!(blocked)
    File.chmod!(blocked, 0o555)
    on_exit(fn -> File.chmod(blocked, 0o755) end)

    if File.mkdir(Path.join(blocked, "probe")) == :ok do
      File.rmdir!(Path.join(blocked, "probe"))
    else
      assert_raise File.Error, fn -> Elzoo.Export.write!(plan) end

      for {path, bytes} <- Map.drop(plan.files, [plan.instructions, plan.receipt]) do
        assert File.read!(Path.join(ctx.destination, path)) == bytes
      end

      refute File.exists?(Path.join(ctx.destination, plan.instructions))
      refute File.exists?(Path.join(ctx.destination, plan.receipt))

      File.chmod!(blocked, 0o755)
      :ok = Elzoo.Export.write!(plan)
      assert File.read!(Path.join(ctx.destination, plan.receipt)) == plan.files[plan.receipt]
    end
  end

  test "a receipt that cannot be written whole does not appear, and nothing temporary stays",
       ctx do
    receipt = ".elzoo/receipts/limit.json"
    install = ".elzoo/install/limit.md"
    size = 262_144

    build = fn destination ->
      %{
        destination: destination,
        instructions: install,
        receipt: receipt,
        files: %{
          "lib/limit.ex" => "# source\n",
          install => "install\n",
          receipt => String.duplicate("r", size)
        }
      }
    end

    plan = build.(ctx.destination)

    # A second VM writes the same plan under a file-size limit below the receipt's size. The
    # ignored signal makes the write fail with an error instead of stopping the VM. The child
    # builds the large receipt itself: only the destination travels in the environment.
    code = """
    plan = %{
      destination: System.fetch_env!("ELZOO_LIMIT_DESTINATION"),
      instructions: #{inspect(install)},
      receipt: #{inspect(receipt)},
      files: %{
        "lib/limit.ex" => "# source\\n",
        #{inspect(install)} => "install\\n",
        #{inspect(receipt)} => String.duplicate("r", #{size})
      }
    }

    try do
      Elzoo.Export.write!(plan)
      IO.puts("written")
    rescue
      error in File.Error -> IO.puts("refused " <> Atom.to_string(error.reason))
    end
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, 0} =
      System.cmd(
        "sh",
        ["-c", ~s(trap "" XFSZ; ulimit -f 16; exec elixir "$@"), "sh"] ++ paths ++ ["-e", code],
        env: [{"ELZOO_LIMIT_DESTINATION", ctx.destination}],
        stderr_to_stdout: true
      )

    assert output =~ "refused efbig", output
    assert File.read!(Path.join(ctx.destination, install)) == "install\n"
    refute File.exists?(Path.join(ctx.destination, receipt))
    stray = Path.join([ctx.destination, Path.dirname(receipt), "*"])
    assert Path.wildcard(stray, match_dot: true) == []

    :ok = Elzoo.Export.write!(plan)
    assert File.read!(Path.join(ctx.destination, receipt)) == plan.files[receipt]
  end

  test "a completed write leaves no temporary file and keeps the ordinary file mode", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    :ok = Elzoo.Export.write!(plan)
    plain = Path.join(ctx.destination, "plain-write")
    File.write!(plain, "x")

    for {path, _bytes} <- plan.files do
      written = Path.join(ctx.destination, path)
      temporary = Path.join(Path.dirname(written), ".*.elzoo-tmp-*")
      assert Path.wildcard(temporary, match_dot: true) == []
      assert File.stat!(written).mode == File.stat!(plain).mode
    end
  end

  @tag timeout: 120_000
  test "an OTP-only piece runs in a normal independent Mix project", ctx do
    plan = Elzoo.Export.plan!(ctx.registry, ["runtime/unit"], ctx.destination)
    Elzoo.Export.write!(plan)
    File.write!(Path.join(ctx.destination, "test/test_helper.exs"), "ExUnit.start()\n")

    {output, status} =
      timed("consumer=runtime/unit consumer_mix_test", fn ->
        # ELZ-463: test-file warnings are fatal here too, as in every other copied consumer.
        System.cmd("mix", ["test", "--warnings-as-errors"],
          cd: ctx.destination,
          stderr_to_stdout: true,
          env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
        )
      end)

    assert status == 0, output
    assert output =~ "1 passed"
  end

  # ELZ-542: the aggregate consumer runs as shards of the ready Pieces, one test per shard, and one
  # whole-catalogue test compiles and starts every ready Piece together. The rule, the constants, the budget
  # warning and the measured times are in the CI guide, section "Aggregate shards".
  # ELZ-073: the inner limit of each inner test, named so that the part test below can assert it.
  @aggregate_inner_timeout 300_000
  def aggregate_inner_timeout, do: @aggregate_inner_timeout

  # The hard bound of each shard test. Its budget is half of it: a shard over the budget warns and passes.
  @aggregate_shard_timeout 1_800_000
  @aggregate_shard_budget_ms div(@aggregate_shard_timeout, 2)
  def aggregate_shard_timeout, do: @aggregate_shard_timeout
  def aggregate_shard_budget_ms, do: @aggregate_shard_budget_ms
  @aggregate_whole_timeout 600_000
  def aggregate_whole_timeout, do: @aggregate_whole_timeout

  @aggregate_shards Elzoo.CheckSelection.aggregate_shards(Elzoo.Registry.load!())
  @aggregate_count length(@aggregate_shards)

  for {ids, shard} <- Enum.with_index(@aggregate_shards, 1) do
    @tag timeout: @aggregate_shard_timeout
    @tag aggregate_shard: shard
    test "aggregate shard #{shard} of #{@aggregate_count} compiles and runs outside Elzoo with only upstream code paths",
         ctx do
      ids = unquote(ids)
      shard = unquote(shard)
      started = System.monotonic_time(:millisecond)

      summary =
        assert_cure_consumer(ctx, ids,
          only_tests_of: ids,
          inner_timeout: @aggregate_inner_timeout,
          slowest_modules: 20
        )

      seconds = (System.monotonic_time(:millisecond) - started) / 1000
      Elzoo.ExportTest.shard_budget!(shard, @aggregate_count, ids, seconds, summary)
    end
  end

  @doc """
  ELZ-542: the budget warning of a shard. Over half of its limit, it prints the warning line with the shard's IDs,
  its slowest modules and the two cures, the same line as a GitHub workflow command (a job annotation), and appends
  the line to `$GITHUB_STEP_SUMMARY` when that is set. It never fails the test: the test's limit is the hard bound.
  A summary file that cannot be written costs only the summary line; the log lines and the annotation stay.
  """
  def shard_budget!(shard, count, ids, seconds, summary, budget_ms \\ @aggregate_shard_budget_ms) do
    budget = budget_ms / 1000

    if seconds > budget do
      line =
        "ELZOO AGGREGATE SHARD OVER BUDGET #{shard}/#{count}: " <>
          "#{:erlang.float_to_binary(seconds, decimals: 1)} s > #{trunc(budget)} s"

      IO.puts(line)
      IO.puts("Shard #{shard} IDs (#{length(ids)}): #{Enum.join(ids, ", ")}")
      IO.puts("Slowest modules of shard #{shard}:\n#{summary}")

      IO.puts(
        "Cures: raise shard_size or add the ID to heavy in test/support/aggregate_shards.json " <>
          "(the CI guide, section \"Aggregate shards\"); never raise the limit."
      )

      IO.puts("::warning title=Aggregate shard over budget::#{line}")

      case System.get_env("GITHUB_STEP_SUMMARY") do
        path when is_binary(path) and path != "" ->
          case File.write(path, line <> "\n", [:append]) do
            :ok -> :ok
            {:error, reason} -> IO.puts("The run summary was not written: #{inspect(reason)}")
          end

        _ ->
          :ok
      end
    end

    :ok
  end

  # ELZ-542: the budget warning of a shard, without a consumer run: over the budget it prints the warning line, the
  # workflow command (a job annotation) and appends the line to $GITHUB_STEP_SUMMARY; it never fails the test.
  test "a shard over its budget warns in the log, an annotation and the run summary, and passes (ELZ-542)" do
    summary =
      Path.join(System.tmp_dir!(), "elzoo-step-summary-#{System.unique_integer([:positive])}")

    previous = System.get_env("GITHUB_STEP_SUMMARY")
    System.put_env("GITHUB_STEP_SUMMARY", summary)

    try do
      over =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok == shard_budget!(2, 5, ["a/a", "b/b"], 901.5, "Top 1 slowest (900.0s)")
        end)

      line = "ELZOO AGGREGATE SHARD OVER BUDGET 2/5: 901.5 s > 900 s"
      assert over =~ ~r/^#{Regex.escape(line)}$/m
      assert over =~ ~r/^::warning title=Aggregate shard over budget::#{Regex.escape(line)}$/m
      assert over =~ "Shard 2 IDs (2): a/a, b/b"
      assert over =~ "Top 1 slowest (900.0s)"
      assert over =~ "raise shard_size or add the ID to heavy"
      assert File.read!(summary) == line <> "\n"

      under =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok == shard_budget!(2, 5, ["a/a"], 900.0, "")
        end)

      assert under == ""
      assert File.read!(summary) == line <> "\n"

      # A summary target that cannot be written (here a directory) keeps the warning advisory.
      File.rm!(summary)
      File.mkdir!(summary)

      unwritable =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok == shard_budget!(2, 5, ["a/a"], 901.5, "")
        end)

      assert unwritable =~ ~r/^#{Regex.escape(line)}$/m
      assert unwritable =~ ~r/^::warning title=Aggregate shard over budget::#{Regex.escape(line)}$/m
      assert unwritable =~ "The run summary was not written: :eisdir"
    after
      File.rm_rf(summary)

      if previous,
        do: System.put_env("GITHUB_STEP_SUMMARY", previous),
        else: System.delete_env("GITHUB_STEP_SUMMARY")
    end
  end

  # ELZ-542: a synthetic catalogue for the harness's test selection: owners `fixture/owner-a` (a module and a test
  # that records its run) and `fixture/owner-b` (a test that records its run), and `fixture/poisoned`, a dependency of
  # owner A whose copied test raises when it is loaded. The root lives under the destination, with the root files that
  # an export reads and a synthetic guide; each fixture Piece starts from a copy of `integration/json`'s directory
  # without its sources.
  defp selection_registry!(ctx) do
    root = Path.join(ctx.destination, "source")

    for file <-
          ~w(mix.lock .tool-versions LICENSE NOTICE registry/providers.json .github/workflows/symbolic-check.yml) do
      File.mkdir_p!(Path.dirname(Path.join(root, file)))
      File.cp!(file, Path.join(root, file))
    end

    guide = Path.join(root, "docs/consuming.md")
    File.mkdir_p!(Path.dirname(guide))
    File.write!(guide, "# Synthetic consumer guide\n")
    template = ctx.registry.entries["integration/json"]

    pieces = [
      {"fixture/poisoned", [],
       [{"test/elz542_poisoned_test.exs", "raise \"a copied dependency test was loaded\"\n"}]},
      {"fixture/owner-a", ["fixture/poisoned"],
       [
         {"lib/elzoo/elz542_owner_a.ex",
          "defmodule Elzoo.Elz542OwnerA do\n  def ok, do: :ok\nend\n"},
         {"test/elz542_owner_a_test.exs", ran_test("Elz542OwnerATest", "elz542_owner_a_ran")}
       ]},
      {"fixture/owner-b", [],
       [{"test/elz542_owner_b_test.exs", ran_test("Elz542OwnerBTest", "elz542_owner_b_ran")}]}
    ]

    entries =
      for {id, dependencies, files} <- pieces do
        directory = "pieces/" <> id
        File.mkdir_p!(Path.dirname(Path.join(root, directory)))
        File.cp_r!(template["directory"], Path.join(root, directory))
        for role <- ~w(lib cure test examples), do: File.rm_rf!(Path.join([root, directory, role]))

        for {file, source} <- files do
          File.mkdir_p!(Path.dirname(Path.join([root, directory, file])))
          File.write!(Path.join([root, directory, file]), source)
        end

        tests = for {file, _} <- files, String.starts_with?(file, "test/"), do: file

        piece =
          template
          |> Map.drop(~w(directory summary disposition phase manifest))
          |> Map.merge(%{
            "id" => id,
            "dependencies" => dependencies,
            "providers" => [],
            "files" => Enum.map(files, &elem(&1, 0)),
            "contract" => "Synthetic test-selection fixture.",
            "grounding" =>
              for(
                f <- tests,
                do: %{"kind" => "test", "file" => f, "claim" => "Selection sentinel."}
              )
          })

        File.write!(Path.join([root, directory, "piece.json"]), Jason.encode!(piece))
        %{"id" => id, "status" => "ready", "manifest" => directory <> "/piece.json"}
      end

    File.write!(
      Path.join(root, "registry/catalogue.json"),
      Jason.encode!(%{"schema_version" => 1, "entries" => entries})
    )

    Elzoo.Registry.load!(root)
  end

  defp ran_test(module, sentinel) do
    """
    defmodule #{module} do
      use ExUnit.Case
      test "records its run", do: File.write!(#{inspect(sentinel)}, "")
    end
    """
  end

  # ELZ-542: a shard's inner run loads the test files of each listed owner and no other copied test file.
  test "a shard loads the tests of each of its owners and no copied dependency test (ELZ-542)",
       ctx do
    registry = selection_registry!(ctx)
    owners = ["fixture/owner-a", "fixture/owner-b"]
    assert_cure_consumer(%{ctx | registry: registry}, owners, only_tests_of: owners)
    assert File.regular?(Path.join(ctx.destination, "test/elz542_poisoned_test.exs"))
    assert File.regular?(Path.join(ctx.destination, "elz542_owner_a_ran"))
    assert File.regular?(Path.join(ctx.destination, "elz542_owner_b_ran"))
  end

  # ELZ-542: the whole-catalogue consumer compiles every copy and loads no copied test file.
  test "the compile-only consumer loads no copied test (ELZ-542)", ctx do
    registry = selection_registry!(ctx)
    owners = ["fixture/owner-a", "fixture/owner-b"]
    assert_cure_consumer(%{ctx | registry: registry}, owners, compile_only: true)
    assert File.regular?(Path.join(ctx.destination, "test/elz542_poisoned_test.exs"))
    refute File.exists?(Path.join(ctx.destination, "elz542_owner_a_ran"))
    refute File.exists?(Path.join(ctx.destination, "elz542_owner_b_ran"))
  end

  # ELZ-542: what only one consumer of every ready Piece shows: the copies of every ready Piece compile together
  # outside Elzoo with only upstream code paths (warnings are errors), the merged install configuration applies,
  # and the consumer application with every Piece's applications starts without the compiler and without Elzoo.
  # No inner test file runs; each Piece's tests run in its shard.
  @tag timeout: @aggregate_whole_timeout
  @tag :aggregate_whole
  test "every ready Piece compiles and starts together in one consumer outside Elzoo (whole catalogue)",
       ctx do
    ids = for {id, %{"status" => "ready"}} <- ctx.registry.entries, do: id
    assert_cure_consumer(ctx, Enum.sort(ids), compile_only: true)
  end

  # ELZ-152: the first step of the aggregate consumer above, alone: the plan of every ready Piece into one
  # destination. No write, no compile, no inner test run. When two Pieces disagree on a target or on a
  # setting, `Elzoo.Export.plan!` raises and its message is the failure. No aggregate or consumer tag: the
  # small gate and the root-b part run it.
  test "every ready Piece plans into one destination", ctx do
    ids = for {id, %{"status" => "ready"}} <- ctx.registry.entries, do: id
    plan = Elzoo.Export.plan!(ctx.registry, ids, ctx.destination)
    assert Enum.sort(Enum.map(plan.pieces, & &1["id"])) == Enum.sort(ids)
    assert File.ls!(ctx.destination) == ["mix.exs"]
  end

  # ELZ-153: one copied consumer for each ready ID that has no per-ID consumer in the inventory
  # (`Elzoo.CheckSelection.consumer_ids/0`). The closure is planned, written and compiled as for every
  # consumer; the inner run takes only the test files of the ID itself. test/test_helper.exs excludes the
  # tag, so the full check and its five parts never run these tests; `mix check --piece` and
  # `mix check --affected` include the tag for every changed ready ID (ELZ-463: also one that was ready at
  # the base). In sequence, here: the closure of such an ID can
  # need the PostgreSQL database.
  # The limit (owner decision on issue #328, 2026-11-13): 300 s on these tests only, the value that ELZ-062
  # set for `assembly/durable-job`. Rule of the task: the largest measured total decides; at most 80 s keeps
  # the default limit, more than 80 s and at most 200 s gives 300 s. Measured on a developer host, three
  # runs each, one at a time (not evidence of the hosted time): `assembly/run-engine` 90.5, 90.7 and
  # 90.0 s; `assembly/http-job` 58.4, 57.4 and 58.2 s; `workflow/agent-loop` 21.3, 21.3 and 22.5 s;
  # `integration/ai-token-count` 19.1, 19.8 and 20.1 s; `workflow/context-compaction` 14.1, 14.7 and
  # 14.8 s. The largest, 90.7 s, is above 80 s. The other 61 IDs outside the inventory are not measured.
  # ELZ-463 (#1302): an ID with an entry in `Elzoo.CheckSelection.own_consumer_limits/0` takes that limit;
  # the table, its rule and its measurements are in lib/elzoo/check_selection.ex.
  for {id, %{"status" => "ready"}} <- Enum.sort(Elzoo.Registry.load!().entries),
      id not in Elzoo.CheckSelection.consumer_ids() do
    @tag timeout: Elzoo.CheckSelection.own_consumer_limit(id)
    @tag new_piece_consumer: id
    test "#{id} runs its own tests in a copied consumer of its own (small gate, changed Piece)",
         ctx do
      assert_cure_consumer(ctx, [unquote(id)], only_tests_of: unquote(id))
    end
  end

  # PostgreSQL consumers share one disposable CI database: in sequence, here. The
  # Other database-free consumers run from test/consumer_group_{a,b,c}_test.exs (ELZ-049).
  # ELZ-062 (owner approval 2026-11-08, time limit only): `assembly/durable-job` alone gets 300 s. It exceeded
  # the 120 s default on the slow VPS runner in runs 42484236992 and 42492726966. Measured under the full suite with
  # the limits raised (branch measure/ELZ-062): 77.6 s on the first fast runner (run 42500718766), 91.3 s on
  # the second fast runner (42497402091) and 128.7 s on the slow VPS runner (42497486307); earlier
  # full runs on the fast runners took 71.2 s and 83.4 s (consumer totals); on the GitHub-hosted runner (ubuntu-24.04, run
  # 42522317222, job 128858289534) it took 79.0 s, 66 percent of the 120 s default. 300 s is 2.3 times the slowest
  # measured time. The other two PostgreSQL consumers keep 120 s (integration/sql 18.8, 26.1 and 52.8 s; integration/jobs
  # 13.9, 17.0 and 37.6 s on the same three machines).
  # ELZ-557 (issue #1352): `integration/ai-text` gets 300 s as well. Its closure reaches `integration/sql` through
  # `delivery/effect-intent`. Hosted `check-consumers-db` totals of its consumer in 31 green runs of
  # 2026-12-03 (push runs of `main` and pull request runs): 66.2 to 101.3 s, median 75.4 s; run 47209613030
  # (pull request, GitHub-hosted slow runner) timed out at 120 s with no total printed, so its time is at
  # least 120 s. The other consumers in that run took 1.25 and 1.7 times their median (`assembly/durable-job`
  # 97.9 s, `state/scheduler` 40.7 s). 300 s is 2.5 times that lower bound and 3.0 times the slowest total
  # that was printed. The ELZ-153 rule (more than 80 s and at most 200 s gives 300 s) and twice the slowest
  # hosted time both give 300 s. The other three keep 120 s: in the same 32 runs `integration/sql` took at
  # most 29.5 s, `integration/jobs` at most 8.8 s and `state/scheduler` at most 40.7 s, so 120 s is 2.9 times
  # the slowest.
  @durable_job_id "assembly/durable-job"
  @ai_text_id "integration/ai-text"
  Elzoo.CureConsumerCase.consumer_tests(
    Elzoo.CureConsumerCase.postgres_consumer_ids() -- [@durable_job_id, @ai_text_id]
  )

  Elzoo.CureConsumerCase.consumer_tests([@durable_job_id, @ai_text_id], timeout: 300_000)

  # ELZ-582: the sole database-free serial consumer, outside the async groups.
  # Keep its previous finite per-ID limit, not the sequential default.
  Elzoo.CureConsumerCase.consumer_tests(Elzoo.CheckSelection.serial_database_free_consumer_ids(),
    timeout: 240_000
  )

  test "affected selection only filters the existing consumer tests", ctx do
    selection =
      Elzoo.CheckSelection.for_changes(
        ctx.registry,
        {:ok, ["pieces/delivery/transformation/README.md"]}
      )

    assert selection.selected == ["assembly/request-route-retry", "delivery/transformation"]
    refute selection.aggregate
    assert selection.uncovered == []

    uncovered =
      Elzoo.CheckSelection.for_changes(
        ctx.registry,
        {:ok, ["pieces/workflow/approval/README.md"]}
      )

    assert uncovered.selected == []
    assert uncovered.aggregate
    assert "workflow/approval" in uncovered.uncovered
    assert uncovered.uncovered == uncovered.affected
    # Per-ID consumers live in four modules since ELZ-049. Count them together; the inventory is
    # unchanged. A targeted run of this file alone cannot see the other modules.
    for module <- Elzoo.CureConsumerCase.consumer_test_modules() do
      assert Code.ensure_loaded?(module),
             "#{inspect(module)} is not loaded; run the whole suite or include its file"
    end

    tests =
      Enum.flat_map(Elzoo.CureConsumerCase.consumer_test_modules(), & &1.__ex_unit__().tests)

    per_id = Enum.filter(tests, &Map.has_key?(&1.tags, :consumer_id))

    aggregate =
      Enum.filter(
        tests,
        &(Map.has_key?(&1.tags, :aggregate_shard) or Map.has_key?(&1.tags, :aggregate_whole))
      )

    assert length(per_id) == 28
    # ELZ-542: one test per shard and the whole-catalogue test.
    assert length(aggregate) == length(Elzoo.CheckSelection.aggregate_shards(ctx.registry)) + 1

    # The per-test limits are part of the measured layout: 240 s for the concurrent groups, 120 s for the
    # sequential PostgreSQL consumers except `assembly/durable-job` (ELZ-062) and `integration/ai-text`
    # (ELZ-557), 300 s each; and exactly 240 s for the ELZ-582 database-free serial consumer.
    for test <- per_id do
      expected =
        cond do
          test.tags.consumer_id == "assembly/request-route-retry" -> 240_000
          test.module != __MODULE__ -> Elzoo.CureConsumerCase.concurrent_timeout()
          test.tags.consumer_id in ["assembly/durable-job", "integration/ai-text"] -> 300_000
          true -> 120_000
        end

      assert test.tags.timeout == expected, "#{test.tags.consumer_id} in #{inspect(test.module)}"
    end

    groups = Elzoo.CureConsumerCase.database_free_groups()
    concurrent = Enum.flat_map([:a, :b, :c], &Map.fetch!(groups, &1))
    serial = Elzoo.CheckSelection.serial_database_free_consumer_ids()
    assert serial == ["assembly/request-route-retry"]
    refute "assembly/request-route-retry" in concurrent
    refute "assembly/request-route-retry" in Elzoo.CureConsumerCase.postgres_consumer_ids()

    assert [%{module: __MODULE__, tags: %{timeout: 240_000}}] =
             Enum.filter(per_id, &(&1.tags.consumer_id == "assembly/request-route-retry"))

    database_free = concurrent ++ serial

    assert Enum.sort(database_free ++ Elzoo.CureConsumerCase.postgres_consumer_ids()) ==
             Enum.sort(Elzoo.CheckSelection.consumer_ids())

    for id <- database_free,
        entry <- Elzoo.Registry.select!(ctx.registry, [id]),
        provider <- Map.get(entry, "providers", []) do
      refute provider in Elzoo.CureConsumerCase.postgres_providers(),
             "#{id} copies #{entry["id"]}, which needs #{provider}; it is not database-free"
    end

    assert Enum.sort(Enum.map(per_id, & &1.tags.consumer_id)) ==
             Enum.sort(Elzoo.CheckSelection.consumer_ids())

    for test <- per_id do
      assert test.name ==
               String.to_atom(
                 "test #{test.tags.consumer_id} carries its own checks into an independent consumer"
               )
    end

    {opts, [], []} =
      OptionParser.parse(Elzoo.CheckSelection.test_args(selection),
        strict: [exclude: :keep, warnings_as_errors: :boolean]
      )

    filters = opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()
    remaining = Enum.filter(tests, &(ExUnit.Filters.eval([], filters, &1.tags, tests) == :ok))
    assert length(remaining) == length(tests) - 26 - length(aggregate)

    assert Enum.any?(remaining, fn test ->
             test.name == :"test an OTP-only piece runs in a normal independent Mix project"
           end)

    for test <- tests -- (per_id ++ aggregate) do
      assert test in remaining
    end
  end

  # ELZ-129: CI can run the full check as five parts at the same time (`mix check --part ...`). The
  # parts must be disjoint and must together run exactly the tests of the full check, and the limits of
  # the consumers must travel with their tests.
  @tag :ci_partition
  test "the five parts partition the suite and every consumer limit is kept (ELZ-129)" do
    for module <- Elzoo.CureConsumerCase.consumer_test_modules() do
      assert Code.ensure_loaded?(module),
             "#{inspect(module)} is not loaded; run the whole suite or include its file"
    end

    # Every test module of the loaded suite, not only the consumer modules: a test of any module that
    # carries a consumer tag must also land in exactly one part (review of PR #144, should-fix 2).
    suite_modules =
      for {module, _} <- :code.all_loaded(), function_exported?(module, :__ex_unit__, 0), do: module

    tests = Enum.flat_map(suite_modules, & &1.__ex_unit__().tests)

    postgres = Elzoo.CheckSelection.postgres_consumer_ids()
    assert Enum.sort(postgres) == Enum.sort(Elzoo.CureConsumerCase.postgres_consumer_ids())

    assert Elzoo.CheckSelection.parts() == [
             "root-a",
             "root-b",
             "aggregate",
             "consumers-db",
             "consumers"
           ]

    # `mix test --only X` is `include: X` plus `exclude: [:test]` (an include wins over an exclude).
    # Parse the actual CLI arguments once per part; file exclusions must not narrow file loading.
    filters =
      Map.new(Elzoo.CheckSelection.parts(), fn part ->
        {opts, [], []} =
          OptionParser.parse(Elzoo.CheckSelection.test_args(Elzoo.CheckSelection.part(part)),
            strict: [only: :keep, exclude: :keep, warnings_as_errors: :boolean]
          )

        include = opts |> Keyword.get_values(:only) |> ExUnit.Filters.parse()
        exclude = opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()
        {part, {include, exclude ++ if(include == [], do: [], else: [:test])}}
      end)

    selects? = fn part, test ->
      {include, exclude} = Map.fetch!(filters, part)
      # The runner adds the test name under `:test` before it evaluates the filters.
      tags = Map.put(test.tags, :test, test.name)
      ExUnit.Filters.eval(include, exclude, tags, [test]) == :ok
    end

    for test <- tests do
      expected =
        cond do
          Map.has_key?(test.tags, :aggregate_shard) or Map.has_key?(test.tags, :aggregate_whole) ->
            [["aggregate"]]

          test.tags[:consumer_id] in postgres ->
            [["consumers-db"]]

          Map.has_key?(test.tags, :consumer_id) ->
            [["consumers"]]

          true ->
            [["root-a"], ["root-b"]]
        end

      actual = Enum.filter(Elzoo.CheckSelection.parts(), &selects?.(&1, test))

      assert actual in expected,
             "#{inspect({test.module, test.name})} must be in exactly one of #{inspect(expected)}, it is in #{inspect(actual)}"
    end

    per_part = fn part -> Enum.filter(tests, &selects?.(part, &1)) end
    shards = Elzoo.CheckSelection.aggregate_shards(Elzoo.Registry.load!())
    assert length(per_part.("aggregate")) == length(shards) + 1
    assert length(per_part.("consumers-db")) == length(postgres)
    assert length(per_part.("consumers-db")) == 5
    assert length(per_part.("consumers")) == 23

    assert length(per_part.("consumers")) ==
             length(Elzoo.CheckSelection.consumer_ids()) - length(postgres)

    assert per_part.("root-a") != []
    assert per_part.("root-b") != []

    assert length(per_part.("root-a")) + length(per_part.("root-b")) ==
             length(tests) - length(shards) - 1 - length(Elzoo.CheckSelection.consumer_ids())

    # ELZ-603: ordinary tests from both root parts under test/ must execute in piece mode.
    # The pre-suite guard checks the actual directory argument independently of this test being loaded.
    ordinary_root =
      (per_part.("root-a") ++ per_part.("root-b"))
      |> Enum.filter(fn test ->
        String.starts_with?(Path.relative_to(test.tags.file, File.cwd!()), "test/") and
          not Map.has_key?(test.tags, :new_piece_consumer)
      end)

    for file <- [
          "test/checked_command_copy_support_test.exs",
          "test/wave4_command_conversation_test.exs"
        ] do
      assert Enum.any?(ordinary_root, &(Path.relative_to(&1.tags.file, File.cwd!()) == file)), file
    end

    registry = Elzoo.Registry.load!()

    for ids <- [
          ["assembly/checked-command"],
          ["integration/sql"],
          ["state/new-one"],
          ["core/port", "state/new-one"]
        ] do
      selection = Elzoo.CheckSelection.piece(registry, %{pieces: ids})
      args = Elzoo.CheckSelection.test_args(selection)
      assert :ok = Elzoo.CheckSelection.validate_piece_test_args!(selection, args)

      {opts, paths, []} =
        OptionParser.parse(args,
          strict: [warnings_as_errors: :boolean, include: :keep, exclude: :keep]
        )

      assert "test" in paths
      include = opts |> Keyword.get_values(:include) |> ExUnit.Filters.parse()

      exclude =
        (opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()) ++ [:new_piece_consumer]

      for test <- ordinary_root do
        tags = Map.put(test.tags, :test, test.name)

        assert ExUnit.Filters.eval(include, exclude, tags, [test]) == :ok,
               "#{inspect({test.module, test.name})} is not selected for #{inspect(ids)}"
      end
    end

    IO.puts(
      "ELZOO PIECE ROOT COVERAGE: #{length(ordinary_root)} ordinary root test identities for each of four changes"
    )

    # ELZ-543: parse the real root-a commands and check that every root-a test
    # is selected by one shard. The root-b files and consumer tags remain outside.
    root_shards = Elzoo.CheckSelection.root_a_shards()
    root_count = length(root_shards)

    root_by_shard =
      for {dirs, index} <- Enum.with_index(root_shards, 1) do
        {:ok, selection} = Elzoo.CheckSelection.root_a_part("#{index}/#{root_count}")
        assert selection.dirs == dirs
        assert Elzoo.CheckSelection.ash_spike?(selection) == (index == 1)

        args = Elzoo.CheckSelection.test_args(selection)

        refute Enum.any?(args, fn arg ->
                 arg in ["--slowest-modules", "--slowest", "--trace"] or
                   String.starts_with?(arg, ["--slowest-modules=", "--slowest=", "--trace="])
               end)

        {opts, [], []} =
          OptionParser.parse(args,
            strict: [exclude: :keep, warnings_as_errors: :boolean]
          )

        excludes = opts |> Keyword.get_values(:exclude) |> ExUnit.Filters.parse()

        Enum.filter(tests, fn test ->
          tags = Map.put(test.tags, :test, test.name)
          ExUnit.Filters.eval([], excludes, tags, [test]) == :ok
        end)
      end

    seen = root_by_shard |> List.flatten() |> Enum.frequencies()

    for test <- per_part.("root-a") do
      assert Map.get(seen, test) == 1,
             "#{test.tags.file}: root-a test #{inspect(test.name)} must run in exactly one shard"
    end

    assert Map.keys(seen) |> Enum.sort() == Enum.sort(per_part.("root-a"))

    # ELZ-542: `mix check --part aggregate --shard I/K` selects shard I's test, and shard 1 also the
    # whole-catalogue test; together the shards select the aggregate part.
    by_shard =
      for shard <- 1..length(shards) do
        {:ok, selection} =
          Elzoo.CheckSelection.aggregate_part(Elzoo.Registry.load!(), "#{shard}/#{length(shards)}")

        {opts, [], []} =
          OptionParser.parse(Elzoo.CheckSelection.test_args(selection),
            strict: [only: :keep, warnings_as_errors: :boolean]
          )

        include = opts |> Keyword.get_values(:only) |> ExUnit.Filters.parse()

        selected =
          Enum.filter(tests, fn test ->
            tags = Map.put(test.tags, :test, test.name)
            ExUnit.Filters.eval(include, [:test], tags, [test]) == :ok
          end)

        assert Enum.map(selected, & &1.tags[:aggregate_shard]) |> Enum.reject(&is_nil/1) == [shard]
        assert Enum.any?(selected, &Map.has_key?(&1.tags, :aggregate_whole)) == (shard == 1)
        selected
      end

    assert Enum.sort(List.flatten(by_shard)) == Enum.sort(per_part.("aggregate"))

    # Limits that the split must not lose: the aggregate shards (the selection test above counts them but
    # does not assert its limits) and the per-ID limits are asserted by the test above.
    for test <- Enum.filter(tests, &Map.has_key?(&1.tags, :aggregate_shard)) do
      assert test.tags.timeout == Elzoo.ExportTest.aggregate_shard_timeout()
    end

    [whole] = Enum.filter(tests, &Map.has_key?(&1.tags, :aggregate_whole))
    assert whole.tags.timeout == Elzoo.ExportTest.aggregate_whole_timeout()
    assert Elzoo.ExportTest.aggregate_shard_timeout() == 1_800_000
    assert Elzoo.ExportTest.aggregate_shard_budget_ms() == 900_000
    assert Elzoo.ExportTest.aggregate_inner_timeout() == 300_000
  end

  # ELZ-153: the partition test above reads the command-line filters only. This test adds the default
  # exclusion of test/test_helper.exs, read from the configuration of this run.
  test "only the small gate and affected mode run the consumer of a changed Piece that has none (ELZ-153, ELZ-463)",
       ctx do
    own = Enum.filter(__MODULE__.__ex_unit__().tests, &Map.has_key?(&1.tags, :new_piece_consumer))

    without = Elzoo.CheckSelection.full(ctx.registry).without_consumer
    assert without != []
    assert Enum.sort(Enum.map(own, & &1.tags.new_piece_consumer)) == without

    # No tag of a part of the full check. The limit of ELZ-153 is on these tests and on no other test.
    for test <- own do
      for tag <- [:consumer_id, :aggregate_shard, :aggregate_whole] do
        refute Map.has_key?(test.tags, tag), "#{test.tags.new_piece_consumer} has the tag #{tag}"
      end

      assert test.tags.timeout ==
               Elzoo.CheckSelection.own_consumer_limit(test.tags.new_piece_consumer)
    end

    default = Enum.filter(ExUnit.configuration()[:exclude], &(&1 == :new_piece_consumer))
    assert default == [:new_piece_consumer]

    # The IDs whose consumer test a selection runs: its `mix test` filters plus the default exclusion.
    runs = fn selection ->
      {opts, _paths, []} =
        OptionParser.parse(Elzoo.CheckSelection.test_args(selection),
          strict: [only: :keep, include: :keep, exclude: :keep, warnings_as_errors: :boolean]
        )

      [only, include, exclude] =
        for key <- [:only, :include, :exclude],
            do: opts |> Keyword.get_values(key) |> ExUnit.Filters.parse()

      exclude = exclude ++ default ++ if(only == [], do: [], else: [:test])

      Enum.sort(
        for test <- own,
            tags = Map.put(test.tags, :test, test.name),
            ExUnit.Filters.eval(only ++ include, exclude, tags, [test]) == :ok,
            do: test.tags.new_piece_consumer
      )
    end

    [id, other | _] = without
    change = {:ok, ["pieces/#{id}/piece.json"]}

    no_base =
      [Elzoo.CheckSelection.full(ctx.registry)] ++
        Enum.map(Elzoo.CheckSelection.parts(), &Elzoo.CheckSelection.part/1)

    for selection <- no_base, do: assert(runs.(selection) == [], inspect(selection.mode))

    # ELZ-463: affected mode runs the consumer of each changed ready ID of its diff, also beside a shared path.
    assert runs.(Elzoo.CheckSelection.for_changes(ctx.registry, change)) == [id]
    shared = {:ok, ["mix.exs", "pieces/#{id}/piece.json"]}
    assert runs.(Elzoo.CheckSelection.for_changes(ctx.registry, shared)) == [id]

    piece = &Elzoo.CheckSelection.piece(ctx.registry, %{pieces: &1})
    assert runs.(piece.([id])) == [id]
    assert runs.(piece.([other, id])) == [id, other]

    # An ID of the inventory and a directory that is not a ready ID get none, and neither does a dependant.
    inventory = piece.(["core/port", "family/not-a-ready-id"])
    assert inventory.affected -- Elzoo.CheckSelection.consumer_ids() != []
    assert runs.(inventory) == []
  end

  # ELZ-463 (#1302): every own-consumer limit covers the longest test limit its Piece declares; an ID outside
  # the table declares none above the default and no test without a bound; a table limit is the one the rule
  # gives from its measured total, and at most the cap. The declared limits are the `:timeout` tags that ExUnit
  # compiled (`Elzoo.CureConsumerCase.declared_timeouts/2`, covered in test/cure_consumer_case_helper_test.exs).
  @tag timeout: 300_000
  @tag timeout_guard: true
  test "every own-consumer limit covers the longest test limit its Piece declares (ELZ-463)", ctx do
    assert is_pid(ctx.consumer_progress), "the guard must retain progress from fixture setup"
    profile = System.get_env("ELZOO_TIMEOUT_GUARD_PROFILE") == "true"
    if profile, do: guard_load("start")

    try do
      assert_own_consumer_limits!(ctx.registry, Elzoo.CheckSelection.own_consumer_limits(),
        profile: profile,
        progress: ctx.consumer_progress
      )
    after
      if profile, do: guard_load("end")
    end
  end

  test "the own-consumer metadata guard retains its measured finite budget (ELZ-587)" do
    assert [guard] = Enum.filter(__MODULE__.__ex_unit__().tests, & &1.tags[:timeout_guard])
    assert Map.get(guard.tags, :timeout) == 300_000
  end

  defp guard_load(phase) do
    load =
      case File.read("/proc/loadavg") do
        {:ok, contents} ->
          case Regex.run(~r/^([0-9]+(?:\.[0-9]+)?) /, contents, capture: :all_but_first) do
            [load] -> load
            _ -> "unavailable"
          end

        _ ->
          "unavailable"
      end

    IO.puts(
      "ELZOO TIMEOUT GUARD load phase=#{phase} one_minute=#{load} schedulers=#{System.schedulers_online()}"
    )
  end

  test "the own-consumer guard checks an unselected ready ID under audit-log selection", ctx do
    alias Elzoo.CheckSelection, as: S
    selected = "state/audit-log"
    unselected = "state/artifact"
    selection = S.piece(ctx.registry, %{pieces: [selected]})
    assert selected in selection.new_piece_consumers
    refute unselected in selection.affected
    refute unselected in S.consumer_ids()

    entry = fn id, source ->
      dir = Path.join(ctx.destination, id)
      File.mkdir_p!(Path.join(dir, "test"))
      File.write!(Path.join(dir, "test/bound_test.exs"), source)
      %{"status" => "ready", "directory" => dir, "files" => ["test/bound_test.exs"]}
    end

    registry = %{
      ctx.registry
      | entries: %{
          selected =>
            entry.(selected, """
            defmodule Elzoo.GuardSelectedFixtureTest do
              use ExUnit.Case
              @tag timeout: 100
              test "finite", do: flunk("must not run")
            end
            """),
          unselected =>
            entry.(unselected, """
            defmodule Elzoo.GuardUnselectedFixtureTest do
              use ExUnit.Case
              @tag timeout: :infinity
              test "unbounded", do: flunk("must not run")
            end
            """)
        }
    }

    assert_raise ExUnit.AssertionError,
                 ~r/state\/artifact: test\/bound_test.exs declares a test without a bound/,
                 fn ->
                   assert_own_consumer_limits!(registry, %{})
                 end
  end

  defp assert_own_consumer_limits!(registry, table, opts \\ []) do
    Elzoo.CureConsumerCase.with_consumer_progress(
      "timeout_guard",
      :guard_inventory,
      fn progress -> check_own_consumer_limits!(registry, table, progress, opts) end,
      opts[:progress]
    )
  end

  defp check_own_consumer_limits!(registry, table, progress, opts) do
    alias Elzoo.CheckSelection, as: S

    evidence =
      "a table entry in Elzoo.CheckSelection needs the own-consumer total measured alone without a limit " <>
        "(`mix test test/export_test.exs --trace --include new_piece_consumer:<ID> --only " <>
        "new_piece_consumer:<ID>`), three runs with the commit and the host's load, recorded in the comment " <>
        "above the table"

    own =
      for {id, %{"status" => "ready"}} <- registry.entries,
          id not in S.consumer_ids(),
          do: id

    test_files =
      for id <- own,
          entry = registry.entries[id],
          file <- entry["files"],
          String.starts_with?(file, "test/") and String.ends_with?(file, "_test.exs"),
          do: {Path.join(entry["directory"], file), {id, file}}

    timeouts =
      test_files
      |> Enum.map(&elem(&1, 0))
      |> Elzoo.CureConsumerCase.declared_timeouts(
        File.cwd!(),
        [progress: progress, ids: length(own)] ++ opts
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Elzoo.CureConsumerCase.progress_phase(progress, :guard_calculate)

    declared = fn id ->
      for {path, {^id, file}} <- test_files,
          timeout <- Map.get(timeouts, path, []),
          do: {file, if(is_integer(timeout), do: timeout, else: :no_bound)}
    end

    for id <- Map.keys(table) do
      assert id in own,
             "#{id} is in the limit table but is not a ready ID outside the inventory; remove its entry, or " <>
               "for a ready ID outside the inventory, #{evidence}"
    end

    for id <- own do
      limits = declared.(id)

      case table do
        %{^id => %{total_ms: total, limit_ms: limit}} ->
          {file, longest} =
            limits
            |> Enum.filter(&is_integer(elem(&1, 1)))
            |> Enum.max_by(&elem(&1, 1), fn -> {"no test file", 0} end)

          rule = S.own_consumer_rule(longest, total)

          assert limit == rule,
                 "#{id}: the table limit #{limit} ms is not the rule's #{rule} ms from its measured total " <>
                   "#{total} ms and its longest declared limit #{longest} ms (#{file}); #{evidence}"

          assert limit <= S.own_consumer_cap_ms(),
                 "#{id}: its limit #{limit} ms is above the cap of #{S.own_consumer_cap_ms()} ms (its measured " <>
                   "total #{total} ms, its longest declared limit #{longest} ms in #{file}); its suite " <>
                   "must shrink, or, if the totals were measured above the core count, ask the coordinator; " <>
                   evidence

        _ ->
          for {file, value} <- limits do
            assert value != :no_bound,
                   "#{id}: #{file} declares a test without a bound, so only the own-consumer limit bounds it; " <>
                     evidence

            assert value <= S.own_consumer_default_ms(),
                   "#{id}: #{file} declares a test limit of #{value} ms, longer than the default own-consumer " <>
                     "limit of #{S.own_consumer_default_ms()} ms; #{evidence}"
          end
      end
    end
  end
end
