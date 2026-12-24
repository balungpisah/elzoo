defmodule Elzoo.MixProject do
  use Mix.Project

  @cure_revision "23592b0e6c6b00f60e219424c80b72b70d4cb5e5"

  def project do
    [
      app: :elzoo,
      version: "0.1.0",
      elixir: "== 1.20.5",
      start_permanent: Mix.env() == :prod,
      # The Cure task module is compiled with the Elixir sources, then Cure
      # runs before Mix's :app compiler so Cure BEAMs are listed in elzoo.app.
      compilers: (Mix.compilers() -- [:app]) ++ [:cure, :app],
      elixirc_paths: ["lib"] ++ Path.wildcard("pieces/**/lib"),
      test_paths: ["test", "pieces"],
      test_ignore_filters: [
        ~r/test_helper.exs$/,
        ~r/\/examples\//,
        # The standalone ELZ-601 comparison runs explicitly against two separately built projects.
        ~r{(?:^|/)test/support/elz601_yaml_provider_differential\.exs$}
      ],
      cure_paths: Path.wildcard("pieces/**/cure"),
      deps: deps(),
      aliases: aliases(),
      elixirc_options: [warnings_as_errors: true]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Elzoo.Application, []}
    ]
  end

  def cli do
    [
      preferred_envs: [
        setup: :test,
        check: :test,
        "elzoo.ash_spike": :test,
        "elzoo.ledger": :test,
        "elzoo.take": :test
      ]
    ]
  end

  defp deps do
    [
      # Keep Cure on the exact release commit. The release also has a branch
      # with the same name, so a tag/version-only ref is not reproducible.
      {:cure, git: "https://github.com/cure-lang/cure-lang.git", ref: @cure_revision, depth: 1},
      # ELZ-160 outside-VM Lua provider (MIT), source only.
      {:lua_source,
       git: "https://github.com/lua/lua.git",
       ref: "7579fc9d7ed90240487251dfb69168f8e64e9294",
       compile: false,
       app: false},
      # Jason is deliberately an external implementation at the adapter edge.
      {:jason, "== 1.4.5"},
      {:req, "== 0.7.5"},
      {:finch, "== 0.25.0"},
      # ELZ-053 integration/object-store provider: S3 URL handling and SigV4 presign on the pinned
      # Req (Apache-2.0). Multipart is not used, so ex_aws_s3 is not added.
      {:req_s3, "== 0.2.5"},
      {:ecto_sql, "== 3.15.0"},
      {:postgrex, "== 0.23.1"},
      # ELZ-010 integration/jobs provider (also used by the test/elz010_* probes).
      {:oban, "== 2.24.2"},
      # ELZ-031 domain/money provider (pinned directly for domain/money).
      {:decimal, "== 3.2.1"},
      # ELZ-029 runtime/os-isolation provider: OS-process spawn, group, deadline and reaping
      # through its port program (BSD-2-Clause). runtime: false because its port program refuses
      # to start as root without an effective user; Elzoo.OsProcess.Provider starts it with one.
      {:erlexec, "== 2.6.8", runtime: false, system_env: [{"REBUILD_ERLEXEC", "1"}]},
      # ELZ-054 integration/notification provider (MIT). runtime: false: only Swoosh.Email and
      # Swoosh.Adapters.SMTP.deliver/2 are called; Swoosh's application (API client, local
      # storage) is never started, so no global :swoosh configuration is needed.
      {:swoosh, "== 1.31.0", runtime: false},
      # The SMTP transport Swoosh's SMTP adapter requires (BSD-2-Clause); its server is the
      # in-process test SMTP server of the notification tests.
      {:gen_smtp, "== 1.3.0"},
      # ELZ-052 runtime/telemetry provider (also a transitive dependency of Oban, Ecto and
      # Req); a direct dependency of the Piece.
      {:telemetry, "== 1.4.3"},
      # ELZ-107: public Prometheus counters and formatter; ddskerl is its required closure.
      {:prometheus, "== 6.1.3"},
      # ELZ-055 state/audit-log provider (Apache-2.0): trigger-based change capture.
      {:carbonite, "== 0.17.0"},
      # ELZ-079 integration/ai-text-anthropic provider (Apache-2.0); used through its documented
      # provider-callback API. Not runtime: false: its application initializes the provider
      # registry. Its .env loading is switched off in config/config.exs (load_dotenv: false).
      {:req_llm, "== 1.32.0"},
      # Req.Test stubs for the ELZ-079 provider tests (Apache-2.0), an ordinary provider of the
      # exported Anthropic Piece because the exporter has no test-only form. Not test-only: the
      # ELZ-083 ex_mcp closure (plug_cowboy) needs plug at runtime, so one pin serves both.
      {:plug, "== 1.21.0"},
      # ELZ-081 integration/text-chunking provider (MIT): the recursive splitter and its byte
      # ranges; its one requirement nimble_options is already locked at 1.2.0.
      {:text_chunker, "== 1.0.1"},
      # ELZ-083 integration/mcp-client provider (MIT): MCP protocol, era negotiation and the
      # Streamable HTTP client transport. Its application starts its own supervisors, so it is
      # not runtime: false; its server-side plug_cowboy/cowboy closure is required by the package.
      {:ex_mcp, "== 1.8.2"},
      # ELZ-082 vector encoding and consumer Postgrex/Ecto types (MIT).
      {:pgvector, "== 0.4.2"},
      # ELZ-099 provider prerequisite: unmodified fuse supplies trip/reset only;
      # bounded recovery admission belongs to the later circuit Piece.
      {:fuse, "== 2.5.0"},
      # ELZ-099 streaming prerequisite: declare the already locked MIT parser
      # directly; no HTTP transport or streaming policy is introduced here.
      {:server_sent_events, "== 1.1.0"},
      # ELZ-097 state/scheduler providers: the public five-field cron evaluator
      # (MIT) and the IANA timezone database Need for non-UTC schedules
      # (Apache-2.0). Oban's internal Oban.Cron.Expression was evaluated and
      # rejected: it is @moduledoc false (not public API) and carries no
      # ambiguity semantics for the DST contract.
      {:crontab, "== 1.2.1"},
      {:tz, "== 0.28.4"},
      # ELZ-176 provider prerequisite for the RC-67 skill frontmatter reader:
      # yaml_elixir (MIT) is the call surface; yamerl (BSD-2-Clause) is named
      # and pinned because it is the parser that decides what a document means.
      {:yaml_elixir, "== 2.13.0"},
      {:yamerl,
       git: "https://github.com/balungpisah/yamerl.git",
       ref: "4f938118f1e5d13521d4d7a9ee8ca9587c26dc9f",
       depth: 1,
       override: true},
      # ELZ-330 provider prerequisite for integration/document-parse (MIT): the HTML parser,
      # already locked at 0.38.5 through cure's md dependency; declared directly and pinned.
      {:floki, "== 0.38.5"},
      # Directly-called primary providers pinned to match registry/providers.json and mix.lock.
      {:jsv, "== 0.28.3"},
      {:jose, "== 1.11.13"},
      {:ex_json_schema, "== 0.11.5"},
      {:plug_crypto, "== 2.2.1"},
      {:idna, "== 8.0.0"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "compile", "elzoo.ash_spike --setup"]
    ]
  end
end
