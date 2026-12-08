# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/scope_indexer"
require "rigor/inference/scope_indexer/surface_writes"
require_relative "../../../support/surface_write_witness_fixtures"
require_relative "../../../../tool/surface_write_census"

# ADR-137 WD1/WD2 (#3774 slice S1) — the per-file surface-write classifier. Nothing reads its rows yet, so these
# pins, the parity with the census over the witness fixtures and the totality run are the only oracles: a missing or
# over-bounded row here becomes a wrong fold, which is a diagnostic on a correct program, once a reader lands.
#
# Each pin parses the prelude and a program and reads the program's rows as `[verb, side, kind, target, payload]`, in
# source order. The pins marked FP fail closed (a missing row or a too-narrow bound is a wrong answer later); the
# ones marked P pin precision (a wider row costs typed calls, not correctness).
RSpec.describe Rigor::Inference::ScopeIndexer::SurfaceWrites do
  def sw = Rigor::Scope::SurfaceWrite

  def prelude
    "module D; def greet = :d; end; module L; include D; end; class Page; def greet = :p; end; module Loud; end\n"
  end

  def rows_of(program)
    source = prelude + program
    described_class.rows(Prism.parse(source).value, "a.rb")
                   .select { |row| sw.start_offset(row) >= prelude.size || sw.unclassified?(row) }
                   .map { |row| row[2..] }
  end

  top = [:top]
  every = [:every]
  greet = [:names, [:greet]]
  const = ->(*names) { [:const, names] }
  private_greet = ->(target) { ["private", :instance, :table, target, greet] }

  pins = {
    # The visibility and removal verbs of #3769, through a value, a computed name and a hook.
    "1 FP: a send through a local bound to a constant" =>
      ["l = L; l.send(:private, :greet)", [private_greet[const["L"]]]],
    "2 FP: a send on a method parameter" =>
      ["def patch(m) = m.send(:private, :greet)", [private_greet[top]]],
    "3 FP: an each over an all-constant array literal" =>
      ["[L].each { |m| m.send(:private, :greet) }", [private_greet[const["L"]]]],
    "4 FP: a tap's block parameter" =>
      ["L.tap { |m| m.send(:private, :greet) }", [private_greet[const["L"]]]],
    "5 FP: const_get" =>
      ["Object.const_get(:L).send(:private, :greet)", [private_greet[top]]],
    "6 FP: a removal through a local" =>
      ["d = D; d.send(:remove_method, :greet)", [["remove_method", :instance, :table, const["D"], greet]]],
    "7 FP: a splatted visibility argument" =>
      ["module L; private(*%i[greet]); end", [["private", :instance, :table, const["L"], every]]],
    "8 FP: a name a constant holds" =>
      ["module L; NAME = :greet; attr_reader NAME; end", [["attr_reader", :instance, :table, const["L"], every]]],
    "9 FP: an interpolated undef" =>
      ["module L; undef :\"gr\#{'ee'}t\"; end", [["undef", :instance, :table, const["L"], every]]],
    "10 FP: a visibility call in a singleton method" =>
      ["module L; def self.setup = private(:greet); end", [private_greet[[:sub, const["L"]]]]],
    "11 FP: a nested def lands on the definee, not on self" =>
      ["module L; def self.setup; def greet = :l; end; end", [["def", :instance, :table, const["L"], greet]]],
    "12 FP: an instance-side mixin hook's parameter" =>
      ["class Module; def prepend_features(base) = base.send(:private, :greet); end",
       [private_greet[[:mixers, [:inst, const["Module"]], "prepend_features"]]]],
    "13 FP: a called method handle" =>
      ["module L; def self.const_added(_n) = method(:private).call(:greet); end", [private_greet[[:sub, const["L"]]]]],
    "14 FP: a Module.new block" =>
      ["L2 = Module.new do; include D; private(*%i[greet]); end",
       [["include", :instance, :include, const["L2"], [:closure, [["D"]]]],
        ["private", :instance, :table, const["L2"], every]]],
    "15 P: bare visibility toggles and a lexical def" =>
      ["module L; private; def helper = 1; module_function; end", []],
    "16 P: attr_reader with a Symbol and a String" =>
      ["module L; attr_reader :other, \"more\"; end",
       [["attr_reader", :instance, :table, const["L"], [:names, %i[other more]]]]],
    # The mixin hooks of #3771.
    "17 FP: a hook body and an extend through a local" =>
      ["module T; def self.extended(base) = base.prepend(Loud); end; k = Page; k.extend(T)",
       [["prepend", :instance, :prepend, [:mixers, const["T"], "extended"], [:closure, [%w[T::Loud Loud]]]],
        ["extend", :singleton, :include, const["Page"], [:closure, [["T"]]]]]],
    "18 FP: a rebound hook parameter" =>
      ["module T; def self.extended(base); base = Page; base.prepend(Loud); end; end",
       [["prepend", :instance, :prepend, top, [:closure, [%w[T::Loud Loud]]]]]],
    "19 FP: an extend on a method parameter" =>
      ["def wire(k) = k.extend(T)", [["extend", :singleton, :object_singleton, top, [:closure, [["T"]]]]]],
    "20 FP: a mixin argument through a local" =>
      ["m = T; Page.extend(m)", [["extend", :singleton, :include, const["Page"], [:closure, [["T"]]]]]],
    "21 FP: a verb a local's literal write set names" =>
      ["v = :extend; Page.send(v, REG.first)", [["extend", :singleton, :include, const["Page"], every]]],
    "22 FP: extend(self) in a module body" =>
      ["module T; Page.extend(self); end",
       [["extend", :singleton, :include, const["T::Page", "Page"], [:closure, [["T"]]]]]],
    "23 FP: a fresh class through a local" =>
      ["k = Class.new(Page); k.prepend(Loud)",
       [["prepend", :instance, :prepend, [:fresh, const["Page"]], [:closure, [["Loud"]]]]]],
    "23 FP: a factory block's parameter" =>
      ["Class.new(Page) { |c| c.prepend(Loud) }",
       [["prepend", :instance, :prepend, [:fresh, const["Page"]], [:closure, [["Loud"]]]]]],
    "24 FP: a rebound block parameter" =>
      ["Class.new do |cls|; cls = Page; cls.extend(T); end",
       [["extend", :singleton, :object_singleton, top, [:closure, [["T"]]]]]],
    "25 FP: a class_eval on a hook parameter" =>
      ["module T; def self.included(base) = base.class_eval { prepend Loud }; end",
       [["prepend", :instance, :prepend, [:mixers, const["T"], "included"], [:closure, [%w[T::Loud Loud]]]]]],
    "26 P: a lexical extend" =>
      ["class Holder; extend T; end",
       [["extend", :singleton, :include, const["Holder"], [:closure, [%w[Holder::T T]]]]]],
    # The witness fixtures' shapes.
    "27 FP: x02, an unbounded define_method" =>
      ["def install(t, n) = t.define_method(n) { :loud }", [["define_method", :instance, :table, top, every]]],
    "28 FP: q07, a class_eval on x.class" =>
      ["class Loader; def load(c) = c.class.class_eval { define_method(:data_path) { } }; end",
       [["define_method", :instance, :table, top, [:names, [:data_path]]]]],
    "29 FP: q10, a macro files one row at its primitive verb" =>
      ["class Base; def self.make(n) = define_method(n) { }; end; [Page].each { |k| k.make(:greet) }",
       [["define_method", :instance, :table, [:sub, const["Base"]], every]]],
    "30 FP: n28, the inherited hook's parameter" =>
      ["class Base; def self.inherited(sub); super; sub.define_method(:greet) { }; end; end",
       [["define_method", :instance, :table, [:sub, const["Base"]], greet]]],
    "31 FP: n02, a name a block parameter holds" =>
      ["class Page; [:greet].each { |n| define_method(n) { } }; end",
       [["define_method", :instance, :table, const["Page"], every]]],
    "32 FP: WD2, a receiverless verb in an unknown block" =>
      ["class Page; configure { define_method(:x) { } }; end",
       [["define_method", :instance, :table, top, [:names, [:x]]]]],
    "33 P: WD6, arguments that cannot be modules under no bound" =>
      ["s = name; s.prepend(\"a\"); list.prepend(Item.new)", []],
    "34 FP: WD6, a module builder under a bound" =>
      ["class C; include Builder.new(:x); end", [["include", :instance, :include, const["C"], every]]],
    "35 P: x06, visibility verbs with arguments" =>
      ["class Page; private attr_reader :a; private def z = 1; private :greet; public; end",
       [["private", :instance, :table, const["Page"], [:names, [:a]]],
        ["attr_reader", :instance, :table, const["Page"], [:names, [:a]]],
        ["private", :instance, :table, const["Page"], [:names, [:z]]],
        ["private", :instance, :table, const["Page"], greet]]],
    "36 FP: x06, public through a local" =>
      ["k = Page; k.send(:public, :greet)", [["public", :instance, :table, const["Page"], greet]]],
    "37 FP: NV, a verb no literal names files nothing (the stated residual)" =>
      ["Page.send(verb, Loud)", []],
    # Shapes the pins above do not reach.
    "a def in a class << body on an object" =>
      ["o = Object.new; class << o; def greet = 1; end",
       [["def", :singleton, :object_singleton, [:inst, const["Object"]], greet]]],
    "a string class_eval" =>
      ["Page.class_eval(\"def greet = 1\")", [["class_eval", :instance, :table, const["Page"], every]]],
    "a def on another receiver" =>
      ["def Page.greet = 1", [["def", :singleton, :table, const["Page"], greet]]],
    "an attr on an object no bound reaches files nothing" =>
      ["node.attr(\"x\")", []],
    "a local read past a binding call is no bound" =>
      ["l = L; binding; l.send(:private, :greet)", [private_greet[top]]],
    "a computed reflective call in scope unbounds its locals" =>
      ["l = L; l.send(name); l.send(:private, :greet)", [private_greet[top]]],
    "a write in a nested block reads only a constant" =>
      ["l = L; [1].each { l = self }; l.send(:private, :greet)", [private_greet[top]]],
    "a refinement's body is a module made at the site" =>
      ["module R; refine(Page) { def self.x = 1; alias_method :g, :greet }; end",
       [["def", :singleton, :table, [:fresh, nil], [:names, [:x]]],
        ["alias_method", :instance, :table, [:fresh, nil], [:names, [:g]]]]],
    "Struct.new is a fresh class, not an instance of Struct" =>
      ["k = Struct.new(:a); k.include(Loud)",
       [["include", :instance, :include, [:fresh, nil], [:closure, [["Loud"]]]]]],
    "module_function and the class visibility verbs write the singleton side" =>
      ["module L; module_function :greet; private_class_method def self.x = 1; end",
       [["module_function", :singleton, :table, const["L"], greet],
        ["private_class_method", :singleton, :table, const["L"], [:names, [:x]]]]],
    # Review round 1 of #3814.
    "R1.1 FP: a block on super is a frame of its own, with no bound on self" =>
      ["class Page; t = Loud; def setup; t = make; super { t.define_method(:a) { } }; end; end",
       [["define_method", :instance, :table, top, [:names, [:a]]]]],
    "R1.1 FP: a call block nested in a block on a bare super" =>
      ["class Page; t = Loud; def setup(*); t = make; super { [1].each { t.define_method(:a) { } } }; end; end",
       [["define_method", :instance, :table, top, [:names, [:a]]]]],
    "R1.2 FP: alias and undef in a class << body on an object" =>
      ["o = Object.new; class << o; alias greet2 greet; undef greet; end",
       [["alias", :singleton, :object_singleton, [:inst, const["Object"]], [:names, [:greet2]]],
        ["undef", :singleton, :object_singleton, [:inst, const["Object"]], greet]]],
    "R1.2 FP: alias and undef in class << self inside def self.setup" =>
      ["class Page; def self.setup; class << self; alias g2 greet; undef greet; end; end; end",
       [["alias", :singleton, :table, [:sub, const["Page"]], [:names, [:g2]]],
        ["undef", :singleton, :table, [:sub, const["Page"]], greet]]],
    "R1.3 FP: define_singleton_method's block runs on the receiver, as a singleton" =>
      ["class Page; define_singleton_method(:s) { private :greet }; end",
       [["define_singleton_method", :singleton, :table, const["Page"], [:names, [:s]]],
        private_greet[[:sub, const["Page"]]]]],
    "R1.3 FP: define_method with a constant receiver runs on an instance of it" =>
      ["class Page; Loud.define_method(:s) { define_method(:x) { } }; end",
       [["define_method", :instance, :table, const["Page::Loud", "Loud"], [:names, [:s]]],
        ["define_method", :instance, :table, [:inst, const["Page::Loud", "Loud"]], [:names, [:x]]]]],
    "R1.3 FP: a definer's block on a receiver no bound reaches is no bound" =>
      ["class Page; obj.define_singleton_method(:s) { private :greet }; end",
       [["define_singleton_method", :singleton, :object_singleton, top, [:names, [:s]]], private_greet[top]]],
    "R1.3 FP: at the top level, self is main" =>
      ["define_singleton_method(:s) { private :greet }; extend Loud",
       [["define_singleton_method", :singleton, :object_singleton, [:inst, const["Object"]], [:names, [:s]]],
        private_greet[top],
        ["extend", :singleton, :object_singleton, [:inst, const["Object"]], [:closure, [["Loud"]]]]]],
    "R1.4 FP: a block passed to an evaluator writes anything" =>
      ["Page.class_eval(&blk); x.instance_exec(&blk); module_exec(&blk)",
       [["class_eval", :instance, :table, const["Page"], every],
        ["instance_exec", :singleton, :table, top, every],
        ["module_exec", :instance, :table, const["Object"], every]]],
    # Review round 2 of #3814.
    "R2.A FP: define_method on a singleton side runs on the module or a subclass" =>
      ["class Page; singleton_class.define_method(:a) { private :greet }; " \
       "class << self; define_method(:b) { private :greet }; end; " \
       "singleton_class.send(:define_method, :c) { private :greet }; end; " \
       "Page.singleton_class.define_method(:d) { private :greet }",
       [["define_method", :singleton, :table, const["Page"], [:names, [:a]]], private_greet[[:sub, const["Page"]]],
        ["define_method", :singleton, :table, const["Page"], [:names, [:b]]], private_greet[[:sub, const["Page"]]],
        ["define_method", :singleton, :table, const["Page"], [:names, [:c]]], private_greet[[:sub, const["Page"]]],
        ["define_method", :singleton, :table, const["Page"], [:names, [:d]]], private_greet[[:sub, const["Page"]]]]],
    "R2.B FP: a block passed to a class factory writes anything" =>
      ["K = Class.new(&blk); M = Module.new(&blk); S = Struct.new(:a, &blk); Data.define(:a, &blk)",
       [["new", :instance, :table, const["K"], every], ["new", :instance, :table, const["M"], every],
        ["new", :instance, :table, const["S"], every], ["define", :instance, :table, top, every]]],
    "R2.C FP: a class << Const body in a dynamic body runs with it" =>
      ["def setup; class << Page; def a = 1; alias b greet; undef greet; end; end; " \
       "class << Page; def c = 1; alias d greet; end",
       [["def", :singleton, :table, const["Page"], [:names, [:a]]],
        ["alias", :singleton, :table, const["Page"], [:names, [:b]]],
        ["undef", :singleton, :table, const["Page"], greet]]],
    "R2.F FP: at the top level, singleton_class and instance_eval write main's own singleton" =>
      ["singleton_class.include(Loud); instance_eval { def a = 1 }",
       [["include", :singleton, :object_singleton, [:inst, const["Object"]], [:closure, [["Loud"]]]],
        ["def", :singleton, :object_singleton, [:inst, const["Object"]], [:names, [:a]]]]],
    "R1.5 P: WD6, more arguments that cannot be modules" =>
      ["class Page; include(a: 1); include(:\"a\#{1}\"); include(`x`); include(1r); include(1i); include(-> {}); " \
       "include(__FILE__); end", []]
  }

  pins.each do |label, (program, expected)|
    it "files #{label}" do
      expect(rows_of(program)).to eq(expected)
    end
  end

  it "files one row per row of the census on the witness fixtures, top where the census says top (parity)" do
    census_verb = lambda do |verb|
      spelled = verb.to_s.delete_suffix("(send)")
      ["def recv.x", "nested def", "def in block"].include?(spelled) ? "def" : spelled
    end
    # `fixture id + line => reason`; the plan allows only the census's tap/then limit, a rebound hook parameter and a
    # nested def filed on its definee. None is needed today.
    exceptions = {}
    mismatches = SurfaceWriteWitnessFixtures.all.flat_map do |fixture|
      census = SurfaceWriteCensus.of_sources("a.rb" => fixture.source)
      rows = described_class.rows(Prism.parse(fixture.source).value, "a.rb")
      found = census.rows.reject { |row| row.verb.to_s == "class<<" }.filter_map do |row|
        verb = census_verb[row.verb]
        matching = rows.select { |lib| sw.line(lib) == row.line && sw.verb(lib) == verb }
        next if exceptions.key?("#{fixture.id}:#{row.line}")
        next "#{fixture.id}:#{row.line} #{verb}: no row" if matching.empty?
        next if matching.any? { |lib| sw.top?(lib) == (row.target_class == "top") }

        "#{fixture.id}:#{row.line} #{verb}: census #{row.target}, rows #{matching.map { |lib| sw.target(lib) }}"
      end
      unbounded = census.unbounded_rows.map(&:line).uniq.sort
      filed = rows.select { |lib| sw.unbounded?(lib) }.map { |lib| sw.line(lib) }.uniq.sort
      found << "#{fixture.id}: unbounded lines #{unbounded} by the census, #{filed} filed" if unbounded != filed
      found
    end

    expect(SurfaceWriteWitnessFixtures.all.size).to be > 100
    expect(mismatches).to be_empty
  end

  describe "over every file of lib/ and every witness fixture" do
    before(:all) do # rubocop:disable RSpec/BeforeAfterAll -- one classification of ~900 files, read by two examples
      sources = Dir.glob(File.expand_path("../../../../lib/**/*.rb", __dir__)).to_h { |path| [path, File.read(path)] }
      SurfaceWriteWitnessFixtures.all.each { |fixture| sources[fixture.id] = fixture.source }
      @rows = sources.to_h { |path, source| [path, described_class.rows(Prism.parse(source).value, path)] }
    end

    attr_reader :rows

    it "files no unclassified row (totality)" do
      expect(rows.select { |_, file_rows| file_rows.any? { |row| sw.unclassified?(row) } }.keys).to be_empty
    end

    it "files shareable seven-field rows with no visibility Symbol outside a names payload (shape)" do
      visibility = %i[public private protected]
      leaves = ->(value) { value.is_a?(Array) ? value.flat_map { |entry| leaves[entry] } : [value] }
      bad = rows.flat_map do |path, file_rows|
        file_rows.filter_map do |row|
          outside = row[0..5] + (sw.payload(row).first == :names ? [] : [sw.payload(row)])
          next if Ractor.shareable?(row) && row.size == 7 && !leaves[outside].intersect?(visibility)

          "#{path}: #{row.inspect}"
        end
      end
      expect(bad).to be_empty
      expect(rows.values.sum(&:size)).to be > 1000
    end
  end

  # Flip this when S2 lands the first reader of the rows. Until then only the discovery plumbing and the doctor
  # listing may name the member.
  it "is named by nothing in lib/ but the discovery plumbing (no reader yet)" do
    lib = File.expand_path("../../../../lib", __dir__)
    plumbing = %w[rigor/analysis/runner.rb rigor/analysis/runner/project_pre_passes.rb rigor/inference/scope_indexer.rb
                  rigor/inference/project_seed_tables.rb rigor/scope/discovery_index.rb rigor/cli/doctor_command.rb]
    naming = Dir.glob(File.join(lib, "**/*.rb")).select { |path| File.read(path).include?("discovered_surface_writes") }
                .map { |path| path.delete_prefix("#{lib}/") }

    expect(naming - plumbing).to be_empty, <<~MSG
      #{(naming - plumbing).join(', ')} reads the surface-write rows. The first reader needs, in the same change, the
      WD7 dependency keys, the rows' part in the declaration signature and the per-file merge in ScopeIndexer.index
      (ADR-137 S2).
    MSG
    expect(naming).to include("rigor/scope/discovery_index.rb")
  end

  it "fails closed on a raise: one unclassified row, not a dropped file" do
    root = Prism.parse("module L; private :greet; end").value
    allow(described_class::Walk).to receive(:new).and_raise(ArgumentError)

    expect(described_class.rows(root, "a.rb")).to eq([sw::UNCLASSIFIED])
  end

  it "fails closed on a stack overflow too" do
    root = Prism.parse("module L; private :greet; end").value
    allow(described_class::Walk).to receive(:new).and_raise(SystemStackError)

    expect(described_class.rows(root, "a.rb")).to eq([sw::UNCLASSIFIED])
  end

  # Counter-based, so it pins linearity without a timing bound: every local of a scope resolves through one index walk.
  it "walks a scope once for the writes of all its locals" do
    source = (0...2000).map { |i| "l#{i} = L; l#{i}.send(:private, :greet)" }.join("\n")
    root = Prism.parse(source).value
    walks = 0
    allow_any_instance_of(described_class::Walk).to receive(:index_writes).and_wrap_original do |original, *args, **kw| # rubocop:disable RSpec/AnyInstance
      walks += 1 if kw.empty? && args.size == 1
      original.call(*args, **kw)
    end

    rows = described_class.rows(root, "a.rb")

    expect(rows.size).to eq(2000)
    expect(rows.map { |row| sw.target(row) }.uniq).to eq([[:const, ["L"]]])
    expect(walks).to eq(1)
  end
end
