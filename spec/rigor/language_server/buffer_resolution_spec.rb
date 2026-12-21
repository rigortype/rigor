# frozen_string_literal: true

require "rigor/language_server"
require "rigor/configuration"

# Issue #4113 — a buffer holding a memo constant `||=` or a def-level `rescue => CONST` parses with a prism 2.x error
# that CRuby 4.0 does not raise. `BufferResolution#parses_cleanly?` is the gate hover, inlay hints, references,
# definition, completion and signature help ask before reading the buffer, and it reads the errors through
# `Analysis::ParseErrorFilter`, so those providers answer on the buffer as `rigor check` analyses it. Local rename
# asks the filter on its own parse.
RSpec.describe Rigor::LanguageServer::BufferResolution do
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:configuration) { Rigor::Configuration.new("paths" => [], "target_ruby" => "4.0") }
  let(:project_context) { Rigor::LanguageServer::ProjectContext.new(configuration: configuration) }
  let(:uri) { "file:///tmp/lsp-buffer-resolution.rb" }
  let(:source) do
    <<~RUBY
      def registry = (REGISTRY ||= {})
      def risky; Integer("x"); rescue => LAST_ERROR; end
      value = 42
      value
    RUBY
  end

  before { skip "prism 1.x reports no dynamic constant assignment for these shapes" if Prism::VERSION.to_i < 2 }

  it "lets a provider answer on the buffer" do
    buffer_table.open(uri: uri, bytes: source, version: 1)
    provider = Rigor::LanguageServer::HoverProvider.new(buffer_table: buffer_table, project_context: project_context)

    hover = provider.provide(uri: uri, line: 3, character: 0)

    expect(hover[:contents][:value]).to include("# Type\n42")
  end

  it "lets a local be renamed in the buffer" do
    rename = Rigor::LanguageServer::LocalRename.new(source, version: "4.0")

    expect(rename.prepare(source.b.index("value"))).to have_attributes(start_offset: source.b.index("value"))
    expect(rename.rename(source.b.index("value"), "count").text).to include("count = 42\ncount\n")
  end
end
