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

  let(:floored) { "Dynamic[Array[Dynamic[top]]]" }

  describe "a hand-off that is no proven borrow" do
    it "floors a tuple, a hash shape and a String handed to a call on an untyped receiver" do
      expect(dumped_types(<<~RUBY)).to eq(["{ a: Dynamic[top], b: Dynamic[top] }", floored, "Dynamic[String]"])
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

    it "floors an argument a Set keeps" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 2)
        def shovel
          a = [1]
          Set[0] << a
          dump_type(a)
        end

        def add
          a = [1]
          Set[0].add(a)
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

    it "reads a probe by its receiver: a method of that name on another object is a hand-off" do
      expect(dumped_types(<<~RUBY)).to eq([floored])
        def run(o)
          a = [1]
          o.dump_type(a)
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

    # The statement pass reads a closure's body from the scope the statement left, which is not the scope the
    # call runs in: there a local the receiver reads proves no borrow.
    it "floors where the receiver of a call in a closure reads a local a parameter may shadow" do
      expect(dumped_types(<<~RUBY)).to eq([floored] * 3)
        def within_the_receiver(o)
          a = [1]
          s = [[[2]]]
          [o].each { |s| s.first.include?(a) }
          dump_type(a)
          s
        end

        def block_parameter(o)
          a = [1]
          s = [[2]]
          [o].each { |s| s.include?(a) }
          dump_type(a)
          s
        end

        def lambda_parameter
          a = [1]
          s = [[2]]
          f = ->(s) { s.include?(a) }
          dump_type(a)
          [f, s]
        end
      RUBY
    end

    # `it` names the parameter of the block it sits in, whatever an enclosing block binds it to: in the scope the
    # statement left it is the outer block's `[[2]]`, whose `include?` would read as a core reader.
    it "floors where the receiver of a call in a nested block is `it`" do
      source = <<~RUBY
        require "rigor/testing"
        include Rigor::Testing

        def run(ks)
          [[[2]]].each do
            it.size
            a = [1]
            ks.each { it.include?(a) }
            dump_type(a)
            a.last.upcase
          end
        end
      RUBY
      expect(analyze(files: { "code.rb" => source }).diagnostics.map { |d| [d.qualified_rule, d.message] })
        .to eq([["dump.type", "dump_type: #{floored}"]])
    end

    # A guard: the parser reads `_1` as a local variable, and no enclosing block can bind it (Ruby rejects a numbered
    # parameter in a block nested in one that uses one), so the scope the statement left never answers it.
    it "floors where the receiver of a call in a nested block is `_1`" do
      expect(dumped_types(<<~RUBY)).to eq([floored])
        def run(ks)
          [[[2]]].each do
            it.size
            a = [1]
            ks.each { _1.include?(a) }
            dump_type(a)
          end
        end
      RUBY
    end

    it "floors where the receiver of a call in a closure reads a local rebound before the closure runs" do
      expect(dumped_types(<<~RUBY)).to eq([floored])
        class Kp
          def include?(other) = (other << "s"; false)
        end

        def rebound
          a = [1]
          s = [[2]]
          f = -> { s.include?(a) }
          s = Kp.new
          f.call
          dump_type(a)
        end
      RUBY
    end

    it "keeps the fact where the receiver of a call in a closure reads no local" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]"])
        def run
          a = [1]
          [0].each { [[2]].include?(a) }
          dump_type(a)
        end
      RUBY
    end

    it "floors a keyword value, a shorthand keyword and a block-pass" do
      expect(dumped_types(<<~RUBY)).to eq([floored, floored, "Dynamic[String]"])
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
      expect(dumped_types(<<~RUBY)).to eq(["[1, #{floored}]", "{ k: 1, l: #{floored} }"])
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
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[String]", "Dynamic[String] | [Dynamic[Array[Dynamic[top]]]]"])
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

  # ADR-135 WD13 — the floor is gradual at the top, so what it leaves fits whatever the method declares. A nominal
  # there (`String`, `Array[...]`) is refuted by a literal or refined return on correct code.
  describe "a floored local against a declared literal or refined type" do
    let(:sig) do
      { "decl.rbs" => <<~RBS }
        class Decl
          def literal: (untyped) -> ("asc" | "desc")
          def tuple: (untyped) -> ["asc" | "desc"]
          def record: (untyped) -> { dir: "asc" | "desc" }
          def splatted_record: (untyped) -> { dir: "asc" | "desc" }
          %a{rigor:v1:return: non-empty-array[Integer]}
          def non_empty: (untyped) -> Array[Integer]
          %a{rigor:v1:return: non-empty-array[Integer]}
          def guarded: (untyped, Array[Integer]) -> Array[Integer]
          %a{rigor:v1:return: non-empty-string}
          def non_empty_string: (untyped) -> String
          def optional: (untyped) -> ("a" | nil)
          def control: () -> "asc"
        end
      RBS
    end

    def reported(source, sig)
      analyze(files: { "code.rb" => source }, sig: sig).diagnostics.reject { |d| d.severity == :info }
                                                       .map { |d| [d.line, d.qualified_rule] }
    end

    it "reports nothing where a floored literal is returned, and still reports a wrong one" do
      expect(reported(<<~RUBY, sig)).to eq([[20, "def.return-type-mismatch"]])
        class Decl
          def literal(_o)
            d = "asc"
            puts d
            d
          end

          def tuple(o)
            a = ["asc"]
            o.log(*a)
            a
          end

          def optional(o)
            s = o ? "a" : nil
            puts s
            s
          end

          def control = "x"
        end
      RUBY
    end

    it "reports nothing where a floored record is returned, handed on whole or as a double splat" do
      expect(reported(<<~RUBY, sig)).to eq([[14, "def.return-type-mismatch"]])
        class Decl
          def record(o)
            h = { dir: "asc" }
            o.log(h)
            h
          end

          def splatted_record(o)
            h = { dir: "asc" }
            o.log(**h)
            h
          end

          def control = "x"
        end
      RUBY
    end

    it "reports nothing where a floored local is returned against a non-empty refinement" do
      expect(reported(<<~RUBY, sig)).to eq([[21, "def.return-type-mismatch"]])
        class Decl
          def non_empty(log)
            xs = [1, 2]
            log.debug(xs)
            xs
          end

          def guarded(log, xs)
            raise ArgumentError if xs.empty?

            log.debug(xs)
            xs
          end

          def non_empty_string(o)
            s = "abc"
            o.log(s)
            s
          end

          def control = "x"
        end
      RUBY
    end
  end

  # A store after the floor is a store the engine models: the loop's content join reads the gradual carrier as the
  # carrier it wraps, and makes the carrier in its answer gradual again. Declined as shapeless, the join kept the
  # continuation binding, and the zero-iteration `nil` with it, where the same store on the nominal replaces it.
  describe "a modelled store after the floor" do
    let(:sig) do
      { "stores.rbs" => <<~RBS }
        class Stores
          def do_while: (untyped) -> Array[Integer]
          def until_push: (untyped) -> Array[Integer]
          def hash_store: (untyped) -> Hash[Symbol, Integer]
          def receiver_route: () -> Array[Integer]
          def kept_by_container: () -> Array[Integer]
          def control: (untyped) -> String
        end

        class Blocks
          def each_arg: (untyped) -> Array[Integer]
          def each_recv: () -> Array[Integer]
          def times_hash: (untyped) -> Hash[Symbol, Integer]
          def map_container: () -> Array[Integer]
          def with_index: (untyped) -> Array[Integer]
          def control: (untyped) -> Array[Integer]
        end
      RBS
    end

    # The five forms a store after the floor reported on before the join read a gradual carrier, and a control: a
    # String, whose join on the nominal keeps the zero-iteration `nil` (`String?`). A loop that may not run leaves it,
    # and the floor's `Dynamic` must not take it in.
    let(:loops) do
      <<~RUBY
        class Array
          def frob! = self
        end

        class Stores
          def do_while(o)
            i = 0
            begin
              row = [1]; o.keep(row)
              row << 2
              i += 1
            end while i < 2
            row
          end

          def until_push(o)
            i = 0
            until i >= 2
              row = [1]; o.keep(row)
              row.push(2)
              i += 1
            end
            row
          end

          def hash_store(o)
            i = 0
            while i < 2
              h = {}; o.keep(h)
              h[:a] = 1
              i += 1
            end
            h
          end

          def receiver_route
            i = 0
            while i < 2
              row = [1]; row.frob!
              row << 2
              i += 1
            end
            row
          end

          def kept_by_container
            i = 0
            rows = []
            while i < 2
              row = [1]; rows << row
              row << 2
              i += 1
            end
            row
          end

          def control(o)
            while o.more?
              s = +"a"; o.keep(s)
              s << "b"
            end
            s
          end
        end
      RUBY
    end

    # The same stores in a block the call runs here, which the block seam joins: the `nil` from before the block is
    # dropped as the same store on the nominal drops it. The control stores nothing, so nothing joins and its `nil`
    # stays.
    let(:blocks) do
      <<~RUBY
        class Array
          def frob! = self
        end

        class Blocks
          def each_arg(o)
            row = nil
            [1, 2].each do
              row = [1]
              o.keep(row)
              row << 2
            end
            row
          end

          def each_recv
            row = nil
            [1, 2].each do
              row = [1]
              row.frob!
              row << 2
            end
            row
          end

          def times_hash(o)
            h = nil
            2.times do
              h = {}
              o.keep(h)
              h[:a] = 1
            end
            h
          end

          def map_container
            rows = []
            last = nil
            [1, 2].map do |n|
              last = [n]
              rows << last
              last << 0
            end
            last
          end

          def with_index(o)
            row = nil
            [1, 2].each_with_index do |_x, i|
              row = [i]
              o.keep(row)
              row << 2
            end
            row
          end

          def control(o)
            row = nil
            [].each do
              row = [1]
              o.keep(row)
            end
            row
          end
        end
      RUBY
    end

    def reported(source, sig)
      analyze(files: { "code.rb" => source }, sig: sig).diagnostics.reject { |d| d.severity == :info }
                                                       .map { |d| [d.line, d.qualified_rule] }
    end

    it "reports nothing where a loop stores into a local it has handed on, and still reports the nil a loop leaves" do
      expect(reported(loops, sig)).to eq([[57, "def.return-type-mismatch"]])
    end

    it "reports nothing where a block stores into a local it has handed on, and still reports one storing nothing" do
      expect(reported(blocks, sig)).to eq([[57, "def.return-type-mismatch"]])
    end

    it "joins a store into a gradual carrier in a block and in an each_with_object memo" do
      joined = ["Dynamic[Array[2 | Dynamic[top]]]", "Dynamic[Array[1 | 2 | Dynamic[top]]]"]
      expect(dumped_types(<<~RUBY)).to eq(joined)
        def captured(o)
          row = nil
          [1, 2].each do
            row = [1]
            o.keep(row)
            row << 2
          end
          dump_type(row)
        end

        def memo(o)
          m = [0]
          o.keep(m)
          dump_type([1, 2].each_with_object(m) { |x, memo| memo << x })
        end
      RUBY
    end

    it "leaves the carrier a loop stores into gradual, with what the store added, and a nil beside it as it was" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[2 | Dynamic[top]]]", "Dynamic[String]?"])
        def run(o)
          i = 0
          while i < 2
            row = [1]
            o.keep(row)
            row << 2
            i += 1
          end
          dump_type(row)
        end

        def text(o)
          while o.more?
            s = +"a"
            o.keep(s)
            s << "b"
          end
          dump_type(s)
        end
      RUBY
    end

    # A guard: a straight-line store on the gradual carrier is declined, and the carrier it leaves is gradual, so
    # nothing reads the store's absence as a fact.
    it "keeps the carrier gradual across a straight-line store, so a read of what was stored reports nothing" do
      source = <<~RUBY
        def run(o)
          a = [1]
          o.keep(a)
          a << "s"
          dump_type(a)
          a.last.upcase
        end
      RUBY
      expect(dumped_types(source)).to eq(["Dynamic[Array[Dynamic[top]]]"])
      expect(reported(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), {})).to eq([])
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

    # `keep` appends to its argument. Each statement narrows `x` to `"a"`; the first three read it before the hand-off
    # returns, the control only after. The last hands it on in a block, which may run after the narrowing: `each` has
    # run by then, so its floor is the precision a block hand-off gives up.
    let(:nested_hand_offs) do
      <<~RUBY
        class O
          def keep(x) = (x << "b"; true)
        end

        class K
          def and_operand(o, flag)
            x = flag ? +"a" : +"c"
            return unless x == "a" && [o.keep(x)]
            puts "same" if x == "a"
          end

          def receiver_chain(o, flag)
            x = flag ? +"a" : +"c"
            return unless x == "a" && puts(o.keep(x)).nil?
            puts "same" if x == "a"
          end

          def or_operand(o, flag)
            x = flag ? +"a" : +"c"
            return if x != "a" || [o.keep(x)].empty?
            puts "same" if x == "a"
          end

          def control(o, flag)
            x = flag ? +"a" : +"c"
            return unless [o.keep(x)] && x == "a"
            puts "same" if x == "a"
          end

          def in_block(o, flag)
            x = flag ? +"a" : +"c"
            return unless [1].each { o.keep(x) } && x == "a"
            puts "same" if x == "a"
          end
        end
      RUBY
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
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[top]]]"])
        def run(o)
          a = [1]
          a = [o.keep(a).size, 2]
          dump_type(a)
        end
      RUBY
    end

    # A literal the statement narrowed the local to before the hand-off returned may be stale after it: `keep` made
    # `x` `"ab"`. One read only after the hand-off holds, which the control's always-true condition shows.
    it "floors a literal read ahead of the hand-off or handed on in a block, and keeps one narrowed after it" do
      rules = analyze(files: { "code.rb" => nested_hand_offs }).diagnostics.reject { |d| d.severity == :info }
      expect(rules.map { |d| [d.line, d.qualified_rule] }).to eq([[27, "flow.always-truthy-condition"]])
    end

    it "floors that refinement at the next hand-off, and a literal the statement leaves in place" do
      expect(dumped_types(<<~RUBY, sig: sig)).to eq(%w[Dynamic[String] Dynamic[String]])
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
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(['"lit"', "Dynamic[String]", '"a" | "b"'])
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
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[String]"])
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
        ['["a", "b"]', "[Dynamic[Array[Dynamic[top]]], 2]", "{ k: Dynamic[Array[Dynamic[top]]], l: 2 }"]
      )
    end

    it "declines a local the frame rebinds or shadows" do
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(["Dynamic[String]"] * 3)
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
      expect(dumped_types(<<~RUBY, magic: magic)).to eq(%w[String Dynamic[String]])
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

  describe "a self-returning call on the floored carrier (#4016)" do
    let(:sig) do
      { "decl.rbs" => <<~RBS }
        class Decl
          %a{rigor:v1:return: non-empty-array[Integer]} def copied: (untyped) -> Array[Integer]
          %a{rigor:v1:return: non-empty-array[Integer]} def tapped: (untyped) -> Array[Integer]
        end
      RBS
    end

    let(:source) do
      <<~RUBY
        class Decl
          def copied(o)
            xs = [1, 2]
            o.record(xs)
            dump_type(xs.dup)
            xs.dup
          end

          def tapped(o)
            xs = [1, 2]
            o.record(xs)
            xs.tap { nil }
          end
        end
      RUBY
    end

    it "keeps the gradual top over the raw nominal" do
      expect(dumped_types(source, sig: sig)).to eq(["Dynamic[Array]"])
    end

    it "binds a self-yielding block's parameter to the class with its element gradual" do
      expect(dumped_types(<<~RUBY)).to eq(["Array[Dynamic[top]]", "Dynamic[top]"])
        def run(o)
          xs = [1, 2]
          o.record(xs)
          xs.tap do |y|
            dump_type(y)
            dump_type(y.first)
          end
        end
      RUBY
    end

    it "lets a declared refinement stand, as the plain carrier does" do
      files = { "code.rb" => %(require "rigor/testing"\ninclude Rigor::Testing\n#{source}) }
      rules = analyze(files: files, sig: sig).diagnostics.map(&:qualified_rule)
      expect(rules).not_to include("def.return-type-mismatch")
    end
  end
end
