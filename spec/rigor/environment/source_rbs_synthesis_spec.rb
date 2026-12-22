# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

# Issue #1536 — the per-file digest the incremental session compares across an edit (ADR-89 WD1). It must move
# whenever what the loader would read for the file moves, from ANY loaded synthesizer, and must say "unknown"
# rather than guess when it cannot read an output.
RSpec.describe Rigor::Environment::SourceRbsSynthesis do
  let(:none) { described_class::NO_CONTRIBUTION }
  let(:path) { File.join(Dir.mktmpdir("rigor-source-rbs-digest-"), "a.rb") }

  before { File.write(path, "class A\nend\n") }
  after { FileUtils.rm_rf(File.dirname(path)) }

  # The digest reads only a plugin's id (and, with a store, its entry); no plugin needs to be loaded.
  def synthesizer(id, &body)
    plugin = Struct.new(:manifest).new(Struct.new(:id).new(id))
    [plugin, body]
  end

  def digest(*synthesizers)
    described_class.digest(synthesizers, path, nil)
  end

  it "answers the no-contribution sentinel when no synthesizer is loaded or none contributes" do
    expect(digest).to eq(none)
    expect(digest(synthesizer("a") { nil }, synthesizer("b") { "" })).to eq(none)
  end

  it "answers a hex digest that moves with the rendered RBS and with the plugin that rendered it" do
    string = digest(synthesizer("a") { "class A\n  def x: () -> String\nend\n" })
    integer = digest(synthesizer("a") { "class A\n  def x: () -> Integer\nend\n" })
    other_plugin = digest(synthesizer("b") { "class A\n  def x: () -> String\nend\n" })

    expect([string, integer, other_plugin]).to all(match(/\A\h{64}\z/))
    expect([string, integer, other_plugin].uniq.size).to eq(3)
  end

  it "reads a failed synthesis as one stable value, whatever its message says" do
    failed_on_line3 = digest(synthesizer("a") { [:error, "RBS::ParsingError: boom on line 3"] })

    expect(failed_on_line3).not_to eq(none)
    expect(digest(synthesizer("a") { [:error, "RBS::ParsingError: boom on line 4"] })).to eq(failed_on_line3)
  end

  it "leaves notices out, digesting a WD12 outcome as the RBS the loader reads from it" do
    rbs = "class A\n  def x: () -> String\nend\n"
    plain = digest(synthesizer("a") { rbs })

    expect(digest(synthesizer("a") { [:ok, rbs, ["`#: x` on line 3 was not honoured"]] })).to eq(plain)
    expect(digest(synthesizer("a") { [:ok, rbs, ["`#: x` on line 4 was not honoured"]] })).to eq(plain)
    expect(digest(synthesizer("a") { [:ok, "", ["nothing bound"]] })).to eq(none)
  end

  it "digests the RBS text whole, comments included" do
    # RBS reads a `# resolve-type-names:` magic comment at the start of a buffer, where rbs-inline copies a
    # `.rb` file's first comment line, so a comment line can change the environment (#1549).
    resolving = digest(synthesizer("a") { "# resolve-type-names: true\nclass A\nend\n" })

    expect(digest(synthesizer("a") { "# resolve-type-names: false\nclass A\nend\n" })).not_to eq(resolving)
  end

  it "moves when any one of several synthesizers' output moves" do
    fixed = synthesizer("a") { "class A\nend\n" }

    expect(digest(fixed, synthesizer("b") { "class A\n  def y: () -> void\nend\n" }))
      .not_to eq(digest(fixed, synthesizer("b") { "class A\n  def y: () -> bool\nend\n" }))
  end

  it "answers nil, never a guess, when an output cannot be digested" do
    expect(digest(synthesizer("a") { "class A\nend\n" }, synthesizer("b") { -> {} })).to be_nil
  end

  it "reads a raising synthesizer as no contribution, which is what the loader reads too" do
    expect(digest(synthesizer("a") { raise ArgumentError, "boom" })).to eq(none)
  end

  # Issue #4123 — a synthesizer parses the file for the configured target with the loaded Prism.
  it "synthesizes again under another target_ruby or another Prism" do
    store = Rigor::Cache::Store.new(root: File.join(File.dirname(path), "cache"))
    entry = Rigor::Cache::Descriptor::PluginEntry.new(id: "a", version: "1", config_hash: nil)
    plugin = Struct.new(:manifest, :plugin_entry).new(Struct.new(:id).new("a"), entry)
    calls = 0
    callable = ->(_path) { "class A\n  # #{calls += 1}\nend\n" }
    output = lambda do |target|
      Rigor::Source::ProjectParse.with_target(target) { described_class.output_for(plugin, callable, path, store) }
      calls
    end

    expect([output.call("3.3"), output.call("3.3"), output.call("3.4")]).to eq([1, 1, 2])
    stub_const("Prism::VERSION", "0.0.1")
    expect(output.call("3.3")).to eq(3)
  end
end
