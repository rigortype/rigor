# frozen_string_literal: true

require "rigor/language_server"
require "rigor/configuration"

RSpec.describe Rigor::LanguageServer::DocumentSymbolProvider do
  let(:buffer_table)  { Rigor::LanguageServer::BufferTable.new }
  let(:configuration) { Rigor::Configuration.new("paths" => []) }
  let(:project_context) { Rigor::LanguageServer::ProjectContext.new(configuration: configuration) }
  let(:provider) do
    described_class.new(buffer_table: buffer_table, project_context: project_context)
  end

  let(:uri) { "file:///abs/foo.rb" }

  describe "#provide" do

    # Issue #2795 — `s = "あ😀"; ` is 15 bytes and 11 UTF-16 code units (`あ` 3 bytes and 1 unit, `😀` 4 and 2).
    it "writes symbol ranges in UTF-16 code units" do
      buffer_table.open(uri: uri, bytes: %(s = "あ😀"; def foo; end\n), version: 1)

      symbol = provider.provide(uri).first

      # `def foo; end` spans units 11..23; `foo` units 15..18.
      expect(symbol.slice(:range, :selectionRange)).to eq(
        range: { start: { line: 0, character: 11 }, end: { line: 0, character: 23 } },
        selectionRange: { start: { line: 0, character: 15 }, end: { line: 0, character: 18 } }
      )
    end

    it "returns nil for non-file URIs" do
      expect(provider.provide("untitled:Foo")).to be_nil
    end

    it "returns nil when the buffer isn't open" do
      expect(provider.provide("file:///nope.rb")).to be_nil
    end

    it "returns an empty array for a buffer with no class / module / def" do
      buffer_table.open(uri: uri, bytes: "x = 1\n", version: 1)

      expect(provider.provide(uri)).to eq([])
    end

    it "surfaces a top-level def as a Function symbol (kind 12)" do
      buffer_table.open(uri: uri, bytes: "def foo\n  1\nend\n", version: 1)

      symbols = provider.provide(uri)
      expect(symbols.size).to eq(1)
      expect(symbols.first).to include(name: "foo", kind: 12)
    end

    it "surfaces a class with nested methods" do
      buffer_table.open(uri: uri, bytes: <<~RUBY, version: 1)
        class Foo
          def bar
            1
          end

          def self.baz
            2
          end
        end
      RUBY

      symbols = provider.provide(uri)
      expect(symbols.size).to eq(1)
      class_sym = symbols.first
      expect(class_sym).to include(name: "Foo", kind: 5)
      expect(class_sym[:children].map { |c| [c[:name], c[:kind]] }).to eq(
        [["bar", 6], ["self.baz", 6]]
      )
    end

    it "surfaces a module with nested class" do
      buffer_table.open(uri: uri, bytes: <<~RUBY, version: 1)
        module Outer
          class Inner
            def m
              1
            end
          end
        end
      RUBY

      symbols = provider.provide(uri)
      expect(symbols.size).to eq(1)
      expect(symbols.first[:kind]).to eq(2) # Module
      expect(symbols.first[:name]).to eq("Outer")
      inner = symbols.first[:children].first
      expect(inner[:kind]).to eq(5) # Class
      expect(inner[:name]).to eq("Inner")
      expect(inner[:children].first[:name]).to eq("m")
    end

    it "renders qualified-constant class names (e.g. Foo::Bar)" do
      buffer_table.open(uri: uri, bytes: "class Foo::Bar; end\n", version: 1)

      symbols = provider.provide(uri)
      expect(symbols.first[:name]).to eq("Foo::Bar")
    end

    it "uses 0-based positions in range/selectionRange" do
      buffer_table.open(uri: uri, bytes: "class Foo\nend\n", version: 1)

      class_sym = provider.provide(uri).first
      # First line of source = LSP line 0.
      expect(class_sym[:range][:start][:line]).to eq(0)
      expect(class_sym[:selectionRange][:start][:line]).to eq(0)
    end
  end

  describe "qualified_name_of (private)" do
    def name_of(source)
      provider.send(:qualified_name_of, Prism.parse(source).value.statements.body.first)
    end

    it "renders a top-level ::Foo constant path (nil parent) as the bare name" do
      expect(name_of("::Foo")).to eq("Foo")
    end

    it "falls back to the node's source slice for an unexpected node type" do
      expect(name_of("foo + bar")).to eq("foo + bar")
    end
  end
end
