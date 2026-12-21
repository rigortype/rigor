# frozen_string_literal: true

require "spec_helper"

# Issues #1911, #1819, #1633 — the visibility lints read a `def` or `attr_*` wrapped in a visibility call with that
# call's visibility. Ruby 4.0.5's answer for each shape is in the comment; the reported shapes are true positives
# (Ruby raises NoMethodError on the call), the quiet ones are correct programs.
RSpec.describe "visibility lints over wrapped defs and attrs (#1911, #1819, #1633)", type: :runner do
  def rules(source = nil, files: {})
    lints = %w[def.method-visibility-mismatch def.override-visibility-reduced]
    analyze(source, files: files).diagnostics.select { |d| lints.include?(d.rule) }
                                 .map { |d| [File.basename(d.path), d.line, d.rule] }
  end

  def mismatch(line, path = "code.rb") = [path, line, "def.method-visibility-mismatch"]

  it "reports a call to a wrapped private def, endless or not, and not to the def after it (#1911, #1819)" do
    expect(rules(<<~RUBY)).to eq([mismatch(7), mismatch(8)])
      class Vault
        private def kp; end
        private def secret = 1
        def open = 2
      end

      Vault.new.kp
      Vault.new.secret
      Vault.new.open
    RUBY
  end

  # Ruby: `w=` and `x` are private, `r` protected (a protected call from outside raises too, but the rule
  # reports only private, as it does for a protected def).
  it "reports a call to a private attr member (#1911)" do
    expect(rules(<<~RUBY)).to eq([mismatch(10), mismatch(11)])
      class Box
        protected attr_reader :r
        private attr_accessor :x

        private

        attr_writer :w
      end

      Box.new.w = 1
      Box.new.x
      Box.new.r
    RUBY
  end

  # Ruby: `foo` is public.
  it "is quiet on `public def` under a bare `private`, and still reports the def after it (#1633)" do
    expect(rules(<<~RUBY)).to eq([mismatch(8)])
      class K
        private
        public def foo = 1
        def bar = 1
      end

      K.new.foo
      K.new.bar
    RUBY
  end

  # Ruby: `Base#foo` is private, so `Sub#foo` reduces nothing.
  it "does not report a private override of a wrapped private def (#1633)" do
    expect(rules(<<~RUBY)).to eq([])
      class Base
        private def foo = 1
      end

      class Sub < Base
        private

        def foo = 2
      end
    RUBY
  end

  # Ruby: `MmA.new.mm_x` prints `:handled` — the explicit-receiver private call goes to the
  # project-reopened `Object#method_missing`, so the rule stays silent (#3302). The hook lives in a
  # sibling file: the row must not appear against either file.
  it "is quiet when a project-reopened Object#method_missing handles the private call (#3302)" do
    o_rb = <<~RUBY
      class Object
        def method_missing(name, *a) = name == :mm_x ? :handled : super
        def respond_to_missing?(n, p = false) = n == :mm_x || super
      end
    RUBY
    files = { "a.rb" => "class MmA\n  private def mm_x = 1\nend\n\nMmA.new.mm_x\n", "o.rb" => o_rb }
    expect(rules(files: files)).to eq([])
  end

  # Ruby: `B1.go` prints `:handled` — the explicit-receiver singleton-private call dispatches down the
  # singleton ancestry whose tail answers the *instance* hook, so the rule stays silent too. Round-1
  # review (Severe): checking only the call side's own kind kept reporting this shape.
  it "is quiet when an instance Object#method_missing handles a singleton-private call (#3302)" do
    b_rb = <<~RUBY
      class B1
        class << self
          private def k = 1
        end
        def self.go
          B1.k
        end
      end
      B1.go
    RUBY
    o_rb = <<~RUBY
      class Object
        def method_missing(name, *a) = name == :k ? :handled : super
        def respond_to_missing?(n, p = false) = n == :k || super
      end
    RUBY
    expect(rules(files: { "a.rb" => b_rb, "o.rb" => o_rb })).to eq([])
  end

  # Ruby: `B1.k` still raises NoMethodError — a singleton hook on Kernel never answers the
  # singleton dispatch (the reachable tail is Class/Module instance methods plus Object/BasicObject
  # singletons) — so the mismatch row stays (review of #4050, Minor 1a).
  it "reports a singleton-private call when only Kernel answers the singleton hook (#4050)" do
    b_rb = <<~RUBY
      class B1
        class << self
          private def k = 1
        end
        def self.go
          B1.k
        end
      end
      B1.go
    RUBY
    o_rb = <<~RUBY
      class Kernel
        def self.method_missing(name, *a) = :handled
      end
    RUBY
    expect(rules(files: { "a.rb" => b_rb, "o.rb" => o_rb })).to eq([mismatch(6, "a.rb")])
  end

  # Ruby: `Foo.new.x` raises NoMethodError — Foo cannot descend from Object, so the project
  # Object#method_missing never answers — so the mismatch row stays (review of #4050, Minor 1b).
  it "reports a private call on a BasicObject subclass the Object hook cannot answer (#4050)" do
    a_rb = <<~RUBY
      class Foo < BasicObject
        private def x = 1
      end

      Foo.new.x
    RUBY
    o_rb = <<~RUBY
      class Object
        def method_missing(name, *a) = :handled
      end
    RUBY
    expect(rules(files: { "a.rb" => a_rb, "o.rb" => o_rb })).to eq([mismatch(5, "a.rb")])
  end

  # Ruby: `MmB.new.mm_y` still raises NoMethodError — `respond_to_missing?` alone never answers a
  # call — so the mismatch row stays (review of #4050, round 2).
  it "reports a private call when the core hook is respond_to_missing? alone (#4050)" do
    a_rb = <<~RUBY
      class MmB
        private def mm_y = 1
      end

      MmB.new.mm_y
    RUBY
    o_rb = <<~RUBY
      class Object
        def respond_to_missing?(n, p = false) = n == :mm_y
      end
    RUBY
    expect(rules(files: { "a.rb" => a_rb, "o.rb" => o_rb })).to eq([mismatch(5, "a.rb")])
  end

  # Ruby: `Fb.k` still raises NoMethodError — singleton(Fb) descends through
  # singleton(BasicObject), never through singleton(Object) — so the mismatch row stays
  # (review of #4050, round 2).
  it "reports a singleton-private call on a BasicObject subclass an Object singleton hook cannot answer (#4050)" do
    b_rb = <<~RUBY
      class Fb < BasicObject
        class << self
          private def k = 1
        end
        def self.go
          Fb.k
        end
      end
      Fb.go
    RUBY
    o_rb = <<~RUBY
      class Object
        def self.method_missing(name, *a) = :handled
      end
    RUBY
    expect(rules(files: { "b.rb" => b_rb, "o.rb" => o_rb })).to eq([mismatch(6, "b.rb")])
  end

  # Ruby: `Fb.k` prints `:obj` — the singleton ancestry passes through Class → Module → Object,
  # so the Object instance hook answers even for a BasicObject-rooted class object (review of
  # #4050, round 3).
  it "is quiet when an Object instance hook answers a singleton-private call on a BasicObject subclass (#4050)" do
    b_rb = <<~RUBY
      class Fb < BasicObject
        class << self
          private def k = 1
        end
        def self.go
          Fb.k
        end
      end
      Fb.go
    RUBY
    o_rb = <<~RUBY
      class Object
        def method_missing(name, *a) = name == :k ? :obj : super
      end
    RUBY
    expect(rules(files: { "b.rb" => b_rb, "o.rb" => o_rb })).to eq([])
  end

  # Ruby: the same silence through a reopened `module Kernel` and a reopened `class BasicObject`
  # (#3302 acceptance criteria).
  it "is quiet when a reopened Kernel or BasicObject instance hook handles the private call (#3302)" do
    a_rb = <<~RUBY
      class MmC
        private def mm_z = 1
      end

      MmC.new.mm_z
    RUBY
    k_rb = <<~RUBY
      module Kernel
        def method_missing(name, *a) = :handled
      end
    RUBY
    expect(rules(files: { "a.rb" => a_rb, "o.rb" => k_rb })).to eq([])
    bo_rb = <<~RUBY
      class BasicObject
        def method_missing(name, *a) = :handled
      end
    RUBY
    expect(rules(files: { "a.rb" => a_rb, "o.rb" => bo_rb })).to eq([])
  end

  # Ruby: `B1.k` prints `:handled` — the singleton ancestry passes through Class, whose
  # instance hook answers — so the rule stays silent (Issue #4065).
  it "is quiet when a project Class instance hook handles a singleton-private call (#4065)" do
    b_rb = <<~RUBY
      class B1
        class << self
          private def k = 1
        end
        def self.go
          B1.k
        end
      end
      B1.go
    RUBY
    o_rb = <<~RUBY
      class Class
        def method_missing(name, *a) = name == :k ? :handled : super
      end
    RUBY
    expect(rules(files: { "b.rb" => b_rb, "o.rb" => o_rb })).to eq([])
  end

  # Ruby: the same through `Module` — `B1.k` prints `:handled` (Issue #4065).
  it "is quiet when a project Module instance hook handles a singleton-private call (#4065)" do
    b_rb = <<~RUBY
      class B1
        class << self
          private def k = 1
        end
        def self.go
          B1.k
        end
      end
      B1.go
    RUBY
    o_rb = <<~RUBY
      class Module
        def method_missing(name, *a) = name == :k ? :handled : super
      end
    RUBY
    expect(rules(files: { "b.rb" => b_rb, "o.rb" => o_rb })).to eq([])
  end

  # Control: without any hook the same call still reports.
  it "reports a singleton-private call with no hook anywhere (#4065)" do
    b_rb = <<~RUBY
      class B1
        class << self
          private def k = 1
        end
        def self.go
          B1.k
        end
      end
      B1.go
    RUBY
    expect(rules(files: { "b.rb" => b_rb })).to eq([mismatch(6, "b.rb")])
  end

  it "reports a wrapped private override of a public def (control)" do
    expect(rules(<<~RUBY)).to eq([["code.rb", 6, "def.override-visibility-reduced"]])
      class Base
        def foo = 1
      end

      class Sub < Base
        private def foo = 2
      end
    RUBY
  end

  # Ruby: the condition is false, so `K#x` is the public first def; `public(*[])` is a bare `public`, so `L#a` is
  # public. The walk records each private and contested, so neither is reported.
  it "is quiet on a conditional wrapped def and after a splatted toggle" do
    expect(rules(<<~RUBY)).to eq([])
      class K
        def x = 1
        private def x = 2 if RUBY_VERSION < "3"
      end

      class L
        private

        public(*[])
        def a = 1
      end

      K.new.x
      L.new.a
    RUBY
  end

  # #1633 — Ruby raises NoMethodError on each `a`: a toggle written on `self`, sent with a literal name or given a
  # block is a bare `private`. `Maybe#a` is private too (the `if true` runs), but the walk cannot tell a toggle
  # under a condition from none, so it contests the slot and the rule declines rather than answer. The `Maybe` row is
  # a guard: the walk records `a` public, so it stays quiet without the contest too.
  it "reports a def after a toggle written on self, sent or given a block, and declines one under a condition" do
    expect(rules(<<~RUBY)).to eq([mismatch(13), mismatch(14), mismatch(15), mismatch(16)])
      class Sent; send(:private); def a = 1; end
      class UnderscoreSent; __send__(:private); def a = 1; end
      class OnSelf; self.private; def a = 1; end
      class WithBlock; private {}; def a = 1; end
      class Maybe
        if true
          private {}
        end
        def a = 1
      end

      Maybe.new.a
      Sent.new.a
      UnderscoreSent.new.a
      OnSelf.new.a
      WithBlock.new.a
    RUBY
  end

  # Ruby: a bare `public` under a condition leaves `ut` public where it runs, which the walk cannot tell.
  it "is quiet on an attr after an uncertain toggle" do
    expect(rules(<<~RUBY)).to eq([])
      class UncertainToggle
        private
        public if RUBY_VERSION > "3"
        attr_reader :ut
      end

      UncertainToggle.new.ut
    RUBY
  end

  # Ruby: each call succeeds (`nil`, the attr reader): a factory block no constant names is the anonymous class's
  # body, and its `private`, attrs and defs do not reach the enclosing class.
  {
    "a local" => "klass = Class.new do\n    private\n    attr_reader :m\n  end",
    "an ivar" => "@k = Struct.new(:z) do\n    private attr_reader :m\n  end",
    "an argument" => "[].push(Class.new do\n    private def m = 2\n  end)",
    "a bare Data.define" => "Data.define(:z) do\n    private def m = 2\n  end",
    "a bare Module.new" => "Module.new do\n    private\n    def m = 2\n  end",
    "a bare Class.new" => "Class.new do\n    private\n    def m = 2\n  end"
  }.each do |label, factory|
    it "is quiet on a member of the enclosing class redefined in a factory block assigned to #{label}" do
      expect(rules("class Host\n  def m = 1\n  attr_reader :m\n  #{factory}\nend\n\nHost.new.m\n")).to eq([])
    end
  end

  # Ruby raises NoMethodError on `a`: the factory block's `public` toggles the anonymous class's default, not the
  # enclosing body's.
  it "keeps the enclosing body's running default across a factory block" do
    expect(rules(<<~RUBY)).to eq([mismatch(9)])
      class OuterToggle
        private
        klass = Class.new do
          public
          attr_reader :zz
        end
        def a = 1
      end
      OuterToggle.new.a
    RUBY
  end

  # Ruby: `private(*[])` makes nothing private, so `name` is the public def and `no_such` is undefined on "s". The
  # splat contests `name`'s visibility, which must not make the call's typing decline.
  it "still types a call whose visibility slot a splat contests" do
    undefined = analyze(<<~RUBY).diagnostics.select { |d| d.rule == "call.undefined-method" }.map(&:line)
      class Named
        def name = "s"
        private(*[])
      end

      Named.new.name.no_such
    RUBY
    expect(undefined).to eq([6])
  end

  it "reads each file's running default for a class reopened in another file" do
    files = {
      "a.rb" => "class R\n  private\n\n  def a = 1\nend\n",
      "b.rb" => "class R\n  def b = 1\n  private def c = 1\nend\n",
      "use.rb" => "R.new.a\nR.new.b\nR.new.c\n"
    }
    expect(rules(files: files)).to eq([mismatch(1, "use.rb"), mismatch(3, "use.rb")])
  end
end
