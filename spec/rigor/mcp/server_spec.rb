# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require "digest"
require "open3"
require "rbconfig"
require "rigor/mcp/skill_catalog"
require "rigor/mcp"
require "rigor/cli"
require "rigor/cache/store"
require "rigor/cache/incremental_snapshot"

RSpec.describe Rigor::MCP::Server do
  subject(:server) { described_class.new(err: StringIO.new) }

  # The tool calls run from a project of one file, a copy of `lib/rigor/version.rb` at the same relative path. Run from
  # the repository root they took the whole checkout for the project, about 20 s of CI time for each check.
  around do |example|
    version_file = File.expand_path("../../../lib/rigor/version.rb", __dir__)
    Dir.mktmpdir("rigor-mcp-server-spec-") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib", "rigor"))
      FileUtils.cp(version_file, File.join(dir, "lib", "rigor", "version.rb"))
      Dir.chdir(dir) { example.run }
    end
  end

  # Every cache root under the cwd's `.rigor/` goes to a tmpdir of its own, so no example can leave a cache where a
  # later spec in the same CI worker reads it back (issue #4118).
  let(:spec_cache_dir) { Dir.mktmpdir("rigor-mcp-server-spec-cache-") }

  after { FileUtils.rm_rf(spec_cache_dir) }

  before do
    project_cache = File.expand_path(".rigor")
    redirect = lambda do |root|
      full = File.expand_path(root.to_s)
      full == project_cache || full.start_with?("#{project_cache}/") ? File.join(spec_cache_dir, "cache") : root
    end
    allow(Rigor::Cache::Store).to receive(:new).and_wrap_original do |original, root:, **rest|
      original.call(root: redirect.call(root), **rest)
    end
    allow(Rigor::Cache::IncrementalSnapshot).to receive(:new).and_wrap_original do |original, root:, **rest|
      original.call(root: redirect.call(root), **rest)
    end
  end

  # Convenience: send a request and round-trip through JSON so all hash accesses use string keys (mirrors the wire
  # format).
  def request(id:, method:, params: nil)
    req = { "id" => id, "method" => method }
    req["params"] = params if params
    JSON.parse(JSON.generate(server.handle(req)))
  end

  def tool_call(name, arguments = {})
    request(id: 1, method: "tools/call",
            params: { "name" => name, "arguments" => arguments })
  end

  # ------------------------------------------------------------------ # Protocol lifecycle #
  # ------------------------------------------------------------------ #

  describe "initialize" do
    it "returns the protocol version and server info" do
      resp = request(id: 0, method: "initialize", params: {})

      expect(resp["error"]).to be_nil
      result = resp["result"]
      expect(result["protocolVersion"]).to eq(described_class::PROTOCOL_VERSION)
      expect(result.dig("serverInfo", "name")).to eq("rigor")
      expect(result.dig("serverInfo", "version")).to eq(Rigor::VERSION)
      expect(result.dig("capabilities", "tools", "listChanged")).to be(false)
    end
  end

  describe "ping" do
    it "returns an empty result" do
      resp = request(id: 1, method: "ping")

      expect(resp["error"]).to be_nil
      expect(resp["result"]).to eq({})
    end
  end

  describe "notifications (no id)" do
    it "returns nil for notifications/initialized" do
      result = server.handle({ "method" => "notifications/initialized" })

      expect(result).to be_nil
    end
  end

  describe "unknown method" do
    it "returns a -32601 error" do
      resp = request(id: 9, method: "tools/nope")

      expect(resp["result"]).to be_nil
      expect(resp.dig("error", "code")).to eq(-32_601)
    end
  end

  describe "tools/list" do
    it "lists the eleven expected tool names" do
      resp = request(id: 2, method: "tools/list")

      names = resp.dig("result", "tools").map { |t| t["name"] }
      expect(names).to contain_exactly(
        "rigor_check", "rigor_type_of", "rigor_triage", "rigor_lens",
        "rigor_definition", "rigor_references", "rigor_symbols", "rigor_annotate", "rigor_sig_gen", "rigor_explain",
        "rigor_coverage"
      )
    end

    it "includes an inputSchema for each tool" do
      resp = request(id: 2, method: "tools/list")

      resp.dig("result", "tools").each do |tool|
        expect(tool["inputSchema"]).to be_a(Hash), "#{tool['name']} has no inputSchema"
        expect(tool["inputSchema"]["type"]).to eq("object")
      end
    end
  end

  describe "tools/call with an unknown name" do
    it "returns a -32602 error" do
      resp = tool_call("rigor_nonexistent")

      expect(resp["result"]).to be_nil
      expect(resp.dig("error", "code")).to eq(-32_602)
    end
  end

  # #3411 — a line that parses but is not a request object, and a tools/call whose params is not an object, are
  # answered rather than raising out of the loop. No CLI boot: none of these reaches a tool.
  describe "malformed messages" do
    [[{ "jsonrpc" => "2.0", "id" => 1, "method" => "ping" }], 7, "valid", "str", true, false, nil].each do |message|
      it "answers #{message.inspect} with -32600 and a null id" do
        resp = JSON.parse(JSON.generate(server.handle(message)))

        expect(resp["id"]).to be_nil
        expect(resp.dig("error", "code")).to eq(-32_600)
        expect(resp).not_to have_key("result")
      end
    end

    [[1], "rigor_explain", 5, true].each do |params|
      it "answers a tools/call whose params is #{params.inspect} with -32602, keeping its id" do
        resp = request(id: 3, method: "tools/call", params: params)

        expect(resp["id"]).to eq(3)
        expect(resp.dig("error", "code")).to eq(-32_602)
      end
    end

    it "reads a tools/call with no params as one with empty params, so it names no tool" do
      resp = request(id: 5, method: "tools/call")

      expect(resp.dig("error", "code")).to eq(-32_602)
      expect(resp.dig("error", "message")).to eq("Unknown tool: nil")
    end

    it "still answers ping whose params is not an object" do
      expect(request(id: 4, method: "ping", params: [1])).to eq("jsonrpc" => "2.0", "id" => 4, "result" => {})
    end
  end

  # ------------------------------------------------------------------ #
  # Revision 2026-07-28 (ADR-33 WD9): no handshake; each request names its version and the client's capabilities in
  # `params._meta`, and each result says it is complete. Only `server.handle` runs — no CLI boot except the one
  # tools/call example.
  # ------------------------------------------------------------------ #

  describe "revision 2026-07-28" do
    let(:modern_meta) do
      {
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => {}
      }
    end

    def modern(method, params = {}, meta: modern_meta)
      request(id: "m1", method: method, params: params.merge("_meta" => meta))
    end

    it "answers server/discover with its versions, capabilities, server info and cache hints" do
      result = modern("server/discover").fetch("result")

      expect(result).to include(
        "resultType" => "complete",
        "supportedVersions" => ["2026-07-28"],
        "ttlMs" => described_class::CACHE_TTL_MS,
        "cacheScope" => "public"
      )
      expect(result["capabilities"]).to eq(
        "tools" => { "listChanged" => false }, "resources" => {},
        "extensions" => { "io.modelcontextprotocol/skills" => {} }
      )
      expect(result.dig("_meta", "io.modelcontextprotocol/serverInfo"))
        .to eq({ "name" => "rigor", "version" => Rigor::VERSION })
    end

    it "marks tools/list complete and cacheable, with the same tools the legacy list has" do
      result = modern("tools/list").fetch("result")

      expect(result).to include("resultType" => "complete", "ttlMs" => described_class::CACHE_TTL_MS,
                                "cacheScope" => "public")
      expect(result.dig("_meta", "io.modelcontextprotocol/serverInfo", "name")).to eq("rigor")
      expect(result["tools"]).to eq(request(id: 2, method: "tools/list").dig("result", "tools"))
    end

    it "marks a tools/call result complete and keeps the tool's content" do
      result = modern("tools/call", { "name" => "rigor_explain", "arguments" => { "rule" => "call.undefined-method" } })
               .fetch("result")

      expect(result["resultType"]).to eq("complete")
      expect(result.dig("_meta", "io.modelcontextprotocol/serverInfo", "name")).to eq("rigor")
      expect(result["isError"]).to be(false)
      expect(result.dig("content", 0, "text")).to include("call.undefined-method")
    end

    it "keeps an unknown tool a -32602 error, with no result" do
      resp = modern("tools/call", { "name" => "rigor_nonexistent" })

      expect(resp["result"]).to be_nil
      expect(resp.dig("error", "code")).to eq(-32_602)
    end

    it "keeps a result's own _meta beside the server info" do
      result = server.send(:complete, { _meta: { "x" => 1 } })

      expect(result[:_meta]).to include("x" => 1, "io.modelcontextprotocol/serverInfo" => hash_including(name: "rigor"))
    end

    it "still answers ping, which the revision dropped" do
      expect(modern("ping")["result"]).to include("resultType" => "complete")
    end

    it "refuses an unsupported version with -32022, naming the supported and requested versions" do
      resp = modern("tools/list", meta: modern_meta.merge("io.modelcontextprotocol/protocolVersion" => "1900-01-01"))

      expect(resp["error"]).to include("code" => -32_022)
      expect(resp.dig("error", "data")).to eq({ "supported" => ["2026-07-28"], "requested" => "1900-01-01" })
    end

    it "refuses a request without clientCapabilities with -32602" do
      resp = modern("tools/list", meta: modern_meta.except("io.modelcontextprotocol/clientCapabilities"))

      expect(resp.dig("error", "code")).to eq(-32_602)
      expect(resp.dig("error", "message")).to include("clientCapabilities")
    end

    it "refuses server/discover without a protocol version with -32602" do
      resp = request(id: 3, method: "server/discover")

      expect(resp.dig("error", "code")).to eq(-32_602)
      expect(resp.dig("error", "message")).to include("protocolVersion")
    end

    it "refuses a non-string protocol version with -32602" do
      resp = modern("tools/list", meta: modern_meta.merge("io.modelcontextprotocol/protocolVersion" => 20_260_728))

      expect(resp.dig("error", "code")).to eq(-32_602)
    end

    it "answers an unknown method with -32601" do
      expect(modern("tools/nope").dig("error", "code")).to eq(-32_601)
    end

    it "answers initialize by the legacy handshake even when _meta names the new version" do
      result = modern("initialize").fetch("result")

      expect(result["protocolVersion"]).to eq(described_class::PROTOCOL_VERSION)
      expect(result).not_to have_key("resultType")
    end

    it "holds no era across requests: a legacy request after a modern one is answered the legacy way" do
      modern("server/discover")

      expect(request(id: 4, method: "tools/list")["result"]).not_to have_key("resultType")
      expect(request(id: 5, method: "ping")["result"]).to eq({})
    end

    it "treats a request whose _meta names no protocol version as legacy, clientCapabilities or not" do
      resp = request(id: 7, method: "tools/list",
                     params: { "_meta" => { "io.modelcontextprotocol/clientCapabilities" => {} } })

      expect(resp["error"]).to be_nil
      expect(resp["result"]).not_to have_key("resultType")
    end

    it "treats a legacy request whose _meta carries only a progress token as legacy" do
      resp = request(id: 6, method: "tools/list", params: { "_meta" => { "progressToken" => 1 } })

      expect(resp["result"]).not_to have_key("resultType")
    end

    # ADR-33 WD10: the gem's own skills/, served over the Skills extension. The manifest digests and Claude Code's size
    # limits are checked over the real tree in spec/rigor/mcp/skill_catalog_spec.rb; these pin the wire shape.
    describe "the Skills extension" do
      let(:catalog) { Rigor::MCP::SkillCatalog.load }
      let(:skill_uri) { "skill://rigor-mcp-setup/SKILL.md" }

      it "lists every bundled skill with its uri, front matter and manifest, cacheable and on one page" do
        result = modern("skills/list").fetch("result")

        expect(result).to include("resultType" => "complete", "ttlMs" => described_class::CACHE_TTL_MS,
                                  "cacheScope" => "public")
        expect(result).not_to have_key("nextCursor")
        expect(result["skills"]).to eq(JSON.parse(JSON.generate(catalog.entries)))
        expect(result["skills"].map { it["uri"] }).to include(skill_uri)
      end

      it "gets one skill by its SKILL.md uri" do
        result = modern("skills/get", { "uri" => skill_uri }).fetch("result")

        expect(result["resultType"]).to eq("complete")
        expect(result["skill"]).to eq(JSON.parse(JSON.generate(catalog.skill(skill_uri).entry)))
      end

      it "reads a skill file as markdown text whose bytes match its manifest entry" do
        result = modern("resources/read", { "uri" => skill_uri }).fetch("result")
        expect(result.fetch("contents").size).to eq(1)
        content = result.dig("contents", 0)
        entry = modern("skills/get", { "uri" => skill_uri }).dig("result", "skill", "resources", 0)

        expect(content).to include("uri" => skill_uri, "mimeType" => "text/markdown")
        expect(content["text"].bytesize).to eq(entry["size"])
        expect("sha256:#{Digest::SHA256.hexdigest(content['text'])}").to eq(entry["digest"])
        expect(result).to include("ttlMs" => described_class::CACHE_TTL_MS, "cacheScope" => "public")
      end

      it "lists the served files as resources" do
        resources = modern("resources/list").dig("result", "resources")

        expect(resources.map { it["uri"] }).to match_array(catalog.skills.flat_map(&:resources).map(&:uri))
        expect(resources.find { it["uri"] == skill_uri }).to include("name" => "rigor-mcp-setup",
                                                                     "mimeType" => "text/markdown")
      end

      it "answers -32602 with the uri for a skill or file it does not serve" do
        %w[skills/get resources/read].each do |method|
          resp = modern(method, { "uri" => "skill://nope/SKILL.md" })

          expect(resp["result"]).to be_nil
          expect(resp["error"]).to include("code" => -32_602, "data" => { "uri" => "skill://nope/SKILL.md" })
        end
        expect(modern("skills/get", { "uri" => "skill://rigor-mcp-setup/references/x.md" }).dig("error", "code"))
          .to eq(-32_602)
        expect(modern("resources/read").dig("error", "code")).to eq(-32_602)
      end

      it "answers -32602 for a cursor it never issued" do
        expect(modern("skills/list", { "cursor" => "abc" }).dig("error", "code")).to eq(-32_602)
        expect(modern("resources/list", { "cursor" => "abc" }).dig("error", "code")).to eq(-32_602)
      end

      it "serves none of it to a legacy request" do
        %w[skills/list skills/get resources/list resources/read].each do |method|
          expect(request(id: 8, method: method).dig("error", "code")).to eq(-32_601)
        end
        expect(request(id: 8, method: "initialize").dig("result", "capabilities"))
          .to eq({ "tools" => { "listChanged" => false } })
      end

      context "with skills turned off" do
        subject(:server) { described_class.new(err: StringIO.new, skills: false) }

        it "declares neither resources nor the extension, and answers the methods -32601" do
          expect(modern("server/discover").dig("result",
                                               "capabilities")).to eq({ "tools" => { "listChanged" => false } })
          %w[skills/list skills/get resources/list resources/read].each do |method|
            expect(modern(method).dig("error", "code")).to eq(-32_601)
          end
        end
      end

      it "reads the skills only at the first skills request, never at discover or a tool call" do
        allow(Rigor::MCP::SkillCatalog).to receive(:load).and_call_original
        modern("server/discover")
        modern("tools/list")
        modern("tools/call", { "name" => "rigor_explain", "arguments" => { "rule" => "call.undefined-method" } })
        expect(Rigor::MCP::SkillCatalog).not_to have_received(:load)

        modern("skills/list")
        modern("resources/read", { "uri" => skill_uri })
        expect(Rigor::MCP::SkillCatalog).to have_received(:load).once
      end

      # A slow boot pushes Claude Code past its server/discover probe, and a client that falls back to `initialize` is
      # never offered skills (ADR-33 WD10 d). `exe/rigor` loads `rigor/cli` at boot (26 light files, no engine), so this
      # pins the stronger in-process property: serving discover and the skills adds neither `rigor/cli` nor the engine.
      it "answers discover and the skills methods without loading rigor/cli" do
        lib = File.expand_path("../../../lib", __dir__)
        script = <<~RUBY
          require "rigor/mcp"
          meta = { "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                   "io.modelcontextprotocol/clientCapabilities" => {} }
          server = Rigor::MCP::Server.new
          [["server/discover", {}], ["skills/list", {}], ["resources/list", {}],
           ["skills/get", { "uri" => "#{skill_uri}" }], ["resources/read", { "uri" => "#{skill_uri}" }]].each do |m, p|
            raise m unless server.handle("id" => 1, "method" => m, "params" => p.merge("_meta" => meta)).key?("result")
          end
          puts $LOADED_FEATURES.grep(%r{/lib/rigor/cli(?:.rb|/)})
        RUBY
        out, status = Open3.capture2(RbConfig.ruby, "-I", lib, "-e", script, stdin_data: "")

        expect(status).to be_success
        expect(out).to be_empty
      end
    end
  end

  # Catalogue-only: no file I/O, so this block stays fast.
  describe "rigor_explain" do
    it "returns a JSON catalog entry for a known rule" do
      resp = tool_call("rigor_explain", { "rule" => "call.undefined-method" })

      expect(resp["error"]).to be_nil
      result = resp["result"]
      expect(result["isError"]).to be(false)
      text = result.dig("content", 0, "text")
      entries = JSON.parse(text)
      expect(entries).to be_an(Array)
      expect(entries.first["id"]).to eq("call.undefined-method")
    end

    it "returns the full catalog when no rule is given" do
      resp = tool_call("rigor_explain")

      entries = JSON.parse(resp.dig("result", "content", 0, "text"))
      expect(entries.size).to be > 1
      expect(entries.map { |e| e["id"] }).to include("call.undefined-method", "call.wrong-arity")
    end

    it "sets isError=true and exits with usage code for an unknown rule" do
      resp = tool_call("rigor_explain", { "rule" => "no.such.rule.xyz" })

      expect(resp["result"]["isError"]).to be(true)
    end
  end

  describe "rigor_check" do
    it "returns a JSON diagnostic report for a clean file" do
      resp = tool_call("rigor_check", { "paths" => ["lib/rigor/version.rb"] })

      expect(resp["error"]).to be_nil
      result = resp["result"]
      expect(result["isError"]).to be(false)
      parsed = JSON.parse(result.dig("content", 0, "text"))
      expect(parsed).to have_key("diagnostics")
      expect(parsed["diagnostics"]).to be_an(Array)
    end

    it "writes its cache under the spec's tmpdir, not the project's .rigor/cache" do
      tool_call("rigor_check", { "paths" => ["lib/rigor/version.rb"] })

      expect(Dir.glob(File.join(spec_cache_dir, "cache", "rbs.environment", "**", "*.entry"))).not_to be_empty
    end
  end

  describe "rigor_type_of" do
    it "returns missing-args error when file/line/col are absent" do
      resp = tool_call("rigor_type_of", { "file" => "lib/rigor/version.rb" })

      expect(resp.dig("error", "code")).to eq(-32_602)
    end

    it "returns the inferred type at a known location" do
      resp = tool_call("rigor_type_of",
                       { "file" => "lib/rigor/version.rb", "line" => 4, "col" => 15 })

      expect(resp["error"]).to be_nil
      result = resp["result"]
      expect(result["isError"]).to be(false)
      parsed = JSON.parse(result.dig("content", 0, "text"))
      expect(parsed["type"]).to be_a(String)
      expect(parsed["type"]).not_to be_empty
    end
  end

  describe "rigor_lens" do
    it "returns missing-arg error when files is absent or empty" do
      expect(tool_call("rigor_lens").dig("error", "code")).to eq(-32_602)
      expect(tool_call("rigor_lens", { "files" => [] }).dig("error", "code")).to eq(-32_602)
    end

    it "rejects a files value that is not a list of strings" do
      expect(tool_call("rigor_lens", { "files" => [5] }).dig("error", "code")).to eq(-32_602)
      expect(tool_call("rigor_lens", { "files" => { "a" => "b" } }).dig("error", "code")).to eq(-32_602)
    end

    # Every lens call runs in a project of its own: lens baselines every file under the configuration's `paths:`,
    # not only the ones it is asked about, and from this repository's root that is Rigor's whole lib/ — 21 minutes
    # on a CI worker, paid by whichever example ran first with the snapshot cold.
    def in_small_project(&)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "lib", "calc.rb"), "class Calc\n  def m(x) = 1\nend\n")
        Dir.chdir(dir, &)
      end
    end

    it "returns the lens/v0 document for a known file" do
      resp = in_small_project { tool_call("rigor_lens", { "files" => ["lib/calc.rb"] }) }

      expect(resp["error"]).to be_nil
      expect(resp.dig("result", "isError")).to be(false)
      document = JSON.parse(resp.dig("result", "content", 0, "text"))
      expect(document["schema"]).to eq("lens/v0")
      expect(document["files"].first).to include("path" => "lib/calc.rb", "status" => "ok")
    end

    it "keeps a command's SystemExit off the JSON-RPC channel and stays up" do
      cli = instance_double(Rigor::CLI)
      allow(cli).to receive(:run) do
        puts "usage" # rubocop:disable RSpec/Output -- writing to stdout is the point: the capture must hold it
        exit(3)
      end
      allow(Rigor::CLI).to receive(:new).and_return(cli)
      resp = nil
      expect { resp = tool_call("rigor_check", { "paths" => ["lib"] }) }.not_to output.to_stdout

      expect(resp.dig("result", "isError")).to be(true)
      expect(request(id: 10, method: "ping")["result"]).to eq({})
    end

    it "reports an error a command printed only to stderr as an error" do
      resp = tool_call("rigor_annotate", { "file" => "no/such/file.rb" })

      expect(resp.dig("result", "isError")).to be(true)
      expect(resp.dig("result", "content", 0, "text")).to include("no/such/file.rb")
    end

    it "reads a file named like a flag as a file, and stays up" do
      resp = in_small_project { tool_call("rigor_lens", { "files" => ["--version"] }) }

      expect(resp.dig("result", "isError")).to be(false)
      expect(JSON.parse(resp.dig("result", "content", 0, "text"))["files"].first["status"]).to eq("not_found")
      expect(request(id: 9, method: "ping")["result"]).to eq({})
    end
  end

  describe "rigor_annotate" do
    it "returns missing-arg error when file is absent" do
      resp = tool_call("rigor_annotate")

      expect(resp.dig("error", "code")).to eq(-32_602)
    end

    it "returns annotated source for a known file" do
      resp = tool_call("rigor_annotate", { "file" => "lib/rigor/version.rb" })

      expect(resp["error"]).to be_nil
      text = resp.dig("result", "content", 0, "text")
      expect(text).to include("VERSION")
    end
  end

  describe "rigor_triage" do
    it "returns a JSON triage report for a known path" do
      resp = tool_call("rigor_triage", { "paths" => ["lib/rigor/version.rb"] })

      expect(resp["error"]).to be_nil
      result = resp["result"]
      expect(result["isError"]).to be(false)
      parsed = JSON.parse(result.dig("content", 0, "text"))
      expect(parsed).to have_key("distribution")
    end

    it "threads --top= into argv when a top argument is provided" do
      argv = server.send(:build_argv, "rigor_triage", { "top" => 5 })
      expect(argv).to include("--top=5")
    end
  end

  describe "rigor_coverage" do
    it "returns a JSON precision-coverage report for a known path" do
      resp = tool_call("rigor_coverage", { "paths" => ["lib/rigor/version.rb"] })

      expect(resp["error"]).to be_nil
      result = resp["result"]
      expect(result["isError"]).to be(false)
      parsed = JSON.parse(result.dig("content", 0, "text"))
      expect(parsed).to have_key("by_file")
    end
  end

  describe "rigor_sig_gen" do
    def text_of(resp)
      resp.dig("result", "content", 0, "text")
    end

    it "threads --params= into argv when a params argument is provided" do
      argv = server.send(:build_argv, "rigor_sig_gen", { "params" => "observed" })
      expect(argv).to include("--params=observed")
    end

    # #1398 — an MCP client never sees stderr, so the "no test root observed" reason rides in the response.
    it "carries the observation report in the response under params=observed" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\ntest_paths:\n  - tests\n")
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "lib", "calc.rb"), "class Calc\n  def m(x) = 1\nend\n")

        resp = tool_call("rigor_sig_gen", { "params" => "observed", "paths" => [File.join(dir, "lib")],
                                            "config" => File.join(dir, ".rigor.yml") })

        expect(JSON.parse(text_of(resp)).fetch("observation"))
          .to eq("paths" => [], "missing" => [File.join(dir, "tests")])
      end
    end

    # #2078 — the server runs wherever its client started it; the test roots are found under the config file's
    # directory, not the server's working directory.
    it "auto-detects the test roots under the config file's directory, not the server's working directory" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
        FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "spec")])
        File.write(File.join(dir, "lib", "calc.rb"), "class Calc\n  def m(x) = 1\nend\n")
        File.write(File.join(dir, "spec", "calc_spec.rb"), "Calc.new.m(42)\n")

        resp = Dir.mktmpdir do |elsewhere|
          Dir.chdir(elsewhere) do
            tool_call("rigor_sig_gen", { "params" => "observed", "config" => File.join(dir, ".rigor.yml") })
          end
        end

        payload = JSON.parse(text_of(resp))
        expect(payload.fetch("observation")).to eq("paths" => [File.join(dir, "spec")], "missing" => [])
        expect(payload.fetch("candidates").map { it["rbs"] }).to include("def m: (Integer) -> 1")
      end
    end

    # The previous example's project without `params`: a test root is there to observe, so the report's
    # absence is the policy's doing, not a missing root's.
    it "omits the observation report under the default params policy" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
        FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "spec")])
        File.write(File.join(dir, "lib", "calc.rb"), "class Calc\n  def m(x) = 1\nend\n")
        File.write(File.join(dir, "spec", "calc_spec.rb"), "Calc.new.m(42)\n")

        payload = JSON.parse(text_of(tool_call("rigor_sig_gen", { "config" => File.join(dir, ".rigor.yml") })))

        expect(payload).not_to have_key("observation")
        expect(payload.fetch("candidates")).not_to be_empty
      end
    end

    # #1991 — sig-gen read a missing path as empty and returned `{"candidates": []}` with nothing to say why.
    # The entry must match the one rigor_check gives the same path.
    it "reports a missing path the way rigor_check does" do
      sig_gen = JSON.parse(text_of(tool_call("rigor_sig_gen", { "paths" => ["missing.rb"] })))
      check = JSON.parse(text_of(tool_call("rigor_check", { "paths" => ["missing.rb"] })))
      entry = { "path" => "missing.rb", "line" => 1, "column" => 1, "severity" => "error",
                "message" => "no such file or directory" }

      expect(sig_gen.fetch("diagnostics")).to include(include(entry))
      expect(check.fetch("diagnostics")).to include(include(entry))
    end

    # Positive control: an existing path has no diagnostics key at all.
    it "omits diagnostics for an existing path" do
      Dir.mktmpdir do |dir|
        file = File.join(dir, "calc.rb")
        File.write(file, "class Calc\n  def m(x) = 1\nend\n")

        resp = tool_call("rigor_sig_gen", { "paths" => [file] })

        expect(resp.dig("result", "isError")).to be(false)
        expect(JSON.parse(text_of(resp))).not_to have_key("diagnostics")
      end
    end
  end

  # #1992 — a `config` naming no file ran with the default configuration and said nothing. Every tool that takes a
  # `config` argument is a row here; a tool added to TOOLS with a `config` belongs in this table too.
  describe "config argument naming no file" do
    def text_of(resp)
      resp.dig("result", "content", 0, "text")
    end

    # Each tool's minimal arguments for one existing Ruby file, so the only thing that can fail is the config.
    config_tool_args = {
      "rigor_check" => ->(file) { { "paths" => [file] } },
      "rigor_type_of" => ->(file) { { "file" => file, "line" => 1, "col" => 1 } },
      "rigor_triage" => ->(file) { { "paths" => [file] } },
      "rigor_lens" => ->(file) { { "files" => [file] } },
      "rigor_definition" => ->(file) { { "target" => "#{file}:2:7" } },
      "rigor_references" => ->(file) { { "target" => "#{file}:2:7" } },
      "rigor_symbols" => ->(_file) { { "query" => "Calc" } },
      "rigor_annotate" => ->(file) { { "file" => file } },
      "rigor_sig_gen" => ->(file) { { "paths" => [file] } },
      "rigor_coverage" => ->(file) { { "paths" => [file] } }
    }

    config_tool_args.each do |tool, args_for|
      it "reports a missing config as an error for #{tool}" do
        Dir.mktmpdir do |dir|
          file = File.join(dir, "calc.rb")
          File.write(file, "class Calc\n  def m(x) = 1\nend\n")

          ["missing.yml", "--help"].each do |config|
            resp = tool_call(tool, args_for.call(file).merge("config" => config))

            expect(resp.dig("result", "isError")).to be(true), "config #{config.inspect}: #{resp.inspect}"
            expect(text_of(resp)).to include("config file not found: #{config}")
          end
        end
      end

      # Positive control: an existing config file is read and the tool runs.
      it "still runs #{tool} with an existing config file" do
        Dir.mktmpdir do |dir|
          file = File.join(dir, "calc.rb")
          config = File.join(dir, "rigor.yml")
          File.write(file, "class Calc\n  def m(x) = 1\nend\n")
          File.write(config, "paths:\n  - #{dir}\n")

          resp = tool_call(tool, args_for.call(file).merge("config" => config))

          expect(text_of(resp)).not_to include("config file not found")
          expect(resp.dig("result", "isError")).to be(false)
        end
      end
    end
  end

  # #3413 — a config the command refuses before loading (a directory, an unreadable file, a value that is not a
  # string) is the command's usage error, not an internal error out of the second, audit-only load.
  describe "config argument the command refuses" do
    def unusable_configs(dir)
      locked = File.join(dir, "locked.yml")
      File.write(locked, "paths: []\n")
      File.chmod(0o000, locked)
      configs = { "a directory" => dir, "a non-string" => 5, "a NUL byte" => "a\0b" }
      configs["an unreadable file"] = locked unless File.readable?(locked) # root reads anything
      configs
    end

    it "loads none of them for the warnings block, so no Errno or TypeError escapes" do
      Dir.mktmpdir do |dir|
        unusable_configs(dir).each do |label, config|
          expect(server.send(:config_warnings, config)).to eq([]), label
        end
      end
    end

    it "still surfaces a failure inside ConfigAudit" do
      Dir.mktmpdir do |dir|
        config = File.join(dir, "rigor.yml")
        File.write(config, "paths: []\n")
        allow(Rigor::ConfigAudit).to receive(:warnings).and_raise(RuntimeError, "audit bug")

        expect { server.send(:config_warnings, config) }.to raise_error(RuntimeError, "audit bug")
      end
    end

    it "returns the command's own usage error with isError for rigor_annotate" do
      Dir.mktmpdir do |dir|
        file = File.join(dir, "ok.rb")
        File.write(file, "x = 1\n")
        expected = {
          "a directory" => "config path is a directory: #{dir}",
          "a non-string" => "config file not found: 5",
          "a NUL byte" => 'config file not found: "a\u0000b"',
          "an unreadable file" => "config file not readable: "
        }

        unusable_configs(dir).each do |label, config|
          resp = tool_call("rigor_annotate", { "file" => file, "config" => config })

          expect(resp.dig("result", "isError")).to be(true), label
          expect(resp.dig("result", "content", 0, "text")).to include(expected.fetch(label)), label
          expect(resp.dig("result", "content", 0, "text")).not_to include("Internal error"), label
        end
      end
    end
  end

  # #3432 option B — stdin is the server's JSON-RPC channel, so a `config` (or an include it pulls in) that is not a
  # regular file is the command's usage error. `/dev/null` stands in for `/dev/stdin` and a FIFO, which a regression
  # would block on.
  describe "config argument that is not a regular file" do
    it "is refused with isError, for the config itself and for an include" do
      Dir.mktmpdir do |dir|
        file = File.join(dir, "ok.rb")
        File.write(file, "x = 1\n")
        including = File.join(dir, "including.yml")
        File.write(including, "includes: [#{File::NULL}]\n")

        [File::NULL, including].each do |config|
          resp = tool_call("rigor_annotate", { "file" => file, "config" => config })

          expect(resp.dig("result", "isError")).to be(true), config
          expect(resp.dig("result", "content", 0, "text"))
            .to include("config path is not a regular file: #{File::NULL}"), config
        end
        expect(Rigor::Configuration::Loader.regular_files_only?).to be(false)
      end
    end

    # Issue #3472 — the same rule covers the other files a configuration names: a `baseline:` naming a
    # FIFO refuses the check call with `isError` instead of blocking the server on the read.
    it "refuses a baseline that is not a regular file with isError instead of blocking" do
      Dir.mktmpdir do |dir|
        fifo = File.join(dir, "baseline.yml")
        File.mkfifo(fifo)
        config = File.join(dir, "cfg.yml")
        File.write(config, "paths: [#{dir}]\nbaseline: #{fifo}\n")

        resp = Timeout.timeout(30) { tool_call("rigor_check", { "config" => config }) }

        expect(resp.dig("result", "isError")).to be(true)
        expect(resp.dig("result", "content", 0, "text"))
          .to include("baseline path is not a regular file: #{fifo}")
        expect(resp.dig("result", "content", 0, "text")).not_to include("Internal error")
        expect(Rigor::Configuration::Loader.regular_files_only?).to be(false)
      end
    end

    # Issue #3472 (review) — a FIFO `*.rbs` inside `signature_paths:` refuses the check call the same
    # way, end to end: the signature readers that run before the environment build must not block, so
    # the call answers `isError` with the refusal instead of hanging the server.
    it "refuses a signature file that is not a regular file with isError instead of blocking" do
      Dir.mktmpdir do |dir|
        sig_dir = File.join(dir, "sig")
        FileUtils.mkdir_p(sig_dir)
        fifo = File.join(sig_dir, "held.rbs")
        File.mkfifo(fifo)
        File.write(File.join(dir, "a.rb"), "x = 1\n")
        config = File.join(dir, "cfg.yml")
        File.write(config, "paths: [#{dir}]\nsignature_paths: [#{sig_dir}]\n")

        resp = Timeout.timeout(30) { tool_call("rigor_check", { "config" => config }) }

        expect(resp.dig("result", "isError")).to be(true)
        expect(resp.dig("result", "content", 0, "text"))
          .to include("signature path is not a regular file: #{fifo}")
        expect(resp.dig("result", "content", 0, "text")).not_to include("Internal error")
        expect(Rigor::Configuration::Loader.regular_files_only?).to be(false)
      end
    end

    # Issue #3472 (round 2) — a FIFO `*.rb` inside a source directory is skipped at expansion under the
    # restriction, so the check call answers instead of blocking on whichever reader reaches it first.
    it "skips a FIFO source file with isError=false instead of blocking" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\n")
        File.mkfifo(File.join(dir, "held.rb"))
        config = File.join(dir, "cfg.yml")
        File.write(config, "paths: [#{dir}]\n")

        resp = Timeout.timeout(30) { tool_call("rigor_check", { "config" => config }) }

        expect(resp.dig("result", "isError")).to be(false)
        expect(Rigor::Configuration::Loader.regular_files_only?).to be(false)
      end
    end

    # Writes `requests` to a real `rigor mcp` in `dir`, keeps its stdin open as a client does, and answers the
    # responses by id that arrive within the deadline.
    def serve(dir, requests, deadline_seconds: 120)
      exe = File.expand_path("../../../exe/rigor", __dir__)
      Open3.popen3(RbConfig.ruby, exe, "mcp", chdir: dir) do |stdin, stdout, _stderr, wait|
        stdin.write(requests.map { |request| "#{JSON.generate(request)}\n" }.join)
        stdin.flush
        answers = read_answers(stdout, requests.size, deadline_seconds)
        stdin.close
        Process.kill("KILL", wait.pid) unless wait.join(10)
        answers
      end
    end

    def read_answers(stdout, count, deadline_seconds)
      answers = {}
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline_seconds
      while answers.size < count
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break unless remaining.positive? && stdout.wait_readable(remaining)

        line = stdout.gets or break
        answer = JSON.parse(line)
        answers[answer["id"]] = answer
      end
      answers
    end

    # The real hazard, through a real `rigor mcp`: a `config` of `/dev/stdin` names the JSON-RPC channel itself. It
    # is refused without reading the channel, so the call after it is still answered.
    it "refuses /dev/stdin through a real server and keeps answering the requests behind it" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "ok.rb"), "x = 1\n")
        stdin_config = { "file" => "ok.rb", "config" => "/dev/stdin" }
        requests = [
          { "jsonrpc" => "2.0", "id" => 0, "method" => "initialize", "params" => {} },
          { "jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
            "params" => { "name" => "rigor_annotate", "arguments" => stdin_config } },
          { "jsonrpc" => "2.0", "id" => 2, "method" => "tools/call",
            "params" => { "name" => "rigor_explain", "arguments" => { "rule" => "call.undefined-method" } } }
        ]
        responses = serve(dir, requests)

        expect(responses.keys).to contain_exactly(0, 1, 2)
        expect(responses.dig(1, "result", "isError")).to be(true)
        expect(responses.dig(1, "result", "content", 0, "text"))
          .to include("config path is not a regular file: /dev/stdin")
        expect(responses.dig(2, "result", "isError")).to be(false)
      end
    end
  end

  describe "config_path session default" do
    # A blank per-call `config` names no file: the session default applies, and `--config=` never reaches the CLI.
    it "is used when the per-call config is blank" do
      s = described_class.new(config_path: "/tmp/session.yml", err: StringIO.new)

      ["", "   "].each do |blank|
        argv = s.send(:build_argv, "rigor_check", { "paths" => ["lib/"], "config" => blank })
        expect(argv).to include("--config=/tmp/session.yml")
        expect(argv).not_to include("--config=")
      end
    end

    it "is threaded into build_argv as a --config flag" do
      s = described_class.new(config_path: "/tmp/fake.yml", err: StringIO.new)
      # We test the private helper directly to avoid needing a real config file.
      argv = s.send(:build_argv, "rigor_check", { "paths" => ["lib/"] })

      expect(argv).to include("--config=/tmp/fake.yml")
    end

    it "is overridden by a per-call config argument" do
      s = described_class.new(config_path: "/tmp/session.yml", err: StringIO.new)
      argv = s.send(:build_argv, "rigor_check",
                    { "paths" => ["lib/"], "config" => "/tmp/call.yml" })

      expect(argv).to include("--config=/tmp/call.yml")
      expect(argv).not_to include("--config=/tmp/session.yml")
    end
  end

  describe "build_argv exact argv (pins each args[...] read)" do
    it "builds the full rigor_check argv including config and every path" do
      expect(server.send(:build_argv, "rigor_check", { "config" => "custom.yml", "paths" => %w[lib app] }))
        .to eq(["check", "--format=json", "--no-stats", "--config=custom.yml", "--", "lib", "app"])
    end

    it "builds rigor_type_of from file:line:col, nil when any is missing" do
      expect(server.send(:build_argv, "rigor_type_of", { "file" => "a.rb", "line" => 3, "col" => 5 }))
        .to eq(["type-of", "--format=json", "--", "a.rb:3:5"])
      expect(server.send(:build_argv, "rigor_type_of", { "file" => "a.rb" })).to be_nil
    end

    it "builds the full rigor_triage argv including --top and every path" do
      expect(server.send(:build_argv, "rigor_triage", { "top" => 10, "paths" => ["lib"] }))
        .to eq(["triage", "--format=json", "--top=10", "--", "lib"])
    end

    it "builds the full rigor_sig_gen argv including --params and every path" do
      expect(server.send(:build_argv, "rigor_sig_gen", { "params" => "observed", "paths" => ["lib"] }))
        .to eq(["sig-gen", "--print", "--format=json", "--params=observed", "--", "lib"])
    end
  end

  # #3412 — the inputSchema `required` lists are exactly what the server refuses a call for, and a refusal names the
  # argument rather than reading as an unknown tool. Only `build_argv` and the refusal run: no CLI boot.
  describe "required arguments" do
    let(:full_arguments) do
      {
        "rigor_check" => { "paths" => ["lib"] },
        "rigor_type_of" => { "file" => "a.rb", "line" => 1, "col" => 1 },
        "rigor_triage" => { "paths" => ["lib"] },
        "rigor_lens" => { "files" => ["a.rb"] },
        "rigor_definition" => { "target" => "Calc#m" },
        "rigor_references" => { "target" => "Calc#m" },
        "rigor_symbols" => { "query" => "Calc" },
        "rigor_annotate" => { "file" => "a.rb" },
        "rigor_sig_gen" => { "paths" => ["lib"] },
        "rigor_explain" => { "rule" => "call" },
        "rigor_coverage" => { "paths" => ["lib"] }
      }
    end

    it "covers every tool" do
      expect(full_arguments.keys).to match_array(described_class::TOOLS.map { |tool| tool[:name] })
    end

    described_class::REQUIRED_ARGUMENTS.each do |name, required|
      it "runs #{name} with every argument, and refuses it without each required one (#{required.inspect})" do
        arguments = full_arguments.fetch(name)
        expect(server.send(:build_argv, name, arguments)).not_to be_nil
        (arguments.keys - required).each do |optional|
          expect(server.send(:build_argv, name, arguments.except(optional))).not_to be_nil
        end
        required.each do |key|
          expect(server.send(:build_argv, name, arguments.except(key))).to be_nil
        end
      end
    end

    it "runs rigor_check and rigor_coverage without paths, leaving the paths to the configuration" do
      expect(server.send(:build_argv, "rigor_check", {})).to eq(["check", "--format=json", "--no-stats", "--"])
      expect(server.send(:build_argv, "rigor_coverage", {})).to eq(["coverage", "--format=json", "--"])
    end

    it "names the missing argument with -32602, not an unknown tool" do
      resp = tool_call("rigor_type_of", { "file" => "a.rb" })

      expect(resp.dig("error", "code")).to eq(-32_602)
      expect(resp.dig("error", "message")).to eq("Missing required argument for rigor_type_of: line, col")
    end

    it "refuses a files value that is not a non-empty list of strings without calling it unknown" do
      resp = tool_call("rigor_lens", { "files" => [5] })

      expect(resp.dig("error", "code")).to eq(-32_602)
      expect(resp.dig("error", "message")).to eq("Invalid argument for rigor_lens: files")
    end

    [nil, :absent].each do |arguments|
      it "reads #{arguments.inspect} arguments as an empty object, so an argument-less tool runs" do
        params = { "name" => "rigor_explain" }
        params["arguments"] = arguments unless arguments == :absent
        allow(Rigor::CLI).to receive(:new).and_return(instance_double(Rigor::CLI, run: 0))

        resp = JSON.parse(JSON.generate(server.handle({ "id" => 7, "method" => "tools/call", "params" => params })))

        expect(resp).to have_key("result")
        expect(Rigor::CLI).to have_received(:new).with(%w[explain --format=json], out: anything, err: anything)
      end
    end

    it "answers non-object arguments with -32602 under revision 2026-07-28 too" do
      meta = { "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
               "io.modelcontextprotocol/clientCapabilities" => {} }
      resp = request(id: 8, method: "tools/call",
                     params: { "name" => "rigor_explain", "arguments" => [], "_meta" => meta })

      expect(resp.dig("error", "code")).to eq(-32_602)
      expect(resp).not_to have_key("result")
    end

    [[], "x", 5, false].each do |arguments|
      it "answers arguments #{arguments.inspect} with -32602" do
        resp = request(id: 6, method: "tools/call", params: { "name" => "rigor_explain", "arguments" => arguments })

        expect(resp["id"]).to eq(6)
        expect(resp.dig("error", "code")).to eq(-32_602)
        expect(resp).not_to have_key("result")
      end
    end
  end

  describe "flag-shaped arguments are operands, not options" do
    def text_of(resp)
      resp.dig("result", "content", 0, "text")
    end

    it "ends the options before the paths of every path-taking tool" do
      {
        "rigor_check" => %w[check --format=json --no-stats],
        "rigor_triage" => %w[triage --format=json],
        "rigor_sig_gen" => %w[sig-gen --print --format=json],
        "rigor_coverage" => %w[coverage --format=json]
      }.each do |tool, head|
        expect(server.send(:build_argv, tool, { "paths" => ["--format=text", "--workers=4"] }))
          .to eq([*head, "--", "--format=text", "--workers=4"])
      end
    end

    it "ends the options before the file, the position and the rule" do
      expect(server.send(:build_argv, "rigor_annotate", { "file" => "--x.rb" }))
        .to eq(["annotate", "--no-color", "--", "--x.rb"])
      expect(server.send(:build_argv, "rigor_type_of", { "file" => "--x.rb", "line" => 1, "col" => 2 }))
        .to eq(["type-of", "--format=json", "--", "--x.rb:1:2"])
      expect(server.send(:build_argv, "rigor_explain", { "rule" => "--foo" }))
        .to eq(["explain", "--format=json", "--", "--foo"])
      expect(server.send(:build_argv, "rigor_explain", {})).to eq(["explain", "--format=json"])
    end

    it "does not let rigor_check read a path as --format" do
      resp = tool_call("rigor_check", { "paths" => ["--format=text"] })

      expect(JSON.parse(text_of(resp))).to have_key("diagnostics")
    end

    it "does not let rigor_triage read a path as --format" do
      resp = tool_call("rigor_triage", { "paths" => ["--format=text"] })

      expect(JSON.parse(text_of(resp))).to have_key("distribution")
    end

    it "does not let rigor_sig_gen read a path as --format" do
      resp = tool_call("rigor_sig_gen", { "paths" => ["--format=text"] })

      expect(JSON.parse(text_of(resp))).to have_key("candidates")
    end

    # #2206 — a skipped path beside a measured file is named in the result, not dropped with stderr.
    it "names a path rigor_coverage skips beside a measured file in a second text block" do
      Dir.mktmpdir do |dir|
        ok = File.join(dir, "ok.rb")
        File.write(ok, "x = 1\n")
        missing = File.join(dir, "missing.rb")

        resp = tool_call("rigor_coverage", { "paths" => [missing, ok] })

        expect(resp.dig("result", "isError")).to be(false)
        blocks = resp.dig("result", "content").map { |block| block["text"] }
        expect(blocks.size).to eq(2)
        expect(JSON.parse(blocks.first)).to have_key("summary")
        expect(blocks.last).to eq("#{missing}:1:1: warning: no such file or directory (skipped)\n")
      end
    end

    # #2206 — the MCP tool and the CLI word a missing path the same way, as `rigor check` does.
    it "reports a flag-shaped rigor_coverage path as a missing path, worded as the CLI words it" do
      resp = tool_call("rigor_coverage", { "paths" => ["--workers=4"] })

      expect(resp.dig("result", "isError")).to be(true)
      expect(text_of(resp)).to include("--workers=4:1:1: error: no such file or directory")
      expect(text_of(resp)).not_to include("not a file or directory")
    end

    it "reports a flag-shaped rigor_annotate file as a missing file" do
      resp = tool_call("rigor_annotate", { "file" => "--format=text" })

      expect(text_of(resp)).to include("file not found: --format=text")
    end

    it "reports a flag-shaped rigor_type_of file as a missing file" do
      resp = tool_call("rigor_type_of", { "file" => "--x.rb", "line" => 1, "col" => 1 })

      expect(text_of(resp)).to include("file not found: --x.rb")
    end

    it "reports a flag-shaped rigor_explain rule as an unknown rule" do
      resp = tool_call("rigor_explain", { "rule" => "--foo" })

      expect(resp.dig("result", "isError")).to be(true)
      expect(text_of(resp)).to include("Unknown rule: --foo")
    end

    # Guard: it passes with the fix removed; it only asserts the server survives such operands.
    it "survives paths named - and --" do
      %w[- --].each do |path|
        resp = tool_call("rigor_check", { "paths" => [path] })

        expect(resp["error"]).to be_nil
      end
      expect(request(id: 11, method: "ping")["result"]).to eq({})
    end
  end

  describe "call_tool error handling" do
    it "returns an internal-error result and logs when the CLI raises" do
      err = StringIO.new
      s = described_class.new(err: err)
      allow(Rigor::CLI).to receive(:new).and_raise(StandardError.new("kaboom"))

      resp = JSON.parse(JSON.generate(s.handle(
                                        "id" => 1, "method" => "tools/call",
                                        "params" => { "name" => "rigor_check", "arguments" => { "paths" => ["lib"] } }
                                      )))

      expect(resp["result"]["isError"]).to be(true)
      expect(resp.dig("result", "content", 0, "text")).to include("kaboom")
      expect(err.string).to include("rigor mcp:").and include("kaboom")
      # The backtrace is logged on its own lines (newline-joined), so the error output spans more than just the one
      # "rigor mcp:" line.
      expect(err.string.lines.count).to be > 2
    end
  end

  # #2231 — every tool that reads a configuration reports its ConfigAudit warnings, as `rigor check`'s JSON does: an
  # agent whose `.rigor.yml` says `undefined-method: "off"` (a key that does nothing) learns why the rule still fires.
  describe "config_warnings" do
    def with_inert_config(config = "undefined-method: \"off\"\ndisable:\n  - call.undefined-methdo\n")
      Dir.mktmpdir("rigor-mcp-config-warnings-") do |dir|
        file = File.join(dir, "a.rb")
        File.write(file, "x = 1\n")
        config_path = File.join(dir, ".rigor.yml")
        File.write(config_path, "paths:\n  - #{dir}\n#{config}")
        yield file, config_path
      end
    end

    def warning_block(resp)
      blocks = resp.dig("result", "content").drop(1)
      expect(blocks.size).to eq(1), resp.inspect
      JSON.parse(blocks.first.fetch("text")).fetch("config_warnings")
    end

    it "adds a config_warnings block naming the inert key and the inert disable: token" do
      with_inert_config do |file, config|
        resp = tool_call("rigor_annotate", { "file" => file, "config" => config })

        expect(resp.dig("result", "isError")).to be(false)
        expect(resp.dig("result", "content", 0, "text")).to include("x = 1")
        warnings = warning_block(resp)
        expect(warnings.map { |w| w["kind"] }).to contain_exactly("unknown_key", "disabled_rule")
        expect(warnings.find { |w| w["kind"] == "unknown_key" }["key"]).to eq("undefined-method")
        expect(warnings.find { |w| w["kind"] == "disabled_rule" }["token"]).to eq("call.undefined-methdo")
      end
    end

    it "reads the session default config when the call names none" do
      with_inert_config do |file, config|
        s = described_class.new(config_path: config, err: StringIO.new)
        resp = JSON.parse(JSON.generate(s.handle("id" => 1, "method" => "tools/call",
                                                 "params" => { "name" => "rigor_type_of",
                                                               "arguments" => { "file" => file, "line" => 1,
                                                                                "col" => 1 } })))

        # rigor_type_of also carries the ADR-126 shape notice, which is always the last block.
        resp["result"]["content"].pop
        expect(warning_block(resp).map { |w| w["kind"] }).to contain_exactly("unknown_key", "disabled_rule")
      end
    end

    it "appends the ADR-126 shape notice as its own block for rigor_type_of" do
      with_inert_config do |file, config|
        resp = tool_call("rigor_type_of", { "file" => file, "line" => 1, "col" => 1, "config" => config })
        texts = resp.dig("result", "content").map { |b| b.fetch("text") }

        expect(JSON.parse(texts.first)).to be_a(Hash)
        expect(texts.grep(/\Arigor: note .*type-of --format=json.*results/).size).to eq(1)
        expect(texts.last).to start_with("rigor: note")
        expect(JSON.parse(texts[1])).to have_key("config_warnings")
      end
    end

    it "appends the ADR-126 shape notice as its own block for rigor_explain" do
      resp = tool_call("rigor_explain", {})
      texts = resp.dig("result", "content").map { |b| b.fetch("text") }

      expect(JSON.parse(texts.first)).to be_a(Array).or be_a(Hash)
      expect(texts.size).to eq(2)
      expect(texts.last).to match(/\Arigor: note .*explain --format=json.*rules/)
    end

    it "leaves rigor_check with its own config_warnings and no second copy" do
      with_inert_config do |file, config|
        resp = tool_call("rigor_check", { "paths" => [file], "config" => config })

        expect(resp.dig("result", "content").size).to eq(1)
        warnings = JSON.parse(resp.dig("result", "content", 0, "text")).fetch("config_warnings")
        expect(warnings.map { |w| w["kind"] }).to contain_exactly("unknown_key", "disabled_rule")
      end
    end

    it "adds nothing when the configuration has no warnings" do
      with_inert_config("") do |file, config|
        resp = tool_call("rigor_annotate", { "file" => file, "config" => config })

        expect(resp.dig("result", "content").size).to eq(1)
      end
    end

    # Guard: rigor_explain takes no `config` argument and reads no configuration, so a session default that carries
    # warnings must not add a block to its output (the CONFIG_TOOLS filter).
    it "adds nothing to rigor_explain, which reads no configuration" do
      with_inert_config do |_file, config|
        s = described_class.new(config_path: config, err: StringIO.new)
        resp = JSON.parse(JSON.generate(s.handle("id" => 1, "method" => "tools/call",
                                                 "params" => { "name" => "rigor_explain", "arguments" => {} })))

        texts = resp.dig("result", "content").map { |b| b.fetch("text") }
        expect(texts.grep(/config_warnings/)).to be_empty
      end
    end

    # Guard: a configuration that does not load is the CLI's own error to report; the warnings lookup must not turn
    # it into an "Internal error".
    it "reports a broken configuration as the CLI's error, not an internal error" do
      with_inert_config do |file, _config|
        broken = File.join(File.dirname(file), "broken.yml")
        File.write(broken, "disable: [\n")

        resp = tool_call("rigor_annotate", { "file" => file, "config" => broken })

        text = resp.dig("result", "content", 0, "text")
        expect(text).not_to start_with("Internal error")
        expect(resp.dig("result", "content").size).to eq(1)
      end
    end
  end
end
