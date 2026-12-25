# frozen_string_literal: true

require "spec_helper"

# Issue #4239 — Ruby's side of the edge table. `singleton(C)` is read as what it is, an upper bound: every class
# or module object of a fixed universe that is `C` or below it. Each such object is sent through each spelling of
# each guard in Ruby, and the edge it takes must be an edge whose type still holds it.
module ClassObjectGuardOracle
  class SubNumeric < Numeric; end
  class SubString < String; end
  class SubSubString < SubString; end

  module Mixin
    include Comparable
  end

  class Mixed
    include Mixin
  end

  UNIVERSE = {
    "BasicObject" => BasicObject, "Object" => Object, "Numeric" => Numeric, "Integer" => Integer,
    "Float" => Float, "SubNumeric" => SubNumeric, "String" => String, "SubString" => SubString,
    "SubSubString" => SubSubString, "Symbol" => Symbol, "Comparable" => Comparable, "Kernel" => Kernel,
    "Math" => Math, "Mixin" => Mixin, "Mixed" => Mixed, "Module" => Module, "Class" => Class, "IO" => IO,
    "File" => File, "StandardError" => StandardError, "ArgumentError" => ArgumentError
  }.freeze

  # How Ruby says the member's class stands to `K`. `:disjoint` is claimed for two classes only.
  TRUTH = lambda do |member, constant|
    left = UNIVERSE.fetch(member)
    right = UNIVERSE.fetch(constant)
    next :equal if left.equal?(right)
    next :subclass if (left <= right) == true
    next :superclass if (right <= left) == true

    left.is_a?(Class) && right.is_a?(Class) ? :disjoint : :unknown
  end
  # What the engine may know: all of it, the positive edges alone, or nothing past the names. A relation that knows
  # less must still give edges Ruby agrees with.
  KNOWLEDGE = {
    "the true relation" => TRUTH,
    "no disjointness proof" => lambda do |member, constant|
      relation = TRUTH.call(member, constant)
      relation == :disjoint ? :unknown : relation
    end,
    "names alone" => ->(member, constant) { member == constant ? :equal : :unknown }
  }.freeze
  # Each spelling with its row, and Ruby's own answer for the value `d` against the constant's object `k`.
  SPELLINGS = {
    "c == K" => [:==, ->(d, k) { d == k }], "K == c" => [:==, ->(d, k) { k == d }],
    "c.equal?(K)" => [:==, ->(d, k) { d.equal?(k) }], "c.eql?(K)" => [:==, ->(d, k) { d.eql?(k) }],
    "c <= K" => [:<=, ->(d, k) { d <= k }], "K >= c" => [:<=, ->(d, k) { k >= d }],
    "c < K" => [:<, ->(d, k) { d < k }], "K > c" => [:<, ->(d, k) { k > d }],
    "c >= K" => [:>=, ->(d, k) { d >= k }], "K <= c" => [:>=, ->(d, k) { k <= d }],
    "c > K" => [:>, ->(d, k) { d > k }], "K < c" => [:>, ->(d, k) { k < d }]
  }.freeze
  IDENTITY_SPELLINGS = SPELLINGS.select { |_, (row, _)| row == :== }.freeze

  module_function

  def denotation(name)
    UNIVERSE.values.select { |object| (object <= UNIVERSE.fetch(name)) == true }
  end

  def holds?(type, object)
    members = type.is_a?(Rigor::Type::Union) ? type.members : [type]
    members.any? do |member|
      member.is_a?(Rigor::Type::Singleton) && (object <= UNIVERSE.fetch(member.class_name)) == true
    end
  end

  # Every `[spelling, member, constant, edge, object]` where Ruby sends `object` down an edge whose type has dropped
  # it, lazily, so a caller that wants one stops at the first. `sent` counts the class objects sent so far.
  def violations(relation, sent = [0])
    UNIVERSE.keys.product(UNIVERSE.keys, SPELLINGS.to_a).lazy.flat_map do |member, constant, (spelling, (row, test))|
      type = Rigor::Type::Combinator.singleton_of(member)
      edges = Rigor::Inference::Narrowing::ClassObjectGuards.edges(type, constant, row) do |name|
        relation.call(name, constant)
      end
      denotation(member).filter_map do |object|
        sent[0] += 1
        truthy = test.call(object, UNIVERSE.fetch(constant))
        next if holds?(edges.fetch(truthy ? 0 : 1), object)

        [spelling, member, constant, truthy ? :truthy : :falsey, object]
      end
    end
  end

  # Every cell of the table that keeps something, as `[operator, edge, relation]`.
  def kept_cells
    Rigor::Inference::Narrowing::ClassObjectGuards::TABLE.flat_map do |operator, rows|
      rows.flat_map do |edge, row|
        row.filter_map { |relation, cell| [operator, edge, relation] if cell != :drop && relation != :value }
      end
    end
  end
end

