# frozen_string_literal: true

require "prism"
require "rigor/reflection/local_binding"

# Issue #3561 (#143 S1) — the Prism-scoped declaration of a local, a parameter or a block parameter. Each example puts
# the cursor on a marked occurrence (`⟨`, before the name it addresses) and names the declaration by its byte offset in
# the source with the marks removed.
RSpec.describe Rigor::Reflection::LocalBinding do
  def parse(marked)
    source = marked.delete("⟨")
    [Prism.parse(source, version: "4.0").tap { |result| expect(result.errors).to be_empty }.value, source]
  end

  def at(marked)
    root, = parse(marked)
    described_class.at(root, marked.index("⟨").then { |char| marked[0, char].bytesize })
  end

  # The declaration's name as it stands in the source, with the offset it starts at.
  def declaration_of(marked)
    _, source = parse(marked)
    binding = at(marked)
    expect(binding).to be_a(described_class)
    declared = binding.declaration
    [source.byteslice(declared.start_offset...declared.end_offset), declared.start_offset]
  end

  describe ".at, every parameter kind" do
    let(:source) { "def m(a, (b, c), o = 1, *r, d, k:, ko: 2, **kw, &blk) = [a, b, c, o, r, d, k, ko, kw, blk]" }

    {
      "a" => [:required, 6], "b" => [:required, 10], "c" => [:required, 13], "o" => [:optional, 17],
      "r" => [:rest, 25], "d" => [:required, 28], "k" => [:keyword_required, 31], "ko" => [:keyword_optional, 35],
      "kw" => [:keyword_rest, 44], "blk" => [:block, 49]
    }.each do |name, (kind, offset)|
      it "answers the #{kind} parameter #{name} from a read in the body" do
        read = source.index("[") + source[source.index("[")..].index(/\b#{name}\b/)
        binding = described_class.at(Prism.parse(source).value, read)

        expect([binding.declaration.start_offset, binding.kind]).to eq([offset, kind])
      end
    end

    it "answers `...` from a forwarding argument" do
      expect(declaration_of("def m(...) = f(⟨...)")).to eq(["...", 6])
    end

    it "answers an anonymous rest parameter from itself" do
      expect(declaration_of("def m(⟨*) = f(*)")).to eq(["*", 6])
    end

    it "does not address an anonymous parameter from the position right after it" do
      expect(at("def m(*⟨) = f(*)")).to be_nil
    end

    it "answers nothing on `**nil`, which declares no local" do
      expect(at("def m(**⟨nil); end")).to be_nil
    end

    it "answers a block parameter of a define_method block" do
      expect(declaration_of("define_method(:z) { |q| ⟨q }")).to eq(["q", 21])
    end

    it "answers a lambda parameter" do
      expect(declaration_of("->(y) { ⟨y }")).to eq(["y", 3])
    end
  end

  describe ".at, declarations that are not parameters" do
    {
      "a block-local |;x|" => ["[1].each { |a; b| b = 1; ⟨b }", ["b", 15], :block_local],
      "rescue => e" => ["begin; rescue => e; ⟨e; end", ["e", 17], :local],
      "for x in" => ["for i in [1]; end; ⟨i", ["i", 4], :local],
      "an array pattern capture" => ["case 1; in [w] then ⟨w; end", ["w", 12], :local],
      "a hash pattern capture" => ["case 1; in {a: v} then ⟨v; end", ["v", 15], :local],
      "a hash pattern shorthand" => ["case 1; in {a:} then ⟨a; end", ["a", 12], :local],
      "a => capture" => ["case 1; in [w] => z then ⟨z; end", ["z", 18], :local],
      "a rightward pattern capture" => ["1 => q; ⟨q", ["q", 5], :local],
      "a regexp named capture" => ["/(?<cap>.)/ =~ s; ⟨cap", ["cap", 4], :local],
      "multiple assignment" => ["a, (b, c) = 1; ⟨c", ["c", 7], :local],
      "an op-assign as the first write" => ["x ||= 1; ⟨x", ["x", 0], :local],
      "a body written before its loop condition" => ["begin; y = 1; end while ⟨y", ["y", 7], :local],
      "a modifier body written before its condition's write" => ["x = 1 if (x = 2); ⟨x", ["x", 0], :local]
    }.each do |label, (marked, expected, kind)|
      it "answers #{label}" do
        expect(declaration_of(marked)).to eq(expected)
        expect(at(marked).kind).to eq(kind)
      end
    end

    it "answers a named capture's name in a regexp with an escape, where Prism locates the whole regexp" do
      expect(declaration_of('if /(?<yr>\\d+)-(?<mo>\\d+)/ =~ "2020-01"; p yr, ⟨mo; end')).to eq(["mo", 18])
      expect(declaration_of('if /(?<yr>\\d+)-(?<mo>\\d+)/ =~ "2020-01"; p yr, mo; end'.sub("(?<yr", "(?<⟨yr")))
        .to eq(["yr", 7])
    end

    it "answers a named capture's name in an extended-mode regexp across lines" do
      expect(declaration_of("%r{\n  (?'year'\\d+)\n}x =~ s; ⟨year")).to eq(["year", 9])
    end

    it "answers nothing for a cursor on the regexp's opening around an escaped capture" do
      expect(at('if ⟨/(?<yr>\\d+)/ =~ "2020"; p yr; end')).to be_nil
    end

    # Prism 1.x locates a capture's name only in a regexp with no escape, and 2.x also in one with an escape. With no
    # escape both answer the first of the two names, so 2.x's answer here is the one an unescaped regexp always had.
    it "answers a capture name the regexp's text holds twice: the whole regexp, approximate, on prism 1.x" do
      root, source = parse('/(?<a>\\d)|(?<a>x)/ =~ s; a')
      declared = described_class.at(root, source.bytesize).declaration
      located = Prism::VERSION.to_i >= 2

      text = source.byteslice(declared.start_offset...declared.end_offset)

      expect([text, declared.start_offset, declared.approximate])
        .to eq(located ? ["a", 4, false] : ['/(?<a>\\d)|(?<a>x)/', 0, true])
      expect(at('⟨/(?<a>\\d)|(?<a>x)/ =~ s; a')).to be_nil
    end

    it "answers the first of two capture names in a regexp with no escape" do
      root, source = parse("/(?<a>.)|(?<a>x)/ =~ s; a")
      declared = described_class.at(root, source.bytesize).declaration

      expect([declared.start_offset, declared.end_offset, declared.approximate]).to eq([4, 5, false])
    end

    it "marks a capture approximate when the regexp's text does not spell its name" do
      root, source = parse("/(?<\\\na>.)/ =~ s; a")

      expect(described_class.at(root, source.bytesize).declaration.approximate).to be(true)
    end

    it "does not read a named capture when the regexp is on the right" do
      expect(at("s =~ /(?<cap>.)/; ⟨cap")).to be_nil
    end

    it "answers the outer binding for a pin" do
      expect(declaration_of("x = 1; case 2; in ^⟨x then 1; end")).to eq(["x", 0])
    end

    it "answers a declaration from itself" do
      expect(declaration_of("x = 1; ⟨x = 2; x")).to eq(["x", 0])
    end

    it "addresses the name a cursor stands right after" do
      expect(declaration_of("x = 1; p(x⟨)")).to eq(["x", 0])
    end
  end

  describe ".at, nested scopes" do
    it "answers the outer local for a write inside a block" do
      expect(declaration_of("x = 1; [1].each { ⟨x = 2 }")).to eq(["x", 0])
    end

    it "answers a block-local for a write in a block that comes before the outer one" do
      expect(declaration_of("[1].each { ⟨x = 2 }; x = 3")).to eq(["x", 11])
    end

    it "answers the block parameter that shadows an outer local" do
      expect(declaration_of("x = 1; [1].each { |x| ⟨x }")).to eq(["x", 19])
    end

    it "answers nothing for a name in a def that the outer scope declares" do
      expect(at("x = 1; def m; ⟨x; end")).to be_nil
    end

    it "answers nothing for a name in a class body that the outer scope declares" do
      expect(at("x = 1; class C; ⟨x; end")).to be_nil
    end

    it "answers the outer local in a superclass expression" do
      expect(declaration_of("x = 1; class C < (⟨x ? Object : Object); end")).to eq(["x", 0])
    end

    it "answers the outer local in a class << x expression" do
      expect(declaration_of("a = 1; class << ⟨a; end")).to eq(["a", 0])
    end

    it "answers the outer local in a def receiver" do
      expect(declaration_of("o = Object.new; def ⟨o.m; end")).to eq(["o", 0])
    end
  end

  describe ".at, implicit block parameters" do
    it "refuses the implicit it" do
      expect(at("[1].each { ⟨it }")).to eq(:implicit_local)
    end

    it "refuses a numbered parameter" do
      expect(at("[1].each { ⟨_1 }")).to eq(:implicit_local)
    end

    it "answers the outer local an it reads" do
      expect(declaration_of("it = 5; [1].each { ⟨it }")).to eq(["it", 0])
    end
  end

  describe ".at, names no local declares" do
    it "answers nothing for a local_variable_set symbol, or for the call it does not make a local" do
      expect(at("binding.local_variable_set(⟨:y, 2); y")).to be_nil
      expect(at("binding.local_variable_set(:y, 2); ⟨y")).to be_nil
    end

    it "answers nothing inside an eval string" do
      expect(at("eval('⟨y = 1'); y")).to be_nil
      expect(at("eval('y = 1'); ⟨y")).to be_nil
    end
  end

  describe "#occurrences" do
    it "lists every read, write, op-assign and capture of the binding in source order, with its depth" do
      root, = parse("x = 1; x += 1; [1].each { x ||= 2; -> { x } }; x")
      binding = described_class.index(root).find { |candidate| candidate.name == :x }

      expect(binding.occurrences.map { |occ| [occ.role, occ.start_offset, occ.depth] }).to eq(
        [[:write, 0, 0], [:operator_write, 7, 0], [:operator_write, 26, 1], [:read, 40, 2], [:read, 47, 0]]
      )
    end

    it "keeps a shadowing block parameter out of the outer binding" do
      root, = parse("x = 1; [1].each { |x| x }; x")
      outer, inner = described_class.index(root).select { |candidate| candidate.name == :x }

      expect(outer.occurrences.map(&:start_offset)).to eq([0, 27])
      expect(inner.occurrences.map(&:start_offset)).to eq([19, 22])
    end

    it "measures a multibyte name in bytes" do
      root, = parse("名前 = 1; 名前")
      binding = described_class.index(root).first

      expect(binding.occurrences.map { |occ| [occ.start_offset, occ.end_offset] }).to eq([[0, 6], [12, 18]])
    end
  end

  describe "Occurrence#shorthand" do
    it "is true for a shorthand hash argument and a shorthand hash pattern key, and false otherwise" do
      root, = parse("x = 1; f(x:); f(x: x); case {}; in {a:} then a; end")
      flags = described_class.index(root).to_h do |binding|
        [binding.name, binding.occurrences.map { |occ| [occ.role, occ.shorthand] }]
      end

      expect(flags).to eq(x: [[:write, false], [:read, true], [:read, false]], a: [[:target, true], [:read, false]])
    end
  end

  describe "#reflective?" do
    def reflective?(source)
      root, = parse(source)
      described_class.index(root).find { |binding| binding.name == :x }.reflective?
    end

    [
      "binding", "local_variables", "local_variable_get(:x)", "local_variable_set(:x, 1)",
      "local_variable_defined?(:x)", 'eval("x")', 'instance_eval("x")', 'class_eval("x")', 'module_eval("x")',
      "send(:binding)", '__send__(:eval, "x")', "public_send(:local_variables)", 'send(:instance_eval, "x")',
      "method(:eval)", "method(:binding)", "method(:instance_eval)",
      'send("eval", "x")', 'public_send("binding")', '__send__("class_eval", "x")', 'method("eval")',
      # #3565: a literal naming a reflective method is a handle on it wherever it stands.
      "[self].map(&:binding)", "[self].map(&:local_variables)", "Kernel.instance_method(:eval)",
      "public_method(:eval)", 'send(:send, :eval, "x")', "send(:instance_eval)", 'send("instance_eval")',
      "foo(:binding)", 'foo("binding")', "foo(binding: 1)"
    ].each do |call|
      it "is true for x = 1; #{call}" do
        expect(reflective?("x = 1; #{call}")).to be(true)
      end
    end

    [
      "instance_eval {}", "class_eval do end", "module_eval {}", "send(name)", "method(:puts)", 'send("puts")',
      'foo("the binding")', "foo(:bindings)"
    ].each do |call|
      it "is false for x = 1; #{call}" do
        expect(reflective?("x = 1; #{call}")).to be(false)
      end
    end

    it "is true for the program scope's locals when the file names TOPLEVEL_BINDING, anywhere" do
      expect(reflective?("x = 1; def m = TOPLEVEL_BINDING")).to be(true)
      expect(reflective?("x = 1; def m = ::TOPLEVEL_BINDING")).to be(true)
      expect(reflective?("x = 1; def m = Object::TOPLEVEL_BINDING")).to be(true)
      expect(reflective?("x = 1; def m = ::Object::TOPLEVEL_BINDING")).to be(true)
      expect(reflective?("def m; x = 1; end; TOPLEVEL_BINDING")).to be(false)
      expect(reflective?("x = 1; Foo::TOPLEVEL_BINDING")).to be(false)
    end

    def reflective_locals(source)
      root, = parse(source)
      described_class.index(root).to_h { |binding| [binding.name, binding.reflective?] }
    end

    # #3565: inside a def of a reflective name, `super` and `method(__method__).super_method` are the inherited
    # method running in this frame.
    it "is true for every local of a def named after a reflective method, blocks inside it included" do
      expect(reflective_locals("def eval(code); total = 42; super; end")).to eq(code: true, total: true)
      expect(reflective_locals("def instance_eval(code, *rest); super; end")).to eq(code: true, rest: true)
      expect(reflective_locals("def binding; total = 42; super(); end")).to eq(total: true)
      expect(reflective_locals("def eval(code); [1].each { |n| -> (m) { m } }; end")).to eq(code: true, n: true,
                                                                                            m: true)
      expect(reflective_locals("def self.eval(code); method(__method__).super_method.call(code); end"))
        .to eq(code: true)
    end

    it "is false for a def of another name, and for the locals around a reflective def" do
      expect(reflective_locals("def run(code); total = 42; super; end")).to eq(code: false, total: false)
      expect(reflective_locals("x = 1; def eval(code); end")).to eq(x: false, code: true)
      expect(reflective_locals("def eval(code); def inner(y); end; end")).to eq(code: true, y: false)
    end

    # #3565: a literal naming a reflective method is a handle, and a handle runs in whatever frame calls it.
    it "is true for every local of a file that holds a literal naming a reflective method" do
      ["EV = Kernel.method(:eval)", "Kernel.instance_method('binding')", "define_method(:eval, &body)",
       "define_method(:eval) { super() }", "foo(binding: 1)", "%i[local_variables]",
       'send("ev" "al", "1")', "foo(:'binding')", "%w[eval]"].each do |handle|
        expect(reflective_locals("#{handle}; def m; z = 1; end; [1].each { |a| a }")).to eq(z: true, a: true),
                                                                                         handle
      end
    end

    it "is false for a literal that only resembles one, and for an interpolated string" do
      ["foo(:evaluate)", 'foo("the binding")', %{foo("ev1al")}, 'foo("ev" "il")'].each do |literal|
        expect(reflective_locals("#{literal}; def m; z = 1; end")).to eq(z: false), literal
      end
    end

    it "is true for every local of a file that names a frame reader" do
      ["TracePoint.new(:line) {}", "RubyVM::DebugInspector.open {}", "set_trace_func(nil)",
       "Thread.current.add_trace_func(tracer)", 'require "binding_of_caller"', "foo.of_caller(1)",
       "Object.const_get(:TracePoint)", 'const_get("DebugInspector")', "send(:add_trace_func, tracer)"].each do |reader|
        expect(reflective_locals("#{reader}; def m; z = 1; end; [1].each { |a| a }")).to eq(z: true, a: true)
      end
    end

    # #3565: `Proc#binding` is the binding of the frame the proc was made in.
    it "is true for every local of a file that calls binding on a receiver" do
      ["make.binding", "blk.binding.local_variable_get(:z)", "proc {}.binding", "@blk&.binding"].each do |call|
        expect(reflective_locals("#{call}; def m; z = 1; end; [1].each { |a| a }")).to eq(z: true, a: true), call
      end
    end

    it "keeps a bare binding, and self.binding, to its own scope" do
      expect(reflective_locals("x = 1; binding; def m; z = 1; end")).to eq(x: true, z: false)
      expect(reflective_locals("x = 1; self.binding; def m; z = 1; end")).to eq(x: true, z: false)
    end

    it "is true for every local of a file that aliases a reflective method" do
      expect(reflective_locals("alias mine eval; def m; z = 1; end")).to eq(z: true)
      expect(reflective_locals("alias_method :mine, :binding; def m; z = 1; end")).to eq(z: true)
      expect(reflective_locals("alias mine puts; alias_method :other, :print; def m; z = 1; end")).to eq(z: false)
    end

    it "is true for the program scope's locals, and no others, when the file names ERB" do
      expect(reflective_locals("x = 1; def m; z = 1; ERB.new('').result; end")).to eq(x: true, z: false)
      expect(reflective_locals("x = 1; ::ERB; Foo::ERB")).to eq(x: true)
      expect(reflective_locals("x = 1; Foo::ERB")).to eq(x: false)
      expect(reflective_locals("x = 1; def m; z = 1; Object.const_get(:ERB); end")).to eq(x: true, z: false)
      expect(reflective_locals('x = 1; def m; z = 1; const_get("TOPLEVEL_BINDING"); end')).to eq(x: true, z: false)
    end

    it "lists the spellings it holds for, in source order" do
      root, = parse("x = 1; binding; [1].each { eval('') }; def m = TOPLEVEL_BINDING; TracePoint")

      expect(described_class.index(root).first.reflective_sites)
        .to eq([[7, 14], [27, 31], [47, 63], [65, 75]])
      expect(described_class.index(parse("x = 1").first).first.reflective_sites).to eq([])
    end

    it "is true when the scope, or a block in it, calls binding" do
      root, = parse("x = 1; [1].each { binding }; y = 2; def m; z = 1; end")
      reflective = described_class.index(root).to_h { |binding| [binding.name, binding.reflective?] }

      expect(reflective).to eq(x: true, y: true, z: false)
    end

    it "is false for the outer scope's locals when the call is in a def" do
      root, = parse("x = 1; def m; binding; end")

      expect(described_class.index(root).first.reflective?).to be(false)
    end

    it "is false for a block's own local when the call is in the enclosing scope" do
      root, = parse("eval(''); [1].each { |a| a }")

      expect(described_class.index(root).first.reflective?).to be(false)
    end
  end
end
