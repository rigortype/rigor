# frozen_string_literal: true

require "rigor/language_server"

RSpec.describe Rigor::LanguageServer::EditorSettings do
  let(:logged) { [] }
  let(:log) { ->(message) { logged << message } }

  def parse(raw) = described_class.parse(raw, log: log)

  describe ".parse" do
    it "gives the defaults for nil and {} without logging" do
      [nil, {}, { rigor: nil }, { rigor: {} }].each do |raw|
        settings = parse(raw)
        expect([settings.minimum_severity, settings.inlay_hints]).to eq(["hint", {}])
      end
      expect(logged).to be_empty
    end

    # The shape the VS Code extension sends, in `initializationOptions` and in `settings` alike.
    it "reads the section under a `rigor` key" do
      settings = parse({ rigor: { diagnostics: { minimumSeverity: "warning" }, inlayHints: { parameterNames: true } } })

      expect(settings.minimum_severity).to eq("warning")
      expect(settings.inlay_hints).to eq("parameterNames" => true)
      expect(logged).to be_empty
    end

    it "reads a bare section" do
      expect(parse({ diagnostics: { minimumSeverity: "error" } }).minimum_severity).to eq("error")
    end

    it "ignores and logs a non-object payload or section" do
      expect(parse("warning")).to equal(described_class::DEFAULT)
      expect(parse({ rigor: [1] })).to equal(described_class::DEFAULT)
      expect(logged.size).to eq(2)
      expect(logged).to all(include("expected an object"))
    end

    it "ignores and logs a key outside the allowlist, applying the rest" do
      settings = parse({ rigor: { paths: ["lib"], diagnostics: { minimumSeverity: "info", rules: {} } } })

      expect(settings.minimum_severity).to eq("info")
      expect(logged).to eq(["ignoring unknown editor setting `paths`",
                            "ignoring unknown editor setting `diagnostics.rules`"])
    end

    it "ignores and logs an invalid severity, keeping the default" do
      expect(parse({ rigor: { diagnostics: { minimumSeverity: "fatal" } } }).minimum_severity).to eq("hint")
      expect(parse({ rigor: { diagnostics: { minimumSeverity: 1 } } }).minimum_severity).to eq("hint")
      expect(parse({ rigor: { diagnostics: "error" } }).minimum_severity).to eq("hint")
      expect(logged.size).to eq(3)
    end

    it "stores an unknown inlay-hint kind silently and drops a non-Boolean one with a log line" do
      settings = parse({ rigor: { inlayHints: { someFutureKind: false, typeOfLocals: "yes" } } })

      expect(settings.inlay_hints).to eq("someFutureKind" => false)
      expect(logged).to eq(['ignoring editor setting `inlayHints.typeOfLocals`: expected true or false, got "yes"'])
    end

    it "ignores and logs an inlayHints value that is not a map" do
      expect(parse({ rigor: { inlayHints: true } }).inlay_hints).to eq({})
      expect(logged.size).to eq(1)
    end
  end

  # Issue #2726 § Precedence — the project may switch an editor feature off; the editor cannot switch it back on.
  describe ".effective" do
    def hints(editor, project)
      described_class.effective(described_class.new(inlay_hints: editor), project: { inlay_hints: project }).inlay_hints
    end

    it "keeps the editor's switch when the project says nothing" do
      expect(hints({ "k" => true }, {})).to eq("k" => true)
      expect(hints({ "k" => false }, {})).to eq("k" => false)
    end

    it "lets the project's off win over the editor's on" do
      expect(hints({ "k" => true }, { "k" => false })).to eq("k" => false)
      expect(hints({}, { "k" => false })).to eq("k" => false)
    end

    it "lets the editor switch off what the project leaves on" do
      expect(hints({ "k" => false }, { "k" => true })).to eq("k" => false)
    end

    it "passes the minimum severity through" do
      editor = described_class.new(minimum_severity: "warning")
      expect(described_class.effective(editor).minimum_severity).to eq("warning")
    end
  end

  describe "#severity_threshold" do
    it "maps each severity to its LSP DiagnosticSeverity integer" do
      thresholds = described_class::SEVERITIES.map { |s| described_class.new(minimum_severity: s).severity_threshold }
      expect(thresholds).to eq([1, 2, 3, 4])
    end
  end
end