RSpec.describe Rigor::Inference::Narrowing::ClassObjectGuards do
  def singleton(name) = Rigor::Type::Combinator.singleton_of(name)

  def union(*names) = Rigor::Type::Combinator.union(*names.map { |name| singleton(name) })

  def constant(value) = Rigor::Type::Combinator.constant_of(value)

  describe ".edges" do
    # The issue's table, one row per guard and edge. The columns: the member is `K`, below `K`, above `K`, proven
    # disjoint from `K`, unknown.
    {
      %i[== truthy] => %i[exact drop exact drop exact],
      %i[== falsey] => %i[keep keep keep keep keep],
      %i[<= truthy] => %i[keep keep exact drop keep],
      %i[<= falsey] => %i[drop drop keep keep keep],
      %i[< truthy] => %i[keep keep exact drop keep],
      %i[< falsey] => %i[keep drop keep keep keep],
      %i[>= truthy] => %i[keep drop keep drop keep],
      %i[>= falsey] => %i[keep keep keep keep keep],
      %i[> truthy] => %i[drop drop keep drop keep],
      %i[> falsey] => %i[keep keep keep keep keep]
    }.each do |(operator, edge), cells|
      %i[equal subclass superclass disjoint unknown].zip(cells).each do |relation, cell|
        it "answers #{cell} on the #{edge} edge of `c #{operator} K` for a #{relation} member" do
          edges = described_class.edges(singleton("M"), "K", operator) { relation }
          answer = { keep: singleton("M"), drop: Rigor::Type::Combinator.bot, exact: singleton("K") }.fetch(cell)

          expect(edges.fetch(edge == :truthy ? 0 : 1)).to eq(answer)
        end
      end
    end

    it "maps each member on its own and joins what they leave" do
      type = union("Integer", "Numeric", "String")
      ordering = { "Integer" => :equal, "Numeric" => :superclass, "String" => :disjoint }

      truthy, falsey = described_class.edges(type, "Integer", :<=) { |member| ordering.fetch(member) }

      expect(truthy).to eq(singleton("Integer"))
      expect(falsey).to eq(union("Numeric", "String"))
    end

    it "answers bot only when every member is dropped" do
      truthy, falsey = described_class.edges(union("String", "Symbol"), "Integer", :==) { :disjoint }

      expect(truthy).to eq(Rigor::Type::Combinator.bot)
      expect(falsey).to eq(union("String", "Symbol"))
    end

    it "drops nil, true and false on the truthy edge of the identity row and keeps them on the falsey edge" do
      values = [constant(nil), constant(true), constant(false), Rigor::Type::Combinator.nominal_of("NilClass")]
      type = Rigor::Type::Combinator.union(singleton("Q"), *values)

      truthy, falsey = described_class.edges(type, "Q", :==) { :equal }

      expect(truthy).to eq(singleton("Q"))
      expect(falsey).to eq(type)
    end

    it "declines an ordering guard over a nil member" do
      type = Rigor::Type::Combinator.union(singleton("Q"), constant(nil))

      expect(described_class.edges(type, "Q", :<=) { :equal }).to be_nil
    end

    it "declines a value with an untyped member" do
      type = Rigor::Type::Combinator.union(singleton("Q"), Rigor::Type::Combinator.untyped)

      expect(described_class.edges(type, "Q", :==) { :equal }).to be_nil
    end

    it "declines a value with an instance member" do
      type = Rigor::Type::Combinator.union(singleton("Q"), Rigor::Type::Combinator.nominal_of("Class"))

      expect(described_class.edges(type, "Q", :==) { :equal }).to be_nil
    end

    it "declines a value with a literal member other than nil, true and false" do
      type = Rigor::Type::Combinator.union(singleton("Q"), constant(1))

      expect(described_class.edges(type, "Q", :==) { :equal }).to be_nil
    end

    it "declines an operator the table has no row for" do
      expect(described_class.edges(singleton("Q"), "Q", :===) { :equal }).to be_nil
    end

    it "builds only class-object types and bot" do
      built = %i[equal subclass superclass disjoint unknown].flat_map do |relation|
        described_class::TABLE.keys.flat_map do |operator|
          described_class.edges(union("M", "N"), "K", operator) { relation }
        end
      end

      expect(built.flat_map { |type| type.is_a?(Rigor::Type::Union) ? type.members : [type] })
        .to all(be_a(Rigor::Type::Singleton).or(be_a(Rigor::Type::Bot)))
    end
  end

  describe "the table against Ruby" do
    ClassObjectGuardOracle::KNOWLEDGE.each do |label, relation|
      it "sends no class object down an edge that excludes it, given #{label}" do
        sent = [0]
        found = ClassObjectGuardOracle.violations(relation, sent).to_a

        # Not vacuous: 21 names, each against each, in 12 spellings, each for every object at or below the member.
        expect(sent.first).to be > 15_000
        expect(found).to eq([])
      end
    end

    it "sends nil, true and false down the falsey edge of every identity spelling, which keeps them" do
      universe = ClassObjectGuardOracle::UNIVERSE
      spellings = ClassObjectGuardOracle::IDENTITY_SPELLINGS.values
      taken = [nil, true, false].product(universe.keys, spellings).map do |value, name, (_, test)|
        truthy, falsey = described_class.edges(constant(value), name, :==) { :unknown }
        test.call(value, universe.fetch(name)) ? truthy : falsey
      end

      expect(taken.uniq).to contain_exactly(constant(nil), constant(true), constant(false))
    end

    # The mutation table of the cells that keep something, held in the spec: turning any one of them to a drop
    # must be caught by Ruby under some state of knowledge. A cell this could not catch would be one the oracle
    # does not reach, and the examples above would then prove nothing about it.
    ClassObjectGuardOracle.kept_cells.each do |operator, edge, relation|
      it "is failed by Ruby when the #{relation} cell on the #{edge} edge of `c #{operator} K` drops its member" do
        table = described_class::TABLE
        row = table[operator][edge].merge(relation => :drop)
        stub_const("#{described_class}::TABLE", table.merge(operator => table[operator].merge(edge => row)))

        caught = ClassObjectGuardOracle::KNOWLEDGE.values.filter_map do |known|
          ClassObjectGuardOracle.violations(known).first
        end

        expect(caught).not_to be_empty
      end
    end
  end
end
