# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/cli/mcp_command"

RSpec.describe Rigor::CLI::McpCommand do
  # Build the command with captured streams. The happy `#run` path boots a long-running stdio server loop (ADR-33), so
  # these examples exercise only the option parsing and the early-return branches — the unit-testable logic.
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  def command(argv)
    described_class.new(argv: argv, out: out, err: err)
  end

  describe "#parse_options" do
    it "defaults to the stdio transport and no config" do
      expect(command([]).send(:parse_options)).to eq(transport: "stdio", config: nil, skills: true)
    end

    it "reads --no-skills" do
      expect(command(["--no-skills"]).send(:parse_options)).to include(skills: false)
    end

    # #1992 — the --config value must name a file that exists, so the example makes one.
    it "reads --transport and --config" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          File.write("rigor.yml", "")
          options = command(["--transport=stdio", "--config=rigor.yml"]).send(:parse_options)
          expect(options).to eq(transport: "stdio", config: "rigor.yml", skills: true)
        end
      end
    end

    # #1992 — a session default naming no file is refused before the server would start. The option parser
    # raises, which Rigor::CLI#run turns into the usage exit.
    it "refuses a --config naming no file, before any server starts" do
      expect { command(["--config=missing.yml"]).send(:parse_options) }
        .to raise_error(Rigor::ConfigurationError, /config file not found: missing\.yml/)
    end

    it "returns :usage_error and prints the banner on an unknown flag" do
      cmd = command(["--nope"])
      expect(cmd.send(:parse_options)).to eq(:usage_error)
      expect(err.string).to include(described_class::USAGE)
    end
  end

  describe "#run" do
    it "rejects an unsupported transport with a usage exit (without booting a server)" do
      cmd = command(["--transport=websocket"])
      expect(cmd.run).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.string).to include("unsupported transport").and include("websocket")
    end

    it "returns a usage exit when option parsing fails" do
      expect(command(["--nope"]).run).to eq(Rigor::CLI::EXIT_USAGE)
    end

    # #4225: Ruby's default YJIT limit is one a cold `rigor_check` reaches, after which the server is slower than
    # with no JIT at all.
    it "enables YJIT with the server's memory limit before it serves" do
      allow(Rigor::Runtime::Jit).to receive(:enable_for_server)
      saved = $stdin
      $stdin = StringIO.new

      expect(command([]).run).to eq(0)
      expect(Rigor::Runtime::Jit).to have_received(:enable_for_server)
    ensure
      $stdin = saved
    end
  end
end
