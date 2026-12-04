# frozen_string_literal: true

require "spec_helper"

# ADR-135 S3's argument hand-off (#3558): a local that holds a content fact and is handed bare to code the engine did
# not model takes the mutable-value floor. The spellings run against CRuby are rows of
# `spec/fixtures/oracle_rows/mut_soundness_matrix.yml` (`open-3331-*`, `open-2494-*`, `open-2700-*`, `rt-h*`, and the
# `residue-3646-*` rows for what the kept key set leaves stale); this file pins what those rows do not: which
# hand-offs are borrows, where in a statement the hand-off may sit, the argument forms, and the frozen proof.
RSpec.describe Rigor::Inference::UnmodelledUse, type: :runner do
  def dumped_types(source, magic: "", sig: {})
    files = { "code.rb" => %(#{magic}require "rigor/testing"\ninclude Rigor::Testing\n#{source}) }
    analyze(files: files, sig: sig).diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
    end
  end

  let(:floored) { "Array[Dynamic[Integer]]" }

  describe "a hand-off that is no proven borrow" do
    it "floors a tuple, a hash shape and a String handed to a call on an untyped receiver" do
      expect(dumped_types(<<~RUBY)).to eq(["{ a: Dynamic[top], b: Dynamic[top] }", floored, "String"])
        def run(o)
          h = { a: true, b: [1] }
          t = [1]
          s = +"str"
          o.keep(h, t, s)
          dump_type(h)
          dump_type(t)
          dump_type(s)
        end
      RUBY
    end

    it "floors after a constructor, an implicit-self call nothing answers and an attribute write" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 3)
        class Box
          attr_writer :items
        end

        def constructed
          a = [1]
          Struct.new(:x).new(a)
          dump_type(a)
        end

        def implicit
          a = [1]
          zz_no_such_helper(a)
          dump_type(a)
        end

        def written(box)
          a = [1]
          box.items = a
          dump_type(a)
        end
      RUBY
    end

    it "floors after a method only a signature answers: a signature is no model of what it does to an argument" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 2)
        def kernel
          a = [1]
          puts a
          dump_type(a)
        end

        def singleton
          a = [1]
          Array(a)
          dump_type(a)
        end
      RUBY
    end

    it "floors an argument any object keeps in an instance variable or an Enumerator" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 2)
        def ivar
          a = [1]
          "s".instance_variable_set(:@kept, a)
          dump_type(a)
        end

        def enumerator
          a = [1]
          [0].to_enum(:each_slice, a)
          dump_type(a)
        end
      RUBY
    end

    it "floors an argument a core container keeps, on a literal send too" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 4)
        def shovel(out)
          a = [1]
          [0] << a
          dump_type(a)
        end

        def stored
          a = [1]
          { k: 0 }.store(:v, a)
          dump_type(a)
        end

        def sent
          a = [1]
          [0].send(:push, a)
          dump_type(a)
        end

        def default
          a = [1]
          h = Hash.new
          h.default = a
          dump_type(a)
        end
      RUBY
    end

    it "floors after a method of a core class that only a signature outside Ruby's own declares" do
      sig = { "core_ext.rbs" => "class Array[unchecked out Elem]\n  def absorb: (untyped) -> void\nend\n" }
      expect(dumped_types(<<~RUBY, sig: sig)).to eq([floored])
        def run
          a = [1]
          [0].absorb(a)
          dump_type(a)
        end
      RUBY
    end

    it "floors after a call the value class of the receiver does not answer" do
      expect(dumped_types(<<~RUBY)).to eq([floored])
        def run
          a = [1]
          [0].zz_no_such_method(a)
          dump_type(a)
        end
      RUBY
    end

    it "floors after a core method the project redefines" do
      expect(dumped_types(<<~RUBY)).to eq([floored])
        class Array
          def include?(other) = (other << "s"; false)
        end

        def run
          a = [1]
          [0].include?(a)
          dump_type(a)
        end
      RUBY
    end

    it "floors after a super and after a yield nested in an operand" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 2)
        class Base
          def take(x) = x
        end

        class Sub < Base
          def take(x)
            a = [1]
            super(a)
            dump_type(a)
          end

          def give
            a = [1]
            puts(yield(a))
            dump_type(a)
          end
        end
      RUBY
    end
  end

  describe "a proven borrow" do
    it "keeps the fact across a core reader of a value class" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]"] * 2)
        def run
          a = [1]
          [0].concat(a)
          [[1]].include?(a)
          { k: 0 }.key?(a)
          "x" == a
          dump_type(a)
        end

        def union(flag)
          a = [1]
          r = flag ? [0] : { k: 0 }
          r.include?(a)
          dump_type(a)
        end
      RUBY
    end

    it "leaves a hand-off the callee census owns to the census" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]", "[1]", "Array[Dynamic[top]]"])
        class Reader
          def total(xs) = xs.sum
        end

        def helper(xs) = xs.size
        def writer(xs) = xs << "s"

        def resolved_self
          a = [1]
          helper(a)
          dump_type(a)
        end

        def resolved_receiver
          a = [1]
          Reader.new.total(a)
          dump_type(a)
        end

        def written
          a = [1]
          writer(a)
          dump_type(a)
        end
      RUBY
    end

    it "does not read a probe as a use" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]", "[1]", "[1]"])
        def run
          a = [1]
          dump_type(a)
          Rigor::Testing.dump_type(a)
          assert_type("[1]", a)
          dump_type(a)
        end
      RUBY
    end

    it "leaves a nominal, and the local a same-named block parameter shadows, as they are" do
      expect(dumped_types(<<~RUBY)).to eq(["Array[String]", "[1]"])
        def nominal(o)
          c = ARGV.dup
          o.keep(c)
          dump_type(c)
        end

        def block_local(o)
          a = [1]
          [[2]].each { |a| o.keep(a) }
          dump_type(a)
        end
      RUBY
    end
  end

  describe "where the hand-off sits and how the argument is spelled" do
    it "floors where the call is a receiver, an operand, an element or a condition" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 4)
        def chained(o)
          a = [1]
          o.keep(a).done
          dump_type(a)
        end

        def operand(o)
          a = [1]
          puts(o.keep(a))
          dump_type(a)
        end

        def element(o)
          a = [1]
          x = [o.keep(a)]
          dump_type(a)
          x
        end

        def condition(o)
          a = [1]
          dump_type(a) if o.keep(a)
        end
      RUBY
    end

    it "floors a local a block or lambda body hands on, after the statement that holds the closure" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 2)
        def in_block(o)
          a = [1]
          [0].each { o.keep(a) }
          dump_type(a)
        end

        def in_lambda(o)
          a = [1]
          f = -> { o.keep(a) }
          dump_type(a)
          f
        end
      RUBY
    end

    it "floors a keyword value, a shorthand keyword and a block-pass" do
      expect(dumped_types(<<~RUBY)).to eq([floored, floored, "String"])
        def keyword(o)
          a = [1]
          o.keep(k: a)
          dump_type(a)
        end

        def shorthand(o)
          a = [1]
          o.keep(a:)
          dump_type(a)
        end

        def block_pass(o)
          s = +"to_s"
          o.keep(&s)
          dump_type(s)
        end
      RUBY
    end

    # `*a` and `**h` hand the callee a new Array or Hash of the elements, so the container's own shape stands.
    it "keeps the arity of a splatted tuple and the keys of a double-splatted shape, and floors each slot" do
      expect(dumped_types(<<~RUBY)).to eq(["[1, Array[Dynamic[Integer]]]", "{ k: 1, l: Array[Dynamic[Integer]] }"])
        def splat(o)
          a = [1, [2]]
          o.keep(*a)
          dump_type(a)
        end

        def double_splat(o)
          h = { k: 1, l: [2] }
          o.keep(**h)
          dump_type(h)
        end
      RUBY
    end

    it "floors a splatted String, which is handed on itself, and a splatted union member-wise" do
      expect(dumped_types(<<~RUBY)).to eq(["String", "String | [Array[Dynamic[Integer]]]"])
        def string(o)
          s = +"str"
          o.keep(*s)
          dump_type(s)
        end

        def union(o, flag)
          u = flag ? [[1]] : +"str"
          o.keep(*u)
          dump_type(u)
        end
      RUBY
    end

    it "keeps the fact where the local is not the argument itself" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]"] * 2)
        def element(o)
          a = [1]
          o.keep([a])
          dump_type(a)
        end

        def read(o)
          a = [1]
          o.keep(a.first)
          dump_type(a)
        end
      RUBY
    end

    # The known limit #3558 tracks: the operands of one statement are typed from one scope.
    it "still reads the old fact in a later operand of the same statement" do
      expect(dumped_types(<<~RUBY)).to eq(["1", floored])
        def run(o)
          a = [1]
          x = [o.keep(a), dump_type(a.last)]
          dump_type(a)
          x
        end
      RUBY
    end
  end

  describe "a refinement the call itself establishes" do
    let(:sig) do
      { "validator.rbs" => <<~RBS }
        class Validator
          %a{rigor:v1:assert value is non-empty-string}
          def assert_present!: (::String value) -> void
        end
      RBS
    end

    it "keeps what an assertion signature says of the argument on return" do
      expect(dumped_types(<<~RUBY, sig: sig)).to eq(%w[non-empty-string non-empty-string])
        def from_nominal
          name = ARGV.first.to_s
          Validator.new.assert_present!(name)
          dump_type(name)
        end

        def from_literal
          name = +"Alice"
          Validator.new.assert_present!(name)
          dump_type(name)
        end
      RUBY
    end

    # A precision limit: the pass reads the frame after the statement, so a literal the statement rebinds floors.
    it "floors a literal the statement itself rebinds, which is no refinement" do
      expect(dumped_types(<<~RUBY)).to eq(["Array[Dynamic[Integer]]"])
        def run(o)
          a = [1]
          a = [o.keep(a).size, 2]
          dump_type(a)
        end
      RUBY
    end

    it "floors that refinement at the next hand-off, and a literal the statement leaves in place" do
      expect(dumped_types(<<~RUBY, sig: sig)).to eq(%w[String String])
        def later(o)
          name = +"Alice"
          Validator.new.assert_present!(name)
          o.keep(name)
          dump_type(name)
        end

        def no_assertion(o)
          name = +"Alice"
          o.keep(name)
          dump_type(name)
        end
      RUBY
    end
  end

  describe "the frozen proof (ADR-135 WD11)" do
    let(:magic) { "# frozen_string_literal: true\n" }

    it "keeps a String literal the parser marks frozen, and floors a chilled or unfrozen one" do
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(['"lit"', "String", '"a" | "b"'])
        def run(o, flag)
          s = "lit"
          t = +"mut"
          u = flag ? "a" : "b"
          o.keep(s, t, u)
          dump_type(s)
          dump_type(t)
          dump_type(u)
        end
      RUBY
      expect(dumped_types(<<~RUBY)).to eq(["String"])
        def run(o)
          s = "lit"
          o.keep(s)
          dump_type(s)
        end
      RUBY
    end

    it "keeps a frozen container's arity and keys and floors each slot that can change" do
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(
        def run(o)
          deep = %w[a b].freeze
          tuple = [[1], 2].freeze
          shape = { k: [1], l: 2 }.freeze
          o.keep(deep, tuple, shape)
          dump_type(deep)
          dump_type(tuple)
          dump_type(shape)
        end
      RUBY
        ['["a", "b"]', "[Array[Dynamic[Integer]], 2]", "{ k: Array[Dynamic[Integer]], l: 2 }"]
      )
    end

    it "declines a local the frame rebinds or shadows" do
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(["String"] * 3)
        def rebound(o)
          s = "lit"
          o.keep(s)
          dump_type(s)
          s = +"other"
          s
        end

        def compound(o)
          s = "lit"
          o.keep(s)
          dump_type(s)
          s += "more"
          s
        end

        def shadowed(o)
          s = "lit"
          [1].each { |s| s }
          o.keep(s)
          dump_type(s)
        end
      RUBY
    end

    it "declines an interpolated String and a dup" do
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(["String"] * 2)
        def run(o)
          s = "a\#{1}b"
          t = "lit".dup
          o.keep(s, t)
          dump_type(s)
          dump_type(t)
        end
      RUBY
    end
  end
end
