# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "rigor"
require "rigor/language_server"
require "rigor/configuration"

# Issue #3665 / ADR-103 WD16 item 4 — the editor stays free of effects unless `effects.lsp: true`. Specified in
# `docs/internal-spec/language-server.md` § "Effects in the editor". Default-on is simulated with the
# `effects-on-by-default` bleeding-edge feature, which makes a configuration with no `effects:` key collect.
RSpec.describe "effects in the editor" do
  def tracer
    File.expand_path("../../integration/fixtures/effects/tracer", __dir__)
  end

  def configuration(**extra)
    Rigor::Configuration.new({ "paths" => [tracer] }.merge(extra.transform_keys(&:to_s)))
  end

  let(:default_on) { configuration(bleeding_edge: ["effects-on-by-default"]) }

  describe Rigor::Configuration do
    it "drops effects for the editor when they are on by default" do
      expect(default_on.effects_enabled?).to be(true)

      editor = default_on.for_editor
      expect(editor.effects_enabled?).to be(false)
      expect(editor.effects_written?).to be(false)
      expect(editor).to be_frozen
    end

    it "drops a written block for the editor and keeps saying the block is written" do
      editor = configuration(effects: {}).for_editor

      expect(editor.effects_enabled?).to be(false)
      expect(editor.effects_written?).to be(true)
    end

    it "keeps effects in the editor under effects.lsp: true" do
      written = configuration(effects: { "lsp" => true })

      expect(written.effects_lsp?).to be(true)
      expect(written.for_editor.effects_enabled?).to be(true)
    end

    it "keeps the editor configuration effect-free across a bleeding-edge re-derivation" do
      editor = default_on.for_editor.with_bleeding_edge(true)

      expect(editor.effects_enabled?).to be(false)
    end

    it "leaves effects.lsp out of the effects identity" do
      plain = configuration(effects: {})
      with_lsp = configuration(effects: { "lsp" => true })

      expect(Rigor::Effects::Identity.config_digest(with_lsp)).to eq(Rigor::Effects::Identity.config_digest(plain))
    end
  end

  describe Rigor::LanguageServer::ProjectContext do
    it "analyses with the editor configuration, on construction and on reload" do
      context = described_class.new(configuration: default_on, configuration_loader: -> { default_on })
      expect(context.configuration.effects_enabled?).to be(false)

      context.send(:reload_configuration)
      expect(context.configuration.effects_enabled?).to be(false)
    end
  end

  describe Rigor::LanguageServer::DiagnosticPublisher do
    def publish_runner(config)
      runners = []
      allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, *args, **kwargs|
        original.call(*args, **kwargs).tap { |runner| runners << runner }
      end
      buffer_table = Rigor::LanguageServer::BufferTable.new
      path = File.join(tracer, "app.rb")
      buffer_table.open(uri: "file://#{path}", bytes: File.binread(path), version: 1)
      publisher = described_class.new(
        writer: Class.new { def write(_payload) = nil }.new, buffer_table: buffer_table,
        project_context: Rigor::LanguageServer::ProjectContext.new(configuration: config)
      )
      publisher.publish_for("file://#{path}")
      runners.last
    end

    it "records no effects when effects are on by default" do
      expect(publish_runner(default_on).effect_table).to be_empty
    end

    it "records effects under effects.lsp: true" do
      expect(publish_runner(configuration(effects: { "lsp" => true })).effect_table).not_to be_empty
    end
  end
end
