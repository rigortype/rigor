# frozen_string_literal: true

require "rigor/language_server"
require "rigor/configuration"

# Issue #3561 (#143 S1) — `textDocument/definition` for locals, parameters and block parameters.
RSpec.describe Rigor::LanguageServer::DefinitionProvider do
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:configuration) { Rigor::Configuration.new("paths" => []) }
  # A strict double: the local lane reads the buffer's parse (`parse_for`) and nothing else, so a discovery fold, a
  # seeded scope or a scope index (`seeded_scope_for`, `discovery_seed_for`, `project_tables_for`,
  # `with_scope_index`) would raise.
  let(:project_context) do
    instance_double(Rigor::LanguageServer::ProjectContext, configuration: configuration).tap do |context|
      allow(context).to receive(:parse_for) do |path, entry|
        Prism.parse(entry.bytes, filepath: path, version: configuration.target_ruby)
      end
    end
  end
  let(:log) { [] }
  let(:provider) do
    described_class.new(buffer_table: buffer_table, project_context: project_context, log: ->(line) { log << line })
  end
  let(:uri) { "file:///tmp/definition.rb" }

  def open(text)
    buffer_table.open(uri: uri, bytes: text, version: 1)
  end

  def range(line, from, to) = { start: { line: line, character: from }, end: { line: line, character: to } }

  it "answers a local's declaration as a Location" do
    open("x = 1\nputs x\n")

    expect(provider.provide(uri: uri, line: 1, character: 5)).to eq([{ uri: uri, range: range(0, 0, 1) }])
    expect(log).to be_empty
  end

  it "answers a LocationLink, with the whole declaring write as its target range, when the client supports links" do
    open("value = 1\nputs value\n")

    expect(provider.provide(uri: uri, line: 1, character: 7, link_support: true)).to eq(
      [{ originSelectionRange: range(1, 5, 10), targetUri: uri, targetRange: range(0, 0, 9),
         targetSelectionRange: range(0, 0, 5) }]
    )
  end

  it "answers a block parameter" do
    open("[1].each do |item|\n  p item\nend\n")

    expect(provider.provide(uri: uri, line: 1, character: 4)).to eq([{ uri: uri, range: range(0, 13, 17) }])
  end

  # `あ😀` is 7 bytes and 3 UTF-16 code units: the line reads `s = "あ😀"; t = s` and `s` after `t = ` is unit 15.
  it "reads and writes positions in UTF-16 code units on a multibyte line" do
    open(%(s = "あ😀"; t = s\n))

    expect(provider.provide(uri: uri, line: 0, character: 15)).to eq([{ uri: uri, range: range(0, 0, 1) }])
  end

  it "answers a multibyte local's range in UTF-16 code units" do
    open("名前 = 1; p 名前\n")

    expect(provider.provide(uri: uri, line: 0, character: 11)).to eq([{ uri: uri, range: range(0, 0, 2) }])
  end

  it "answers null, logging no_target, on a multibyte string" do
    open(%(s = "あ😀"\n))

    expect(provider.provide(uri: uri, line: 0, character: 6)).to be_nil
    expect(log).to eq(["definition: null (no_target) for #{uri}"])
  end

  it "answers null, logging syntax_error, for a buffer that does not parse" do
    open("x = 1\ndef broken\n  x\n")

    expect(provider.provide(uri: uri, line: 0, character: 0)).to be_nil
    expect(log).to eq(["definition: null (syntax_error) for #{uri}"])
  end

  it "answers null, logging buffer_unsynced, for a buffer the server could not keep in sync" do
    open("x = 1\nx\n")
    buffer_table.apply_changes(
      uri: uri, changes: [{ range: { start: { line: 0 }, end: { line: 0, character: 0 } }, text: "y" }], version: 2
    )

    expect(provider.provide(uri: uri, line: 1, character: 0)).to be_nil
    expect(log).to eq(["definition: null (buffer_unsynced) for #{uri}"])
  end

  it "answers null, logging buffer_unsynced, for a document that is not open" do
    expect(provider.provide(uri: "file:///tmp/not_open.rb", line: 0, character: 0)).to be_nil
    expect(log).to eq(["definition: null (buffer_unsynced) for file:///tmp/not_open.rb"])
  end

  it "answers null, logging implicit_local, on the implicit it" do
    open("[1].each { it }\n")

    expect(provider.provide(uri: uri, line: 0, character: 11)).to be_nil
    expect(log).to eq(["definition: null (implicit_local) for #{uri}"])
  end

  it "answers the outer local an it reads" do
    open("it = 5\n[1].each { it }\n")

    expect(provider.provide(uri: uri, line: 1, character: 11)).to eq([{ uri: uri, range: range(0, 0, 2) }])
  end

  # A self call is the syntactic lane's (`definition_provider/syntactic_lane_spec.rb`), which reads the fold view;
  # this buffer is no file of the project, so the lane has nothing to answer from.
  it "answers null, logging no_target, on a method call" do
    fold = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    allow(project_context).to receive(:fold_view_for) { |**arguments| fold.fold_view_for(**arguments) }
    open("x = 1\ndef m = x\n")

    expect(provider.provide(uri: uri, line: 1, character: 8)).to be_nil
    expect(log).to eq(["definition: null (no_target) for #{uri}"])
  end

  it "answers null, logging no_target, for a line the buffer does not have" do
    open("x = 1\n")

    expect(provider.provide(uri: uri, line: 9, character: 0)).to be_nil
    expect(log).to eq(["definition: null (no_target) for #{uri}"])
  end

  it "runs no discovery fold and no ScopeIndexer.index" do
    allow(Rigor::Inference::ScopeIndexer).to receive(:index).and_call_original
    open("x = 1\nx\n")

    provider.provide(uri: uri, line: 1, character: 0)

    expect(Rigor::Inference::ScopeIndexer).not_to have_received(:index)
  end
end
