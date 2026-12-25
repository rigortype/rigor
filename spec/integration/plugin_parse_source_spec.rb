# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# Issue #4143 — `Plugin::Base#parse_source` reads a plugin's project file as the configured `target_ruby` does. The
# expectations hold on prism 1.x and 2.x; CI's `prism-compat` job runs this file on 1.x.
RSpec.describe "Plugin::Base#parse_source" do
  # Valid up to Ruby 3.3, and a syntax error for every Prism's default version.
  let(:old_syntax) { "def fill(list, &blk) = list[0, &blk] = 1\n" }
  # Ruby 4.0 runs it; prism 2.x reports it for every `version:`, and `ParseErrorFilter` drops the report below 4.1.
  let(:const_write) { "def m; X ||= 1; end\n" }

  # Asks on the analysis thread, which has the target installed, and on a thread of its own, which has none.
  let(:plugin) do
    Class.new(Rigor::Plugin::Base) do
      manifest(id: "parse-probe", version: "0.1.0")

      producer(:readable) { |_params| !parse_source(io_boundary.read_file("dsl/probe.rb")).nil? }

      def diagnostics_for_file(path:, root:, **)
        source = io_boundary.read_file("dsl/probe.rb")
        answers = { "analysis" => parse_source(source), "own" => Thread.new { parse_source(source) }.value,
                    "producer" => producer_value(:readable) }
        answers.map do |name, answer|
          diagnostic(root, path: path, rule: name, severity: :info, message: answer ? "read" : "rejected")
        end
      end
    end
  end

  around { |example| Dir.mktmpdir("rigor-parse-source-") { |dir| Dir.chdir(dir) { example.run } } }

  before do
    stub_const("ParseProbe", plugin)
    Rigor::Plugin.unregister!
  end

  after { Rigor::Plugin.unregister! }

  def configuration(target)
    Rigor::Configuration.new("paths" => %w[lib], "target_ruby" => target, "plugins" => ["parse-probe"])
  end

  def answers(target, probe, cache_store: nil)
    { "lib/main.rb" => "1\n", "dsl/probe.rb" => probe }.each do |name, source|
      FileUtils.mkdir_p(File.dirname(name))
      File.binwrite(name, source)
    end
    Rigor::Plugin.unregister!
    requirer = ->(_name) { Rigor::Plugin.register(plugin) }
    runner = Rigor::Analysis::Runner.new(configuration: configuration(target), cache_store: cache_store,
                                         plugin_requirer: requirer)
    rows = guarded_run(runner).diagnostics.select { it.source_family == "plugin.parse-probe" }
    rows.to_h { [it.rule, it.message] }
  end

  def everywhere(answer) = { "analysis" => answer, "own" => answer, "producer" => answer }

  def instance(target)
    services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                           configuration: configuration(target))
    plugin.new(services: services)
  end

  it "reads a file whose syntax only the configured target accepts" do
    expect(answers("3.3", old_syntax)).to eq(everywhere("read"))
  end

  it "answers nil for a file the configured target rejects" do
    expect(answers("4.0", old_syntax)).to eq(everywhere("rejected"))
  end

  it "returns a file holding only an error the target Ruby does not raise" do
    expect(answers("4.0", const_write)).to eq(everywhere("read"))
  end

  it "filters for the configured target on a thread with none installed" do
    skip "prism 1.x never reports the shape" if Prism::VERSION.start_with?("1.")

    expect(answers("4.1", const_write)).to eq(everywhere("rejected"))
  end

  it "recomputes a producer's value under another target_ruby" do
    store = Rigor::Cache::Store.new(root: "cache")
    expect(answers("3.3", old_syntax, cache_store: store)["producer"]).to eq("read")
    expect(answers("4.0", old_syntax, cache_store: store)["producer"]).to eq("rejected")
  end

  it "keys a producer on the configured target where no analysis installed one" do
    FileUtils.mkdir_p("dsl")
    File.write("dsl/probe.rb", old_syntax)
    values = %w[3.3 4.0].map do |target|
      services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                             configuration: configuration(target),
                                             cache_store: Rigor::Cache::Store.new(root: "cache"))
      plugin.new(services: services).cache_for(:readable).call
    end
    expect(values).to eq([true, false])
  end

  it "parses with Prism's default, without raising, for a target Prism does not support" do
    expect(instance("2.7").parse_source("a = 1\n")).to be_a(Prism::ProgramNode)
    expect(instance("2.7").parse_source("def (")).to be_nil
  end

  it "returns a file whose invalid bytes are in a comment or after `__END__`" do
    ["x = 1 # \xff\n", "x = 1\n__END__\n\xff\n"].each do |source|
      expect(instance("4.0").parse_source(source.b)).to be_a(Prism::ProgramNode)
    end
  end

  it "reads the magic comment's encoding or UTF-8, not the String's own" do
    latin = "x = \"\xe9\"\n".dup.force_encoding(Encoding::ISO_8859_1)
    expect(instance("4.0").parse_source(latin)).to be_nil
    expect(instance("4.0").parse_source("# encoding: iso-8859-1\n#{latin.b}".b)).to be_a(Prism::ProgramNode)
  end

  it "filters an unsupported target's parse as the running Ruby, whatever this thread has installed" do
    stub_const("RUBY_VERSION", "4.0.10")
    node = Rigor::Source::ProjectParse.with_target("4.1") { instance("2.7").parse_source(const_write) }
    expect(node).to be_a(Prism::ProgramNode)
  end

  { "no configuration" => nil, "a configuration without `target_ruby`" => Object.new }.each do |name, stand_in|
    it "keeps `cache_for` working with #{name}, while `parse_source` raises" do
      services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                             configuration: stand_in,
                                             cache_store: Rigor::Cache::Store.new(root: "cache"))
      klass = Class.new(Rigor::Plugin::Base) { manifest(id: "parse-free", version: "0.1.0") }
      klass.producer(:answer) { |_params| 1 }
      expect(klass.new(services: services).cache_for(:answer).call).to eq(1)
      expect { klass.new(services: services).parse_source("1") }.to raise_error(NoMethodError)
    end
  end

  it "answers nil for bytes invalid in the source's encoding, and raises for a nil source" do
    expect(instance("4.0").parse_source("x = \"\xff\"\n".b)).to be_nil
    expect { instance("4.0").parse_source(nil) }.to raise_error(TypeError)
  end

  it "gives Prism `path` as the filepath" do
    node = instance("4.0").parse_source("__FILE__", path: Pathname("dsl/x.rb"))
    expect(node.statements.body.first.filepath).to eq("dsl/x.rb")
  end
end
