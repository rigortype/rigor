# frozen_string_literal: true

require "json"
require "stringio"

module Rigor
  module MCP
    # JSON-RPC 2.0 dispatcher for the MCP server.
    #
    # Each public `handle` call takes a parsed request hash and returns a response hash (or nil for notifications that
    # require no reply). Tool implementations delegate to `CLI.new(argv, out:, err:).run` with StringIO capture — every
    # tool stays in sync with its CLI counterpart automatically (ADR-33 WD4).
    class Server # rubocop:disable Metrics/ClassLength
      # The revision a legacy client (one that opens with `initialize`) is answered with. Kept at the revision this
      # server was first written to: nothing it serves needs a later legacy revision (ADR-33 WD9).
      PROTOCOL_VERSION = "2024-11-05"

      # The stateless revisions (ADR-33 WD9): a request carrying `params._meta[PROTOCOL_VERSION_KEY]` is handled by
      # these rules, one request at a time, with no handshake before it.
      SUPPORTED_VERSIONS = ["2026-07-28"].freeze
      PROTOCOL_VERSION_KEY = "io.modelcontextprotocol/protocolVersion"
      CLIENT_CAPABILITIES_KEY = "io.modelcontextprotocol/clientCapabilities"
      SERVER_INFO_KEY = "io.modelcontextprotocol/serverInfo"

      # `server/discover`'s `capabilities.extensions` while skills are served (ADR-33 WD10). The Skills extension takes
      # no optional setting here: every skill carries a complete manifest, so `directoryRead` is not offered.
      SKILLS_EXTENSION = "io.modelcontextprotocol/skills"
      EXTENSIONS = { SKILLS_EXTENSION => {}.freeze }.freeze

      # The methods only a server that serves skills answers; with `--no-skills` they are `-32601`.
      SKILLS_METHODS = %w[skills/list skills/get resources/list resources/read].freeze

      # How long a client may cache `server/discover` and `tools/list`. Neither changes while the process runs, so the
      # number only bounds how stale a cache that outlives a `rigor` upgrade can be. Nothing in either is per-user.
      CACHE_TTL_MS = 3_600_000
      CACHE_SCOPE = "public"

      # JSON-RPC error codes the 2026-07-28 revision defines (-32020..-32099 are MCP's).
      UNSUPPORTED_PROTOCOL_VERSION = -32_022
      INVALID_PARAMS = -32_602
      METHOD_NOT_FOUND = -32_601
      # JSON-RPC 2.0's own: a message that parses but is not a request object (#3411).
      INVALID_REQUEST = -32_600
      # JSON-RPC 2.0 § 5.1: the server failed while handling a request it could read (#3435).
      INTERNAL_ERROR = -32_603

      TOOLS = [
        {
          name: "rigor_check",
          description: "Analyze Ruby files for type errors, undefined methods, arity mismatches, " \
                       "and nil-receiver risks. Returns a JSON diagnostic report.",
          inputSchema: {
            type: "object",
            properties: {
              paths: {
                type: "array",
                items: { type: "string" },
                description: "Files or directories to analyze (defaults to configured paths)"
              },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            }
          }
        },
        {
          name: "rigor_type_of",
          description: "Get the inferred type of the expression at a specific location in a Ruby file.",
          inputSchema: {
            type: "object",
            properties: {
              file: { type: "string",  description: "Path to the Ruby file" },
              line: { type: "integer", description: "1-based line number" },
              col: { type: "integer", description: "1-based column number" },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            },
            required: %w[file line col]
          }
        },
        {
          name: "rigor_triage",
          description: "Summarize a project's diagnostics: rule distribution, per-file hotspots, " \
                       "and heuristic hints for the most common error clusters. Returns JSON. " \
                       "Useful for understanding the shape of a diagnostic set before deciding what to fix.",
          inputSchema: {
            type: "object",
            properties: {
              paths: {
                type: "array",
                items: { type: "string" },
                description: "Files or directories to analyze (defaults to configured paths)"
              },
              top: { type: "integer", description: "Number of hotspot files to include (default: 10)" },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            }
          }
        },
        {
          name: "rigor_lens",
          description: "Map the classes, modules, methods and attributes the given Ruby files declare, with the " \
                       "type `rigor check` gives each one and where that type came from (sig/, an inline " \
                       "comment, a plugin, a library, or inference). Returns the lens/v0 JSON document " \
                       "(experimental). Pass every file you need in one call: each call pays one analysis run.",
          inputSchema: {
            type: "object",
            properties: {
              files: {
                type: "array",
                items: { type: "string" },
                description: "Ruby files to map (required)"
              },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            },
            required: ["files"]
          }
        },
        {
          name: "rigor_definition",
          description: "Where a method, class or constant is defined, or the name at a position. Returns the " \
                       "navigation/v0 JSON document (experimental). A refusal, or an answer with no sites, is not " \
                       "evidence a method is unused.",
          inputSchema: {
            type: "object",
            properties: {
              target: {
                type: "string",
                description: "Foo, Foo#bar, Foo.baz or FILE:LINE:COL (1-based, column in bytes)"
              },
              overrides: {
                type: "boolean",
                description: "For a method name, add the definitions in project descendants in the configured files"
              },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            },
            required: ["target"]
          }
        },
        {
          name: "rigor_references",
          description: "Every spelling of a method's name, grouped by verdict: the callers to check before " \
                       "renaming, removing or changing it. Returns the navigation/v0 JSON document " \
                       "(experimental). Unresolved rows are not proven non-callers. An answer with no rows is " \
                       "not evidence a method is unused: its `not_seen` list says what was never searched.",
          inputSchema: {
            type: "object",
            properties: {
              target: {
                type: "string",
                description: "Foo#bar, Foo.baz or FILE:LINE:COL (1-based, column in bytes)"
              },
              limit: { type: "integer", description: "Print at most this many rows (default: 200)" },
              offset: { type: "integer", description: "Skip this many listed rows" },
              mentions: { type: "boolean", description: "List every mention row, not the first 5 of each group" },
              verdict: {
                type: "string",
                enum: %w[foreign inert other_name],
                description: "Also list the rows of a decided verdict"
              },
              deadline: {
                type: "number",
                description: "Stop typing other files after this many seconds; does not limit the call"
              },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            },
            required: ["target"]
          }
        },
        {
          name: "rigor_symbols",
          description: "Find the classes, modules, methods and constants the project's files declare by part of " \
                       "a name, without typing anything. Returns the navigation/v0 JSON document (experimental). " \
                       "No rows is not evidence a name does not exist or is unused: its `not_seen` list says " \
                       "what is never listed. A printed name is a `target` as is for rigor_definition and, for " \
                       "a method, rigor_references, though either may still refuse it.",
          inputSchema: {
            type: "object",
            properties: {
              query: {
                type: "string",
                description: "Matched literally, ignoring case, against whole qualified names (Order#tot)"
              },
              limit: { type: "integer", description: "Print at most this many rows (default: 200)" },
              offset: { type: "integer", description: "Skip this many matching rows" },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            },
            required: ["query"]
          }
        },
        {
          name: "rigor_annotate",
          description: "Return the given Ruby source file with each line's last-expression type " \
                       "appended as a comment. Useful for understanding how Rigor infers types " \
                       "through a file.",
          inputSchema: {
            type: "object",
            properties: {
              file: { type: "string", description: "Path to the Ruby file to annotate" },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            },
            required: ["file"]
          }
        },
        {
          name: "rigor_sig_gen",
          description: "Generate RBS skeleton signatures inferred from Ruby source files. " \
                       "Returns a JSON report of candidates with their classifications " \
                       "(new-file, new-method, tighter-return, equivalent, skipped).",
          inputSchema: {
            type: "object",
            properties: {
              paths: {
                type: "array",
                items: { type: "string" },
                description: "Files or directories to generate signatures for (defaults to configured paths)"
              },
              params: {
                type: "string",
                enum: %w[untyped observed],
                description: "Parameter policy: untyped (default) or observed " \
                             "(harvests call-site argument types from the configured test_paths)"
              },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            }
          }
        },
        {
          name: "rigor_explain",
          description: "Look up the description of one or all Rigor diagnostic rules. " \
                       "Returns JSON. Without a rule argument, returns the full catalog.",
          inputSchema: {
            type: "object",
            properties: {
              rule: {
                type: "string",
                description: "Rule ID, legacy alias, or family prefix (call, flow, def, assert, dump, global, " \
                             "suppression, static, effect). Omit to list every rule."
              }
            }
          }
        },
        {
          name: "rigor_coverage",
          description: "Report type-precision coverage: the ratio of expressions Rigor types as " \
                       "Constant / Nominal / shaped / refined (precise) vs Dynamic or top (opaque). " \
                       "Returns JSON. Useful for measuring the impact of adding new fold rules.",
          inputSchema: {
            type: "object",
            properties: {
              paths: {
                type: "array",
                items: { type: "string" },
                description: "Files or directories to scan (defaults to configured paths)"
              },
              config: { type: "string", description: "Path to .rigor.yml (optional)" }
            }
          }
        }
      ].freeze
      Ractor.make_shareable(TOOLS)

      # Each tool's `inputSchema.required`, by name. `build_argv` refuses a call missing any of them, and nothing else
      # (#3412): the schema a client reads is the check the server makes.
      REQUIRED_ARGUMENTS = TOOLS.to_h { |tool| [tool[:name], tool.dig(:inputSchema, :required) || []] }.freeze
      Ractor.make_shareable(REQUIRED_ARGUMENTS)

      # The tools that read a configuration — the ones taking a `config` argument — and so report its warnings.
      CONFIG_TOOLS = TOOLS.filter_map { |tool| tool[:name] if tool.dig(:inputSchema, :properties, :config) }.freeze
      Ractor.make_shareable(CONFIG_TOOLS)

      # The ADR-142 navigation tools (contract `docs/internal-spec/navigation.md`), each the command of the same name
      # run with `--format=json`: `operand` is the property passed after `--`, `switches` are boolean properties and
      # `options` valued ones, each named as its flag is.
      NAVIGATION_TOOLS = {
        "rigor_definition" => { command: "definition", operand: "target", switches: %w[overrides], options: [] },
        "rigor_references" => { command: "references", operand: "target", switches: %w[mentions],
                                options: %w[limit offset verdict deadline] },
        "rigor_symbols" => { command: "symbols", operand: "query", switches: [], options: %w[limit offset] }
      }.freeze
      Ractor.make_shareable(NAVIGATION_TOOLS)

      def initialize(config_path: nil, err: $stderr, skills: true)
        @config_path = config_path
        @err = err
        @skills = skills
      end

      # Whether a response can echo this id back in JSON: a string that is valid UTF-8, an integer, or a finite number.
      def self.valid_id?(id)
        case id
        when String then id.valid_encoding?
        when Integer then true
        when Float then id.finite?
        else false
        end
      end

      # Dispatches a parsed JSON-RPC request hash. Returns nil for notifications (requests without an `id`).
      #
      # The era is read from each request, never from an earlier one (ADR-33 WD9): a request whose `params._meta` names
      # a protocol version, and every `server/discover`, is answered by the 2026-07-28 rules; `initialize`, and
      # anything else without that field, is the legacy protocol, answered exactly as before.
      #
      # A parsed line that is not a request object (a batch array, a number, a string, `true`, `false`, `null`) has no
      # `id` to read, so it is answered `-32600` with a null `id` (JSON-RPC 2.0 § 5.1, #3411). MCP has not used batching
      # since 2025-06-18, so a batch is refused whole.
      #
      # An `id` JSON-RPC 2.0 does not allow (anything but a string, a number or null), or one a response cannot echo
      # back (a non-finite number, a string that is not valid UTF-8), is refused the same way with a null `id` (#3426).
      def handle(request)
        return error(nil, INVALID_REQUEST, "Invalid Request: not a request object") unless request.is_a?(Hash)

        id = request["id"]

        # A notification carries no `id` and requires no response.
        return nil if id.nil?
        unless self.class.valid_id?(id)
          return error(nil, INVALID_REQUEST,
                       "Invalid Request: id is not a string or a finite number")
        end

        meta = request_meta(request)
        if modern?(request["method"], meta)
          handle_modern(id, request, meta)
        else
          handle_legacy(id, request)
        end
      end

      # ADR-126 WD4 — `rigor_type_of` and `rigor_explain` print documents whose top-level shape changes in the next
      # minor, and their CLI says so on stderr, which `tool_result` drops once there is a document. The notice is
      # carried to the agent as its own `text` content block, the same text the CLI printed, so the document block
      # stays byte-for-byte what the CLI wrote. When stdout is empty the error text already is stderr.
      SHAPE_NOTICE_TOOLS = %w[rigor_type_of rigor_explain].freeze

      private

      def handle_legacy(id, request)
        method_name = request["method"]
        case method_name
        when "initialize"  then handle_initialize(id)
        when "ping"        then success(id, {})
        when "tools/list"  then success(id, { tools: TOOLS })
        when "tools/call"  then tools_call(id, request["params"])
        else method_not_found(id, method_name)
        end
      end

      def handle_modern(id, request, meta)
        refusal = modern_refusal(id, meta)
        return refusal if refusal

        method_name = request["method"]
        case method_name
        when "server/discover" then success(id, complete(discover_result))
        # The revision drops `ping`; answering it costs nothing and keeps a client that still sends one connected.
        when "ping"            then success(id, complete({}))
        when "tools/list"      then success(id, complete(cacheable({ tools: TOOLS })))
        when "tools/call"
          response = tools_call(id, request["params"])
          response.key?("result") ? success(id, complete(response["result"])) : response
        else
          return handle_skills(id, method_name, request["params"]) if @skills && SKILLS_METHODS.include?(method_name)

          method_not_found(id, method_name)
        end
      end

      # The Skills extension's methods and the `resources` methods it serves files through (ADR-33 WD10). The catalog is
      # read at the first of these, never at discover or a tool call, and then frozen for the process. `params` is an
      # object here: a 2026-07-28 request carries its `_meta` in it.
      def handle_skills(id, method_name, params)
        case method_name
        when "skills/list"    then listing(id, params) { { skills: skill_catalog.entries } }
        when "resources/list" then listing(id, params) { { resources: skill_catalog.resource_list } }
        when "skills/get"     then skills_get(id, params["uri"])
        else resources_read(id, params["uri"])
        end
      end

      # Both lists fit one page, so no `nextCursor` is ever sent, and any cursor is one this server never issued.
      def listing(id, params)
        unless params["cursor"].nil?
          return error(id, INVALID_PARAMS, "Invalid cursor",
                       data: { cursor: params["cursor"] })
        end

        success(id, complete(cacheable(yield)))
      end

      def skills_get(id, uri)
        skill = skill_catalog.skill(uri) if uri.is_a?(String)
        return error(id, INVALID_PARAMS, "Skill not found", data: { uri: uri }) unless skill

        success(id, complete(cacheable({ skill: skill.entry })))
      end

      def resources_read(id, uri)
        contents = skill_catalog.contents(uri) if uri.is_a?(String)
        return error(id, INVALID_PARAMS, "Resource not found", data: { uri: uri }) unless contents

        success(id, complete(cacheable({ contents: contents })))
      end

      def skill_catalog
        @skill_catalog ||= begin
          require_relative "skill_catalog"
          SkillCatalog.load(err: @err)
        end
      end

      # The two `_meta` fields every 2026-07-28 request carries. A version this server does not speak is refused with
      # the versions it does, so the client can retry with one of them.
      def modern_refusal(id, meta)
        version = meta[PROTOCOL_VERSION_KEY]
        unless version.is_a?(String)
          return error(id, INVALID_PARAMS, "Missing required params._meta[#{PROTOCOL_VERSION_KEY.inspect}]")
        end
        unless SUPPORTED_VERSIONS.include?(version)
          return error(id, UNSUPPORTED_PROTOCOL_VERSION, "Unsupported protocol version",
                       data: { supported: SUPPORTED_VERSIONS, requested: version })
        end
        return nil if meta[CLIENT_CAPABILITIES_KEY].is_a?(Hash)

        error(id, INVALID_PARAMS, "Missing required params._meta[#{CLIENT_CAPABILITIES_KEY.inspect}]")
      end

      def discover_result
        capabilities = { tools: { listChanged: false } }
        capabilities.merge!(resources: {}, extensions: EXTENSIONS) if @skills
        {
          supportedVersions: SUPPORTED_VERSIONS,
          capabilities: capabilities
        }.then { cacheable(it) }
      end

      def cacheable(result)
        result.merge(ttlMs: CACHE_TTL_MS, cacheScope: CACHE_SCOPE)
      end

      def modern?(method_name, meta)
        return false if method_name == "initialize"

        method_name == "server/discover" || meta.key?(PROTOCOL_VERSION_KEY)
      end

      # Every 2026-07-28 result is complete, and carries the server info the revision asks each result for, beside any
      # `_meta` the result already has (results here use symbol keys).
      def complete(result)
        { resultType: "complete" }.merge(result, _meta: server_info_meta.merge(result.fetch(:_meta, {})))
      end

      def server_info_meta
        require_relative "../version"
        { SERVER_INFO_KEY => { name: "rigor", version: Rigor::VERSION } }
      end

      def request_meta(request)
        params = request["params"]
        meta = params["_meta"] if params.is_a?(Hash)
        meta.is_a?(Hash) ? meta : {}
      end

      def method_not_found(id, method_name)
        error(id, METHOD_NOT_FOUND, "Method not found: #{method_name.inspect}")
      end

      def finish_tool_result(name, args, out, err, exit_code)
        result = with_config_warnings(tool_result(out, err, exit_code), name, args, out)
        result = with_shape_notice(result, name, out, err)
        with_path_warnings(result, name, out, err)
      end

      # #2206 — `rigor coverage` writes its path warnings (a missing path skipped beside files it measures) to stderr,
      # which a successful run drops. The tool carries the CLI's whole stderr (path warnings and any other warnings)
      # as a second text block, unfiltered, so an agent sees what was skipped.
      def with_path_warnings(result, name, out, err)
        return result unless name == "rigor_coverage" && !out.empty? && !err.strip.empty?

        result.merge(content: result.fetch(:content) + [{ type: "text", text: err }])
      end

      def with_shape_notice(result, name, out, err)
        return result unless SHAPE_NOTICE_TOOLS.include?(name) && !out.empty?

        notice = err[CLI::JsonDocument::NOTICE_PATTERN]
        return result unless notice

        result.merge(content: result.fetch(:content) + [{ type: "text", text: notice }])
      end

      def handle_initialize(id)
        require_relative "../version"
        success(id, {
                  protocolVersion: PROTOCOL_VERSION,
                  capabilities: { tools: { listChanged: false } },
                  serverInfo: { name: "rigor", version: Rigor::VERSION }
                })
      end

      # `tools/call` reads its tool from `params`, so `params` that is present and not an object is `-32602` (#3411).
      # Other methods read no `params` beyond `_meta`, and keep ignoring them.
      def tools_call(id, params)
        params = {} if params.nil?
        return error(id, INVALID_PARAMS, "Invalid params: tools/call params is not an object") unless params.is_a?(Hash)

        arguments = params["arguments"]
        call_tool(id, params["name"], arguments.nil? ? {} : arguments)
      end

      def call_tool(id, name, args)
        refusal = call_refusal(name, args)
        return error(id, INVALID_PARAMS, refusal) if refusal

        argv = build_argv(name, args)

        out_io = StringIO.new
        err_io = StringIO.new
        require_relative "../cli"
        require_relative "../configuration"
        # #3432 — stdin is this server's JSON-RPC channel: every configuration file the call reads must be a regular
        # file, so a `config` of `/dev/stdin` or a FIFO is the command's usage error rather than a read of the protocol.
        result = Configuration::Loader.regular_files_only do
          exit_code = with_captured_streams(out_io, err_io) do
            CLI.new(argv, out: out_io, err: err_io, **navigation_options(name)).run
          end
          finish_tool_result(name, args, out_io.string, err_io.string, exit_code)
        end

        success(id, result)
      rescue SystemExit => e
        # Defence against any command that exits: it must not take the server down with it.
        success(id, { content: [{ type: "text", text: "Command exited (status #{e.status})" }], isError: true })
      rescue StandardError => e
        @err.puts("rigor mcp: #{e.class}: #{e.message}")
        @err.puts(e.backtrace.first(5).join("\n")) if e.backtrace
        success(id, {
                  content: [{ type: "text", text: "Internal error: #{e.message}" }],
                  isError: true
                })
      end

      # ADR-142 WD6 (#4183) — the one project world this process holds, for the navigation tools only. Every other
      # tool's command is built without it and reads what it reads itself.
      def navigation_options(name)
        return {} unless NAVIGATION_TOOLS.key?(name)

        require_relative "../navigation/held_world"
        { navigation_world: (@navigation_world ||= Navigation::HeldWorld.new) }
      end

      # Why a `tools/call` is `-32602`, or nil when it runs. A missing argument names the argument rather than reading
      # as an unknown tool, and `arguments` other than an object is refused before anything reads it (#3412).
      def call_refusal(name, args)
        return "Unknown tool: #{name.inspect}" unless REQUIRED_ARGUMENTS.key?(name)
        return "Invalid params: arguments is not an object" unless args.is_a?(Hash)
        return nil if build_argv(name, args)

        missing = REQUIRED_ARGUMENTS.fetch(name).reject { |key| args[key] }
        return "Missing required argument for #{name}: #{missing.join(', ')}" unless missing.empty?

        "Invalid argument for #{name}: #{REQUIRED_ARGUMENTS.fetch(name).join(', ')}"
      end

      # A non-zero exit with nothing on stdout printed only an error; exit 1 with a document (check, lens) is a
      # result, not an error, as are a navigation command's refusal (1) and ambiguous symbol (2).
      def tool_result(out, err, exit_code)
        is_error = [CLI::EXIT_USAGE, CLI::EXIT_INTERNAL_ERROR].include?(exit_code) || (out.empty? && !exit_code.zero?)
        { content: [{ type: "text", text: out.empty? ? err : out }], isError: is_error }
      end

      # Issue #2231 — `rigor check` puts {ConfigAudit} warnings in its JSON `config_warnings`; the other tools read the
      # same configuration and said nothing about it, so an agent saw `call.undefined-method` on a project whose
      # `.rigor.yml` misspelt the key meant to silence it and got no hint why. Every tool that takes a `config`
      # argument now carries them: a second `text` content block holding `{"config_warnings": [...]}`, each entry the
      # shape check's JSON uses. The tool's own document is left byte-for-byte as its CLI printed it, and an output
      # that already carries the key (check's) gets no second copy. Nothing is added when there is nothing to say,
      # nor when the configuration does not load — the CLI has already reported that.
      def with_config_warnings(result, name, args, out)
        return result unless CONFIG_TOOLS.include?(name)

        warnings = config_warnings(present_config(args["config"]) || @config_path)
        return result if warnings.empty? || carries_config_warnings?(out)

        block = { type: "text", text: JSON.generate({ "config_warnings" => warnings.map(&:to_h) }) }
        result.merge(content: result.fetch(:content) + [block])
      end

      # Only a configuration that does not load is "no warnings to show": the CLI has already reported that error.
      # A failure in ConfigAudit itself is a bug and surfaces as an internal error rather than reading as clean.
      #
      # The path is the one the command read: `build_argv` wrote it into `--config=` as a string, and the command
      # refused it by `CLI::Options.config_path` before loading anything. The same check runs here first, so a
      # directory, an unreadable file or a non-string value is the command's usage error rather than an `Errno` or a
      # `TypeError` out of `Configuration.load` (#3413).
      def config_warnings(config_path)
        require_relative "../configuration"
        require_relative "../config_audit"
        require_relative "../cli/options"
        begin
          configuration = Configuration.load(config_path && CLI::Options.config_path(config_path.to_s))
        rescue ConfigurationError
          return []
        end
        ConfigAudit.warnings(configuration)
      end

      def carries_config_warnings?(out)
        document = JSON.parse(out)
        document.is_a?(Hash) && document.key?("config_warnings")
      rescue JSON::ParserError
        false
      end

      # The JSON-RPC channel is the process's stdout, so nothing a command writes past its `out:` (an option
      # parser's `--help`, a stray `puts`) may reach it while the command runs.
      def with_captured_streams(out_io, err_io)
        stdout = $stdout
        stderr = $stderr
        $stdout = out_io
        $stderr = err_io
        yield
      ensure
        $stdout = stdout
        $stderr = stderr
      end

      def build_argv(name, args) # rubocop:disable Metrics/MethodLength,Metrics/CyclomaticComplexity,Metrics/AbcSize,Metrics/PerceivedComplexity
        effective_config = present_config(args["config"]) || @config_path

        case name
        when "rigor_check"
          argv = ["check", "--format=json", "--no-stats"]
          argv << "--config=#{effective_config}" if effective_config
          argv + ["--", *Array(args["paths"])]

        when "rigor_type_of"
          return nil unless args["file"] && args["line"] && args["col"]

          argv = ["type-of", "--format=json"]
          argv << "--config=#{effective_config}" if effective_config
          # `--` ends the options, so a file named like a flag is a file.
          argv + ["--", "#{args['file']}:#{args['line']}:#{args['col']}"]

        when "rigor_triage"
          argv = ["triage", "--format=json"]
          argv << "--config=#{effective_config}" if effective_config
          argv << "--top=#{args['top']}" if args["top"]
          argv + ["--", *Array(args["paths"])]

        when "rigor_lens"
          files = args["files"]
          return nil unless files.is_a?(Array) && !files.empty? && files.all?(String)

          argv = ["lens", "--format=json"]
          argv << "--config=#{effective_config}" if effective_config
          # `--` ends the options, so a file named like a flag (`--version`) is a file.
          argv + ["--", *files]

        when "rigor_annotate"
          return nil unless args["file"]

          argv = ["annotate", "--no-color"]
          argv << "--config=#{effective_config}" if effective_config
          argv + ["--", args["file"]]

        when "rigor_sig_gen"
          argv = ["sig-gen", "--print", "--format=json"]
          argv << "--config=#{effective_config}" if effective_config
          argv << "--params=#{args['params']}" if args["params"]
          argv + ["--", *Array(args["paths"])]

        when "rigor_explain"
          argv = ["explain", "--format=json"]
          args["rule"] ? argv + ["--", args["rule"]] : argv

        when "rigor_coverage"
          argv = ["coverage", "--format=json"]
          argv << "--config=#{effective_config}" if effective_config
          argv + ["--", *Array(args["paths"])]

        when *NAVIGATION_TOOLS.keys
          navigation_argv(NAVIGATION_TOOLS.fetch(name), args, effective_config)
        end
      end

      # Every option value the client gave reaches the command, so one the CLI would reject is its usage error rather
      # than dropped. Only `null` (and `false` for a switch) leaves a flag out. An operand that is not a string is
      # refused here: its text (`["greet"]`) would be a query that matches nothing.
      def navigation_argv(tool, args, config)
        operand = args[tool.fetch(:operand)]
        return nil unless operand.is_a?(String)

        argv = [tool.fetch(:command), "--format=json"]
        argv << "--config=#{config}" if config
        tool.fetch(:switches).each do |key|
          value = args[key]
          # A switch takes no value, so anything but a boolean is passed as one for the command to refuse.
          argv << (value == true ? "--#{key}" : "--#{key}=#{value}") unless value.nil? || value == false
        end
        tool.fetch(:options).each { |key| argv << "--#{key}=#{args[key]}" unless args[key].nil? }
        argv + ["--", operand]
      end

      # A per-call `config` that is blank names no file, so the session default applies rather than `--config=`
      # reaching the CLI as an empty path (which the CLI refuses).
      def present_config(value)
        return value unless value.is_a?(String) && value.strip.empty?

        nil
      end

      def success(id, result)
        { "jsonrpc" => "2.0", "id" => id, "result" => result }
      end

      def error(id, code, message, data: nil)
        body = { "code" => code, "message" => message }
        body["data"] = data if data
        { "jsonrpc" => "2.0", "id" => id, "error" => body }
      end
    end
  end
end
