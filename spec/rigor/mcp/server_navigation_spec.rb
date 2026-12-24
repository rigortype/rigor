# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/mcp"
require "rigor/navigation/listing"

# ADR-142 S4 (issue #4181) — each navigation tool's document is its CLI command's for the same arguments; contract
# `docs/internal-spec/mcp.md` § "Navigation tools".
RSpec.describe Rigor::MCP::Server do
  subject(:server) { described_class.new(err: StringIO.new) }

  around do |example|
    Dir.mktmpdir("rigor-mcp-navigation") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  before do
    write(".rigor.yml", "paths:\n  - lib\n")
    write("narrow.yml", "paths:\n  - lib/use.rb\n")
    write("lib/a.rb", <<~RUBY)
      class Base
        def greet = 1
        def lonely = 2
      end

      class Sub < Base
        def greet = super
      end

      class Other
        def greet = 3
      end
    RUBY
    write("lib/use.rb", <<~RUBY)
      class Use
        def run(thing)
          Sub.new.greet
          Base.new.greet
          Other.new.greet
          thing.greet
        end

        def names = [:greet, :greet, :greet, :greet, :greet, :greet, :greet]
      end
    RUBY
  end

  def write(path, source)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, source)
  end

  def tool_call(name, arguments)
    response = server.handle({ "id" => 1, "method" => "tools/call",
                               "params" => { "name" => name, "arguments" => arguments } })
    JSON.parse(JSON.generate(response))
  end

  def cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.new(argv, out: out, err: err).run
    [status, out.string, err.string]
  end

  # The tool's document and the command's, after asserting both ran to the same answer. `argv` is written out in
  # each example rather than read back from the server's mapping.
  def documents(tool, arguments, *argv)
    status, out, = cli(argv.first, "--format=json", *argv.drop(1))
    result = tool_call(tool, arguments).fetch("result")

    expect(result.fetch("isError")).to be(false), result.inspect
    expect(status).to be_between(0, 2)
    [JSON.parse(result.fetch("content").first.fetch("text")), JSON.parse(out)]
  end

  # One row per argument set: `[label, arguments, CLI flags and TARGET, the answer's status]`.
  {
    "rigor_definition" => [
      ["a symbol", { "target" => "Base#greet" }, %w[Base#greet], "ok"],
      ["a position", { "target" => "lib/use.rb:3:13" }, %w[lib/use.rb:3:13], "ok"],
      ["overrides", { "target" => "Base#greet", "overrides" => true }, %w[--overrides Base#greet], "ok"],
      ["overrides off", { "target" => "Base#greet", "overrides" => false }, %w[Base#greet], "ok"],
      ["a refused target", { "target" => "Base#missing" }, %w[Base#missing], "refused"],
      ["an unknown name", { "target" => "Nope::Base" }, %w[Nope::Base], "refused"],
      ["another config", { "target" => "Base#greet", "config" => "narrow.yml" },
       %w[--config=narrow.yml Base#greet], "refused"]
    ],
    "rigor_references" => [
      ["a symbol", { "target" => "Base#greet" }, %w[Base#greet], "ok"],
      ["a position", { "target" => "lib/a.rb:2:7" }, %w[lib/a.rb:2:7], "ok"],
      ["a page", { "target" => "Base#greet", "limit" => 2, "offset" => 1 },
       %w[--limit=2 --offset=1 Base#greet], "ok"],
      ["every mention", { "target" => "Base#greet", "mentions" => true }, %w[--mentions Base#greet], "ok"],
      ["a verdict", { "target" => "Base#greet", "verdict" => "foreign" }, %w[--verdict=foreign Base#greet], "ok"],
      ["a deadline", { "target" => "Base#greet", "deadline" => 0 }, %w[--deadline=0 Base#greet], "ok"],
      ["null options", { "target" => "Base#greet", "limit" => nil, "verdict" => nil, "mentions" => nil },
       %w[Base#greet], "ok"],
      ["a refused target", { "target" => "Base#missing" }, %w[Base#missing], "refused"],
      ["another config", { "target" => "Base#greet", "config" => "narrow.yml" },
       %w[--config=narrow.yml Base#greet], "refused"]
    ],
    "rigor_symbols" => [
      ["a match", { "query" => "greet" }, %w[greet], "ok"],
      ["no match", { "query" => "nothing_at_all" }, %w[nothing_at_all], "ok"],
      ["a page", { "query" => "greet", "limit" => 1, "offset" => 1 }, %w[--limit=1 --offset=1 greet], "ok"],
      ["a query with #", { "query" => "Base#" }, %w[Base#], "ok"],
      ["another config", { "query" => "greet", "config" => "narrow.yml" }, %w[--config=narrow.yml greet], "ok"]
    ]
  }.each do |tool, sets|
    sets.each do |label, arguments, argv, status|
      it "answers #{tool} with the command's document for #{label}" do
        over_mcp, over_cli = documents(tool, arguments, tool.delete_prefix("rigor_"), *argv)

        expect(over_mcp).to eq(over_cli)
        expect(over_mcp.fetch("status")).to eq(status)
      end
    end
  end

  # What makes the equalities above say something: each option changes the fixture's answer.
  it "reads a fixture on which every references option changes the document" do
    plain = documents("rigor_references", { "target" => "Base#greet" }, "references", "Base#greet").first

    [{ "limit" => 2 }, { "offset" => 1 }, { "mentions" => true }, { "verdict" => "foreign" },
     { "deadline" => 0 }].each do |option|
      result = tool_call("rigor_references", { "target" => "Base#greet" }.merge(option))

      expect(JSON.parse(result.dig("result", "content", 0, "text"))).not_to eq(plain), option.inspect
    end
  end

  it "reads a fixture on which every symbols option changes the document" do
    plain = documents("rigor_symbols", { "query" => "greet" }, "symbols", "greet").first

    [{ "limit" => 1 }, { "offset" => 1 }, { "config" => "narrow.yml" }].each do |option|
      result = tool_call("rigor_symbols", { "query" => "greet" }.merge(option))

      expect(JSON.parse(result.dig("result", "content", 0, "text"))).not_to eq(plain), option.inspect
    end
  end

  it "passes an empty query on, so the command refuses it as a usage error" do
    result = tool_call("rigor_symbols", { "query" => "" }).fetch("result")

    expect(result.fetch("isError")).to be(true)
    expect(result.dig("content", 0, "text")).to include("rigor symbols: QUERY must not be empty")
  end

  it "returns an ambiguous symbol's candidates as a result, not an error" do
    write("lib/b.rb", "module Deep\n  class Leaf\n    def go = 1\n  end\nend\n")

    over_mcp, over_cli = documents("rigor_definition", { "target" => "Leaf#go" }, "definition", "Leaf#go")

    expect(over_mcp).to eq(over_cli)
    expect(over_mcp.values_at("status", "candidates")).to eq(["ambiguous", ["Deep::Leaf#go"]])
  end

  # Guard: no navigation world is held between calls today, so no one line of the server can be removed to fail it.
  it "reads the files again on each call" do
    before_edit = tool_call("rigor_definition", { "target" => "Base#greet" })
    write("lib/a.rb", "\n#{File.read('lib/a.rb')}")

    over_mcp, over_cli = documents("rigor_definition", { "target" => "Base#greet" }, "definition", "Base#greet")

    expect(over_mcp).to eq(over_cli)
    expect(over_mcp).not_to eq(JSON.parse(before_edit.dig("result", "content", 0, "text")))
  end

  {
    "a limit below 1" => ["rigor_references", { "limit" => 0 }, "--limit must be at least 1"],
    "a fractional limit" => ["rigor_references", { "limit" => 1.5 }, "invalid argument: --limit=1.5"],
    "a false limit" => ["rigor_references", { "limit" => false }, "invalid argument: --limit=false"],
    "an unknown verdict" => ["rigor_references", { "verdict" => "bound" }, "invalid argument: --verdict=bound"],
    "a negative deadline" => ["rigor_references", { "deadline" => -1 }, "--deadline must not be negative"],
    "a non-boolean mentions" => ["rigor_references", { "mentions" => "false" }, "--mentions=false"],
    "a non-boolean overrides" => ["rigor_definition", { "overrides" => 1 }, "--overrides=1"],
    "a class symbol" => ["rigor_references", { "target" => "Base" }, "names no method"],
    "a flag-shaped target" => ["rigor_definition", { "target" => "--overrides" }, "got \"--overrides\""],
    "a missing file" => ["rigor_definition", { "target" => "nope.rb:1:1" }, "no such file: nope.rb"]
  }.each do |label, (tool, arguments, message)|
    it "returns the command's usage error with isError for #{label}" do
      result = tool_call(tool, { "target" => "Base#greet" }.merge(arguments)).fetch("result")

      expect(result.fetch("isError")).to be(true)
      expect(result.dig("content", 0, "text")).to include(message)
      expect(result.dig("content", 0, "text")).not_to include("Internal error")
    end
  end

  { "rigor_definition" => "target", "rigor_references" => "target", "rigor_symbols" => "query" }.each do |tool, key|
    [["Base#greet"], { "name" => "greet" }, true, 5].each do |operand|
      it "refuses #{tool} with -32602 for the #{key} #{operand.inspect}" do
        error = tool_call(tool, { key => operand }).fetch("error")

        expect(error.values_at("code", "message")).to eq([-32_602, "Invalid argument for #{tool}: #{key}"])
      end
    end

    it "runs #{tool} with a string #{key}" do
      expect(tool_call(tool, { key => "Base#greet" }).dig("result", "isError")).to be(false)
    end
  end

  describe "the descriptions (ADR-142 rule 3)" do
    let(:descriptions) { described_class::TOOLS.to_h { |tool| [tool[:name], tool[:description]] } }

    it "says an unresolved row is not a proven non-caller and no rows is not evidence of disuse" do
      expect(descriptions.fetch("rigor_references"))
        .to include("Unresolved rows are not proven non-callers")
        .and include("An answer with no rows is not evidence a method is unused")
        .and include("`not_seen`")
      expect(descriptions.fetch("rigor_definition")).to include("is not evidence a method is unused")
    end

    it "says a symbols answer with no rows is not evidence of absence or disuse" do
      expect(descriptions.fetch("rigor_symbols"))
        .to include("No rows is not evidence a name does not exist or is unused")
        .and include("`not_seen`")
        .and include("though either may still refuse it")
    end

    it "offers the verdicts the command lists" do
      tool = described_class::TOOLS.find { |candidate| candidate[:name] == "rigor_references" }

      expect(tool.dig(:inputSchema, :properties, :verdict, :enum)).to eq(Rigor::Navigation::Listing::DECIDED.map(&:to_s))
    end
  end
end
