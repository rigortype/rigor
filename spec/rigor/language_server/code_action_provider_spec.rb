# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "rigor/language_server"
require "rigor/configuration"

# Issue #2728 — `textDocument/codeAction`. The suppression actions are pinned by their round trip: the buffer is
# checked as the server publishes it, the action's edit is applied, and the edited buffer is checked again. The edited
# text's exact shape is pinned in `suppression_edits_spec.rb`.
RSpec.describe Rigor::LanguageServer::CodeActionProvider do
  let(:writer) do
    Class.new do
      attr_reader :payloads

      def initialize = @payloads = []
      def write(payload) = @payloads << payload
    end.new
  end
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:project_context) do
    Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.new("paths" => []))
  end
  let(:publisher) do
    Rigor::LanguageServer::DiagnosticPublisher.new(writer: writer, buffer_table: buffer_table,
                                                   project_context: project_context)
  end
  let(:provider) do
    described_class.new(buffer_table: buffer_table, project_context: project_context,
                        published_version: publisher.method(:published_version))
  end

  let(:dir) { Dir.mktmpdir("rigor-lsp-code-action-") }
  let(:uri) { "file://#{File.join(dir, 'demo.rb')}" }

  around do |example|
    Dir.chdir(dir) { example.run }
    FileUtils.rm_rf(dir)
  end

  # Publishes `text` as buffer `version` and returns the diagnostics the client was sent.
  def publish(text, version)
    if version == 1
      buffer_table.open(uri: uri, bytes: text,
                        version: 1)
    else
      buffer_table.change(uri: uri,
                          bytes: text, version: version)
    end
    publisher.publish_for(uri)
    writer.payloads.last.dig(:params, :diagnostics)
  end

  def actions(diagnostics) = provider.provide(uri: uri, context: { diagnostics: diagnostics })

  def apply(text, action, version:)
    changes = action.dig(:edit, :documentChanges)
    expect(changes.size).to eq(1)
    change = changes.first
    expect(change[:textDocument]).to eq(uri: uri, version: version)
    change[:edits].reduce(text) do |acc, edit|
      Rigor::LanguageServer::IncrementalSync.apply(acc, edit.merge(text: edit[:newText]))
    end
  end

  def rules(diagnostics) = diagnostics.map { |diagnostic| diagnostic[:code] }

  # Applies the action titled `title` to `text` (version 1) and returns [edited text, the diagnostics it gets].
  def round_trip(text, title)
    action = actions(publish(text, 1)).find { |candidate| candidate[:title] == title }
    expect(action).not_to be_nil, "no action #{title.inspect}"
    edited = apply(text, action, version: 1)
    [edited, publish(edited, 2)]
  end

  describe "the round trip through the real check" do
    it "suppresses on the line: the diagnostic goes and no suppression.* diagnostic comes" do
      edited, after = round_trip("x = 1.foo\ny = 2\n", "Suppress call.undefined-method on this line")

      expect(edited).to eq("x = 1.foo  # rigor:disable call.undefined-method\ny = 2\n")
      expect(after).to be_empty
    end

    it "suppresses in the file" do
      edited, after = round_trip("# frozen_string_literal: true\nx = 1.foo\n",
                                 "Suppress call.undefined-method in this file")

      expect(edited).to eq("# frozen_string_literal: true\n# rigor:disable-file call.undefined-method\nx = 1.foo\n")
      expect(after).to be_empty
    end

    it "suppresses past multibyte text on a CRLF line" do
      text = "\"é😀\".bar\r\n2\r\n"
      edited, after = round_trip(text, "Suppress call.undefined-method on this line")

      expect(edited).to eq("\"é😀\".bar  # rigor:disable call.undefined-method\r\n2\r\n")
      expect(after).to be_empty
    end

    it "suppresses on a last line with no trailing newline" do
      _, after = round_trip("1\n1.foo", "Suppress call.undefined-method on this line")
      expect(after).to be_empty
    end

    it "puts a multi-line diagnostic's marker on its start line, where the engine matches it" do
      text = "1.foo(\n  2\n)\n"
      diagnostics = publish(text, 1)
      expect(diagnostics.map { |d| d.dig(:range, :start, :line) }).to eq([0])

      edited, after = round_trip(text, "Suppress call.undefined-method on this line")
      expect(edited).to eq("1.foo(  # rigor:disable call.undefined-method\n  2\n)\n")
      expect(after).to be_empty
    end

    it "offers one line action per rule on a shared line, and the two compose into one marker" do
      text = "1.foo; \"a\".upcase(1, 2, 3)\n"
      offered = actions(publish(text, 1)).map { |action| action[:title] }
      expect(offered).to include("Suppress call.undefined-method on this line",
                                 "Suppress call.wrong-arity on this line")

      edited, after = round_trip(text, "Suppress call.undefined-method on this line")
      expect(rules(after)).to eq(["call.wrong-arity"])

      action = actions(after).find { |candidate| candidate[:title] == "Suppress call.wrong-arity on this line" }
      final = apply(edited, action, version: 2)
      expect(final).to eq("1.foo; \"a\".upcase(1, 2, 3)  # rigor:disable call.undefined-method call.wrong-arity\n")
      expect(publish(final, 3)).to be_empty
    end

    it "suppresses a suppression.* diagnostic on the marker's own line" do
      edited, after = round_trip("# rigor:disable call.undefined-metod\n",
                                 "Suppress suppression.unknown-rule on this line")

      expect(edited).to eq("# rigor:disable call.undefined-metod suppression.unknown-rule\n")
      expect(after).to be_empty
    end

    it "offers only the file action for a diagnostic on a heredoc body line" do
      text = "x = <<~A\n  \#{1.foo}\nA\n"
      diagnostics = publish(text, 1)
      expect(diagnostics.map { |d| d.dig(:range, :start, :line) }).to eq([1])

      titles = actions(diagnostics).map { |action| action[:title] }
      expect(titles).not_to include("Suppress call.undefined-method on this line")
      _, after = round_trip(text, "Suppress call.undefined-method in this file")
      expect(after).to be_empty
    end
  end

  describe "what is offered" do
    it "offers nothing that edits once the buffer has moved past the version the diagnostics came from" do
      diagnostics = publish("x = 1.foo\n", 1)
      buffer_table.change(uri: uri, bytes: "\nx = 1.foo\n", version: 2)

      expect(actions(diagnostics).map do |action|
        action[:title]
      end).to eq(["Open the documentation for call.undefined-method"])
    end

    it "offers no edit to a client that does not apply versioned documentChanges" do
      diagnostics = publish("x = 1.foo\n", 1)
      offered = provider.provide(uri: uri, context: { diagnostics: diagnostics }, versioned_edits: false)

      expect(offered.map { |action| action[:title] }).to eq(["Open the documentation for call.undefined-method"])
    end

    it "opens the documentation through the server's command" do
      diagnostics = publish("x = 1.foo\n", 1)
      action = actions(diagnostics).find { |candidate| candidate.key?(:command) }

      expect(action).to include(kind: "quickfix", diagnostics: diagnostics)
      expect(action[:command]).to eq(title: "Open the documentation for call.undefined-method",
                                     command: "rigor.server.openRuleDocumentation",
                                     arguments: ["call.undefined-method"])
    end

    it "offers nothing when the request asks only for other kinds" do
      diagnostics = publish("x = 1.foo\n", 1)

      expect(provider.provide(uri: uri, context: { diagnostics: diagnostics, only: ["refactor"] })).to eq([])
      expect(provider.provide(uri: uri, context: { diagnostics: diagnostics, only: ["quickfix"] })).not_to be_empty
    end

    it "ignores diagnostics from other sources and diagnostics without a rule" do
      publish("x = 1.foo\n", 1)
      foreign = { range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }, source: "rubocop",
                  code: "call.undefined-method" }

      expect(actions([foreign, foreign.merge(source: "rigor", code: nil)])).to eq([])
    end

    it "offers one line action per line and rule, and one file action per rule" do
      titles = actions(publish("1.foo; 2.foo\n3.foo\n", 1)).map { |action| action[:title] }

      expect(titles.count("Suppress call.undefined-method in this file")).to eq(1)
      expect(titles.count("Suppress call.undefined-method on this line")).to eq(2)
    end
  end

  it "offers no suppression in a buffer that is not a .rb file" do
    erb = "file://#{File.join(dir, 'view.erb')}"
    buffer_table.open(uri: erb, bytes: "x.foo\n", version: 1)
    any_version = described_class.new(buffer_table: buffer_table, project_context: project_context,
                                      published_version: ->(_) { 1 })
    row = { range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }, source: "rigor",
            code: "call.undefined-method" }

    expect(any_version.provide(uri: erb, context: { diagnostics: [row] }).map { |action| action[:title] })
      .to eq(["Open the documentation for call.undefined-method"])
  end

  it "offers no edit for a rule no in-source marker reaches, nor for a bare plugin id" do
    publish("x = 1\n", 1)
    rows = %w[plugin_loader.runtime-error rbs.coverage.missing-gem plugin.rails].map do |code|
      { range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }, source: "rigor", code: code }
    end

    expect(actions(rows).select { |action| action.key?(:edit) }).to eq([])
  end

  # The signature action's own contract is pinned in `signature_action_spec.rb`; these pin when the provider asks it.
  describe "the signature action" do
    def source = "class Demo\n  def value = 1\nend\n"

    before do
      File.write("demo.rb", source)
      publish(source, 1)
    end

    def offered(context = {}, versioned_edits: true)
      client = Rigor::LanguageServer::SignatureAction::Client.new(change_annotations: true, create_files: true)
      provider.provide(uri: uri, context: { diagnostics: [] }.merge(context),
                       range: { start: { line: 1, character: 2 }, end: { line: 1, character: 2 } },
                       versioned_edits: versioned_edits, signature_client: client)
              .map { |action| action[:kind] }
    end

    it "is offered as refactor.rewrite on a request the user made for refactorings" do
      expect(offered({ only: ["refactor"] })).to eq(["refactor.rewrite"])
      expect(offered({ only: ["refactor.rewrite"], triggerKind: 1 })).to eq(["refactor.rewrite"])
      expect(offered({ only: %w[quickfix refactor] })).to eq(["refactor.rewrite"])
    end

    it "types nothing for a request without `only` or one whose `only` names no refactoring" do
      allow(Rigor::SigGen::Generator).to receive(:new).and_call_original

      expect(offered).to eq([])
      expect(offered({ triggerKind: 1 })).to eq([])
      expect(offered({ only: ["quickfix"] })).to eq([])
      expect(offered({ only: [""] })).to eq([])
      expect(Rigor::SigGen::Generator).not_to have_received(:new)
    end

    it "is not offered on a refactor request the client made on its own" do
      expect(offered({ only: ["refactor"], triggerKind: 2 })).to eq([])
    end

    it "is not offered once the buffer has moved past the published version, nor without versioned edits" do
      expect(offered({ only: ["refactor"] }, versioned_edits: false)).to eq([])

      buffer_table.change(uri: uri, bytes: source, version: 2)
      expect(offered({ only: ["refactor"] })).to eq([])
    end
  end

  describe "a plugin's diagnostic" do
    it "is suppressed by its qualified id and gets no documentation action" do
      publish("x = 1\n", 1)
      row = { range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }, source: "rigor",
              code: "plugin.rails.unknown-column" }

      expect(actions([row]).map { |action| action[:title] })
        .to eq(["Suppress plugin.rails.unknown-column on this line",
                "Suppress plugin.rails.unknown-column in this file"])
    end
  end

  describe ".suppressible?" do
    it "takes built-in check rules, pre-eval rows and plugins' qualified ids, and not the run-level rows" do
      expect(described_class.suppressible?("call.undefined-method")).to be(true)
      expect(described_class.suppressible?("pre-eval.parse-error")).to be(true)
      expect(described_class.suppressible?("plugin.rails.unknown-column")).to be(true)
      expect(described_class.suppressible?("plugin_loader.runtime-error")).to be(false)
      expect(described_class.suppressible?("plugin.rails")).to be(false)
      expect(described_class.suppressible?("rbs.coverage.untyped")).to be(false)
    end
  end
end
