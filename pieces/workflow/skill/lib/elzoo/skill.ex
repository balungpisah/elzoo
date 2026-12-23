defmodule Elzoo.Skill do
  @moduledoc """
  Pure reader of a skill folder that the caller gives as data.

  `read/4` turns a map of relative paths to file bytes into the skill entry of a
  recipe package and the other files of the folder. It reads no file system,
  runs the YAML reader in a heap-capped worker under a guard with a time limit
  (the README states what `read/4` waits for) and checks nothing of the entry
  that `Elzoo.RecipePackage` checks. `sources/3` gives the tool-registry
  sources of the skills of a checked package and the host descriptors of the tools that they declare, and `load/4`
  and `read_file/3` answer one call of each of its tools.
  Refusals are fixed atoms that hold no path, file byte, frontmatter value or
  body.
  """

  alias Elzoo.{RecipePackage, UntrustedContent}

  @max_files 256
  @max_file_bytes 1_048_576
  @max_folder_bytes 8_388_608
  @max_path_bytes 1_024
  @max_frontmatter_bytes 16_384
  @max_parse_heap_words 1_048_576
  @max_parse_ms 5_000

  @type reason ::
          :invalid_input
          | :invalid_path
          | :folder_too_large
          | :missing_skill_md
          | :invalid_utf8
          | :missing_frontmatter
          | :frontmatter_too_large
          | :frontmatter_too_complex
          | :invalid_yaml
          | :not_a_map
          | :tab_indentation
          | :yaml_alias
          | :duplicate_key
          | :empty_body

  @type call_reason ::
          :invalid_input
          | :no_skills
          | :invalid_arguments
          | :unknown_skill
          | :unknown_file
          | :empty_body
          | :file_too_large
          | :undescribed_tool

  @doc """
  Reads the skill folder `files` (relative path to bytes) of the skill `name`.

  `version` and `tools` are what the caller declares for the skill. Gives
  `{:ok, %{entry: entry, files: rest}}`, where `entry` has the members `"name"`,
  `"version"`, `"tools"`, `"frontmatter"` and `"body"` and `rest` is `files`
  without `"SKILL.md"`, or `{:error, reason}`. The first failing check, in the
  order of the Contract, is the result.
  """
  @spec read(term(), term(), term(), term()) ::
          {:ok,
           %{entry: %{optional(String.t()) => term()}, files: %{optional(binary()) => binary()}}}
          | {:error, reason()}
  def read(name, version, tools, files) do
    with :ok <- check_input(name, version, tools, files),
         :ok <- check_paths(files),
         :ok <- check_bounds(files),
         {:ok, skill_md} <- fetch_skill_md(files),
         :ok <- check_utf8(skill_md),
         {:ok, frontmatter, body} <- split(skill_md),
         :ok <- check_frontmatter_size(frontmatter),
         {:ok, text} <- scan(frontmatter),
         :ok <- check_not_blank(text),
         {:ok, map} <- parse(text),
         :ok <- check_body(body) do
      entry = %{
        "name" => name,
        "version" => version,
        "tools" => tools,
        "frontmatter" => map,
        "body" => body
      }

      {:ok, %{entry: entry, files: Map.delete(files, "SKILL.md")}}
    end
  end

  @doc """
  The tool-registry sources for the skills of the checked `package`.

  Gives `{:ok, sources}`. The first source is of kind `pinned_skill`, with the
  tools `load_skill` and `read_skill_file`; the description of each skill is in
  the input schema of `load_skill`, and it names no tool of a skill and no
  `allowed-tools` text. Then, for the skill at 1-based position `k` that declares
  at least one tool, in package order, comes one source `id <> "-" <> k` of kind
  `other`, callable `adapter`, with no tool: the load of the skill fills it.

  `descriptors` are the tool descriptors that the host gives; the package says
  only which tools a skill brings. The first failing check is the result:
  `id` is 1 to 32 bytes of `[a-zA-Z0-9_-]`, else `{:error, :invalid_input}`; a
  package with no skill is `{:error, :no_skills}`; `descriptors` is a proper list
  of maps that are not structs, else `:invalid_input`; the longest source id is
  at most 32 bytes, else `:invalid_input`; each declared tool has exactly one
  descriptor with that `"name"`, in the order of the skills and their tools: none
  is `:undescribed_tool`, two or more are `:invalid_input`. A descriptor that no
  skill declares is ignored, and no other part of a descriptor is checked here.
  """
  @spec sources(term(), term(), term()) ::
          {:ok, [%{optional(String.t()) => term()}]}
          | {:error, :invalid_input | :no_skills | :undescribed_tool}
  def sources(id, package, descriptors) do
    with :ok <- check_id(id),
         {:ok, skills} <- skills(package),
         :ok <- check_descriptors(descriptors),
         :ok <- check_source_ids(id, skills),
         :ok <- check_described(skills, descriptors) do
      per_skill =
        for {skill, k} <- Enum.with_index(skills, 1), skill["tools"] != [] do
          %{"id" => source_id(id, k), "kind" => "other", "callable" => "adapter", "tools" => []}
        end

      {:ok, [pinned_source(id, skills) | per_skill]}
    end
  end

  defp pinned_source(id, skills) do
    names = Enum.map(skills, & &1["name"])

    listing =
      Enum.map_join(skills, "\n", &(&1["name"] <> ": " <> &1["frontmatter"]["description"]))

    load = %{
      "trust" => "untrusted",
      "name" => "load_skill",
      "description" => "Load the instructions of one skill by its name.",
      "annotations" => nil,
      "input_schema" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "enum" => names, "description" => listing}
        },
        "required" => ["name"],
        "additionalProperties" => false
      }
    }

    read_file = %{
      "trust" => "untrusted",
      "name" => "read_skill_file",
      "description" => "Read one file of a skill by its relative path.",
      "annotations" => nil,
      "input_schema" => %{
        "type" => "object",
        "properties" => %{
          "skill" => %{"type" => "string", "enum" => names},
          "path" => %{"type" => "string", "minLength" => 1}
        },
        "required" => ["skill", "path"],
        "additionalProperties" => false
      }
    }

    %{
      "id" => id,
      "kind" => "pinned_skill",
      "callable" => "adapter",
      "tools" => [load, read_file]
    }
  end

  @doc """
  Answers one call of `load_skill` over the checked `package`.

  `id` and `descriptors` are the operands of `sources/3`. `arguments` is the
  `arguments` member of the tool call. Gives the payload of a completed outcome
  that carries a declaration with the body of the skill, byte for byte, and a
  listing: for a skill that declares tools, the source `id <> "-" <> k` of the
  skill and the one descriptor of each declared tool, in the order of the
  skill's `tools` and as the host gave it; for a skill with no tool, no listing.
  Otherwise `{:error, reason}`, the first failing check being the result:
  `:invalid_input` for the `id`, the `descriptors` or the source id bound, as in
  `sources/3`; then `:invalid_arguments`, `:unknown_skill` or `:empty_body`; then,
  for the asked skill only, `:undescribed_tool` or `:invalid_input`.
  """
  @spec load(term(), term(), term(), term()) ::
          {:ok, %{optional(String.t()) => term()}}
          | {:error,
             :invalid_input
             | :invalid_arguments
             | :unknown_skill
             | :empty_body
             | :undescribed_tool}
  def load(id, package, descriptors, arguments) do
    with :ok <- check_id(id),
         :ok <- check_descriptors(descriptors),
         :ok <- check_source_ids(id, package_skills(package)),
         {:ok, name} <- load_arguments(arguments),
         {:ok, skill, k} <- find_skill(package, name),
         :ok <- if(skill["body"] == "", do: {:error, :empty_body}, else: :ok),
         {:ok, tools} <- describe(skill, descriptors) do
      listing =
        if tools == [], do: nil, else: %{"source" => source_id(id, k), "tools" => tools}

      {:ok,
       %{
         "declaration" => %{
           "skill" => %{"name" => name, "instructions" => skill["body"]},
           "listing" => listing
         }
       }}
    end
  end

  @doc """
  Answers one call of `read_skill_file` over the checked `package`.

  `files` maps a skill name to the `files` value that `read/4` gave for that
  skill. Gives a tool result with the bytes of the file as marked content, or
  `{:error, reason}`; the checks are in the order of the Contract.
  """
  @spec read_file(term(), term(), term()) ::
          {:ok, %{optional(String.t()) => term()}} | {:error, call_reason()}
  def read_file(package, files, arguments) do
    with {:ok, skill, path} <- file_arguments(arguments),
         {:ok, _skill, _k} <- find_skill(package, skill),
         :ok <- if(path == "SKILL.md", do: {:error, :unknown_file}, else: :ok),
         {:ok, bytes} <- fetch_file(files, skill, path),
         :ok <- if(byte_size(bytes) > @max_file_bytes, do: {:error, :file_too_large}, else: :ok) do
      {media_type, encoding, text} =
        if String.valid?(bytes),
          do: {"text/plain", "utf8", bytes},
          else: {"application/octet-stream", "base64", Base.encode64(bytes)}

      {:ok, marked} =
        UntrustedContent.decode(%{
          "schema_id" => "elzoo.untrusted-content.marked",
          "schema_version" => 1,
          "sources" => ["skill:" <> skill],
          "trust" => "untrusted",
          "max_bytes" => max(1, byte_size(text)),
          "content" => text
        })

      {:ok,
       %{
         "content" => UntrustedContent.encode(marked),
         "media_type" => media_type,
         "encoding" => encoding
       }}
    end
  end

  defp check_id(id) when is_binary(id) do
    if Regex.match?(~r/\A[a-zA-Z0-9_-]{1,32}\z/, id), do: :ok, else: {:error, :invalid_input}
  end

  defp check_id(_id), do: {:error, :invalid_input}

  defp package_skills(package), do: RecipePackage.encode(package)["skills"]

  defp skills(package) do
    case package_skills(package) do
      [_ | _] = skills -> {:ok, skills}
      _other -> {:error, :no_skills}
    end
  end

  defp find_skill(package, name) do
    case package
         |> package_skills()
         |> Enum.with_index(1)
         |> Enum.find(&(elem(&1, 0)["name"] == name)) do
      nil -> {:error, :unknown_skill}
      {skill, k} -> {:ok, skill, k}
    end
  end

  defp source_id(id, k), do: id <> "-" <> Integer.to_string(k)

  defp check_descriptors(descriptors),
    do: if(descriptor_list?(descriptors), do: :ok, else: {:error, :invalid_input})

  defp descriptor_list?([]), do: true

  defp descriptor_list?([descriptor | rest]) when is_map(descriptor) and not is_struct(descriptor),
    do: descriptor_list?(rest)

  defp descriptor_list?(_other), do: false

  # The longest source id is that of the last skill that declares a tool.
  defp check_source_ids(id, skills) do
    last =
      skills
      |> Enum.with_index(1)
      |> Enum.filter(fn {skill, _k} -> skill["tools"] != [] end)
      |> List.last()

    case last do
      nil ->
        :ok

      {_skill, k} ->
        if byte_size(source_id(id, k)) <= 32, do: :ok, else: {:error, :invalid_input}
    end
  end

  defp check_described(skills, descriptors) do
    Enum.reduce_while(skills, :ok, fn skill, :ok ->
      case describe(skill, descriptors) do
        {:ok, _tools} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # The one descriptor of each tool that the skill declares, in the order of the
  # skill's `tools`; the first identity with none or with several is the result.
  defp describe(skill, descriptors) do
    Enum.reduce_while(skill["tools"], {:ok, []}, fn identity, {:ok, found} ->
      case Enum.filter(descriptors, &(Map.get(&1, "name") == identity)) do
        [descriptor] -> {:cont, {:ok, [descriptor | found]}}
        [] -> {:halt, {:error, :undescribed_tool}}
        _several -> {:halt, {:error, :invalid_input}}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.reverse(found)}
      error -> error
    end
  end

  defp load_arguments(%{"name" => name} = arguments)
       when map_size(arguments) == 1 and is_binary(name),
       do: {:ok, name}

  defp load_arguments(_arguments), do: {:error, :invalid_arguments}

  defp file_arguments(%{"skill" => skill, "path" => path} = arguments)
       when map_size(arguments) == 2 and is_binary(skill) and is_binary(path),
       do: {:ok, skill, path}

  defp file_arguments(_arguments), do: {:error, :invalid_arguments}

  defp fetch_file(files, _skill, _path) when not is_map(files) or is_struct(files),
    do: {:error, :invalid_input}

  defp fetch_file(files, skill, path) do
    with {:ok, folder} <- Map.fetch(files, skill) |> found(),
         true <- (is_map(folder) and not is_struct(folder)) || {:error, :invalid_input},
         {:ok, bytes} <- Map.fetch(folder, path) |> found() do
      if is_binary(bytes), do: {:ok, bytes}, else: {:error, :invalid_input}
    end
  end

  defp found({:ok, _value} = found), do: found
  defp found(:error), do: {:error, :unknown_file}

  defp check_input(name, version, tools, files)
       when is_binary(name) and is_binary(version) and is_list(tools) and is_map(files) and
              not is_struct(files) do
    if not List.improper?(tools) and
         Enum.all?(files, fn {path, bytes} -> is_binary(path) and is_binary(bytes) end) do
      :ok
    else
      {:error, :invalid_input}
    end
  end

  defp check_input(_name, _version, _tools, _files), do: {:error, :invalid_input}

  defp check_paths(files) do
    if Enum.all?(files, fn {path, _bytes} -> valid_path?(path) end) do
      :ok
    else
      {:error, :invalid_path}
    end
  end

  defp valid_path?(path) do
    byte_size(path) in 1..@max_path_bytes and String.valid?(path) and
      not String.contains?(path, [<<0>>, "\\"]) and
      not Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."]))
  end

  defp check_bounds(files) do
    sizes = Enum.map(files, fn {_path, bytes} -> byte_size(bytes) end)

    if map_size(files) > @max_files or Enum.any?(sizes, &(&1 > @max_file_bytes)) or
         Enum.sum(sizes) > @max_folder_bytes do
      {:error, :folder_too_large}
    else
      :ok
    end
  end

  defp fetch_skill_md(%{"SKILL.md" => skill_md}), do: {:ok, skill_md}
  defp fetch_skill_md(_files), do: {:error, :missing_skill_md}

  defp check_utf8(skill_md) do
    if String.valid?(skill_md), do: :ok, else: {:error, :invalid_utf8}
  end

  defp split("---\n" <> rest), do: find_closing(rest, rest, 0)
  defp split("---\r\n" <> rest), do: find_closing(rest, rest, 0)
  defp split(_skill_md), do: {:error, :missing_frontmatter}

  defp find_closing(all, rest, offset) do
    case :binary.split(rest, "\n") do
      [line, remaining] ->
        if line in ["---", "---\r"] do
          {:ok, binary_part(all, 0, offset), remaining}
        else
          find_closing(all, remaining, offset + byte_size(line) + 1)
        end

      ["---"] ->
        {:ok, binary_part(all, 0, offset), ""}

      _other ->
        {:error, :missing_frontmatter}
    end
  end

  defp check_frontmatter_size(frontmatter) do
    if byte_size(frontmatter) > @max_frontmatter_bytes do
      {:error, :frontmatter_too_large}
    else
      :ok
    end
  end

  # The scan finds the places where a YAML node can begin; it is not a YAML
  # reader. Pass 1 makes the text `T`, pass 2 looks at every line for a
  # document marker, pass 3 reads the lines in order. The first refusal ends it.
  defp scan(frontmatter) do
    text = String.replace(frontmatter, "\r\n", "\n")
    lines = String.split(text, "\n")

    cond do
      String.contains?(text, "\r") -> {:error, :invalid_yaml}
      Enum.any?(lines, &document_marker?/1) -> {:error, :not_a_map}
      true -> scan_lines(lines, nil, MapSet.new(), text)
    end
  end

  defp document_marker?(line) do
    line in ["---", "..."] or String.starts_with?(line, ["--- ", "---\t", "... ", "...\t"])
  end

  # `region` is nil, `{:block, opening_column}` or `{:flow, opening_column,
  # state}`; `seen` holds the top-level keys of the earlier lines.
  defp scan_lines([], _region, _seen, text), do: {:ok, text}

  defp scan_lines([line | lines], region, seen, text) do
    {indent, rest} = drop_spaces(line)

    if region_line?(region, indent, rest) do
      with {:ok, region} <- scan_region_line(region, line),
           do: scan_lines(lines, region, seen, text)
    else
      case scan_line(indent, rest, seen) do
        {:ok, region, seen} -> scan_lines(lines, region, seen, text)
        {:error, _reason} = error -> error
      end
    end
  end

  defp region_line?(nil, _indent, _rest), do: false
  defp region_line?({:block, column}, indent, rest), do: blank?(rest) or indent > column

  # An open flow collection goes on at any indentation, as the reader allows.
  defp region_line?({:flow, column, {_last, _quote, depth}}, indent, rest),
    do: depth > 0 or blank?(rest) or indent > column or comment?(rest)

  # Block text is not scanned. A flow region is scanned by `flow_line/2`, which
  # carries its state from line to line.
  defp scan_region_line({:block, _column} = region, _line), do: {:ok, region}

  defp scan_region_line({:flow, column, state}, line) do
    with {:ok, state} <- flow_line(line, state), do: {:ok, {:flow, column, state}}
  end

  # The scan of the text of a flow region, outside quoted text. `state` is
  # `{last, quote, depth}`: `last` is `:start` after `{`, `[`, `,`, `:`, a
  # comment or the end of a tag (a token can start here, after any blanks and
  # line breaks), `:close` after `]` or `}` (a `&` or `*` can start a token
  # here, a `?` cannot), `:quoted` after a closing quote (only blanks, a
  # comment, `,`, `:`, `]` or `}` may follow; any other byte is `invalid_yaml`)
  # and `:other` after anything else; `quote` is nil, `:single` or `:double`;
  # `depth` is the number of open `[` and `{`. A `?` at a token start that a
  # space, a tab or the line end follows is the explicit-key indicator and is
  # `invalid_yaml`, before every alias of the line. A `&` or `*` at a token
  # start (`:start` or `:close`), and a `<<` anywhere, is `yaml_alias`; so is an
  # escape of double-quoted text that decodes to `<` (see `lt_escape?/1`).
  defp flow_line(line, state) do
    case flow_bytes(line, state, true, String.contains?(line, "<<")) do
      {:ok, state, false} -> {:ok, state}
      {:ok, _state, true} -> {:error, :yaml_alias}
      {:error, _reason} = error -> error
    end
  end

  defp flow_bytes("", state, _blank, alias?), do: {:ok, state, alias?}

  defp flow_bytes(<<"''", rest::binary>>, {_last, :single, _depth} = state, _blank, alias?),
    do: flow_bytes(rest, state, false, alias?)

  defp flow_bytes(<<"'", rest::binary>>, {_last, :single, depth}, _blank, alias?),
    do: flow_bytes(rest, {:quoted, nil, depth}, false, alias?)

  defp flow_bytes(
         <<"\\", _, rest::binary>> = text,
         {_last, :double, _depth} = state,
         _blank,
         alias?
       ),
       do: flow_bytes(rest, state, false, alias? or lt_escape?(text))

  defp flow_bytes(<<"\"", rest::binary>>, {_last, :double, depth}, _blank, alias?),
    do: flow_bytes(rest, {:quoted, nil, depth}, false, alias?)

  defp flow_bytes(<<_, rest::binary>>, {_last, quote, _depth} = state, _blank, alias?)
       when quote != nil,
       do: flow_bytes(rest, state, false, alias?)

  defp flow_bytes(<<c, rest::binary>>, state, _blank, alias?) when c in [?\s, ?\t],
    do: flow_bytes(rest, state, true, alias?)

  # A comment ends the token: the next byte that is not blank starts a new one.
  defp flow_bytes(<<"#", _::binary>>, {_last, quote, depth}, true, alias?),
    do: {:ok, {:start, quote, depth}, alias?}

  # After a closing quote only `,`, `:`, `]`, `}`, blanks and a comment follow.
  defp flow_bytes(<<c, _::binary>>, {:quoted, _quote, _depth}, _blank, _alias?)
       when c not in [?,, ?:, ?], ?}],
       do: {:error, :invalid_yaml}

  defp flow_bytes(<<"?", c, _::binary>>, {:start, _quote, _depth}, _blank, _alias?)
       when c in [?\s, ?\t],
       do: {:error, :invalid_yaml}

  defp flow_bytes("?", {:start, _quote, _depth}, _blank, _alias?), do: {:error, :invalid_yaml}

  defp flow_bytes(<<c, rest::binary>>, {_last, _quote, depth}, _blank, alias?)
       when c in [?{, ?[],
       do: flow_bytes(rest, {:start, nil, depth + 1}, false, alias?)

  defp flow_bytes(<<c, rest::binary>>, {_last, _quote, depth}, _blank, alias?)
       when c in [?,, ?:],
       do: flow_bytes(rest, {:start, nil, depth}, false, alias?)

  defp flow_bytes(<<c, rest::binary>>, {_last, _quote, depth}, _blank, alias?)
       when c in [?}, ?]],
       do: flow_bytes(rest, {:close, nil, max(depth - 1, 0)}, false, alias?)

  defp flow_bytes(<<c, rest::binary>>, {last, _quote, depth}, _blank, _alias?)
       when last in [:start, :close] and c in [?&, ?*],
       do: flow_bytes(rest, {:other, nil, depth}, false, true)

  defp flow_bytes(<<"'", rest::binary>>, {:start, _quote, depth}, _blank, alias?),
    do: flow_bytes(rest, {:other, :single, depth}, false, alias?)

  defp flow_bytes(<<"\"", rest::binary>>, {:start, _quote, depth}, _blank, alias?),
    do: flow_bytes(rest, {:other, :double, depth}, false, alias?)

  defp flow_bytes(<<"!<", rest::binary>>, {:start, _quote, _depth} = state, _blank, alias?) do
    case :binary.split(rest, ">") do
      [_tag, more] -> flow_bytes(more, state, false, alias?)
      [_tag] -> {:error, :invalid_yaml}
    end
  end

  defp flow_bytes(<<"!", rest::binary>>, {:start, _quote, _depth} = state, _blank, alias?),
    do: flow_bytes(drop_tag(rest), state, false, alias?)

  defp flow_bytes(<<_, rest::binary>>, {_last, _quote, depth}, _blank, alias?),
    do: flow_bytes(rest, {:other, nil, depth}, false, alias?)

  # The rest of the text after the end of a tag: a tag ends at a space, a tab,
  # the line end or one of `,`, `[`, `]`, `{`, `}`.
  defp drop_tag(<<c, _::binary>> = rest) when c in [?\s, ?\t, ?,, ?[, ?], ?{, ?}], do: rest
  defp drop_tag(<<_, rest::binary>>), do: drop_tag(rest)
  defp drop_tag(""), do: ""

  defp scan_line(indent, rest, seen) do
    cond do
      blank?(rest) or comment?(rest) ->
        {:ok, nil, seen}

      String.starts_with?(rest, "\t") ->
        {:error, :tab_indentation}

      true ->
        {text, column, indicator} = drop_indicators(rest, indent, nil)
        # A node text with no key and no indicator opens its region at the
        # column of the node text itself, which is `indent`: the line is the
        # key's own line.
        scan_node(text, column, indicator || indent, indent == 0 and indicator == nil, seen)
    end
  end

  defp blank?(text), do: Regex.match?(~r/\A[ \t]*\z/, text)
  defp comment?(text), do: String.starts_with?(text, "#")

  # Drops each leading `-` or `:` followed by spaces/tabs and a last lone `-`;
  # `indicator` is the column of the last one dropped. A `?` indicator is not
  # dropped: `scan_node/5` refuses it.
  defp drop_indicators(<<c, b, more::binary>>, column, _indicator)
       when c in [?-, ?:] and b in [?\s, ?\t] do
    {blanks, rest} = drop_blanks(more)
    drop_indicators(rest, column + 2 + blanks, column)
  end

  defp drop_indicators("-", column, _indicator), do: {"", column + 1, column}
  defp drop_indicators(text, column, indicator), do: {text, column, indicator}

  defp drop_spaces(text), do: drop_spaces(text, 0)
  defp drop_spaces(<<" ", rest::binary>>, count), do: drop_spaces(rest, count + 1)
  defp drop_spaces(rest, count), do: {count, rest}

  # Spaces and tabs: the separation around a `:` and after a tag.
  defp drop_blanks(text), do: drop_blanks(text, 0)

  defp drop_blanks(<<c, rest::binary>>, count) when c in [?\s, ?\t],
    do: drop_blanks(rest, count + 1)

  defp drop_blanks(rest, count), do: {count, rest}

  # Scans the node text `text`, which starts at `column`. `region` is the
  # opening column of a region that starts here, `top?` tells that a key found
  # here is a top-level key.
  defp scan_node("", _column, _region, _top?, seen), do: {:ok, nil, seen}

  defp scan_node(<<c, _::binary>>, _column, _region, _top?, _seen) when c in [?&, ?*],
    do: {:error, :yaml_alias}

  # The explicit-key indicator: a `?` that a space, a tab or the end of the
  # text follows, where a node can start.
  defp scan_node(<<??, c, _::binary>>, _column, _region, _top?, _seen) when c in [?\s, ?\t],
    do: {:error, :invalid_yaml}

  defp scan_node("?", _column, _region, _top?, _seen), do: {:error, :invalid_yaml}

  defp scan_node("!<" <> rest, column, region, top?, seen) do
    case :binary.split(rest, ">") do
      [tag, more] ->
        {blanks, next} = drop_blanks(more)
        scan_node(next, column + 2 + byte_size(tag) + 1 + blanks, region, top?, seen)

      [_unclosed] ->
        {:error, :invalid_yaml}
    end
  end

  defp scan_node("!" <> rest, column, region, top?, seen) do
    after_tag = drop_tag(rest)
    tag_len = 1 + byte_size(rest) - byte_size(after_tag)
    {blanks, next} = drop_blanks(after_tag)
    scan_node(next, column + tag_len + blanks, region, top?, seen)
  end

  defp scan_node(<<c, _::binary>> = text, _column, region, _top?, seen) when c in [?[, ?{] do
    with {:ok, state} <- flow_line(text, {:start, nil, 0}),
         do: {:ok, {:flow, region, state}, seen}
  end

  defp scan_node(<<q, _::binary>> = text, column, _region, top?, seen) when q in [?', ?"] do
    scan_quoted(text, column, top?, seen)
  end

  defp scan_node(text, column, region, top?, seen) do
    if block_indicator?(text) do
      {:ok, {:block, region}, seen}
    else
      scan_plain(text, column, top?, seen)
    end
  end

  defp block_indicator?(text), do: Regex.match?(~r/\A[|>][+\-1-9]{0,2}(?: +(?:#.*)?)?\z/, text)

  # A quoted scalar ends on its line. Only blanks and the end of the line, a
  # comment (after a blank) or a `:` that a blank or the end of the line follows
  # may come after the closing quote; every other byte is `invalid_yaml`, so no
  # text is glued on to a quoted scalar. A double-quoted scalar, key or value,
  # with an escape that decodes to `<` is `yaml_alias`, as the key `<<` is.
  defp scan_quoted(<<q, body::binary>>, column, top?, seen) do
    case quote_end(q, body, 0) do
      nil ->
        {:error, :invalid_yaml}

      length ->
        inner = binary_part(body, 0, length)
        closing = binary_part(body, length + 1, byte_size(body) - length - 1)
        {spaces, after_quote} = drop_blanks(closing)
        key = if q == ?', do: String.replace(inner, "''", "'"), else: inner
        escaped_lt? = q == ?" and double_lt_escape?(inner)

        case after_quote do
          "" when escaped_lt? ->
            {:error, :yaml_alias}

          "" ->
            {:ok, nil, seen}

          "#" <> _ when spaces > 0 and escaped_lt? ->
            {:error, :yaml_alias}

          "#" <> _ when spaces > 0 ->
            {:ok, nil, seen}

          ":" <> value when value == "" or binary_part(value, 0, 1) in [" ", "\t"] ->
            if escaped_lt? do
              {:error, :yaml_alias}
            else
              {more, value} = drop_blanks(value)
              value_at = column + length + 2 + spaces + 1 + more
              key_value(key, value, value_at, column, top?, seen)
            end

          _other ->
            {:error, :invalid_yaml}
        end
    end
  end

  # Walks double-quoted text left to right, a `\` and the next byte as one pair,
  # as `quote_end/3` does, so `\\x3c` is an escaped backslash and the text `x3c`.
  defp double_lt_escape?(<<"\\", _, rest::binary>> = text),
    do: lt_escape?(text) or double_lt_escape?(rest)

  defp double_lt_escape?(<<_, rest::binary>>), do: double_lt_escape?(rest)
  defp double_lt_escape?(""), do: false

  # Whether text that starts at a `\` begins with an escape that the pinned
  # reader decodes to `<`: `\x3c`, `\u003c` or `\U0000003c`, either case of `c`.
  defp lt_escape?(<<"\\x3", c, _::binary>>) when c in [?c, ?C], do: true
  defp lt_escape?(<<"\\u003", c, _::binary>>) when c in [?c, ?C], do: true
  defp lt_escape?(<<"\\U0000003", c, _::binary>>) when c in [?c, ?C], do: true
  defp lt_escape?(_text), do: false

  defp quote_end(?', <<"''", rest::binary>>, i), do: quote_end(?', rest, i + 2)
  defp quote_end(?', <<"'", _::binary>>, i), do: i
  defp quote_end(?", <<"\\", _, rest::binary>>, i), do: quote_end(?", rest, i + 2)
  defp quote_end(?", <<"\"", _::binary>>, i), do: i
  defp quote_end(q, <<_, rest::binary>>, i), do: quote_end(q, rest, i + 1)
  defp quote_end(_q, "", _i), do: nil

  defp scan_plain(text, column, top?, seen) do
    case key_end(text, 0) do
      nil ->
        {:ok, nil, seen}

      length ->
        key = text |> binary_part(0, length) |> String.replace(~r/[ \t]+\z/, "")
        {blanks, value} = drop_blanks(binary_part(text, length + 1, byte_size(text) - length - 1))
        key_value(key, value, column + length + 1 + blanks, column, top?, seen)
    end
  end

  # The first `:` that is followed by a space, a tab or the end of the text.
  defp key_end(<<":", c, _::binary>>, i) when c in [?\s, ?\t], do: i
  defp key_end(":", i), do: i
  defp key_end(<<_, rest::binary>>, i), do: key_end(rest, i + 1)
  defp key_end("", _i), do: nil

  # A key is checked before its value; the value opens its regions at the
  # column of the key.
  defp key_value("<<", _value, _value_at, _column, _top?, _seen), do: {:error, :yaml_alias}

  defp key_value(key, value, value_at, column, top?, seen) do
    if top? and MapSet.member?(seen, key) do
      {:error, :duplicate_key}
    else
      seen = if top?, do: MapSet.put(seen, key), else: seen
      scan_node(value, value_at, column, false, seen)
    end
  end

  defp check_not_blank(text) do
    if text =~ ~r/\A[ \t\n]*\z/, do: {:error, :not_a_map}, else: :ok
  end

  defp parse(text) do
    parent = self()
    ref = make_ref()

    {guard, mon} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:trap_exit, true)
          guard_pid = self()
          parent_mon = Process.monitor(parent)

          worker =
            :erlang.spawn_opt(
              fn ->
                result = YamlElixir.read_from_string(text, [])
                send(guard_pid, {ref, result})
              end,
              [
                :link,
                {:max_heap_size,
                 %{
                   size: @max_parse_heap_words,
                   kill: true,
                   error_logger: false,
                   include_shared_binaries: true
                 }}
              ]
            )

          receive do
            {^ref, result} ->
              receive do: ({:EXIT, ^worker, _} -> :ok)
              Process.demonitor(parent_mon, [:flush])
              send(parent, {ref, result})

            {:EXIT, ^worker, :normal} ->
              Process.demonitor(parent_mon, [:flush])

              receive do
                {^ref, result} -> send(parent, {ref, result})
              after
                0 -> :ok
              end

            {:EXIT, ^worker, reason} ->
              Process.demonitor(parent_mon, [:flush])
              exit(reason)

            {:DOWN, ^parent_mon, :process, ^parent, _reason} ->
              Process.exit(worker, :kill)
              exit(:normal)
          after
            @max_parse_ms ->
              Process.exit(worker, :kill)
              Process.demonitor(parent_mon, [:flush])
              exit(:killed)
          end
        end,
        [:monitor]
      )

    receive do
      {^ref, {:ok, map}} when is_map(map) ->
        receive do: ({:DOWN, ^mon, :process, ^guard, _} -> :ok)
        {:ok, map}

      {^ref, {:ok, _other}} ->
        receive do: ({:DOWN, ^mon, :process, ^guard, _} -> :ok)
        {:error, :not_a_map}

      {^ref, {:error, _error}} ->
        receive do: ({:DOWN, ^mon, :process, ^guard, _} -> :ok)
        {:error, :invalid_yaml}

      {:DOWN, ^mon, :process, ^guard, :killed} ->
        drain_parse_result(ref)
        {:error, :frontmatter_too_complex}

      {:DOWN, ^mon, :process, ^guard, _reason} ->
        drain_parse_result(ref)
        {:error, :invalid_yaml}
    after
      @max_parse_ms + 50 ->
        Process.exit(guard, :kill)
        receive do: ({:DOWN, ^mon, :process, ^guard, _} -> :ok)
        drain_parse_result(ref)
        {:error, :frontmatter_too_complex}
    end
  end

  defp drain_parse_result(ref) do
    receive do
      {^ref, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp check_body(""), do: {:error, :empty_body}
  defp check_body(_body), do: :ok
end
