# frozen_string_literal: true

require "rigor/language_server"
require "rigor/configuration"

# Issue #2727 — `textDocument/inlayHint`. Each kind and its suppressions are specified in
# `docs/internal-spec/language-server.md` § "Inlay hints".
RSpec.describe Rigor::LanguageServer::InlayHintProvider do
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:project_context) do
    Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.new("paths" => []))
  end
  let(:provider) { described_class.new(buffer_table: buffer_table, project_context: project_context) }
  let(:uri) { "file:///tmp/lsp-inlay.rb" }
  let(:whole) { { start: { line: 0, character: 0 }, end: { line: 1000, character: 0 } } }

  let(:all_on) do
    Rigor::LanguageServer::EditorSettings.new(inlay_hints: described_class::DEFAULT_KINDS.keys.to_h { |k| [k, true] })
  end

  def hints(source, range: whole, settings: all_on)
    buffer_table.open(uri: uri, bytes: source, version: 1)
    provider.provide(uri: uri, range: range, settings: settings)
  end

  # `[line, character, label]` per hint, 0-based like the LSP.
  def labels(source, **)
    hints(source, **).map { |h| [*h[:position].values_at(:line, :character), h[:label]] }
  end

  def only(kind)
    Rigor::LanguageServer::EditorSettings.new(inlay_hints: described_class::DEFAULT_KINDS.keys.to_h do |k|
      [k, k == kind]
    end)
  end

  describe "variableTypes" do
    let(:settings) { only("variableTypes") }

    it "puts the type hover shows after a local where it is first assigned" do
      source = "h = ENV['X']\n"
      hover = Rigor::LanguageServer::HoverProvider.new(buffer_table: buffer_table, project_context: project_context)

      expect(labels(source, settings: settings)).to eq([[0, 1, ": String?"]])
      expect(hover.provide(uri: uri, line: 0, character: 0).dig(:contents, :value)).to include("# Type\nString?\n")
    end

    it "gives no hint for a Dynamic type, alone or as a member, nor for top or bot" do
      source = <<~RUBY
        x = foo
        u = [foo, ENV['A']].first
        g = [[foo]].first
        r = raise('x') if false
      RUBY

      expect(hints(source, settings: settings)).to be_empty
    end

    it "gives no hint where the right-hand side is a literal or `X.new`" do
      expect(hints("n = 1\ns = 'a'\na = [ENV['A']]\nk = Object.new\n", settings: settings)).to be_empty
    end

    # Review of #3728 (Redmine's `password = +''` showed `: ""`): a copy of a literal is the literal's type.
    it "gives no hint where the right-hand side copies a literal: unary `+` or `-`, `.dup`, `String.new`" do
      source = "password = +''\nfrozen = -'a'\nlist = [].dup\ntext = 'a'.dup\nbuffer = String.new('a')\n"

      expect(hints(source, settings: settings)).to be_empty
      expect(labels("copied = +ENV.fetch('A')\n", settings: settings)).to eq([[0, 6, ": String"]])
    end

    # Review of #3728 (Redmine's `hidden_macros = @hidden_macros = []` showed `: []`).
    it "gives no hint where a chained assignment's right-hand side is a literal" do
      source = "hidden = @hidden = []\na = b = 1\nc = $g = {}\nd = K = 'k'\ne = @@e = :e\n"

      expect(hints(source, settings: settings)).to be_empty
      expect(labels("f = @f = ENV.fetch('A')\n", settings: settings)).to eq([[0, 1, ": String"]])
    end

    it "hints only the first binding of a local in its scope, and never an op-assign" do
      source = <<~RUBY
        h = ENV['X']
        h = ENV['Y']
        m ||= ENV['Z']
        m = ENV['Z']
        def f
          h = ENV['W']
        end
        [1].each { y = ENV.fetch('A') }
        y = ENV['B']
      RUBY

      expect(labels(source, settings: settings).map(&:first)).to eq([0, 5, 7, 8])
    end

    it "gives no hint on a multiple assignment, whose targets hover types as Dynamic" do
      source = "pair = [ENV['A'], ENV['B']].first(2)\na, b = pair\na = ENV['C']\n"

      expect(labels(source, settings: settings).map(&:first)).to eq([0])
    end

    # #1220 / #2925: the engine's answer for a local carried around a loop can be the first iterations' values.
    {
      "a while loop" => "i = 0\nwhile i < 10\n  j = i + 1\n  i = j\nend\n",
      "a do block" => "x = 0\n(1..20).each do\n  y = x + 1\n  x = y\nend\n",
      "a brace block, as a range" => "total = 0\n[5, 6, 7, 8, 9].each { |v| sum = total + v; total = sum }\n",
      "an until loop" => "count = 0\nuntil count > 3\n  nxt = count.succ\n  count = nxt\nend\n",
      "a loop block" => "n = 0\nloop do\n  m = n + 1\n  n = m\n  break if n > 5\nend\n",
      "a nested block, as a nil union" => "[[1]].each { |row| row.each { k = ENV['K'] } }\n"
    }.each do |shape, source|
      it "withholds a value-precise type inside #{shape}" do
        expect(hints(source, settings: settings)).to be_empty
      end
    end

    # #3343: a `for` loop's rebinds reach no fixpoint, so the values after it are the first iterations' too.
    it "withholds a value-precise type inside a `for` body and after it in the scope" do
      sum = "acc = 0\nfor e in [1, 2, 3, 4, 5]\n  nx = acc + e\n  acc = nx\nend\nfin = acc\n"
      text = "s = ''\nfor e in [1, 2, 3]\n  s = s + e.to_s\nend\nout = s\n"

      expect(hints(sum, settings: settings)).to be_empty
      expect(hints(text, settings: settings)).to be_empty
    end

    it "starts each def's scope with no `for` seen" do
      expect(labels("for e in [1]; end\ndef f\n  n = [1, 2].sum\nend\n", settings: settings)).to eq([[2, 3, ": 3"]])
    end

    # #2925: Kernel#loop's block joins each pass into the next one's entry, so a class type inside it is every
    # pass's, as inside an `each` block.
    it "hints a local inside a `loop` block at the type every pass can hold" do
      source = "x = ENV.fetch('A')\nloop do\n  px = x\n  x = ENV.keys\n  break if px.empty?\nend\n"

      expect(labels(source, settings: settings)).to eq([[0, 1, ": String"], [2, 4, ": Array[String] | String"]])
    end

    it "hints a block parameter's class type inside a `loop` block" do
      source = "loop do\n  ENV.keys.each { |k| k }\n  break\nend\n"

      expect(labels(source, settings: only("blockParameterTypes"))).to eq([[1, 20, ": String"]])
    end

    it "still hints a class type inside a block" do
      expect(labels("items = ENV.keys\nitems.each { |s| n = s.to_s }\n", settings: settings))
        .to eq([[0, 5, ": Array[String]"], [1, 18, ": String"]])
    end

    # Review of #3728: the shortened form dropped `nil`, which sorts last, so an optional value read as non-optional.
    it "shortens a union over three members besides nil, and keeps nil" do
      expect(labels("e = [1, 's', :a, nil, 2.0].sample\n", settings: settings))
        .to eq([[0, 1, ": \"s\" | 1 | 2.0 | … | nil"]])
      expect(labels("e = [1, 's', :a, nil].sample\n", settings: settings))
        .to eq([[0, 1, ": \"s\" | 1 | :a | nil"]])
    end

    # Review of #3728: a label ran to 600 characters. The cut keeps a trailing `?`, and moves `nil` last to keep it.
    it "cuts a label over LABEL_BUDGET characters, keeping its nil" do
      shape = "{ aaaaaaaaaa: ENV.fetch('A'), bbbbbbbbbb: ENV.fetch('B'), cccccccccc: ENV.fetch('C'), " \
              "dddddddddd: ENV.fetch('D'), eeeeeeeeee: ENV.fetch('E') }"
      optional, union = labels("o = [#{shape}, nil].sample\nu = [#{shape}, 1, nil].sample\n", settings: settings)
                        .map(&:last)

      expect([optional, union].map(&:length)).to eq([2 + described_class::LABEL_BUDGET] * 2)
      expect(optional).to start_with(": { aaaaaaaaaa: String, ").and end_with("…?")
      expect(union).to start_with(": 1 | { aaaaaaaaaa: String, ").and end_with("… | nil")
    end

    it "counts columns in UTF-16 code units" do
      expect(labels("変数 = ENV['X']\n", settings: settings)).to eq([[0, 2, ": String?"]])
    end
  end

  describe "blockParameterTypes" do
    let(:settings) { only("blockParameterTypes") }

    it "puts the parameter's type at block entry after it" do
      expect(labels("'s'.then { |v| v }\n", settings: settings)).to eq([[0, 13, ": String"]])
    end

    it "withholds a value-precise parameter type" do
      expect(hints("[1, 2].each { |i| i }\n", settings: settings)).to be_empty
    end

    it "gives no hint for a Dynamic parameter or a numbered / `it` parameter" do
      expect(hints("foo.each { |v| v }\n[1].each { p _1 }\n[1].each { p it }\n", settings: settings)).to be_empty
    end
  end

  describe "returnTypes" do
    let(:settings) { only("returnTypes") }

    it "puts the return `rigor sig-gen` would write after an unsigned def's parameters" do
      source = <<~RUBY
        class Foo
          def many(x)
            return 1 if x
            return "s" if x == 2
            return :a if x == 3
            return 2.0 if x == 4
            nil
          end

          def self.label = ENV.fetch("L")
        end
      RUBY

      expect(labels(source, settings: settings))
        .to eq([[1, 13, "-> (\"s\" | 1 | Float | … | nil)"], [9, 16, "-> String"]])
    end

    it "cuts a return label over LABEL_BUDGET characters, keeping its nil" do
      shape = "{ aaaaaaaaaa: ENV.fetch('A'), bbbbbbbbbb: ENV.fetch('B'), cccccccccc: ENV.fetch('C'), " \
              "dddddddddd: ENV.fetch('D'), eeeeeeeeee: ENV.fetch('E') }"
      source = "class Baz\n  def whole = #{shape}\n  def maybe(x) = x ? #{shape} : nil\nend\n"
      whole, maybe = labels(source, settings: settings).map(&:last)

      expect([whole, maybe].map(&:length)).to eq([3 + described_class::LABEL_BUDGET] * 2)
      expect(whole).to start_with("-> { aaaaaaaaaa: String, ").and end_with("…")
      expect(maybe).to start_with("-> ({ aaaaaaaaaa: String, ").and end_with("… | nil)")
    end

    it "withholds a value-precise return of a def whose body has a `for` loop" do
      source = <<~RUBY
        class Foo
          def total
            acc = 0
            for e in [1, 2, 3, 4, 5]
              acc += e
            end
            acc
          end
        end
      RUBY

      expect(hints(source, settings: settings)).to be_empty
    end

    it "gives no hint for a def an RBS or inline signature declares, nor a top-level one, nor an untyped return" do
      source = <<~RUBY
        class String
          def upcase = "x"
        end
        class Foo
          #: () -> Integer
          def annotated = 1

          # @rbs return: String
          def tagged = "x"

          def dynamic(x) = x

          def initialize
            @x = ENV.fetch("X")
          end

          class << self
            def upcase = "x"
          end
        end
        def top = 1
      RUBY

      expect(hints(source, settings: settings)).to be_empty
    end
  end

  describe "parameterNames" do
    let(:settings) { only("parameterNames") }

    it "puts the parameter's name before each positional argument, never before a keyword argument" do
      expect(labels("'abc'.center(10, '*')\nFile.open('x', 'r', encoding: 'UTF-8')\n", settings: settings))
        .to eq([[0, 13, "width:"], [0, 17, "pad_string:"], [1, 10, "file_name:"], [1, 15, "mode:"]])
    end

    it "gives no hint where the argument is already spelled as the parameter" do
      expect(labels("width = 10\n'abc'.center(width, '*')\n", settings: settings)).to eq([[1, 20, "pad_string:"]])
    end

    it "gives no hint for one argument, a splat, a Dynamic receiver, `send`, disagreeing overloads or `[]` / `[]=`" do
      source = <<~RUBY
        'abc'.center(10)
        'abc'.center(10, *['*'])
        foo.center(10, '*')
        'abc'.send(:center, 10, '*')
        'abc'.slice(0, 1)
        h = { a: 1 }
        h[:b] = 2
        arr = [1, 2, 3]
        arr[0, 2]
      RUBY

      expect(hints(source, settings: settings)).to be_empty
    end
  end

  describe "the request" do
    it "returns only the hints inside the requested range" do
      source = "a = ENV['A']\nb = ENV['B']\nc = ENV['C']\n"
      range = { start: { line: 1, character: 0 }, end: { line: 1, character: 20 } }

      expect(labels(source, range: range)).to eq([[1, 1, ": String?"]])
    end

    it "returns nothing for a buffer with a syntax error" do
      expect(hints("a = ENV['A']\ndef broken\n")).to eq([])
    end

    # Issue #3493 — on by default once the position-index cache and request cancellation landed.
    it "switches every kind on by default" do
      source = "a = ENV['A']\n'abc'.center(10, '*')\n"

      expect(hints(source, settings: Rigor::LanguageServer::EditorSettings::DEFAULT)).to eq(hints(source))
      expect(hints(source).size).to eq(3)
    end

    it "returns nothing of a kind that is switched off" do
      off = Rigor::LanguageServer::EditorSettings.new(inlay_hints: { "variableTypes" => false })

      expect(hints("a = ENV['A']\n", settings: off)).to eq([])
    end

    it "returns nothing for a buffer that is not open" do
      expect(provider.provide(uri: "file:///nope.rb", range: whole)).to eq([])
    end
  end
end
