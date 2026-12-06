# frozen_string_literal: true

# Issue #3762 — the same-definer discharge of the `:class_mixed` mark (#3581). A read whose first definer on the chain
# is `D` stands when `D` is the only entry, over every module a mixin on a receiver no table names lists, that
# records the name, and no entry there may put every name on the class. Each program was run on Ruby 4.0.10: a quiet
# row's program prints `fold`, so the condition the discharge would call constant is not; the reporting row's
# program prints nothing, so its warning is right.
require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/analysis/incremental_session"
require "rigor/cache/store"
require "rigor/cache/incremental_snapshot"
require "rigor/configuration"

RSpec.describe "the same-definer discharge of the class-mixed mark (#3762)", type: :runner do
  around do |example|
    Dir.mktmpdir("rigor-same-definer-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:definer) { "module D\n  def greet = :d\nend\n" }

  def write(relative, contents)
    FileUtils.mkdir_p(File.dirname(relative))
    File.write(relative, contents)
  end

  def configuration
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0))
  end

  def rows(diagnostics)
    diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }.map { |d| [d.path, d.line] }.sort
  end

  def cold_rows
    rows(guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]).diagnostics)
  end

  def check(source)
    write("lib/a.rb", definer + source)
    cold_rows.map(&:last)
  end

  # `X.new.run` is `D#greet` before and after the prepend: `L`'s closure adds only `D`.
  it "reads the chain when the listed module's one answerer is the chain's first definer" do
    source = "module L\n  include D\nend\nclass X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.prepend(L)\nputs 'fold' if X.new.run == :x\n"

    expect(check(source)).to eq([13])
  end

  # `include L` skips `D`, which `Sup` already holds, and puts `E2` ahead of it: `X.new.run` is `:e2`.
  it "declines where a second definer in the listed closure lands ahead past the superclass-seen skip" do
    source = "module E2\n  def greet = :e2\nend\nmodule L\n  include E2\n  include D\nend\n" \
             "class Sup\n  include D\nend\nclass X < Sup\n  def run = greet\nend\n" \
             "k = X\nk.include(L)\nputs 'fold' if X.new.run == :e2\n"

    expect(check(source)).to be_empty
  end

  # The prepended `L` hides `greet` (an `undef`) or makes it private, so the explicit call reaches `method_missing`.
  {
    "an `undef`" => "undef greet",
    "a `private :greet`" => "private :greet"
  }.each do |shape, line|
    it "counts #{shape} in a listed includer of the definer as a second answerer" do
      source = "module L\n  include D\n  #{line}\nend\n" \
               "class X\n  include D\n  def method_missing(name, *) = name == :greet ? :missing : super\n  " \
               "def respond_to_missing?(*) = true\nend\nk = X\nk.prepend(L)\nputs 'fold' if X.new.greet != :d\n"

      expect(check(source)).to be_empty
    end
  end

  # `X` defines `greet` itself, so the first definer is `X`, and the prepend puts a second `D` ahead of it.
  it "declines a prepend of a module the class already includes when the class defines the name" do
    source = "class X\n  include D\n  def greet = :x\n  def run = greet\nend\n" \
             "k = X\nk.prepend(D)\nputs 'fold' if X.new.run == :d\n"

    expect(check(source)).to be_empty
  end

  # Guard: a record on a listed module's singleton side counts as an answerer, as it does on the per-name branch
  # (a concern's `class_methods` block is recorded there). `L.greet` is not mixed in, so Ruby prints `fold` and a
  # report would be right; the row pins that the discharge reads the same tables, not a false positive.
  it "counts a name a listed module records only on its singleton side as an answerer" do
    source = "module L\n  include D\n  def self.greet = :ls\nend\nclass X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.prepend(L)\nputs 'fold' if X.new.run == :d\n"

    expect(check(source)).to be_empty
  end

  # A module's own singleton method is a first definer on its singleton side, and a prepend of the module to its
  # singleton class puts the instance `greet` ahead: Ruby prints `:instance`. No constant is used as a value, so only
  # the side test keeps the class-side candidate set from answering `M.greet` as the singleton method.
  it "does not discharge for a first definer on a singleton side" do
    source = "module M\n  def self.greet(a) = :singleton\n  def greet = :instance\nend\nclass X\n  include M\nend\n" \
             "k = X.ancestors[1].singleton_class\nk.prepend(M)\np X.ancestors[1].greet\n"
    root = Prism.parse(source).value
    scope = Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)[root]

    expect(Rigor::Reflection.method_definers("M", :greet, kind: :singleton, scope: scope).known?).to be(false)
  end

  # Issue #3762 review round 1 — the discharge needs every module of the listed closures to be inert. Each program
  # prepends `L` (which includes `D`) to `X` through a local and then reads `X.new.greet`; Ruby prints `fold`, because
  # the shape changed `greet` (private or removed, so `method_missing` answers; aliased; redefined).
  def inert_row(body: "", after: "", before: "")
    "#{before}module L\n  include D\n#{body}end\nclass X\n  include D\n  def zzz = :z\n  " \
      "def method_missing(name, *) = name == :greet ? :missing : super\n  def respond_to_missing?(*) = true\nend\n" \
      "k = X\nk.prepend(L)\n#{after}puts 'fold' if X.new.greet != :d\n"
  end

  # The `private :greet`-style shapes the tables record are read as answerers too; the `alias_method` and `send`
  # rows also leave a body-call or dynamic mark (guards: they stay quiet with the inert-body test removed). The
  # `attr_*` rows are the refused neighbours of round 2's literal `attr_*` admission. They are guards: a non-literal
  # `attr_*` also leaves `<open-instance-names>`, which `every_name?` reads, and `attr_accessor :greet` is a name the
  # closure records, so `L` is a second answerer.
  {
    "`private(*%i[greet])`" => "  private(*%i[greet])\n",
    "`private NAME`" => "  NAME = :greet\n  private NAME\n",
    "a `private` in an iterator block" => "  %i[greet].each { |n| private n }\n",
    "`protected(*%i[greet])`" => "  protected(*%i[greet])\n",
    "`module_function(*%i[greet])`" => "  module_function(*%i[greet])\n",
    "an `undef` of an interpolated symbol" => "  undef :\"gr\#{'ee'}t\"\n",
    "an `alias_method` under a constant name" => "  NAME = :greet\n  def zzz = :z\n  alias_method NAME, :zzz\n",
    "a body-level `send(:private, :greet)`" => "  send(:private, :greet)\n",
    "an `attr_reader` of a splatted name" => "  attr_reader(*%i[greet])\n",
    "an `attr_reader` of a computed name" => "  NAME = :greet\n  attr_reader NAME\n",
    "an `attr_reader` of an interpolated name" => "  attr_reader :\"gr\#{'ee'}t\"\n",
    "a literal `attr_accessor` of the name" => "  attr_accessor :greet\n"
  }.each do |shape, body|
    it "declines when a listed module's body holds #{shape}" do
      expect(check(inert_row(body: body))).to be_empty
    end
  end

  # The module's own `setup` changes `greet` when something calls it through a block parameter, so no constant is
  # used as a value. The `define_method` row is a guard: the existence table records the literal name on `L`.
  {
    "a visibility call" => "  def self.setup = private(:greet)\n",
    "an `attr_reader`" => "  def self.setup = attr_reader(:greet)\n",
    "a nested `def`" => "  def self.setup\n    def greet = :l\n  end\n",
    "a `define_method`" => "  def self.setup = define_method(:greet) { :l }\n"
  }.each do |shape, body|
    it "declines when a listed module's method body holds #{shape}" do
      after = "X.ancestors.each { |m| m.setup if m.respond_to?(:setup) }\n"
      expect(check(inert_row(body: body, after: after))).to be_empty
    end
  end

  # The constant-receiver and `module_eval` rows are guards: the call also leaves the dynamic mark on `L`.
  {
    "a local" => "l = L\nl.send(:private, :greet)\n",
    "an array literal" => "[L].each { |m| m.send(:private, :greet) }\n",
    "a `tap` receiver" => "L.tap { |m| m.send(:private, :greet) }\n",
    "`const_get`" => "Object.const_get(:L).send(:private, :greet)\n",
    "a method argument" => "def patch(m) = m.send(:private, :greet)\npatch(L)\n",
    "a local holding the definer" => "d = D\nd.send(:remove_method, :greet)\n",
    "a constant receiver" => "L.send(:private, :greet)\n",
    "a constant alias" => "M2 = L\nM2.send(:private, :greet)\n",
    "a `module_eval` block" => "L.module_eval { private :greet }\n"
  }.each do |shape, after|
    it "declines when the program uses a closure module as a value through #{shape}" do
      expect(check(inert_row(after: after))).to be_empty
    end
  end

  # `NS::L` is used as a value under its short name inside `NS`: the mark goes on `L` as written, and the read asks
  # every trailing part of `NS::L`.
  it "declines when a namespaced closure module is used as a value under its short name" do
    source = "module NS\n  module L\n    include D\n  end\n  def self.patch = L.send(:private, :greet)\nend\n" \
             "class X\n  include D\n  def method_missing(name, *) = name == :greet ? :missing : super\n  " \
             "def respond_to_missing?(*) = true\nend\nk = X\nk.prepend(NS::L)\nNS.patch\n" \
             "puts 'fold' if X.new.greet != :d\n"

    expect(check(source)).to be_empty
  end

  # `Hider#hide_greet` runs on `L` from a constant's value, a receiverless call the walk files as a body call, so
  # `L` answers every name (`every_name?`); the inert-body test reads no singleton method a module extends.
  it "declines when a listed module's constant value calls a method of a module it extends" do
    source = "module Hider\n  def hide_greet = private(:greet)\nend\n" \
             "module L\n  include D\n  extend Hider\n  HIDDEN = hide_greet\nend\n" \
             "class X\n  include D\n  def method_missing(name, *) = name == :greet ? :missing : super\n  " \
             "def respond_to_missing?(*) = true\nend\nk = X\nk.prepend(L)\nputs 'fold' if X.new.greet != :d\n"

    expect(check(source)).to be_empty
  end

  # Guard: `Installer#included` defines `X#greet` ahead of the included `L` (Ruby answers `:i`); the include-hook
  # mark declines it as well.
  it "declines when a listed module extends a module whose instance `included` defines on the includer" do
    source = "module Installer\n  def included(base) = base.define_method(:greet) { :i }\nend\n" \
             "module L\n  include D\n  extend Installer\nend\nclass X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.include(L)\nputs 'fold' if X.new.run == :i\n"

    expect(check(source)).to be_empty
  end

  # `L2`'s chain holds 101 modules with a method each, past the 100-entry cut, and `E` last: Ruby answers `E#greet`.
  it "declines when a listed module's chain is cut" do
    mods = (1..101).map { |i| "module M#{i}\n  def m#{i} = #{i}\nend\n" }.join
    includes = (1..101).map { |i| "  include M#{i}\n" }.join
    source = "module E\n  def greet = :e\nend\n#{mods}module L2\n  include E\n#{includes}end\n" \
             "module L\n  include D\nend\nclass X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.prepend(L)\nk.prepend(L2)\nputs 'fold' if X.new.run == :e\n"

    expect(check(source)).to be_empty
  end

  # `Comparable#clamp` lands ahead of `D#clamp`, once from `L`'s closure (an external entry the project does not
  # declare) and once as a listed RBS module itself. `X#<=>` answers 0, so `clamp` returns the receiver.
  {
    "holds an RBS module" => "module L\n  include D\n  include Comparable\nend\nk = X\nk.prepend(L)\n",
    "is an RBS module" => "module L\n  include D\nend\nk = X\nk.prepend(L)\nk.prepend(Comparable)\n"
  }.each do |shape, wire|
    it "declines when a listed closure #{shape}" do
      write("lib/a.rb", "module D\n  def clamp(*) = :d\nend\nclass X\n  include D\n  def <=>(other) = 0\nend\n" \
                        "#{wire}puts 'fold' if :d != X.new.clamp(1, 2)\n")

      expect(cold_rows).to be_empty
    end
  end

  # Issue #3762 review round 2 — the admitted shapes. Each closure adds no `greet`, so `X.new.run` is `D#greet`
  # (`:d`) and Ruby prints nothing: the warning is right.
  {
    "an argument-less `private` toggle" => "  private\n  def helper = 1\n",
    "an argument-less `module_function` toggle" => "  module_function\n  def helper = 1\n",
    "a literal `attr_reader`" => "  attr_reader :other, \"more\"\n",
    "a core RBS module that does not declare the name" => "  include Comparable\n",
    "a singleton method that reads only its argument" => "  def self.helper(x) = x + 1\n"
  }.each do |shape, body|
    it "discharges when a listed module's body holds #{shape}" do
      source = "module L\n  include D\n#{body}end\nclass X\n  include D\n  def run = greet\nend\n" \
               "k = X\nk.prepend(L)\nputs 'fold' if X.new.run == :x\n"

      expect(check(source)).to eq([source.count("\n") + 3])
    end
  end

  it "counts the writer a literal `attr_writer` generates as an answerer" do
    write("lib/a.rb", "module D\n  def greet=(v)\n    @d = :d\n  end\nend\n" \
                      "module L\n  include D\n  attr_writer :greet\nend\n" \
                      "class X\n  include D\n  def run = (self.greet = 1) && @d\nend\n" \
                      "k = X\nk.prepend(L)\nputs 'fold' if X.new.run.nil?\n")

    expect(cold_rows).to be_empty
  end

  # A core module used as a value can be given the name: `Comparable#greet` lands ahead of `D`. The local hides the
  # call from every table, so only the value-use read declines it.
  it "declines when a core RBS module in a listed closure is used as a value" do
    source = "module L\n  include D\n  include Comparable\nend\nclass X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.prepend(L)\nc = Comparable\nc.define_method(:greet) { :c }\nputs 'fold' if X.new.run == :c\n"

    expect(check(source)).to be_empty
  end

  # `Ext`'s signature is the project's own (a gem's from a collection is read the same way), and the module Ruby
  # loads defines `greet`, which the signature leaves out: only core and stdlib signatures are trusted to be whole.
  it "declines when a listed closure holds a module only a non-core signature declares" do
    write("sig/ext.rbs", "module Ext\nend\n")
    write("vendor/ext.rb", "module Ext\n  def greet = :ext\nend\n")
    source = "require_relative '../vendor/ext'\nmodule L\n  include D\n  include Ext\nend\n" \
             "class X\n  include D\n  def run = greet\nend\nk = X\nk.prepend(L)\nputs 'fold' if X.new.run == :ext\n"

    expect(check(source)).to be_empty
  end

  # A plain class's own instance `include` is no mixin method: the closure still discharges.
  it "discharges beside a plain class's instance method named `include`" do
    source = "class Builder\n  def include(x) = x\nend\nmodule L\n  include D\nend\nclass X\n  include D\n  " \
             "def run = greet\nend\nk = X\nk.prepend(L)\nputs 'fold' if X.new.run == :x\n"

    expect(check(source)).to eq([source.count("\n") + 3])
  end

  # Issue #3762 review round 3 — the module's own `self` escapes from a constant's value or a singleton method's
  # body, a rebind or a qualified spelling reaches it, or a hook on `Module` runs inside every mixin.
  patcher = "module Patcher\n  def self.call(m) = m.send(:private, :greet)\nend\n"
  hide = "    super\n    mods.each { |m| m.send(:private, :greet) }\n"
  {
    "`self` in a constant's value" => { before: patcher, body: "  PATCHED = Patcher.call(self)\n" },
    "`self` in a `method_added` hook" =>
      { before: patcher, body: "  def self.method_added(_) = Patcher.call(self)\n  def helper = 1\n" },
    "`self` returned by a singleton `new`" =>
      { body: "  def self.new = self\n", after: "L.new.send(:private, :greet)\n" },
    "`self` in a method `module_function` copies" =>
      { before: patcher, body: "  module_function\n  def leak = Patcher.call(self)\n",
        after: "X.ancestors.each { |m| m.leak if m.respond_to?(:leak) }\n" },
    "a rebind of the module's name" =>
      { after: "module Other\n  def greet = :o\nend\nL = Other\nk.prepend(L)\n" },
    "a literal `const_set` of the module's name" =>
      { after: "module Other\n  def greet = :o\nend\nObject.const_set(:L, Other)\nk.prepend(L)\n" },
    "a qualified spelling of the module" => { after: "x = Object::L\nx.define_method(:greet) { :l }\n" },
    "a mixin hook defined on `Module`" =>
      { before: "class Module\n  def prepend_features(base) = base.send(:private, :greet)\nend\n" },
    "a module prepended to `Module` with a mixin hook" =>
      { before: "module Hooks\n  def prepend_features(base)\n    super\n    send(:private, :greet)\n  end\n" \
                "end\nclass Module\n  prepend Hooks\nend\n" },
    "a singleton hook that sends a visibility call" =>
      { body: "  def self.const_added(_n) = send(:private, :greet)\n  Z = 1\n" },
    "a singleton hook whose parameter default calls `private`" =>
      { body: "  def self.const_added(_n, x = private(:greet)) = x\n  Z = 1\n" },
    "a singleton hook that calls `attr`" => { body: "  def self.const_added(_n) = attr(:greet)\n  Z = 1\n" },
    "a singleton hook that passes `itself`" =>
      { before: patcher, body: "  def self.const_added(_n) = Patcher.call(itself)\n  Z = 1\n" },
    "a singleton hook that yields itself from `tap`" =>
      { before: patcher, body: "  def self.const_added(_n) = tap { |m| Patcher.call(m) }\n  Z = 1\n" },
    "a singleton hook that calls `method(:private)`" =>
      { body: "  def self.const_added(_n) = method(:private).call(:greet)\n  Z = 1\n" },
    "a `module_function` hook that passes `itself`" =>
      { before: patcher, body: "  module_function\n  def const_added(_n) = Patcher.call(itself)\n  Z = 1\n" },
    "a class's own `self.prepend`" => { before: "class X\n  def self.prepend(*mods)\n#{hide}  end\nend\n" },
    "`Object.prepend`" => { before: "class Object\n  def self.prepend(*mods)\n#{hide}  end\nend\n" },
    "`Class#prepend`" => { before: "class Class\n  def prepend(*mods)\n#{hide}  end\nend\n" }
  }.each do |shape, parts|
    it "declines when the closure escapes through #{shape}" do
      expect(check(inert_row(**parts))).to be_empty
    end
  end

  # `L` is built by `Module.new`, whose block no inert-body test reads.
  it "declines when a listed module is built by `Module.new`" do
    source = "L = Module.new do\n  include D\n  private(*%i[greet])\nend\nclass X\n  include D\n  " \
             "def method_missing(name, *) = name == :greet ? :missing : super\n  " \
             "def respond_to_missing?(*) = true\nend\nk = X\nk.prepend(L)\nputs 'fold' if X.new.greet != :d\n"

    expect(check(source)).to be_empty
  end

  # `E` has no method, so the resolver gives it no chain; a local then defines `greet` on it.
  it "declines when a listed module with no method of its own is used as a value" do
    source = "module E\nend\nmodule L\n  include D\nend\nclass X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.prepend(L)\nk.prepend(E)\ne = E\ne.define_method(:greet) { :e }\n" \
             "puts 'fold' if X.new.run == :e\n"

    expect(check(source)).to be_empty
  end

  # One mark, two names: `greet`'s one answerer is `D`; `other` has `D` and `L`, and `L#other` lands ahead. `other` is
  # read first, so a memo keyed by the mark alone would hand its answerers to `greet`.
  it "keeps each name's answerers apart" do
    write("lib/a.rb", "module D\n  def greet = :d\n  def other = :d\nend\n" \
                      "module L\n  include D\n  def other = :l\nend\n" \
                      "class X\n  include D\n  def run2 = other\n  def run = greet\nend\nk = X\nk.prepend(L)\n" \
                      "puts 'fold' if X.new.run2 == :l\nputs 'fold' if X.new.run == :x\n")

    expect(cold_rows.map(&:last)).to eq([17])
  end

  # Two listed modules each include `D`: `D` is still the one answerer.
  it "reads two listed closures that hold the same definer as one answerer" do
    source = "module L1\n  include D\nend\nmodule L2\n  include D\nend\n" \
             "class X\n  include D\n  def run = greet\nend\n" \
             "k = X\nk.prepend(L1)\nk.prepend(L2)\nputs 'fold' if X.new.run == :x\n"

    expect(check(source)).to eq([17])
  end

  context "with --incremental" do
    def incremental_rows(paths)
      root = File.join(Dir.pwd, ".rigor", "cache")
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: root)
      fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: paths)
      session = Rigor::Analysis::IncrementalSession.new(configuration: configuration, paths: paths,
                                                        cache_store: Rigor::Cache::Store.new(root: root))
      diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
      [rows(diagnostics), warm]
    end

    def seed
      write("lib/d.rb", definer)
      write("lib/l.rb", "module L\n  include D\nend\n")
      write("lib/x.rb", "class X\n  include D\n  def run = greet\nend\n")
      write("lib/wire.rb", "k = X\nk.prepend(L)\n")
      write("lib/use.rb", "puts 'fold' if X.new.run == :d\n")
      write("lib/more.rb", "x = 1\n")
      %w[lib/d.rb lib/l.rb lib/more.rb lib/use.rb lib/wire.rb lib/x.rb]
    end

    # Before the edit Ruby prints `fold` and the warning is right. With the reopening, `L#greet` is prepended ahead
    # of `D` and `X.new.run` is `:l`; with the `undef`, it raises. Either way the read declines.
    it "re-checks a reader when another file gives a listed module a second definer" do
      paths = seed
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/more.rb", "module L\n  def greet = :l\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file uses a listed module as a value" do
      paths = seed
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/more.rb", "l = L\nl.define_method(:greet) { :l }\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file reopens a listed module with a visibility call" do
      paths = seed
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/more.rb", "module L\n  private :greet\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file reopens a listed module with an `undef` of the name" do
      paths = seed
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/more.rb", "module L\n  undef greet\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    # `L`'s chain is `L, D, E`: the per-name branch stops at `D`, so only the discharge's own read files `E`. With the
    # hook, including `E` defines `L#greet`, and `X.new.run` is `:e`.
    it "re-checks a reader when another file gives a module behind the definer in a listed closure a hook" do
      paths = seed
      write("lib/e.rb", "module E\n  def zzz = :z\nend\n")
      write("lib/l.rb", "module L\n  include E\n  include D\nend\n")
      paths += %w[lib/e.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/more.rb", "def E.included(base) = base.define_method(:greet) { :e }\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end
  end
end
