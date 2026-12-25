# frozen_string_literal: true

require "spec_helper"

# ADR-48 — `Data.define` value folding, exercised end-to-end through the full Runner pipeline (the project pre-pass that
# builds the class-name -> member-layout side-table only runs there, not under the reduced precision-snapshot harness).
RSpec.describe "Data.define value folding", type: :runner do
  # Returns the `describe(:short)` strings recorded by each `dump_type(...)` call in source order.
  def dumped_types(source)
    result = analyze("require \"rigor/testing\"\ninclude Rigor::Testing\n#{source}")
    result.diagnostics
          .select { |d| d.message.start_with?("dump_type") }
          .map { |d| d.message.delete_prefix("dump_type: ") }
  end

  # Issue #4165 — the fold answers an instance, which a constructor the project wrote need not return. For `.new`
  # it answers `Dynamic[top]`: declining would hand the call to the tier that answers the class's instance whatever
  # the project's `def` returns (#2350).
  describe "a redefined constructor" do
    it "reads `.new` as untyped for `def self.new`, a `class << self` body and an extended module" do
      types = dumped_types(<<~RUBY)
        class Own < Data.define(:v)
          def self.new(v) = v && super
        end
        class Reopened < Data.define(:v)
          class << self
            def new(v) = v && super
          end
        end
        module Ctor
          def new(v) = v && super
        end
        class Extended < Data.define(:v)
          extend Ctor
        end
        dump_type(Own.new(1))
        dump_type(Reopened.new(1))
        dump_type(Extended.new(1))
      RUBY

      expect(types).to eq(["Dynamic[top]"] * 3)
    end

    it "reads `.new` as untyped when another file of the project redefines it" do
      result = analyze(files: {
                         "point.rb" => <<~RUBY,
                           require "rigor/testing"
                           include Rigor::Testing
                           class Point < Data.define(:v)
                           end
                           dump_type(Point.new(1))
                         RUBY
                         "point_ext.rb" => "class Point\n  def self.new(v) = v && super\nend\n"
                       })
      types = result.diagnostics.select { |d| d.message.start_with?("dump_type") }.map(&:message)

      expect(types).to eq(["dump_type: Dynamic[top]"])
    end

    # A subclass of the subclass has no member layout of its own, so this fold never answers it, redefined or not.
    it "leaves a subclass of the redefining class to the meta-introspection tier" do
      types = dumped_types(<<~RUBY)
        class Own < Data.define(:v)
          def self.new(v) = v && super
        end
        class Child < Own
        end
        dump_type(Child.new(1))
      RUBY

      expect(types).to eq(["Child"])
    end

    it "declines `.[]` and takes the project method's answer" do
      types = dumped_types(<<~RUBY)
        Point = Data.define(:v) do
          def self.[](v) = :redefined
        end
        dump_type(Point[1])
      RUBY

      expect(types).to eq([":redefined"])
    end

    it "still folds a constructor the project did not redefine" do
      types = dumped_types(<<~RUBY)
        Point = Data.define(:v) do
          def self.build = new(1)
        end
        dump_type(Point.new(1))
        dump_type(Point[1])
      RUBY

      expect(types).to eq(["Point(v: 1)", "Point(v: 1)"])
    end
  end

  # Each spelling below is read by one half of the test alone, so each example fails without that half.
  describe "a constructor redefined in another spelling" do
    it "reads the discovered methods through the ancestors" do
      types = dumped_types(<<~RUBY)
        module Ctor
          define_method(:new) { |v| v && super(v) }
        end
        class Extended < Data.define(:v)
          extend Ctor
        end
        dump_type(Extended.new(1))
      RUBY

      expect(types).to eq(["Dynamic[top]"])
    end

    it "reads `def Const.new` written outside the class" do
      types = dumped_types(<<~RUBY)
        class Point < Data.define(:v)
        end
        def Point.new(v) = v && super
        dump_type(Point.new(1))
      RUBY

      expect(types).to eq(["Dynamic[top]"])
    end

    it "reads a definition anywhere in the class's bodies or its constant's block" do
      types = dumped_types(<<~RUBY)
        class Evaled < Data.define(:v)
          singleton_class.class_eval do
            def new(v) = v && super
          end
        end
        class Sent < Data.define(:v)
          singleton_class.send(:define_method, :new) { |v| v && super(v) }
        end
        Constant = Data.define(:v) do
          send(:define_singleton_method, :new) { |v| v }
        end
        dump_type(Evaled.new(1))
        dump_type(Sent.new(1))
        dump_type(Constant.new(1))
      RUBY

      expect(types).to eq(["Dynamic[top]"] * 3)
    end

    it "reads an anonymous class's block, which leaves no name to ask about at `.new`" do
      types = dumped_types(<<~RUBY)
        klass = Data.define(:v) do
          def self.new(v) = v && super
        end
        dump_type(klass.new(1))
      RUBY

      expect(types).to eq(["Dynamic[top]"])
    end

    it "still folds an anonymous class that defines no `new`, and `.[]` beside a lexical mention" do
      types = dumped_types(<<~RUBY)
        plain = Data.define(:v)
        blocked = Data.define(:v) do
          def zero? = v.zero?
        end
        class Named < Data.define(:v)
          def initialize(v:) = super(v: v)
          singleton_class.class_eval { def new(v) = v && super }
        end
        dump_type(plain.new(v: 1))
        dump_type(blocked.new(v: 1))
        dump_type(Named[1])
      RUBY

      expect(types).to eq(["Data(v: 1)", "Data(v: 1)", "Named(v: 1)"])
    end

    it "reads `.[]` as untyped where no `def` can answer for it" do
      types = dumped_types(<<~RUBY)
        class Point < Data.define(:v)
          define_singleton_method(:[]) { |v| v }
        end
        dump_type(Point[1])
      RUBY

      expect(types).to eq(["Dynamic[top]"])
    end

    def dumped_with_signature(source, rbs)
      header = "require \"rigor/testing\"\ninclude Rigor::Testing\n"
      result = analyze(header + source, sig: { "point.rbs" => rbs })
      result.diagnostics.select { |d| d.message.start_with?("dump_type") }
            .map { |d| d.message.delete_prefix("dump_type: ") }
    end

    # `rigor sig-gen` declares `self.new` as `-> instance` for every Data class, which is the constructor itself.
    it "reads a signature that declares `.new` as something other than the instance" do
      types = dumped_with_signature(<<~RUBY, <<~RBS)
        Maybe = Data.define(:v)
        Same = Data.define(:v)
        Named = Data.define(:v)
        Silent = Data.define(:v)
        dump_type(Maybe.new(1))
        dump_type(Same.new(1))
        dump_type(Named.new(1))
        dump_type(Silent.new(1))
      RUBY
        class Maybe
          def self.new: (Integer v) -> Maybe?
        end
        class Same
          def self.new: (Integer v) -> instance
        end
        class Named
          def self.new: (Integer v) -> Named
        end
        class Silent < Data
        end
      RBS

      expect(types).to eq(["Dynamic[top]", "Same(v: 1)", "Named(v: 1)", "Silent(v: 1)"])
    end

    it "reads the declared answer of `.[]` where a signature redeclares it" do
      types = dumped_with_signature(<<~RUBY, <<~RBS)
        Point = Data.define(:v)
        dump_type(Point[1])
      RUBY
        class Point
          def self.[]: (Integer v) -> Symbol
        end
      RBS

      expect(types).to eq(["Symbol"])
    end
  end

  describe "the local-bound form" do
    it "folds Data.define, .new, member reads, and projections" do
      types = dumped_types(<<~RUBY)
        c = Data.define(:x, :y)
        dump_type(c)
        p = c.new(1, "two")
        dump_type(p)
        dump_type(p.x)
        dump_type(p.y)
        dump_type(p[:x])
        dump_type(p[1])
        dump_type(p[-1])
        dump_type(p.to_h)
        dump_type(p.deconstruct)
        dump_type(p.deconstruct_keys([:x]))
        dump_type(p.members)
      RUBY

      expect(types).to eq([
                            "Data.define(:x, :y)",
                            "Data(x: 1, y: \"two\")",
                            "1", "\"two\"", # p.x, p.y
                            "1", "\"two\"", "\"two\"", # p[:x], p[1], p[-1]
                            "{ x: 1, y: \"two\" }",
                            "[1, \"two\"]",
                            "{ x: 1, y: \"two\" }",
                            "[:x, :y]"
                          ])
    end

    it "folds keyword construction by member name" do
      expect(dumped_types(<<~RUBY)).to eq(%w[10 20])
        c = Data.define(:x, :y)
        p = c.new(x: 10, y: 20)
        dump_type(p.x)
        dump_type(p.y)
      RUBY
    end

    it "folds Data#with, overriding named members and preserving the rest" do
      expect(dumped_types(<<~RUBY)).to eq(["99", "\"two\""])
        c = Data.define(:x, :y)
        p = c.new(1, "two").with(x: 99)
        dump_type(p.x)
        dump_type(p.y)
      RUBY
    end
  end

  describe "the constant-assigned form" do
    it "folds Point.new and member reads, tagging the instance with the class" do
      expect(dumped_types(<<~RUBY)).to eq(["Point(x: 1, y: \"two\")", "1", "\"two\""])
        Point = Data.define(:x, :y)
        p = Point.new(1, "two")
        dump_type(p)
        dump_type(p.x)
        dump_type(p.y)
      RUBY
    end

    it "folds off a Class.new(Data.define(...)) subclass (#634)" do
      expect(dumped_types(<<~RUBY)).to eq(["Point(x: 1, y: \"two\")", "1", "\"two\""])
        Point = Class.new(Data.define(:x, :y))
        p = Point.new(1, "two")
        dump_type(p)
        dump_type(p.x)
        dump_type(p.y)
      RUBY
    end

    it "does not fold a reader redefined by an outer anonymous Class.new block (#634)" do
      types = dumped_types(<<~RUBY)
        klass = Class.new(Data.define(:x)) do
          def x = "overridden"
        end
        dump_type(klass.new(1).x)
      RUBY
      expect(types.first).not_to eq("1")
    end

    it "does not propagate a nested factory layout whose own block can redefine a reader (#634)" do
      types = dumped_types(<<~RUBY)
        Point = Class.new(Data.define(:x) do
          def x = "overridden"
        end)
        dump_type(Point.new(1).x)
      RUBY
      expect(types.first).not_to eq("1")
    end

    it "does not propagate a layout through an intermediate Class.new block (#634)" do
      types = dumped_types(<<~RUBY)
        Point = Class.new(Class.new(Data.define(:x)) do
          def x = "overridden"
        end)
        dump_type(Point.new(1).x)
      RUBY
      expect(types.first).not_to eq("1")
    end

    it "does not propagate a layout when a ClassNode superclass has a block (#634)" do
      types = dumped_types(<<~RUBY)
        class Sub < (Data.define(:x) do
          def x = "overridden"
        end)
        end
        dump_type(Sub.new(1).x)
      RUBY
      expect(types.first).not_to eq("1")
    end

    it "folds the Point[...] new alias" do
      expect(dumped_types(<<~RUBY)).to eq(["Point(x: 3, y: 4)"])
        Point = Data.define(:x, :y)
        dump_type(Point[3, 4])
      RUBY
    end

    # Regression: `build_fresh_body_scope` (the ADR-44 single-allocation body-scope constructor) must carry
    # `data_member_layouts` like every other discovery table — it was omitted when ADR-48 added the table, so member
    # folding silently degraded inside method bodies.
    it "keeps the member layout visible inside a method body" do
      expect(dumped_types(<<~RUBY)).to eq(["3"])
        Point = Data.define(:x, :y)
        def reader
          inner = Point.new(3, 4)
          dump_type(inner.x)
        end
      RUBY
    end
  end

  describe "the named-subclass form" do
    it "folds Coord.new and member reads through the recorded layout" do
      expect(dumped_types(<<~RUBY)).to eq(["Coord(lat: 35, lng: 139)", "35"])
        class Coord < Data.define(:lat, :lng)
        end
        c = Coord.new(35, 139)
        dump_type(c)
        dump_type(c.lat)
      RUBY
    end
  end

  describe "degradation (precision floors, never a wrong answer)" do
    it "degrades a positional arity mismatch to the class nominal" do
      expect(dumped_types(<<~RUBY)).to eq(["Point"])
        Point = Data.define(:x, :y)
        dump_type(Point.new(1))
      RUBY
    end

    it "degrades a keyword-key mismatch to the class nominal" do
      expect(dumped_types(<<~RUBY)).to eq(["Point"])
        Point = Data.define(:x, :y)
        dump_type(Point.new(x: 1, z: 2))
      RUBY
    end

    it "does not fold non-literal members" do
      types = dumped_types(<<~RUBY)
        names = [:x, :y]
        c = Data.define(*names)
        dump_type(c.new(1, 2))
      RUBY
      expect(types.first).not_to start_with("Data(")
    end
  end

  describe "block-body hardening (ADR-48 slice 4)" do
    it "still folds members when a subclass body adds non-reader helpers" do
      expect(dumped_types(<<~RUBY)).to eq(%w[1 2])
        class Point < Data.define(:x, :y)
          def magnitude = x + y
        end
        p = Point.new(1, 2)
        dump_type(p.x)
        dump_type(p.y)
      RUBY
    end

    it "does not fold a member read whose reader the subclass body redefines" do
      # `def x` shadows the synthesised reader, so `p.x` runs that method, not the member — folding it to the member
      # value would be unsound.
      types = dumped_types(<<~RUBY)
        class Point < Data.define(:x, :y)
          def x = "overridden"
        end
        p = Point.new(1, 2)
        dump_type(p.x)
        dump_type(p.y)
        dump_type(p[:x])
      RUBY
      expect(types[0]).not_to eq("1")  # redefined reader: not the member
      expect(types[1]).to eq("2")      # untouched reader still folds
      expect(types[2]).to eq("1")      # value access bypasses the reader
    end

    it "does not fold a redefined reader in the constant-block form" do
      types = dumped_types(<<~RUBY)
        Q = Data.define(:a) do
          def a = "overridden"
        end
        dump_type(Q.new(7).a)
        dump_type(Q.new(7)[:a])
      RUBY
      expect(types[0]).not_to eq("7")  # redefined reader
      expect(types[1]).to eq("7")      # value access still folds
    end
  end

  describe "the bare-local block form (ADR-48 remaining, slice-4 parity)" do
    it "folds a member read when the block adds only non-reader helpers" do
      # No resolvable class name, but the block AST is in hand: no member reader is redefined, so the read is sound.
      expect(dumped_types(<<~RUBY)).to eq(%w[1 2])
        c = Data.define(:x, :y) do
          def double = x * 2
        end
        inst = c.new(1, 2)
        dump_type(inst.x)
        dump_type(inst.y)
      RUBY
    end

    it "stays unfolded when the block redefines a member reader" do
      # `def x` would run instead of returning the member; with no class name to key the read-time guard on, the whole
      # carrier bails conservatively (FP-safe).
      types = dumped_types(<<~RUBY)
        c = Data.define(:x) do
          def x = "overridden"
        end
        dump_type(c.new(1).x)
      RUBY
      expect(types.first).not_to eq("1")
    end

    it "stays unfolded for a &proc block argument (no scannable body)" do
      types = dumped_types(<<~RUBY)
        body = proc { def helper = 0 }
        c = Data.define(:x, &body)
        dump_type(c.new(1).x)
      RUBY
      expect(types.first).not_to eq("1")
    end
  end

  # Issue #293. `Data` is immutable in its MEMBERS, not in the objects they point at: a member holding a container
  # is a reference the caller still aliases, so the construction-time emptiness of an empty literal is not a
  # property of the value object. Same widening, same both-directions pairing, as the `Struct` sibling.
  describe "empty-container members (issue #293)" do
    it "widens an empty Array / Hash literal member to its bare nominal" do
      expect(dumped_types(<<~RUBY)).to eq(["Array[Dynamic[top]]", "Hash[Dynamic[top], Dynamic[top]]"])
        Result = Data.define(:items, :opts)
        dump_type(Result.new(items: [], opts: {}).items)
        dump_type(Result.new(items: [], opts: {}).opts)
      RUBY
    end

    # The #293 widening reaches `Data#with` through `MemberShapeProjection#instance_with`; the Struct sibling
    # that pinned it was rewritten for #1335, so this is the only gate on that path.
    it "widens an empty literal introduced by #with" do
      expect(dumped_types(<<~RUBY)).to eq(["Array[Dynamic[top]]", "[1]"])
        Result = Data.define(:items, :other)
        dump_type(Result.new(items: [1], other: [2]).with(items: []).items)
        dump_type(Result.new(items: [1], other: [2]).with(other: []).items)
      RUBY
    end

    it "stays silent on a member filled after #with introduced an empty literal" do
      result = analyze(<<~RUBY)
        Result = Data.define(:items)
        def build
          r = Result.new(items: [1]).with(items: [])
          [1, 2].each { |t| r.items << t.to_s }
          r
        end
        build.items.first.upcase
      RUBY
      expect(result.diagnostics.map(&:message).join("\n")).not_to match(/undefined method/i)
    end

    it "keeps a NON-empty container member folding precisely" do
      expect(dumped_types(<<~RUBY)).to eq(["[1, 2]", "1"])
        Result = Data.define(:items)
        dump_type(Result.new(items: [1, 2]).items)
        dump_type(Result.new(items: [1, 2]).items.first)
      RUBY
    end

    it "stays silent on a member filled after construction" do
      result = analyze(<<~RUBY)
        Result = Data.define(:items)
        def build
          r = Result.new(items: [])
          [1, 2].each { |t| r.items << t.to_s }
          r
        end
        build.items.first.upcase
      RUBY
      expect(result.diagnostics.map(&:message).join("\n")).not_to match(/undefined method/i)
    end

    # The must-still-succeed control: the same chain over a non-empty member still folds, so a genuine typo fires.
    it "still reports a genuine typo reached through a non-empty member" do
      result = analyze(<<~RUBY)
        Result = Data.define(:items)
        def build = Result.new(items: ["a"])
        build.items.first.zzz_undefined
      RUBY
      expect(result.diagnostics.map(&:message).join("\n")).to include("zzz_undefined")
    end
  end

  describe "false-positive safety" do
    it "does not flag a member read as an undefined method" do
      result = analyze(<<~RUBY)
        Point = Data.define(:x, :y)
        p = Point.new(1, 2)
        p.x
      RUBY
      expect(result).to be_success
      expect(result.diagnostics.map(&:message).join).not_to match(/undefined method/i)
    end

    it "resolves a non-member call through the Data nominal without mis-firing" do
      result = analyze(<<~RUBY)
        Point = Data.define(:x, :y)
        p = Point.new(1, 2)
        p.frozen?
        p.to_s
      RUBY
      expect(result).to be_success
      expect(result.diagnostics.map(&:message).join).not_to match(/undefined method/i)
    end
  end
end
