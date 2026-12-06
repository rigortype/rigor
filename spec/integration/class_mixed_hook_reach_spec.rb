# frozen_string_literal: true

# Issue #3761 — a mixin hook's `include`, `prepend` or `extend` on its own parameter lists its module on the
# `:class_mixed` mark only when the hook may run on a class no table names: the hook's module is reached by an
# include, prepend or extend on a receiver that is no constant, no lexical `self` and not provably fresh, or by a call
# of the hook by name. A parameter the `def` rebinds, an optional one, or a read that is not the parameter falls back
# to the unconditional mark. Each row runs the program under the running Ruby as its witness: a quiet row's program
# prints `fold` (Ruby takes the branch Rigor would call always falsey), and a reporting row's prints nothing.
require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/analysis/incremental_session"
require "rigor/cache/store"
require "rigor/cache/incremental_snapshot"
require "rigor/configuration"

RSpec.describe "a mixin hook's mixin on its own parameter (#3761)", type: :runner do
  around do |example|
    Dir.mktmpdir("rigor-class-mixed-hooks-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:page) do
    <<~RUBY
      module Loud
        def greet = :loud
      end

      class Page
        def greet = :page
        def other = :page
        def run = greet
        def run2 = other
      end
    RUBY
  end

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

  # `[Ruby's stdout, the lines Rigor reports]` for `page + source`.
  def witness(source)
    write("lib/a.rb", page + source)
    stdout, status = Open3.capture2(RbConfig.ruby, "lib/a.rb", stdin_data: "")
    raise "the witness program failed" unless status.success?

    [stdout, cold_rows.map(&:last)]
  end

  # A hook of `T` that prepends `Loud` to its parameter, written as each hook Ruby hands the target to.
  def hook(name)
    super_call = name.to_s.end_with?("_features", "_object") ? "    super\n" : ""
    "module T\n  def self.#{name}(base)\n#{super_call}    base.prepend(Loud)\n  end\nend\n"
  end

  describe "a hook whose module is reached" do
    { extended: :extend, extend_object: :extend, included: :include, append_features: :include,
      prepended: :prepend, prepend_features: :prepend }.each do |name, verb|
      {
        "a local" => "k = Page\nk.#{verb}(T)\n",
        "a constant alias" => "K = Page\nK.#{verb}(T)\n",
        "a method parameter" => "def wire(k) = k.#{verb}(T)\nwire(Page)\n",
        "a `send` on a local" => "k = Page\nk.send(:#{verb}, T)\n"
      }.each do |receiver, wiring|
        it "lists the hook's module when #{receiver} #{verb}s a module whose `#{name}` prepends" do
          expect(witness("#{hook(name)}#{wiring}puts 'fold' if Page.new.run == :loud\n")).to eq(["fold\n", []])
        end
      end
    end

    it "lists a module a reached module's hook extends with, whose own hook prepends (transitive)" do
      source = "module B\n  def self.extended(c) = c.prepend(Loud)\nend\n" \
               "module A\n  def self.extended(b) = b.extend(B)\nend\n" \
               "k = Page\nk.extend(A)\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    it "reads a hook in another module's `class << Other` body as that module's" do
      source = "module Other\nend\nmodule T\n  class << Other\n    def extended(base) = base.prepend(Loud)\n  " \
               "end\nend\nk = Page\nk.extend(Other)\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    it "reads a hook another module's body defines on a constant receiver as a mixin it cannot place" do
      source = "module Other\nend\nmodule T\n  def Other.extended(base) = base.prepend(Loud)\nend\n" \
               "k = Page\nk.extend(Other)\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    {
      "a constant receiver" => "Hooked.included(Page)\n",
      "a `send` on a constant" => "Hooked.send(:included, Page)\n",
      "a local receiver" => "m = Hooked\nm.included(Page)\n"
    }.each do |shape, call|
      it "lists the hook's module when its hook is called by name on #{shape}" do
        source = "module Hooked\n  def self.included(base) = base.prepend(Loud)\nend\n#{call}" \
                 "puts 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end

    it "lists an `append_features` hook's module when it is called by name" do
      source = "#{hook(:append_features)}T.append_features(Page)\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end
  end

  # The scratchpad probes of the #3761 design consult: a1, a3, a4 and a5. A named class extends `T`, so nothing reaches
  # it: the mark must come from the read the walk does not take for the parameter.
  describe "a read that is not the hook's parameter" do
    {
      "a rebound parameter (a1)" => "  def self.extended(base)\n    base = Page\n    base.prepend(Loud)\n  end\n",
      "an optional parameter defaulting to a class (a3)" =>
        "  def self.extended(base, other = Page) = other.prepend(Loud)\n",
      "a block parameter shadowing it (a4)" =>
        "  def self.extended(base)\n    [Page].each { |base| base.prepend(Loud) }\n  end\n",
      "a multiple assignment (a5)" =>
        "  def self.extended(base)\n    base, _x = Page, 1\n    base.prepend(Loud)\n  end\n",
      "an `eval` that rebinds it" =>
        "  def self.extended(base)\n    eval('base = Page')\n    base.prepend(Loud)\n  end\n",
      "a `binding` that rebinds it" =>
        "  def self.extended(base)\n    binding.local_variable_set(:base, Page)\n    base.prepend(Loud)\n  end\n",
      "a `binding` a helper rebinds it through" =>
        "  def self.rebind(b) = b.local_variable_set(:base, Page)\n  " \
        "def self.extended(base)\n    rebind(binding)\n    base.prepend(Loud)\n  end\n",
      "a `send(:eval, …)` that rebinds it" =>
        "  def self.extended(base)\n    send(:eval, 'base = Page')\n    base.prepend(Loud)\n  end\n",
      "a numbered parameter (`_1`)" => "  def self.extended(base) = [Page].each { _1.prepend(Loud) }\n",
      "an `it` parameter" => "  def self.extended(base) = [Page].each { it.prepend(Loud) }\n",
      "a rest parameter (`*args`)" =>
        "  def self.extend_object(*args)\n    super\n    Page.then { |x| args.push(x) }\n    " \
        "args.last.prepend(Loud)\n  end\n"
    }.each do |shape, definition|
      it "lists the module unconditionally through #{shape}" do
        source = "module T\n#{definition}end\nclass Holder\n  extend T\nend\nputs 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end
  end

  describe "a hook whose module nothing reaches, and receivers Ruby does not make fresh" do
    it "keeps the fold when nothing reaches the hook's module" do
      expect(witness("#{hook(:extend_object)}puts 'fold' if Page.new.run == :loud\n")).to eq(["", [17]])
    end

    it "keeps the fold when only a named class's body extends the hook's module" do
      source = "#{hook(:extend_object)}class Holder\n  extend T\nend\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["", [20]])
    end

    it "declines through a `Class.new(Page)` block's parameter" do
      source = "k = Class.new(Page) { |c| c.prepend(Loud) }\nputs 'fold' if k.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    it "declines through a `Class.new(Page)` local" do
      expect(witness("k = Class.new(Page)\nk.prepend(Loud)\nputs 'fold' if k.new.run == :loud\n")).to eq(["fold\n", []])
    end

    {
      "rebinds the factory block's parameter" => "Class.new do |cls|\n  cls = Page\n  cls.extend(T)\nend\n",
      "shadows it with a block parameter" => "Class.new do |cls|\n  [Page].each { |cls| cls.extend(T) }\nend\n"
    }.each do |shape, wiring|
      it "lists the hook's module when the program #{shape}" do
        source = "#{hook(:extended)}#{wiring}puts 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end
  end

  # The repros of PR #3771's first review: a value of the hook's module the walk does not follow, a class a constant
  # names, and a block parameter Ruby rebinds. Each was quiet before #3761 and must stay quiet.
  describe "a hook module's constant that escapes" do
    {
      "a local handed to a constant's extend (1a)" => [:extend_object, "m = T\nPage.extend(m)\n"],
      "a local handed to a local's extend (1a)" => [:extend_object, "m = T\nk = Page\nk.extend(m)\n"],
      "a splat (1a)" => [:extend_object, "mods = [T]\nPage.extend(*mods)\n"],
      "a constant alias (1b)" => [:extend_object, "U = T\nPage.extend(U)\n"],
      "a constant alias an include takes (1b)" => [:append_features, "U = T\nPage.include(U)\n"],
      "a computed `send` verb (1c)" => [:extend_object, "v = :extend\nPage.send(v, T)\n"],
      "`method(:extend).call` (1c)" => [:extend_object, "Page.method(:extend).call(T)\n"],
      "`method(:extend_object).call` (1d)" => [:extend_object, "T.method(:extend_object).call(Page)\n"],
      "`method(:extend_object).()` (1d)" => [:extend_object, "T.method(:extend_object).(Page)\n"],
      "a method object as a block (1d)" => [:extend_object, "[Page].each(&T.method(:extend_object))\n"],
      "`bind_call` (1d)" =>
        [:extend_object, "T.singleton_class.instance_method(:extend_object).bind_call(T, Page)\n"],
      "a computed `send` on the module (1d)" => [:extend_object, "name = :extend_object\nT.send(name, Page)\n"],
      "a splatted `send` on the module (1d)" => [:extend_object, "args = [:extend_object, Page]\nT.send(*args)\n"],
      "an `alias_method` in `class << T` (1d)" =>
        [:extend_object, "class << T\n  alias_method :attach, :extend_object\nend\nT.attach(Page)\n"],
      "a concern's `included` block (1e)" =>
        [:extend_object, "module Concern\n  def included(base = nil, &block)\n    return super(base) if base\n\n    " \
                         "@included_block = block\n  end\n\n  def append_features(base)\n    super\n    " \
                         "base.class_eval(&@included_block) if @included_block\n  end\nend\n" \
                         "module Feature\n  extend Concern\n  included do\n    extend T\n  end\nend\n" \
                         "class Page\n  include Feature\nend\n"],
      "a literal `send(:extend, …)` (1c)" => [:extend_object, "Page.send(:extend, T)\n"],
      "a module a lookup returns" => [:extend_object, "Page.extend(Object.const_get(:T))\n"]
    }.each do |shape, (name, wiring)|
      it "lists the hook's module through #{shape}" do
        expect(witness("#{hook(name)}#{wiring}puts 'fold' if Page.new.run == :loud\n")).to eq(["fold\n", []])
      end
    end
  end

  describe "a hook module that hands itself on, or a hook `def` that lands elsewhere" do
    it "lists the hook's module when a method of it extends a constant with `self`" do
      source = "module T\n  def self.extend_object(base)\n    super\n    base.prepend(Loud)\n  end\n\n  " \
               "def self.attach = Page.extend(self)\n  attach\nend\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    it "lists the lexical module when a hook `def` in a block lands on another module" do
      source = "module Other\nend\nmodule T\n  Other.instance_eval do\n    def self.extend_object(base)\n      " \
               "super\n      base.prepend(Loud)\n    end\n  end\nend\nPage.extend(Other)\n" \
               "puts 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    it "lists the module a `Module.new` block's hook `def` lands on" do
      source = "module T\n  ANON = Module.new do\n    def self.extend_object(base)\n      super\n      " \
               "base.prepend(Loud)\n    end\n  end\nend\nPage.extend(T::ANON)\nputs 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end
  end

  # PR #3771's third review round.
  describe "an inert mixin onto a constant some write binds (S1)" do
    {
      "a method's return" => [:extend_object, "def pick = Page\nK = pick\nK.extend(T)\n"],
      "a local" => [:extend_object, "k = Page\nK = k\nK.extend(T)\n"],
      "a multiple assignment" => [:extend_object, "K, J = Page, 1\nK.extend(T)\n"],
      "`itself`" => [:extend_object, "K = Page.itself\nK.extend(T)\n"],
      "an array element" => [:extend_object, "K = [Page].first\nK.extend(T)\n"],
      "`const_set`" => [:extend_object, "Object.const_set(:K, Page)\nK.extend(T)\n"],
      "`send(:const_set, …)`" => [:extend_object, "Object.send(:const_set, :K, Page)\nK.extend(T)\n"],
      "a method's return a class body reopens" =>
        [:append_features, "def pick = Page\nK = pick\nclass K\n  include T\nend\n"],
      "a constant alias a class body reopens" => [:append_features, "SC = Page\nclass SC\n  include T\nend\n"]
    }.each do |shape, (name, wiring)|
      it "lists the hook's module through #{shape}" do
        expect(witness("#{hook(name)}#{wiring}puts 'fold' if Page.new.run == :loud\n")).to eq(["fold\n", []])
      end
    end
  end

  describe "an inert mixin into a module something reaches (S2)" do
    { extend_object: :extend, append_features: :include }.each do |name, verb|
      it "lists the hook's module when a prepended module's body #{verb}s it" do
        source = "#{hook(name)}module Z\n  #{verb} T\nend\nk = Page\nk.prepend(Z)\n" \
                 "puts 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end

    it "lists the hook's module when the module whose body includes it is prepended through its own hook" do
      source = "#{hook(:append_features)}module Z\n  include T\nend\nZ.send(:prepend_features, Page)\n" \
               "puts 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end
  end

  describe "a hook module's value taken without its constant (S3)" do
    let(:hook_body) { "module T\n  def self.extend_object(base)\n    super\n    base.prepend(Loud)\n  end\n\n" }

    {
      "`Page.extend(self)` in its body (3a)" => "  Page.extend(self)\nend\n",
      "`method(:extend_object).call` in its body (3b)" => "  method(:extend_object).call(Page)\nend\n",
      "a computed `send` in its body (3b)" => "  n = :extend_object\n  send(n, Page)\nend\n",
      "`REG << self` and a computed verb (3c)" => "  REG << self\nend\nv = :extend\nPage.send(v, REG.first)\n"
    }.each do |shape, rest|
      it "lists the hook's module through #{shape}" do
        prelude = shape.include?("REG") ? "REG = []\n" : ""
        source = "#{prelude}#{hook_body}#{rest}puts 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end
  end

  describe "a hook module whose own code may run its hook (round 4)" do
    let(:open_hook) { "module T\n  def self.extend_object(base)\n    super\n    base.prepend(Loud)\n  end\n\n" }
    let(:holder) { "class Holder\n  include T\nend\n" }
    let(:computed) { "v = :extend_object\nREG.first.public_send(v, Page)\n" }

    {
      "`alias_method` in `class << self`" =>
        "  class << self\n    alias_method :attach, :extend_object\n  end\n  attach(Page)\nend\n",
      "`singleton_class.alias_method`" =>
        "  singleton_class.alias_method(:attach, :extend_object)\n  attach(Page)\nend\n",
      "`alias` in `class << self`" => "  class << self\n    alias attach extend_object\n  end\n  attach(Page)\nend\n",
      "`method(...)` in a singleton def" =>
        "  def self.included(base) = method(:extend_object).call(Page)\nend\n%<holder>s",
      "a `send` whose name a singleton def is handed" =>
        "  def self.attach(n, k) = send(n, k)\n  def self.included(base) = attach(:extend_object, Page)\n" \
        "end\n%<holder>s",
      "a computed `public_send` in a singleton def" =>
        "  def self.included(base)\n    m = :extend_object\n    public_send(m, Page)\n  end\nend\n%<holder>s",
      "`REG << self` in a singleton def" =>
        "  def self.included(base) = (REG << self)\nend\n%<holder>s%<computed>s",
      "`self` a singleton def returns" =>
        "  def self.me = self\n  def self.included(base) = me.public_send(N, Page)\nend\n%<holder>s",
      "`itself` and a computed `public_send` in its body" => "  itself.public_send(N, Page)\nend\n",
      "`Module.nesting.first` and a computed `public_send` in its body" =>
        "  Module.nesting.first.public_send(N, Page)\nend\n",
      "`tap { |m| … }` and a computed `public_send` in its body" => "  tap { |m| m.public_send(N, Page) }\nend\n",
      "`REG << itself` in its body" => "  REG << itself\nend\n%<computed>s",
      "`const_get` with a literal name" => "end\nObject.const_get(:T).public_send(N, Page)\n",
      "`const_get` through `send`" => "end\nObject.send(:const_get, :T).public_send(N, Page)\n"
    }.each do |shape, rest|
      it "lists the hook's module through #{shape} in its own code" do
        prelude = +""
        prelude << "REG = []\n" if rest.include?("REG")
        prelude << "N = %i[extend_object].first\n" if rest.include?("N,")
        tail = format(rest, holder: holder, computed: computed)
        source = "#{prelude}#{open_hook}#{tail}puts 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end

    it "lists the hook's module through `const_get` of a qualified name" do
      source = "N = %i[extend_object].first\nmodule A\n#{open_hook}end\nend\n" \
               "Object.const_get('A::T').public_send(N, Page)\n" \
               "puts 'fold' if Page.new.run == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end

    {
      "an alias in `class << T`, called in a reopened body" =>
        "class << T\n  alias attach extend_object\nend\nmodule T\n  attach(Page)\nend\n",
      "an alias in `class << T` under another module, called in a reopened body" =>
        "module Q\n  class << T\n    alias attach extend_object\n  end\nend\nmodule T\n  attach(Page)\nend\n",
      "a computed `send` that prepends a module whose body extends it" =>
        "module Z\n  extend T\nend\nv = :prepend\nPage.send(v, Z)\n",
      "a `method(:prepend)` handle that prepends a module whose body extends it" =>
        "module Z\n  extend T\nend\nPage.method(:prepend).call(Z)\n"
    }.each do |shape, rest|
      it "lists the hook's module through #{shape} (M-L, M-V)" do
        expect(witness("#{hook(:extend_object)}#{rest}puts 'fold' if Page.new.run == :loud\n")).to eq(["fold\n", []])
      end
    end
  end

  describe "the walk's fail-closed rules (finding 5)" do
    {
      "a hook `def` in a block" =>
        "module T\n  [1].each do\n    def self.extend_object(base)\n      super\n      base.prepend(Loud)\n    " \
        "end\n  end\nend\nPage.extend(T)\n",
      "a superclass expression" => "%<heo>sclass Sub < Object.tap { Page.extend(T) }\nend\n",
      "the receiver of a mixin" =>
        "%<heo>sT.method(:extend_object).tap { |h| h.call(Page) }.extend(Comparable)\n",
      "a body under a header with a computed namespace" =>
        "%<heo>sns = Object\nclass ns::Holder\n  ALIAS = T\nend\nk = Page\nk.extend(ns::Holder::ALIAS)\n",
      "a `const_set` with a computed name" => "%<heo>sname = :K\nObject.const_set(name, Page)\nK.extend(T)\n",
      "a `const_set` with a computed name a class body reopens" =>
        "%<haf>sname = :K\nObject.const_set(name, Page)\nclass K\n  include T\nend\n",
      "a hook defined in a `class << T` body of another module" =>
        "module T\nend\nmodule X\n  class << T\n    def extend_object(base)\n      super\n      " \
        "base.prepend(Loud)\n    end\n  end\nend\nPage.extend(T)\n"
    }.each do |shape, source|
      it "lists the hook's module through #{shape}" do
        program = format(source, heo: hook(:extend_object), haf: hook(:append_features))

        expect(witness("#{program}puts 'fold' if Page.new.run == :loud\n")).to eq(["fold\n", []])
      end
    end

    it "lists the hook's module through a `class << Page` body's include" do
      source = "#{hook(:append_features)}class Page\n  def self.greet = :pcls\nend\nclass << Page\n  include T\nend\n" \
               "puts 'fold' if Page.greet == :loud\n"

      expect(witness(source)).to eq(["fold\n", []])
    end
  end

  describe "a `Class.new` block's parameter a constant can name, or Ruby can rebind" do
    let(:book) { "class Book\n  def greet = :book\n  def run = greet\nend\nputs 'fold' if Book.new.run == :loud\n" }

    {
      "a constant write (2a)" =>
        "Book = Class.new do |c|\n  c.prepend(Loud)\n  def greet = :book\n  def run = greet\nend\n" \
        "puts 'fold' if Book.new.run == :loud\n",
      "a constant write the program reopens (2b)" => "Book = Class.new { |c| c.prepend(Loud) }\n%<book>s",
      "`const_set` (2c)" => "Object.const_set(:Book, Class.new { |c| c.prepend(Loud) })\n%<book>s",
      "a method's return a constant names (2d)" =>
        "module Wrapper\n  def self.extend_object(cls)\n    super\n    cls.prepend(Loud)\n  end\nend\n" \
        "def wrap = Class.new { |cls| cls.extend(Wrapper) }\nBook = wrap\n%<book>s",
      "an `eval` that rebinds it (3)" =>
        "Class.new { |c| eval('c = Page'); c.prepend(Loud) }\nputs 'fold' if Page.new.run == :loud\n",
      "a `binding` that rebinds it (3)" =>
        "Class.new { |c| binding.local_variable_set(:c, Page); c.prepend(Loud) }\n" \
        "puts 'fold' if Page.new.run == :loud\n",
      "a lexically shadowed `Class` (3)" =>
        "module Shadow\n  class Class\n    def self.new = yield(::Page)\n  end\n  Class.new { |c| c.prepend(Loud) }\n" \
        "end\nputs 'fold' if Page.new.run == :loud\n"
    }.each do |shape, source|
      it "lists the module through #{shape}" do
        expect(witness(format(source, book: book))).to eq(["fold\n", []])
      end
    end
  end

  # These were quiet before #3761 through the unconditional mark of an unlisted hook name, and stay quiet through the
  # hook reading of a named includer.
  describe "a hook whose module a named class mixes in" do
    { extend_object: :extend, append_features: :include, prepend_features: :prepend }.each do |name, verb|
      it "keeps `#{name}`'s prepend on a constant receiver" do
        expect(witness("#{hook(name)}Page.#{verb}(T)\nputs 'fold' if Page.new.run == :loud\n")).to eq(["fold\n", []])
      end

      it "keeps `#{name}`'s prepend in the class body" do
        source = "#{hook(name)}class Page\n  #{verb} T\nend\nputs 'fold' if Page.new.run == :loud\n"

        expect(witness(source)).to eq(["fold\n", []])
      end
    end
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

    let(:paths) { %w[lib/loud.rb lib/page.rb lib/t.rb lib/use.rb lib/wire.rb] }

    before do
      write("lib/loud.rb", "module Loud\n  def greet = :loud\nend\n")
      write("lib/page.rb", page.sub("module Loud\n  def greet = :loud\nend\n", ""))
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
    end

    it "re-checks a reader in another file when a file gains the extend that reaches the hook" do
      write("lib/t.rb", hook(:extend_object))
      write("lib/wire.rb", "x = 1\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "k = Page\nk.extend(T)\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader in another file when a file gains, then drops, an escape of the hook's module" do
      write("lib/t.rb", hook(:extend_object))
      write("lib/wire.rb", "x = 1\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "m = T\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])

      write("lib/wire.rb", "x = 1\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], true])
      expect(cold_rows).to eq([["lib/use.rb", 1]])
    end

    it "re-checks a reader in another file when a file gains a mixin of a module the walk cannot name" do
      write("lib/t.rb", hook(:extend_object))
      write("lib/wire.rb", "x = 1\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "mods = []\nmods.each { |mod| mod.extend(mod) }\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader in another file when a file writes the constant an inert mixin lands on" do
      write("lib/t.rb", "#{hook(:extend_object)}module Holder\n  extend T\nend\n")
      write("lib/wire.rb", "x = 1\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "def pick = Page\nHolder = pick\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader in another file when a reached hook gains the prepend" do
      write("lib/t.rb", "module T\n  def self.extended(base) = nil\nend\n")
      write("lib/wire.rb", "k = Page\nk.extend(T)\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/t.rb", hook(:extended))
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when the name a reached hook prepends becomes a module" do
      write("lib/loud.rb", "x = 1\n")
      write("lib/t.rb", hook(:extended))
      write("lib/wire.rb", "k = Page\nk.extend(T)\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/loud.rb", "module Loud\n  def greet = :loud\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end
  end
end
