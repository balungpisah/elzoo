# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.Registry do
  @moduledoc "Development-time piece inventory, validation and dependency selection."
  @kinds ~w(owned adapter recipe)
  @dispositions ~w(own adapt reuse defer)
  @grounding ~w(proof type test upstream assumption monitor)
  @faces ~w(telemetry config control)
  @catalogue_file_keys ~w(schema_version entries)
  @providers_file_keys ~w(schema_version providers)
  # The closed key set of a catalogue entry. A ready entry is merged with its manifest, so a key outside this set
  # could add a manifest-owned field (files, providers, applications, install_configuration, ...) that
  # validate_piece!/5 never checks; the Registry refuses it.
  @catalogue_keys ~w(id summary disposition phase status manifest reason coverage)
  @piece_keys ~w(
    schema_version id status kind license coverage contract limits
    dependencies providers applications install_configuration files grounding operations
  )
  @proof_keys ~w(kind file symbol claim)
  @type_keys ~w(kind file symbol claim)
  @file_grounding_keys ~w(kind file claim)
  @assumption_keys ~w(kind claim)
  @upstream_keys ~w(kind provider claim page)
  @supported_operation_keys ~w(status contract evidence)
  @inherited_operation_keys ~w(status contract from)
  @plain_operation_keys ~w(status contract)
  @hex_provider_keys ~w(source package version license runtime compile app override hexdocs system_env)
  @git_provider_keys ~w(source package version license url revision runtime compile app override system_env)
  @platform_provider_keys ~w(source tool version license)

  def load!(root \\ File.cwd!()) do
    root = Path.expand(root)
    index = json!(root, "registry/catalogue.json")
    provider_file = json!(root, "registry/providers.json")
    ensure!(is_map(index), "catalogue file must be an object")
    ensure!(is_map(provider_file), "providers file must be an object")
    version!(index)
    version!(provider_file)
    check_keys!(index, @catalogue_file_keys, "catalogue file")
    check_keys!(provider_file, @providers_file_keys, "providers file")
    providers = Map.fetch!(provider_file, "providers")
    ensure!(is_map(providers), "providers must be an object")
    lock = File.read!(source!(root, "mix.lock"))
    Enum.each(providers, &validate_provider!(root, &1, lock))
    guard = version_guard(root, providers, lock)

    raw_entries = Map.fetch!(index, "entries")
    ensure!(is_list(raw_entries), "catalogue entries must be a list")

    entries =
      Enum.map(raw_entries, fn entry ->
        ensure!(is_map(entry), "catalogue entry must be an object: #{inspect(entry)}")
        id!(entry["id"])

        case Enum.sort(Map.keys(entry) -- @catalogue_keys) do
          [] ->
            :ok

          extra ->
            fail!(
              "catalogue entry #{entry["id"]} has keys outside the catalogue schema: " <>
                Enum.join(extra, ", ")
            )
        end

        if Map.has_key?(entry, "disposition") do
          ensure!(
            entry["disposition"] in @dispositions,
            "invalid catalogue disposition: #{entry["id"]}"
          )
        end

        if manifest = entry["manifest"] do
          piece = json!(root, manifest)
          ensure!(is_map(piece), "piece manifest must be an object: #{manifest}")
          version!(piece)
          ensure!(piece["id"] == entry["id"], "manifest ID mismatch: #{manifest}")

          for {key, value} <- entry,
              Map.has_key?(piece, key),
              do:
                ensure!(
                  piece[key] == value,
                  "catalogue and manifest disagree on #{key}: #{manifest}"
                )

          validate_piece!(root, manifest, piece, providers, guard)
          Map.merge(entry, piece) |> Map.put("directory", Path.dirname(manifest))
        else
          ensure!(entry["status"] in ~w(planned deferred), "invalid planned status: #{entry["id"]}")

          ensure!(
            entry["disposition"] in @dispositions,
            "invalid catalogue disposition: #{entry["id"]}"
          )

          nonempty!(entry["reason"], "planned reason: #{entry["id"]}")
          entry
        end
      end)

    ensure!(length(entries) == length(Enum.uniq_by(entries, & &1["id"])), "duplicate catalogue ID")
    registry = %{root: root, entries: Map.new(entries, &{&1["id"], &1}), providers: providers}

    Enum.each(entries, fn entry ->
      if entry["status"] == "ready", do: select!(registry, [entry["id"]])
    end)

    validate_operational_inheritance!(registry)

    registry
  end

  def select!(registry, ids) when is_list(ids) do
    ensure!(ids != [], "select at least one piece ID")

    {_, order} =
      Enum.reduce(Enum.sort(Enum.uniq(ids)), {MapSet.new(), []}, fn id, acc ->
        visit!(registry, id, [], acc)
      end)

    Enum.map(order, &Map.fetch!(registry.entries, &1))
  end

  @doc """
  Derive the pinned documentation root URL for one provider row from `registry/providers.json`.
  Docs roots are derived from package, version, revision or platform tool — never stored as a
  second hand-kept URL.
  """
  def docs_root(%{
        "source" => "hex",
        "package" => package,
        "version" => version,
        "hexdocs" => false
      }),
      do: "https://hex.pm/packages/#{package}/#{version}"

  def docs_root(%{"source" => "hex", "package" => package, "version" => version}),
    do: "https://hexdocs.pm/#{package}/#{version}/"

  def docs_root(%{"source" => "git", "url" => url, "revision" => revision}),
    do: "#{String.replace_suffix(url, ".git", "")}/tree/#{revision}"

  def docs_root(%{"source" => "platform", "tool" => "elixir", "version" => version}),
    do: "https://hexdocs.pm/elixir/#{version}/"

  def docs_root(%{"source" => "platform", "tool" => "erlang", "version" => version}) do
    major = version |> String.split(".", parts: 2) |> hd()
    "https://www.erlang.org/docs/#{major}/"
  end

  def docs_root(%{"source" => "platform", "tool" => "postgresql", "version" => version}),
    do: "https://www.postgresql.org/docs/#{version}/"

  def docs_root(provider),
    do: fail!("cannot derive documentation root for provider: #{inspect(provider)}")

  @doc """
  Compose the pinned documentation URL for one upstream grounding entry against a loaded registry
  (or directly from a provider map and optional relative page).
  """
  def upstream_url(%{providers: providers}, %{"provider" => id} = claim),
    do: upstream_url(Map.fetch!(providers, id), Map.get(claim, "page"))

  def upstream_url(%{} = provider, nil), do: docs_root(provider)

  def upstream_url(%{"source" => "hex", "hexdocs" => false}, page) when is_binary(page),
    do: fail!("provider has no HexDocs pages: #{inspect(page)}")

  def upstream_url(%{"source" => "git", "url" => url, "revision" => revision}, page)
      when is_binary(page),
      do: "#{String.replace_suffix(url, ".git", "")}/blob/#{revision}/#{page}"

  def upstream_url(%{} = provider, page) when is_binary(page),
    do: docs_root(provider) <> page

  def ledger(registry) do
    rows =
      registry.entries
      |> Map.values()
      |> Enum.sort_by(& &1["id"])
      |> Enum.map(fn entry ->
        if entry["status"] == "ready" do
          evidence =
            entry["grounding"]
            |> Enum.map(& &1["kind"])
            |> Enum.uniq()
            |> Enum.sort()
            |> Enum.join(", ")

          providers =
            Enum.map_join(entry["providers"], ", ", fn id ->
              "#{id} #{registry.providers[id]["version"]}"
            end)

          operations = Enum.map_join(@faces, "; ", &"#{&1}: #{entry["operations"][&1]["status"]}")

          "| [#{entry["id"]}](#{entry["directory"]}/README.md) | ready (subset) | #{entry["kind"]} | #{providers} | #{evidence} | #{operations} | #{cell(entry["contract"])} |"
        else
          "| `#{entry["id"]}` | #{entry["status"]} | #{cell(entry["disposition"])} (planned) | — | none claimed | unassessed | #{cell(entry["reason"])} |"
        end
      end)

    """
    # Piece ledger

    Generated by `mix elzoo.ledger`; edit registry/catalogue.json,
    registry/providers.json or a piece.json, then regenerate. `mix check`
    rejects drift. Ready means the linked narrow contract is usable; it does
    not mean the entire capability family is implemented or universally proven.

    Owned = handwritten Elzoo implementation. Adapter = Elzoo translation around
    upstream behavior. Recipe = direct upstream API usage, with no production
    wrapper. Proof/type/test/upstream/assumption labels apply to individual
    claims in each piece.json. Assumptions are not evidence of correctness.

    Operational applicability is declared in each piece.json: supported here,
    inherited from a named provider/dependency, not_applicable (with reason),
    or planned (not supplied). It does not expose a network endpoint or add
    guarantees beyond the declared Contract. See docs/operational-contracts.md.

    | Piece | Status | Implementation | Direct providers | Grounding kinds | Operational applicability | Contract / remaining gap |
    | --- | --- | --- | --- | --- | --- | --- |
    #{Enum.join(rows, "\n")}
    """
  end

  def source!(root, relative) do
    relative!(relative)
    path = Path.join(root, relative)

    relative
    |> Path.split()
    |> Enum.reduce(root, fn segment, base ->
      next = Path.join(base, segment)

      case File.lstat(next) do
        {:ok, %{type: :symlink}} -> fail!("symlink source is not supported: #{relative}")
        {:ok, _} -> :ok
        {:error, reason} -> fail!("missing source #{relative}: #{reason}")
      end

      next
    end)

    ensure!(File.regular?(path), "not a regular source file: #{relative}")
    path
  end

  def relative!(path) do
    ensure!(
      is_binary(path) and path != "" and Path.type(path) == :relative and
        not String.contains?(path, ["\\", "\0"]) and
        Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."])),
      "unsafe relative path: #{inspect(path)}"
    )

    path
  end

  defp validate_piece!(root, manifest, piece, providers, guard) do
    id = piece["id"]
    directory = Path.dirname(manifest)

    ensure!(
      directory == "pieces/#{id}" and Path.basename(manifest) == "piece.json",
      "noncanonical piece location: #{id}"
    )

    check_keys!(piece, @piece_keys, "piece manifest #{id}")
    ensure!(piece["status"] == "ready", "source manifest must be ready: #{id}")
    ensure!(piece["kind"] in @kinds, "unknown implementation kind: #{id}")
    ensure!(piece["license"] == "Apache-2.0", "missing owned-source license: #{id}")
    ensure!(piece["coverage"] == "subset", "declare the scoped coverage: #{id}")
    nonempty!(piece["contract"], "contract: #{id}")
    ensure!(is_list(piece["limits"]) and piece["limits"] != [], "limits missing: #{id}")
    Enum.each(piece["limits"], &nonempty!(&1, "limit: #{id}"))
    ensure!(is_list(piece["dependencies"]), "dependencies missing: #{id}")
    Enum.each(piece["dependencies"], &id!/1)

    ensure!(
      piece["dependencies"] == Enum.uniq(piece["dependencies"]),
      "duplicate dependencies: #{id}"
    )

    ensure!(is_list(piece["providers"]), "providers missing: #{id}")

    Enum.each(
      piece["providers"],
      &ensure!(Map.has_key?(providers, &1), "unknown provider #{&1}: #{id}")
    )

    ensure!(
      piece["providers"] == Enum.uniq(piece["providers"]),
      "duplicate providers: #{id}"
    )

    applications = Map.get(piece, "applications", [])
    ensure!(is_list(applications), "invalid OTP applications: #{id}")

    Enum.each(applications, fn application ->
      ensure!(
        is_binary(application) and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, application),
        "invalid OTP application: #{id}"
      )
    end)

    ensure!(applications == Enum.uniq(applications), "duplicate OTP applications: #{id}")

    validate_install_configuration!(piece, providers)
    readme = source!(root, "#{directory}/README.md")
    files = piece["files"]

    ensure!(
      is_list(files) and files != [] and length(files) == length(Enum.uniq(files)),
      "files missing or duplicated: #{id}"
    )

    Enum.each(files, fn file ->
      relative!(file)

      ensure!(
        hd(Path.split(file)) in ~w(lib cure test examples),
        "unsupported source role: #{id}/#{file}"
      )

      source!(root, "#{directory}/#{file}")
    end)

    actual =
      ~w(lib cure test examples)
      |> Enum.flat_map(fn role ->
        Path.wildcard(Path.join([root, directory, role, "**", "*"]), match_dot: true)
      end)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, Path.join(root, directory)))

    ensure!(MapSet.new(files) == MapSet.new(actual), "unlisted or missing bundle files: #{id}")
    ensure!(is_list(piece["grounding"]) and piece["grounding"] != [], "grounding missing: #{id}")

    ensure!(
      Enum.any?(piece["grounding"], &(is_map(&1) and &1["kind"] == "test")),
      "executable evidence missing: #{id}"
    )

    Enum.reduce(piece["grounding"], %{}, fn claim, proofs ->
      ensure!(is_map(claim), "grounding entry must be an object: #{id}")
      ensure!(claim["kind"] in @grounding, "invalid grounding kind: #{id}")
      nonempty!(claim["claim"], "grounding claim: #{id}")

      case claim["kind"] do
        "proof" ->
          check_keys!(claim, @proof_keys, "proof grounding in #{id}")
          ensure!(claim["file"] in files, "evidence outside bundle: #{id}")

          ensure!(
            "cure" in piece["providers"] and
              String.starts_with?(claim["file"], "cure/") and
              String.ends_with?(claim["file"], ".cure"),
            "proof evidence must be a compiled Cure source under cure/: #{id}"
          )

        "type" ->
          check_keys!(claim, @type_keys, "type grounding in #{id}")
          ensure!(claim["file"] in files, "evidence outside bundle: #{id}")

          if Map.has_key?(claim, "symbol") do
            nonempty!(claim["symbol"], "type symbol: #{id}")
          end

        "test" ->
          check_keys!(claim, @file_grounding_keys, "test grounding in #{id}")
          ensure!(claim["file"] in files, "evidence outside bundle: #{id}")

          ensure!(
            executable_test_file?(claim["file"]),
            "test evidence must be executable: #{id}"
          )

        "monitor" ->
          check_keys!(claim, @file_grounding_keys, "monitor grounding in #{id}")
          ensure!(claim["file"] in files, "evidence outside bundle: #{id}")

        "upstream" ->
          validate_upstream_claim!(id, piece, providers, claim)

        "assumption" ->
          check_keys!(claim, @assumption_keys, "assumption grounding in #{id}")
      end

      if claim["kind"] == "proof" do
        symbol = claim["symbol"]
        nonempty!(symbol, "proof symbol: #{id}")
        file = claim["file"]
        path = source!(root, "#{directory}/#{file}")

        symbols =
          Map.get_lazy(proofs, file, fn ->
            path |> File.read!() |> equality_declarations()
          end)

        ensure!(
          MapSet.member?(symbols, symbol),
          "missing checked equality proof #{symbol}: #{id}"
        )

        Map.put(proofs, file, symbols)
      else
        proofs
      end
    end)

    validate_operations!(piece)
    validate_version_free!(piece, File.read!(readme), guard)
  end

  defp validate_upstream_claim!(id, piece, providers, claim) do
    check_keys!(claim, @upstream_keys, "upstream grounding in #{id}")
    ensure!(claim["provider"] in piece["providers"], "undeclared upstream provider: #{id}")

    if Map.has_key?(claim, "page") do
      validate_page!(id, Map.fetch!(providers, claim["provider"]), claim["page"])
    end
  end

  defp validate_page!(id, provider, page) do
    ensure!(
      provider["hexdocs"] != false,
      "upstream page not allowed for provider without HexDocs: #{id}"
    )

    ensure!(is_binary(page) and page != "", "invalid upstream page: #{id}")

    ensure!(
      not Regex.match?(~r/[\s\x00-\x1f\x7f]/, page) and
        not String.contains?(page, ["://", "\\"]) and
        not String.starts_with?(page, "/"),
      "invalid upstream page #{inspect(page)}: #{id}"
    )

    {path, fragment} =
      case String.split(page, "#", parts: 2) do
        [p] -> {p, nil}
        [p, f] -> {p, f}
      end

    ensure!(
      not String.contains?(path, "?"),
      "invalid upstream page #{inspect(page)}: #{id}"
    )

    segments = String.split(path, "/")

    ensure!(
      path != "" and
        Regex.match?(~r/\A[A-Za-z0-9._~!$&'()*+,;=:@\/-]+\z/, path) and
        Enum.all?(segments, &(&1 not in ["", ".", ".."])),
      "invalid upstream page path #{inspect(page)}: #{id}"
    )

    ensure!(
      is_nil(fragment) or (fragment != "" and not String.contains?(fragment, "#")),
      "invalid upstream page anchor #{inspect(page)}: #{id}"
    )

    ensure!(
      not Regex.match?(
        ~r/\A(?:v?\d+(?:\.\d+)*\/|v?\d+\.\d+|(?=[0-9a-f]*\d)[0-9a-f]{7,40}(?:\/|\z)|(?:tree|blob|commit|current|doc|docs)(?:\/|\z))/i,
        path
      ),
      "upstream page must not start with a version, revision or doc-root prefix #{inspect(page)}: #{id}"
    )
  end

  @platform_names ~w(elixir otp erlang cure lua postgresql)

  @doc """
  Build the version-free guard from registry/providers.json and mix.lock. Exact provider versions,
  revisions and documentation roots live once in registry/providers.json (exported to LEDGER.md
  and consumer receipts); Piece manifests and READMEs name the provider without copying versions
  or provider documentation URLs.
  """
  def version_guard(root, providers) do
    version_guard(root, providers, File.read!(source!(root, "mix.lock")))
  end

  defp version_guard(_root, providers, lock) do
    locked = Regex.scan(~r/^\s*"([a-z0-9_]+)":/m, lock, capture: :all_but_first) |> List.flatten()

    declared_packages =
      Map.keys(providers) ++ Enum.flat_map(Map.values(providers), &List.wrap(&1["package"]))

    names = (declared_packages ++ @platform_names) |> spellings() |> alternation()

    dependencies =
      (declared_packages ++ locked)
      |> Enum.filter(&Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, &1))
      |> alternation()

    git = for {id, %{"source" => "git"} = provider} <- providers, do: {id, provider}

    git_names =
      git
      |> Enum.flat_map(fn {id, provider} -> [id | List.wrap(provider["package"])] end)
      |> Kernel.++(if Map.has_key?(providers, "lua_source"), do: ["lua"], else: [])
      |> spellings()
      |> alternation()

    git_repos =
      git
      |> Enum.map(fn {_, provider} ->
        provider["url"]
        |> String.replace_suffix(".git", "")
        |> String.replace_prefix("https://", "")
        |> String.replace_prefix("http://", "")
      end)
      |> alternation()

    provider_doc_pattern =
      [
        "hexdocs\\.pm(?:/|\\b)",
        "hex\\.pm(?:/|\\b)",
        "(?:www\\.)?erlang\\.org/docs?(?:/|\\b)",
        "(?:www\\.)?postgresql\\.org/docs(?:/|\\b)",
        if(git_repos != "", do: "(?:#{git_repos})(?:[/?#]|\\b)")
      ]
      |> Enum.filter(& &1)
      |> Enum.join("|")

    revisions =
      git
      |> Enum.flat_map(fn {_, provider} -> List.wrap(provider["revision"]) end)
      |> Enum.flat_map(&[&1, String.slice(&1, 0, 8)])
      |> alternation()

    checksums =
      ~r/"([0-9a-f]{64})"/
      |> Regex.scan(lock, capture: :all_but_first)
      |> List.flatten()
      |> alternation()

    version = "v?\\d+\\.\\d+(?:\\.\\d+)*(?![\\w]|\\.\\d)"
    # A SHA has at least one digit, so an all-letter word such as "effaced" is not one.
    sha = "(?=[0-9a-f]*\\d)[0-9a-f]{7,40}"

    [
      {"provider documentation URL", Regex.compile!(provider_doc_pattern, "i")},
      {"provider version",
       Regex.compile!(
         "(?<![\\w-])(?:\\*\\*|`)?(?:#{names})(?:\\*\\*|`)?(?:\\s+(?:library|package))?(?:\\s*[:\\-/@]\\s*|\\s+\\(?)(?:\\*\\*|`)?#{version}",
         "i"
       )},
      # A name joined to its version ("OTP29.1.2", "Pgvector0.4.2"); a bare integer suffix is no version.
      {"provider version", Regex.compile!("(?<![\\w-])(?:#{names})#{version}", "i")},
      # PostgreSQL versions are often written as a bare 1-2 digit major ("PostgreSQL 19",
      # "PostgreSQL19", "Postgres 19", "PG 19", "pg19"); 5-digit SQLSTATE codes such as
      # "PostgreSQL (25001)" are not matched.
      {"PostgreSQL version",
       ~r{(?<![\w-])(?:\*\*|`)?(?:postgresql|postgres(?!ql|x)|pg)(?:\*\*|`)?(?:\s+(?:server|major|version))?(?:\s*[:\-/@]\s*|\s+\(?|)(?:\*\*|`)?v?[1-9]\d?(?:\.\d+)*(?![\w]|\.\d)}i},
      {"pinned dependency tuple",
       Regex.compile!("\\{:(?:#{dependencies}),\\s*\"(?:==|~>|>=)?\\s*v?\\d+\\.\\d+", "i")},
      git_names != "" &&
        {"provider revision",
         Regex.compile!(
           "(?<![\\w-])(?:\\*\\*|`)?(?:#{git_names})(?:\\*\\*|`)?(?:\\s+(?:commit|revision|fork))*(?:\\s*[:\\-/@]\\s*|\\s+)[(\\[]?(?:\\*\\*|`)?#{sha}(?:\\*\\*|`)?(?![\\w])",
           "i"
         )},
      revisions != "" &&
        {"provider revision", Regex.compile!("(?<!\\w)(?:#{revisions})(?!\\w)", "i")},
      checksums != "" &&
        {"locked package checksum", Regex.compile!("(?<!\\w)(?:#{checksums})(?!\\w)", "i")}
    ]
    |> Enum.filter(& &1)
  end

  defp spellings(names) do
    Enum.flat_map(names, fn name ->
      [name | Enum.map(["", " ", ".", "-"], &String.replace(name, "_", &1))]
    end)
  end

  defp alternation(names) do
    names
    |> Enum.uniq()
    |> Enum.sort_by(&{-String.length(&1), &1})
    |> Enum.map_join("|", &Regex.escape/1)
  end

  @doc """
  Refuse exact provider versions, revisions, or provider documentation URLs in a Piece's contract,
  limits, all grounding claims (and upstream page), operations contracts, or README text outside
  its `## Changes` section. The rule is unconditional: a value equal to today's pin is refused
  too, so no copy can go stale at the next bump.
  """
  def validate_version_free!(piece, readme, guard) do
    id = piece["id"]

    fields =
      [{"contract", piece["contract"]}] ++
        Enum.with_index(piece["limits"], &{"limits[#{&2}]", &1}) ++
        (piece["grounding"]
         |> Enum.with_index()
         |> Enum.flat_map(fn {claim, index} ->
           base = [{"grounding[#{index}].claim", claim["claim"]}]

           if claim["kind"] == "upstream" and is_binary(claim["page"]),
             do: [{"grounding[#{index}].page", claim["page"]} | base],
             else: base
         end)) ++
        Enum.map(
          @faces,
          &{"operations.#{&1}.contract", get_in(piece, ["operations", &1, "contract"])}
        )

    Enum.each(fields, fn {field, text} -> version_free!(id, "piece.json #{field}", text, guard) end)

    readme
    |> String.split("\n")
    |> Enum.map_reduce(false, fn line, changes ->
      changes =
        if String.starts_with?(line, "## "),
          do: Regex.match?(~r/\A## Changes\b/, line),
          else: changes

      {if(changes, do: "", else: line), changes}
    end)
    |> elem(0)
    |> Enum.join("\n")
    |> then(fn text ->
      Enum.each(guard, fn {rule, pattern} ->
        case Regex.run(pattern, text, return: :index) do
          [{start, length} | _] ->
            line = text |> binary_part(0, start) |> String.split("\n") |> length()

            fail!(
              "#{rule} in #{id} README.md line #{line}: #{inspect(binary_part(text, start, length))}; name the provider, its version lives in registry/providers.json"
            )

          nil ->
            :ok
        end
      end)
    end)
  end

  defp version_free!(id, field, text, guard) when is_binary(text) do
    Enum.each(guard, fn {rule, pattern} ->
      case Regex.run(pattern, text) do
        [match | _] ->
          fail!(
            "#{rule} in #{id} #{field}: #{inspect(match)}; name the provider, its version lives in registry/providers.json"
          )

        nil ->
          :ok
      end
    end)
  end

  defp version_free!(_, _, _, _), do: :ok

  @doc """
  Validate the optional `install_configuration` field (ELZ-091): a non-empty list of
  `%{"line" => line, "reason" => reason}` maps. Each line must parse, without evaluation, to one
  literal-only `config :app, key: value, ...` call whose application is the package of one of the
  Piece's own declared providers. Lines are data: nothing here or in the exporter evaluates them.
  """
  def validate_install_configuration!(piece, providers) do
    id = piece["id"]

    case Map.fetch(piece, "install_configuration") do
      :error ->
        :ok

      {:ok, items} ->
        ensure!(
          is_list(items) and items != [],
          "install_configuration must be a non-empty list: #{id}"
        )

        packages =
          piece["providers"]
          |> Enum.map(&get_in(providers, [&1, "package"]))
          |> Enum.filter(&is_binary/1)

        Enum.reduce(items, %{}, fn item, seen ->
          ensure!(
            is_map(item) and Enum.sort(Map.keys(item)) == ["line", "reason"],
            "install_configuration item needs exactly line and reason: #{id}"
          )

          single_line!(item["line"], "install_configuration line: #{id}")
          single_line!(item["reason"], "install_configuration reason: #{id}")

          case configuration_settings(item["line"]) do
            {:ok, {app, settings}} ->
              ensure!(
                Atom.to_string(app) in packages,
                "install_configuration configures #{app}, not a declared provider: #{id}"
              )

              Enum.reduce(settings, seen, fn {key, value}, seen ->
                case Map.fetch(seen, {app, key}) do
                  :error ->
                    Map.put(seen, {app, key}, value)

                  {:ok, ^value} ->
                    seen

                  {:ok, other} ->
                    fail!(
                      "install_configuration disagrees on #{inspect(app)} #{inspect(key)}: " <>
                        "#{inspect(other)} vs #{inspect(value)}: #{id}"
                    )
                end
              end)

            {:error, reason} ->
              fail!("invalid install_configuration line (#{reason}): #{id}")
          end
        end)

        lines = Enum.map(items, & &1["line"])
        ensure!(lines == Enum.uniq(lines), "duplicate install_configuration line: #{id}")
    end
  end

  @doc """
  Read one install configuration line as data: parse it (never evaluate it) and return
  `{:ok, {app, keyword}}` only for a single `config :app, key: literal, ...` call. Accepted literals:
  atoms (booleans and nil included), integers, floats, plain strings and lists of these.
  """
  def configuration_settings(line) when is_binary(line) do
    case Code.string_to_quoted(line) do
      {:ok, {:config, _, [app, settings]}} when is_atom(app) and is_list(settings) ->
        cond do
          settings == [] ->
            {:error, "no settings"}

          not Enum.all?(settings, &match?({key, _} when is_atom(key), &1)) ->
            {:error, "settings must be a keyword list"}

          length(Keyword.keys(settings)) != length(Enum.uniq(Keyword.keys(settings))) ->
            {:error, "duplicate setting"}

          not Enum.all?(settings, fn {_, value} -> literal?(value) end) ->
            {:error, "values must be literals"}

          true ->
            {:ok, {app, settings}}
        end

      {:ok, _} ->
        {:error, "not a single config :app, key: value call"}

      {:error, _} ->
        {:error, "does not parse"}
    end
  end

  def configuration_settings(_), do: {:error, "not a string"}

  defp literal?(value) when is_atom(value) or is_number(value) or is_binary(value), do: true
  defp literal?(value) when is_list(value), do: Enum.all?(value, &literal?/1)
  defp literal?(_), do: false

  defp single_line!(value, name) do
    nonempty!(value, name)
    ensure!(not String.contains?(value, ["\n", "\r"]), "single line required: #{name}")
  end

  defp validate_operations!(piece) do
    operations = piece["operations"]
    id = piece["id"]

    ensure!(
      is_map(operations) and Enum.sort(Map.keys(operations)) == Enum.sort(@faces),
      "declare telemetry/config/control applicability: #{id}"
    )

    for face <- @faces do
      entry = operations[face]

      ensure!(
        is_map(entry) and entry["status"] in ~w(supported inherited not_applicable planned),
        "invalid #{face} applicability: #{id}"
      )

      if entry["status"] != "inherited" do
        ensure!(!Map.has_key?(entry, "from"), "unexpected #{face} inheritance: #{id}")
      end

      allowed_keys =
        case entry["status"] do
          "supported" -> @supported_operation_keys
          "inherited" -> @inherited_operation_keys
          _ -> @plain_operation_keys
        end

      check_keys!(entry, allowed_keys, "operations.#{face} in #{id}")
      nonempty!(entry["contract"], "#{face} contract/reason: #{id}")

      if entry["status"] == "supported" do
        evidence = entry["evidence"]
        ensure!(is_list(evidence) and evidence != [], "missing #{face} test evidence: #{id}")
        ensure!(evidence == Enum.uniq(evidence), "duplicate #{face} test evidence: #{id}")

        Enum.each(evidence, fn file ->
          ensure!(
            file in piece["files"] and is_binary(file) and
              executable_test_file?(file) and
              Enum.any?(piece["grounding"], &(&1["kind"] == "test" and &1["file"] == file)),
            "invalid #{face} test evidence: #{id}"
          )
        end)
      end

      if entry["status"] == "inherited" do
        ensure!(
          entry["from"] in (piece["providers"] ++ piece["dependencies"]),
          "undeclared #{face} inheritance: #{id}"
        )
      end
    end
  end

  defp executable_test_file?(file) when is_binary(file) do
    String.starts_with?(file, "test/") and String.ends_with?(file, "_test.exs") and
      Path.basename(file) != "test_helper.exs"
  end

  defp executable_test_file?(_), do: false

  defp validate_operational_inheritance!(registry) do
    Enum.each(registry.entries, fn {id, entry} ->
      if entry["status"] == "ready" do
        for face <- @faces do
          case entry["operations"][face] do
            %{"status" => "inherited", "from" => from} ->
              verify_inherited_face!(registry, id, face, from, MapSet.new([id]))

            _ ->
              :ok
          end
        end
      end
    end)
  end

  defp verify_inherited_face!(registry, origin, face, from, seen) do
    cond do
      Map.has_key?(registry.providers, from) and not Map.has_key?(registry.entries, from) ->
        :ok

      MapSet.member?(seen, from) ->
        fail!("operational #{face} inheritance cycle: #{origin} -> #{from}")

      true ->
        target = Map.get(registry.entries, from)

        ensure!(
          is_map(target) and target["status"] == "ready",
          "invalid #{face} inheritance target #{from}: #{origin}"
        )

        case target["operations"][face] do
          %{"status" => "supported"} ->
            :ok

          %{"status" => "inherited", "from" => next} ->
            verify_inherited_face!(registry, origin, face, next, MapSet.put(seen, from))

          %{"status" => status} ->
            fail!("unsupplied #{face} inheritance from #{from} (#{status}): #{origin}")

          _ ->
            fail!("invalid #{face} inheritance target #{from}: #{origin}")
        end
    end
  end

  # Parse declarations with the pinned Cure parser. Comments and string literals
  # must not count as definitions. Compilation still owns type/proof checking;
  # this only connects a metadata claim to its actual equality declaration.
  defp equality_declarations(source) do
    with {:ok, tokens} <- Cure.Compiler.Lexer.tokenize(source, emit_events: false),
         {:ok, ast} <- Cure.Compiler.Parser.parse(tokens, emit_events: false) do
      ast
      |> declarations()
      |> Enum.filter(fn meta ->
        case meta[:return_type] do
          {:function_call, type_meta, [_, _, _]} -> type_meta[:name] == "Equivalent"
          _ -> false
        end
      end)
      |> MapSet.new(& &1[:name])
    else
      _ -> MapSet.new()
    end
  end

  defp declarations({:function_def, meta, _}), do: [meta]

  defp declarations({kind, _, children}) when kind in [:block, :container],
    do: Enum.flat_map(children, &declarations/1)

  defp declarations(_), do: []

  @doc false
  def validate_provider!(root, entry) do
    validate_provider!(root, entry, File.read!(source!(root, "mix.lock")))
  end

  defp validate_provider!(root, {id, provider}, lock) do
    ensure!(Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, id), "invalid provider ID")
    ensure!(is_map(provider), "provider must be an object: #{id}")
    nonempty!(provider["version"], "provider version: #{id}")
    nonempty!(provider["license"], "provider license: #{id}")

    ensure!(
      not Map.has_key?(provider, "reference"),
      "provider reference must be derived, not declared: #{id}"
    )

    if Map.has_key?(provider, "hexdocs") do
      ensure!(is_boolean(provider["hexdocs"]), "provider hexdocs: #{id}")
      ensure!(provider["source"] == "hex", "provider hexdocs only applies to hex providers: #{id}")
    end

    allowed_keys =
      case provider["source"] do
        "hex" -> @hex_provider_keys
        "git" -> @git_provider_keys
        "platform" -> @platform_provider_keys
        _ -> fail!("invalid provider source: #{id}")
      end

    check_keys!(provider, allowed_keys, "provider #{id}")

    for option <- ~w(runtime compile app override hexdocs) do
      ensure!(
        not Map.has_key?(provider, option) or is_boolean(provider[option]),
        "provider #{option}: #{id}"
      )
    end

    if Map.has_key?(provider, "system_env") do
      env = provider["system_env"]

      ensure!(
        is_map(env) and
          Enum.all?(env, fn {k, v} ->
            is_binary(k) and Regex.match?(~r/\A[A-Z_][A-Z0-9_]*\z/, k) and is_binary(v)
          end),
        "provider system_env: #{id}"
      )
    end

    package = provider["package"]

    case provider["source"] do
      "hex" ->
        ensure!(
          is_binary(package) and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, package),
          "invalid package: #{id}"
        )

        pattern = ~r/"#{Regex.escape(package)}":\s*\{:hex,\s*:#{Regex.escape(package)},\s*"([^"]+)"/

        ensure!(
          Regex.run(pattern, lock, capture: :all_but_first) == [provider["version"]],
          "provider lock mismatch: #{id}"
        )

      "git" ->
        ensure!(
          is_binary(package) and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, package),
          "invalid package: #{id}"
        )

        ensure!(
          is_binary(provider["url"]) and String.starts_with?(provider["url"], "https://"),
          "invalid git url: #{id}"
        )

        ensure!(
          Regex.match?(~r/\A[0-9a-f]{40}\z/, provider["revision"] || ""),
          "git pin missing: #{id}"
        )

        pattern = ~r/"#{Regex.escape(package)}":\s*\{:git,\s*"([^"]+)",\s*"([^"]+)"/

        ensure!(
          Regex.run(pattern, lock, capture: :all_but_first) == [
            provider["url"],
            provider["revision"]
          ],
          "provider lock mismatch: #{id}"
        )

      "platform" ->
        case provider["tool"] do
          tool when tool in ~w(elixir erlang) ->
            ensure!(
              Regex.match?(~r/\A\d+(?:\.\d+)*\z/, provider["version"]),
              "invalid platform version: #{id}"
            )

            pins = File.read!(source!(root, ".tool-versions"))

            ensure!(
              Regex.match?(~r/^#{tool} #{Regex.escape(provider["version"])}(?:-otp-\d+)?$/m, pins),
              "platform pin mismatch: #{id}"
            )

          "postgresql" ->
            ensure!(
              Regex.match?(~r/\A[1-9]\d?\z/, provider["version"]),
              "invalid postgresql major version: #{id}"
            )

            ensure!(
              match?({:ok, _}, Application.ensure_all_started(:yaml_elixir)),
              "cannot start yaml_elixir to verify .github/workflows/symbolic-check.yml: #{id}"
            )

            workflow = File.read!(source!(root, ".github/workflows/symbolic-check.yml"))

            parsed =
              case YamlElixir.read_from_string(workflow) do
                {:ok, %{} = doc} -> doc
                _ -> fail!("cannot parse .github/workflows/symbolic-check.yml: #{id}")
              end

            images =
              case parsed["jobs"] do
                %{} = jobs ->
                  Enum.flat_map(jobs, fn
                    {_, %{"services" => %{} = services}} ->
                      for {svc_name, %{"image" => image}} <- services,
                          is_binary(image) and
                            (svc_name == "postgres" or
                               Regex.match?(
                                 ~r/\A(?:[^\/]+\/)*(?:pgvector\/pgvector:|postgres(?::|@|\z))/,
                                 image
                               )),
                          do: image

                    _ ->
                      []
                  end)

                _ ->
                  []
              end

            ensure!(
              images != [],
              "no PostgreSQL service images in .github/workflows/symbolic-check.yml: #{id}"
            )

            major = Regex.escape(provider["version"])

            expected =
              ~r/\A(?:[^\/]+\/)*(?:pgvector\/pgvector:[^\s]*-pg#{major}(?:-|@|\z)|postgres:#{major}(?:-|\.|@|\z))/

            ensure!(
              Enum.all?(images, &Regex.match?(expected, &1)),
              "postgresql pin mismatch with .github/workflows/symbolic-check.yml: #{id}"
            )

          _ ->
            fail!("invalid platform: #{id}")
        end
    end
  end

  defp visit!(registry, id, active, {seen, order}) do
    ensure!(id not in active, "piece dependency cycle: #{Enum.join([id | active], " -> ")}")
    entry = Map.get(registry.entries, id) || fail!("unknown piece dependency: #{id}")
    ensure!(entry["status"] == "ready", "piece is #{entry["status"]}, not consumable: #{id}")

    if MapSet.member?(seen, id) do
      {seen, order}
    else
      {seen, order} =
        Enum.reduce(entry["dependencies"], {seen, order}, fn dependency, acc ->
          visit!(registry, dependency, [id | active], acc)
        end)

      {MapSet.put(seen, id), order ++ [id]}
    end
  end

  defp check_keys!(map, allowed, context) do
    case Enum.sort(Map.keys(map) -- allowed) do
      [] -> :ok
      extra -> fail!("#{context} has unsupported keys: " <> Enum.join(extra, ", "))
    end
  end

  defp json!(root, file), do: root |> source!(file) |> File.read!() |> Jason.decode!()
  defp version!(data), do: ensure!(data["schema_version"] == 1, "unsupported registry schema")

  defp id!(id),
    do:
      ensure!(
        is_binary(id) and Regex.match?(~r/\A[a-z][a-z0-9-]*\/[a-z][a-z0-9-]*\z/, id),
        "invalid piece ID: #{inspect(id)}"
      )

  defp nonempty!(value, name),
    do: ensure!(is_binary(value) and String.trim(value) != "", "missing #{name}")

  defp ensure!(true, _), do: :ok
  defp ensure!(_, message), do: fail!(message)
  defp fail!(message), do: raise(ArgumentError, message)

  defp cell(text) do
    text |> String.replace("|", "\\|") |> String.replace("\r", " ") |> String.replace("\n", " ")
  end
end
