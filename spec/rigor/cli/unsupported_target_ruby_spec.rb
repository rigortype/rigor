# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/mcp/server"

# Issue #4150 — a `target_ruby` the parser does not support is the configuration error `rigor check` gives, in every
# command that reads project source: before, `sig-gen` and `unused` raised, `lens` reported a failed file, and
# `effects` and `baseline` answered from a run that had read no file and exited 0.
RSpec.describe "a command under an unsupported target_ruby" do
  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)

    [status, out.string, err.string]
  end

  def configure(target_ruby)
    File.write(".rigor.yml", "target_ruby: \"#{target_ruby}\"\npaths:\n  - lib\n")
  end

  # `Foo#bad` gives one `call.undefined-method`, so a baseline has a bucket, and `Foo#greet` one effect.
  def write_source
    File.write("lib/a.rb", "class Foo\n  UNUSED = 1\n  def greet = puts(\"hi\")\n  def bad = 1.nope\nend\n")
  end

  def in_project(target_ruby)
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("lib")
        write_source
        configure(target_ruby)
        yield
      end
    end
  end

  # The line `rigor check` prints for this configuration.
  def check_error
    status, out, = run_cli("check")
    expect(status).to eq(1)
    line = out.lines.grep(/target_ruby "2\.7" is not supported by this Rigor build/).first
    expect(line).to include(".rigor.yml:1:1: error: ")
    line
  end

  [
    %w[sig-gen],
    %w[sig-gen --print --format=json lib/a.rb],
    %w[sig-gen --diff],
    %w[sig-gen --write],
    %w[sig-gen --check],
    %w[unused],
    %w[unused lib],
    %w[lens lib/a.rb],
    %w[effects],
    %w[effects lib/a.rb],
    %w[effects explain],
    %w[effects diff]
  ].each do |argv|
    it "gives `check`'s configuration error for `rigor #{argv.join(' ')}`" do
      in_project("2.7") do
        expected = check_error

        status, out, err = run_cli(*argv)

        expect(err).to eq(expected)
        expect(out).to eq("")
        expect(status).to eq(1)
        expect(Dir.glob("sig/**/*.rbs")).to eq([])
      end
    end
  end

  it "writes no effect snapshot" do
    in_project("2.7") do
      expected = check_error

      status, out, err = run_cli("effects", "update")

      expect([status, out, err]).to eq([1, "", expected])
      expect(File.exist?(".rigor-effects.yml")).to be(false)
    end
  end

  it "does not report `No effect drift` against a snapshot that records nothing" do
    in_project("3.3") do
      File.delete("lib/a.rb")
      expect(run_cli("effects", "update").first).to eq(0)
      write_source
      configure("2.7")
      expected = check_error

      status, out, err = run_cli("effects", "check")

      expect([status, out, err]).to eq([1, "", expected])
    end
  end

  it "still lists the effect vocabulary, which reads no project source" do
    in_project("2.7") do
      status, out, = run_cli("effects", "--list-labels")

      expect(status).to eq(0)
      expect(out).to include("Effect vocabulary")
    end
  end

  it "writes no baseline" do
    in_project("2.7") do
      expected = check_error

      status, out, err = run_cli("baseline", "generate")

      expect([status, out, err]).to eq([1, "", expected])
      expect(File.exist?(".rigor-baseline.yml")).to be(false)
    end
  end

  [%w[baseline regenerate], %w[baseline drift], %w[baseline prune]].each do |argv|
    it "leaves a recorded baseline alone under `rigor #{argv.join(' ')}`" do
      in_project("3.3") do
        expect(run_cli("baseline", "generate").first).to eq(0)
        recorded = File.read(".rigor-baseline.yml")
        configure("2.7")
        expected = check_error

        status, out, err = run_cli(*argv)

        expect([status, out, err]).to eq([1, "", expected])
        expect(File.read(".rigor-baseline.yml")).to eq(recorded)
      end
    end
  end

  describe "through MCP" do
    def call_tool(name, arguments)
      server = Rigor::MCP::Server.new(err: StringIO.new)
      response = server.handle("jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
                               "params" => { "name" => name, "arguments" => arguments })
      response.fetch("result")
    end

    {
      "rigor_sig_gen" => {},
      "rigor_type_of" => { "file" => "lib/a.rb", "line" => 3, "col" => 7 },
      "rigor_lens" => { "files" => ["lib/a.rb"] }
    }.each do |name, arguments|
      it "answers `#{name}` with the configuration error as the tool's error" do
        in_project("2.7") do
          expected = check_error

          result = call_tool(name, arguments)

          expect(result.fetch(:isError)).to be(true)
          expect(result.fetch(:content).first.fetch(:text)).to eq(expected)
        end
      end
    end
  end

  describe "a supported target_ruby" do
    it "still generates signatures" do
      in_project("3.3") do
        status, out, = run_cli("sig-gen")

        expect(status).to eq(0)
        expect(out).to include("def greet: () -> nil")
      end
    end

    it "still reports unused constants" do
      in_project("3.3") do
        status, out, err = run_cli("unused")

        expect([status, err]).to eq([0, ""])
        expect(out).to include("Candidates — nothing reachable references these (1)")
      end
    end

    it "still answers lens" do
      in_project("3.3") do
        status, out, = run_cli("lens", "lib/a.rb")

        expect(status).to eq(0)
        expect(out).to include("class Foo")
      end
    end

    it "still records and checks the effect snapshot" do
      in_project("3.3") do
        expect(run_cli("effects", "update").first).to eq(0)
        expect(File.read(".rigor-effects.yml")).to include("Foo#greet")

        status, out, = run_cli("effects", "check")

        expect(status).to eq(0)
        expect(out).to include("No effect drift")
      end
    end

    it "still records and audits the baseline" do
      in_project("3.3") do
        expect(run_cli("baseline", "generate").first).to eq(0)
        expect(File.read(".rigor-baseline.yml")).to include("call.undefined-method")

        expect(run_cli("baseline", "drift")[0, 2]).to eq([0, "No drift detected.\n"])
      end
    end
  end
end
