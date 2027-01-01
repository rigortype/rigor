# frozen_string_literal: true

require "spec_helper"

# Issue #1121 — `Enumerator::Lazy` reassigns most of `Enumerable` so the call chains another lazy
# enumerator, but upstream `ruby/rbs` declares none of those rewrites on the class. Dispatch therefore
# walked up to `Enumerable` and adopted its EAGER return type on the first chained call: the receiver
# class was lost (`Array[Dynamic[top]]`) and the terminal `force` / `eager` reported
# `call.undefined-method` on correct code. See `data/core_overlay/enumerator.rbs` for the rewrites and
# `docs/internal-spec/inference-engine.md` § generic dispatch for the partial-application binding that
# keeps the element type.
RSpec.describe "Enumerator::Lazy chained calls", type: :runner do
  def analyzed(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
  end

  def dumped_type(expression)
    analyzed("dump_type(#{expression})").diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end.first
  end

  def rules(source)
    analyze(source).diagnostics.map { |diagnostic| diagnostic.rule.to_s }.uniq
  end

  describe "the first chained call" do
    it "keeps Enumerator::Lazy and takes its element from the block's return type" do
      expect(dumped_type("[1, 2, 3].lazy.map { |x| x * 2 }")).to eq("Enumerator::Lazy[2 | 4 | 6]")
    end

    it "binds the receiver's element inside the block body" do
      expect(dumped_type("[1, 2, 3].lazy.map { |x| x.succ }")).to eq("Enumerator::Lazy[2 | 3 | 4]")
    end

    it "types a `&:symbol` block through the same element binding" do
      expect(dumped_type("[1, 2, 3].lazy.map(&:to_s)")).to eq(%(Enumerator::Lazy["1" | "2" | "3"]))
    end

    it "leaves the already-correct lazy receiver unchanged" do
      expect(dumped_type("[1, 2, 3].lazy")).to eq("Enumerator::Lazy[1 | 2 | 3]")
    end
  end

  describe "the intermediate chain stays lazy" do
    it "keeps select / reject / take(n) / take_while / uniq as Enumerator::Lazy" do
      {
        "[1, 2, 3].lazy.select { |x| x.odd? }" => "Enumerator::Lazy[1 | 2 | 3]",
        "[1, 2, 3].lazy.reject { |x| x.odd? }" => "Enumerator::Lazy[1 | 2 | 3]",
        "[1, 2, 3].lazy.take(2)" => "Enumerator::Lazy[1 | 2 | 3]",
        "[1, 2, 3].lazy.take_while { |x| x < 3 }" => "Enumerator::Lazy[1 | 2 | 3]",
        "[1, 2, 3].lazy.uniq" => "Enumerator::Lazy[1 | 2 | 3]"
      }.each do |expression, expected|
        expect(dumped_type(expression)).to eq(expected), expression
      end
    end

    # `flat_map` mirrors upstream's `(Array[U] | U)` block-return spelling, which the method-level type-parameter
    # binder does not read as a bare variable, so `U` stays free and the element is the `Dynamic[top]` floor. That is
    # what the EAGER call answers on the same nominal receiver, so the lazy chain is no worse than the eager one it
    # replaces. `filter_map`'s `(nil | false | U)` is solved from the block's type less `nil` and `false` (#2322), on
    # the eager and the lazy path alike.
    it "keeps the class on filter_map / flat_map, solving filter_map's element from its block" do
      {
        "[1, 2, 3].lazy.filter_map { |x| x * 2 }" => "Enumerator::Lazy[2 | 4 | 6]",
        "[1, 2, 3].lazy.flat_map { |x| [x, x] }" => "Enumerator::Lazy[Dynamic[top]]",
        "ARGV.lazy.map { |x| x.length }" => "Enumerator::Lazy[non-negative-int]"
      }.each do |expression, expected|
        expect(dumped_type(expression)).to eq(expected), expression
      end
    end

    it "propagates the element through a two-step chain" do
      expect(dumped_type("[1, 2, 3].lazy.take(2).map { |x| x * 2 }")).to eq("Enumerator::Lazy[2 | 4 | 6]")
    end
  end

  describe "terminal methods" do
    it "ends the chain as a non-lazy Array" do
      %w[force to_a first(3)].each do |terminal|
        expect(dumped_type("[1, 2, 3].lazy.map { |x| x * 2 }.#{terminal}")).to eq("Array[2 | 4 | 6]"),
                                                                               terminal
      end
    end

    it "ends an intermediate chain as an Array" do
      expect(dumped_type("[1, 2, 3].lazy.select { |x| x.odd? }.to_a")).to eq("Array[1 | 2 | 3]")
    end

    it "answers a non-lazy Enumerator for eager" do
      expect(dumped_type("[1, 2, 3].lazy.map { |x| x * 2 }.eager"))
        .to eq("Enumerator[2 | 4 | 6, Dynamic[top]]")
    end

    # Deliberately un-prefixed: the `dump_type` prelude's own `include Rigor::Testing` is a toplevel
    # implicit-self call and draws ADR-34's `call.unresolved-toplevel`, which has nothing to do with the
    # chain under test.
    it "reports no diagnostic for a correct chain's terminal calls" do
      expect(rules(<<~RUBY)).to be_empty
        [1, 2, 3].lazy.map { |x| x * 2 }.force
        [1, 2, 3].lazy.map { |x| x * 2 }.eager
        [1, 2, 3].lazy.map { |x| x * 2 }.first(3)
      RUBY
    end
  end

  # Issue #3800 — CRuby hands a lazy receiver an `Enumerator::Lazy` wherever a method builds its enumerator
  # (`rb_enumeratorize`), while `Enumerable`, `Enumerator` and `Kernel` declare `Enumerator[X, R]`. Every expected
  # class below is what CRuby 4.0.10 answers for the same call.
  describe "a call that answers an enumerator" do
    it "answers Enumerator::Lazy for the blockless Enumerable, Enumerator and Kernel methods" do
      {
        "[1, 2, 3].lazy.each_slice(2)" => "Enumerator::Lazy[Array[1 | 2 | 3], Enumerator::Lazy[Integer]]",
        "[1, 2, 3].lazy.each_cons(2)" => "Enumerator::Lazy[Array[1 | 2 | 3], Enumerator::Lazy[Integer]]",
        # rbs 4.4 declares a blockless `Lazy#each_with_index` itself, as `Enumerator::Lazy[[E, Integer]]`.
        "[1, 2, 3].lazy.each_with_index" => if RbsLine.v4_4?
                                              "Enumerator::Lazy[[1 | 2 | 3, Integer]]"
                                            else
                                              "Enumerator::Lazy[[1 | 2 | 3, Integer], Enumerator::Lazy[Integer]]"
                                            end,
        "[1, 2, 3].lazy.each_entry" => "Enumerator::Lazy[1 | 2 | 3, Enumerator::Lazy[Integer]]",
        "[1, 2, 3].lazy.each_with_object([])" => "Enumerator::Lazy[[1 | 2 | 3, []], []]",
        "[1, 2, 3].lazy.to_enum" => "Enumerator::Lazy[1 | 2 | 3, Enumerator::Lazy[Integer]]",
        "[1, 2, 3].lazy.enum_for" => "Enumerator::Lazy[1 | 2 | 3, Enumerator::Lazy[Integer]]",
        # ruby/rbs#3368 (rbs 4.3): blockless `Enumerable#group_by` answers `Enumerator[E, Hash[untyped, Array[E]]]`,
        # the Hash `each` returns, where it said `Array[E]`.
        "[1, 2, 3].lazy.group_by" => if RbsLine.v4_3?
                                       "Enumerator::Lazy[1 | 2 | 3, Hash[Dynamic[top], Array[1 | 2 | 3]]]"
                                     else
                                       "Enumerator::Lazy[1 | 2 | 3, Array[1 | 2 | 3]]"
                                     end
      }.each do |expression, expected|
        expect(dumped_type(expression)).to eq(expected), expression
      end
    end

    it "answers Enumerator::Lazy for a block-taking method whose eager form answers an Enumerator" do
      expect(dumped_type("[1, 2, 3].lazy.chunk_while { |a, b| b == a + 1 }"))
        .to eq("Enumerator::Lazy[Array[1 | 2 | 3]]")
    end

    it "keeps each answering the receiver" do
      expect(dumped_type("[1, 2, 3].lazy.each")).to start_with("Enumerator::Lazy[")
    end

    it "answers Enumerator::Lazy for with_index, with a block and without" do
      # ruby/rbs#3285 (rbs 4.3) declares `Enumerator::Lazy#with_index` itself (`Lazy[[E, Integer]]` blockless,
      # `Lazy[E]` with a block), so the answer no longer goes through `Enumerator#with_index`'s `R`.
      blockless, with_block = if RbsLine.v4_3?
                                ["Enumerator::Lazy[[1 | 2 | 3, Integer]]", "Enumerator::Lazy[1 | 2 | 3]"]
                              else
                                ["Enumerator::Lazy[[1 | 2 | 3, Integer], Dynamic[top]]",
                                 "Enumerator::Lazy[1 | 2 | 3, Dynamic[top]]"]
                              end
      expect(dumped_type("[1, 2, 3].lazy.with_index")).to eq(blockless)
      expect(dumped_type("[1, 2, 3].lazy.with_index(1)")).to eq(blockless)
      expect(dumped_type("[1, 2, 3].lazy.with_index { |x, i| x * i }")).to eq(with_block)
      expect(dumped_type("[1, 2, 3].lazy.with_index.map { |x, i| i }")).to eq("Enumerator::Lazy[Integer]")
    end

    it "answers Enumerator::Lazy for a blockless zip and nil for a zip with a block" do
      expect(dumped_type("[1, 2, 3].lazy.zip([4, 5, 6])")).to eq("Enumerator::Lazy[[1 | 2 | 3, Dynamic[top]?]]")
      expect(dumped_type("[1, 2, 3].lazy.zip([4, 5, 6]) { |pair| pair }")).to eq("nil")
    end

    # An untyped argument selects both `zip` overloads, and their returns come back joined under `Dynamic` (#521).
    it "answers Enumerator::Lazy in each arm of a zip whose argument is untyped" do
      dumped = analyzed("def probe(other) = dump_type([1, 2, 3].lazy.zip(other))").diagnostics.map(&:message)
      expect(dumped).to include(
        "dump_type: Dynamic[Enumerator::Lazy[Array[Dynamic[top]]] | Enumerator::Lazy[[1 | 2 | 3, Dynamic[top]?]]]"
      )
    end

    it "keeps the chain lazy through the call, so the terminal call answers an Array" do
      expect(dumped_type("[1, 2, 3].lazy.each_slice(2).map { |pair| pair }"))
        .to eq("Enumerator::Lazy[Array[1 | 2 | 3]]")
      expect(dumped_type("[1, 2, 3].lazy.each_slice(2).map { |pair| pair }.force")).to eq("Array[Array[1 | 2 | 3]]")
    end

    it "reports no diagnostic for a correct chain through such a call" do
      expect(rules(<<~RUBY)).to be_empty
        [1, 2, 3].lazy.each_slice(2).map { |pair| pair.sum }.force
        [1, 2, 3].lazy.each_with_index.map { |x, i| x * i }.force
        [1, 2, 3].lazy.with_index { |x, i| x * i }.force
        [1, 2, 3].lazy.zip([4, 5, 6]).map { |a, b| a + b.to_i }.force
        [1, 2, 3].lazy.to_enum.eager.each_slice(2).to_a
      RUBY
    end

    # `eager` is `Enumerator::Lazy`'s own declaration, and it says a plain `Enumerator`: the call after it is eager.
    it "leaves eager's Enumerator, and the calls on it, eager" do
      expect(dumped_type("[1, 2, 3].lazy.eager")).to start_with("Enumerator[1 | 2 | 3")
      expect(dumped_type("[1, 2, 3].lazy.eager.each_slice(2)")).to start_with("Enumerator[Array[1 | 2 | 3]")
    end

    # The lift reads the return an overload spells. An `Enumerator` that reaches the answer through a type variable
    # is a value the program made: CRuby 4.0.10 answers a plain `Enumerator` for every line here.
    it "leaves an Enumerator a block, the receiver's element or an argument supplied" do
      result = analyzed(<<~RUBY)
        l = [1, 2, 3].lazy
        nested = [[1, 2].each, [3].each].lazy
        dump_type(l.then { |x| x.eager })
        dump_type(l.yield_self { |x| x.eager })
        dump_type(l.then { |x| x.to_a.each_slice(2) })
        dump_type(nested.first)
        dump_type(nested.find { |e| e })
        dump_type(nested.min_by { |e| e.size.to_i })
        dump_type(l.each_with_object([4, 5].each) { |x, _memo| x })
        l.then { |x| x.eager }.each_slice(2).to_a.length
        l.then { |x| x.to_a.each_slice(2) }.to_a.length
        l.each_with_object([4, 5].each) { |x, _memo| x }.to_a.length
      RUBY
      dumps = result.diagnostics.filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule.to_s == "dump.type" }
      expect(dumps.size).to eq(7)
      expect(dumps).to all(start_with("Enumerator[")), dumps.inspect
      expect(result.diagnostics.map { |d| d.rule.to_s }.uniq - %w[dump.type call.unresolved-toplevel]).to eq([])
    end

    # Only CRuby's own methods are known to build their enumerator through `rb_enumeratorize`.
    it "leaves the Enumerator a project signature declares on Enumerable" do
      result = analyze(<<~RUBY, sig: { "enumerable_ext.rbs" => <<~RBS })
        module Enumerable
          def my_snapshot = to_a.each
        end
        require "rigor/testing"
        include Rigor::Testing
        dump_type([1, 2, 3].lazy.my_snapshot)
        [1, 2, 3].lazy.my_snapshot.map { |x| x + 1 }.length
      RUBY
        module Enumerable[unchecked out Elem]
          def my_snapshot: () -> Enumerator[Elem, Array[Elem]]
        end
      RBS
      dumps = result.diagnostics.filter_map { |d| d.message if d.rule.to_s == "dump.type" }
      expect(dumps).to eq(["dump_type: Enumerator[1 | 2 | 3, Array[1 | 2 | 3]]"])
      expect(result.diagnostics.map { |d| d.rule.to_s }.uniq - %w[dump.type call.unresolved-toplevel]).to eq([])
    end

    it "leaves the class object's own enumerator" do
      expect(dumped_type("Enumerator::Lazy.then")).to eq("Enumerator[singleton(Enumerator::Lazy), Dynamic[top]]")
    end

    # The enumerator keeps its second argument, which is what its `each` with a block answers.
    it "keeps what the lazy enumerator's each answers" do
      expect(dumped_type("[1, 2, 3].lazy.sort_by.each { |x| x }")).to eq("Array[1 | 2 | 3]")
    end

    it "leaves a non-lazy receiver's enumerator and zip eager" do
      expect(dumped_type("[1, 2, 3].each.each_slice(2)")).to start_with("Enumerator[Array[1 | 2 | 3]")
      expect(dumped_type("[1, 2, 3].each.zip([4, 5, 6])")).to start_with("Array[")
    end
  end

  describe "an unbounded source" do
    # The element type is the pre-existing floor: a `Constant<Range>` whose endpoint is an infinity has no
    # static element to project. What this pins is that the chain neither hangs (the fold must not walk an
    # unbounded range) nor widens what the receiver's own `.lazy` already answered.
    it "does not hang and does not widen the element type" do
      expect(dumped_type("(1..Float::INFINITY).lazy")).to eq("Enumerator::Lazy[Dynamic[top]]")
      expect(dumped_type("(1..Float::INFINITY).lazy.map { |x| x * 2 }")).to eq("Enumerator::Lazy[Dynamic[top]]")
      expect(dumped_type("(1..Float::INFINITY).lazy.map { |x| x * 2 }.first(3)")).to eq("Array[Dynamic[top]]")
    end
  end

  describe "the eager control" do
    it "leaves the eager Array path untouched" do
      expect(dumped_type("[1, 2, 3].map { |x| x * 2 }")).to eq("[2, 4, 6]")
      expect(dumped_type("[1, 2, 3].map(&:to_s)")).to eq(%(["1", "2", "3"]))
      expect(dumped_type("[1, 2, 3].select { |x| x.odd? }")).to eq("[1, 3]")
      expect(dumped_type("[1, 2, 3].filter_map { |x| x * 2 }")).to eq("[2, 4, 6]")
    end
  end
end
