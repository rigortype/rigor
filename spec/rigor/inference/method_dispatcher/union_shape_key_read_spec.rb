# frozen_string_literal: true

require "spec_helper"

# Issue #3320 — a literal key read on a `Union` receiver asks each `HashShape` / `Tuple` member the way that
# member is asked as the lone receiver, and joins the answers. Before the fix `RbsDispatch`'s union arm projected
# every shape member to `Hash[K, V]` / `Array[E]`, so the read answered every value of every key. Each example
# states the expected type and, where the rule applies, that it is the lone answers joined.
RSpec.describe "MethodDispatcher key read on a union of shapes" do
  def comb = Rigor::Type::Combinator
  def c(value) = comb.constant_of(value)
  def u(*types) = comb.union(*types)
  def shape(pairs, **) = comb.hash_shape_of(pairs, **)

  # The read's receiver is a local, which the mutation census vouches for (#3333).
  def dispatch(receiver, method_name, args = [], block_type: nil, call_node: local_read)
    Rigor::Inference::MethodDispatcher.dispatch(
      receiver_type: receiver, method_name: method_name, arg_types: args, block_type: block_type,
      environment: Rigor::Environment.default, call_node: call_node
    )
  end

  def local_read = Prism.parse("x = nil; x[0]").value.statements.body.last

  def lone_join(members, method_name, args = [], block_type: nil)
    u(*members.map { |member| dispatch(member, method_name, args, block_type: block_type) })
  end

  def expect_read(members, method_name, args, expected)
    answer = dispatch(u(*members), method_name, args)
    expect(answer).to eq(expected)
    expect(answer).to eq(lone_join(members, method_name, args))
  end

  let(:records) { [shape({ a: c(1), b: c("s") }), shape({ a: c(2), b: c(:t) })] }
  let(:disjoint) { [shape({ a: c(1) }), shape({ b: c(2) })] }

  describe "every member declares the key" do
    it "answers the key's own values for `[]`, `fetch` and `dig`" do
      expect_read(records, :[], [c(:a)], u(c(1), c(2)))
      expect_read(records, :fetch, [c(:a)], u(c(1), c(2)))
      expect_read(records, :dig, [c(:a)], u(c(1), c(2)))
      expect_read(records, :[], [c(:b)], u(c("s"), c(:t)))
    end

    it "reads string keys the same way" do
      members = [shape({ "a" => c(1), "b" => c(2.0) }), shape({ "a" => c(:s), "b" => c("x") })]

      expect_read(members, :[], [c("a")], u(c(1), c(:s)))
    end

    it "applies to three members" do
      members = records + [shape({ a: c(3), b: c(4.0) })]

      expect_read(members, :[], [c(:a)], u(c(1), c(2), c(3)))
    end

    it "follows a nested `dig` through each member's own shape" do
      members = [shape({ a: shape({ b: c(1), c: c("x") }) }), shape({ a: shape({ b: c(:q), c: c(2.0) }) })]

      expect_read(members, :dig, [c(:a), c(:b)], u(c(1), c(:q)))
    end
  end

  describe "a member that lacks the key" do
    it "contributes the `nil` a lone shape lacking it answers to `[]`" do
      expect_read(disjoint, :[], [c(:a)], u(c(1), c(nil)))
    end

    it "keeps what a lone shape answers to `fetch`, which the shape tier leaves to the projection (guard)" do
      expect_read(disjoint, :fetch, [c(:a)], u(c(1), c(2)))
      # Without a scope the default binds to `Dynamic[top]` here; `rigor check` answers `0 | 1 | 2`.
      expect_read(disjoint, :fetch, [c(:a), c(0)], u(c(1), c(2), comb.untyped))
    end

    it "contributes `nil` for an optional key" do
      members = [shape({ k: comb.nominal_of("Integer"), o: comb.nominal_of("String") }, optional_keys: [:o]),
                 shape({ k: comb.nominal_of("Symbol"), o: comb.nominal_of("Float") })]

      expect_read(members, :[], [c(:o)], u(comb.nominal_of("String"), c(nil), comb.nominal_of("Float")))
      expect_read(members, :[], [c(:k)], u(comb.nominal_of("Integer"), comb.nominal_of("Symbol")))
    end
  end

  describe "a member that is not a shape" do
    it "keeps a plain Hash member's own answer beside the shape's" do
      plain = comb.nominal_of("Hash", type_args: [comb.nominal_of("Symbol"), comb.nominal_of("String")])

      expect_read([records.first, plain], :[], [c(:a)], u(c(1), comb.nominal_of("String")))
    end

    it "(guard) declines with a `nil` member, as before (the typer's nil-receiver path owns that read)" do
      expect(dispatch(u(records.first, c(nil)), :[],
                      [c(:a)])).to eq(dispatch(u(comb.nominal_of("Object"), c(nil)), :[], [c(:a)]))
    end

    it "(guard) declines with a `Dynamic` member, as before, so the caller keeps the read gradual" do
      expect(dispatch(u(records.first, comb.untyped), :[], [c(:a)])).to be_nil
    end
  end

  describe "the key is not value-pinned (guards: the projection still answers)" do
    it "answers a plain Symbol key with the projected values and no `nil`, as before" do
      expect(dispatch(u(*records), :[], [comb.nominal_of("Symbol")])).to eq(u(c(1), c("s"), c(2), c(:t)))
    end

    it "answers a union of declared keys as the lone shapes do (guard: the same answer as before)" do
      expect_read(records, :[], [u(c(:a), c(:b))], u(c(1), c("s"), c(2), c(:t)))
    end
  end

  describe "a union of Tuples" do
    let(:tuples) { [comb.tuple_of(c(1), c("a")), comb.tuple_of(c(2), c(:b))] }

    it "answers the element at the index" do
      expect_read(tuples, :[], [c(0)], u(c(1), c(2)))
      expect_read(tuples, :fetch, [c(1)], u(c("a"), c(:b)))
      expect_read(tuples, :dig, [c(0)], u(c(1), c(2)))
      expect_read(tuples, :first, [], u(c(1), c(2)))
      expect_read(tuples, :last, [], u(c("a"), c(:b)))
    end
  end

  # Issue #3333 — an out-of-range index answers the member's every element plus `nil`, so the union joins those.
  describe "an index out of range for a Tuple member" do
    let(:tuples) { [comb.tuple_of(c(1), c(2)), comb.tuple_of(c(3))] }

    # Ruby: `[1, 2][1]` is 2 and `[3][1]` is nil; `[1, 2][-2]` is 1 and `[3][-2]` is nil.
    it "answers each member as a lone tuple for `[]`, `at` and `slice`" do
      %i[[] at slice].each do |method_name|
        expect_read(tuples, method_name, [c(1)], u(c(2), c(3), c(nil)))
        expect_read(tuples, method_name, [c(5)], u(c(1), c(2), c(3), c(nil)))
        expect_read(tuples, method_name, [c(-2)], u(c(1), c(3), c(nil)))
      end
    end

    it "keeps `fetch` deferring for the member it is out of range for (guard: the same answer as before)" do
      expect_read(tuples, :fetch, [c(1)], u(c(2), c(3)))
    end

    it "keeps a non-tuple member's own answer" do
      ints = comb.nominal_of("Array", type_args: [comb.nominal_of("Integer")])

      expect_read([tuples.first, ints], :[], [c(5)], u(c(1), c(2), c(nil), comb.nominal_of("Integer")))
      expect_read([tuples.first, ints], :at, [c(5)], u(c(1), c(2), c(nil), comb.nominal_of("Integer")))
    end

    it "keeps today's answer for every member read through an instance variable" do
      ivar_read = Prism.parse("@x[0]").value.statements.body.last

      expect(dispatch(u(*tuples), :[], [c(5)], call_node: ivar_read)).to eq(u(c(1), c(2), c(3)))
    end

    it "(guard) declines with a `Dynamic` member, as before" do
      expect(dispatch(u(tuples.first, comb.untyped), :at, [c(5)])).to be_nil
    end
  end

  describe "calls that are not key reads (guards: the projection still answers)" do
    it "leaves `slice` on a union of hash shapes to the projection" do
      expect(dispatch(u(*records), :slice, [c(:a)])).not_to eq(lone_join(records, :slice, [c(:a)]))
    end

    it "leaves `values`, `key?` and `first` on a union of hash shapes to the projection" do
      %i[values first].each do |method_name|
        expect(dispatch(u(*records), method_name)).not_to eq(lone_join(records, method_name))
      end
      expect(dispatch(u(*records), :key?, [c(:a)])).to eq(u(c(true), c(false)))
    end

    it "leaves `values_at` to the projection, which answers every value of every key (a known limit)" do
      answer = dispatch(u(*records), :values_at, [c(:a)])

      expect(answer).not_to eq(lone_join(records, :values_at, [c(:a)]))
      expect(answer.members).to all(be_a(Rigor::Type::Nominal))
    end
  end

  describe "a block-form read answers as the lone members do" do
    let(:tuples) { [comb.tuple_of(c(1), c("a")), comb.tuple_of(c(2), c(:b))] }

    # Ruby ignores the block on these reads, but the shape tier declines every block-form call (ADR-78 WD1), so a
    # lone member answers through its projection and the union joins those answers, not the shape folds.
    it "joins the projected answers for `first`, `last` and `dig` with a block on a union of Tuples" do
      [[:first, []], [:last, []], [:dig, [c(0)]]].each do |method_name, args|
        answer = dispatch(u(*tuples), method_name, args, block_type: c(0))
        expect(answer).to eq(lone_join(tuples, method_name, args, block_type: c(0)))
        expect(answer).not_to eq(dispatch(u(*tuples), method_name, args))
      end
    end

    it "joins the projected answers for `fetch` with a block on a union of hash shapes" do
      answer = dispatch(u(*records), :fetch, [c(:a)], block_type: c(0))

      expect(answer).to eq(lone_join(records, :fetch, [c(:a)], block_type: c(0)))
      expect(answer).not_to eq(u(c(1), c(2)))
    end
  end

  describe "the arms the read set and the key gate add" do
    # Ruby: `{ a: 1, b: "s" }[:zz]` and `{ a: 2, b: :t }[:zz]` are nil, so a key that may be `:zz` may read nil.
    it "answers a union-of-literals key with an undeclared member as each lone shape does, `nil` included" do
      expect_read(records, :[], [u(c(:a), c(:zz))], u(c(1), c("s"), c(2), c(:t), c(nil)))
    end

    it "keeps the projection when a later `dig` argument is not value-pinned (guard)" do
      members = [shape({ a: shape({ b: c(1), c: c("x") }) }), shape({ a: shape({ b: c(:q), c: c(2.0) }) })]
      args = [c(:a), comb.nominal_of("Symbol")]

      expect(dispatch(u(*members), :dig, args)).not_to eq(lone_join(members, :dig, args))
    end

    # Ruby: `[1, "a"].first(1)` is `[1]` and `[2, :b].last(2)` is `[2, :b]`.
    it "answers `first(n)` and `last(n)` on a union of Tuples with each member's sub-tuple" do
      tuples = [comb.tuple_of(c(1), c("a")), comb.tuple_of(c(2), c(:b))]

      expect_read(tuples, :first, [c(1)], u(comb.tuple_of(c(1)), comb.tuple_of(c(2))))
      expect_read(tuples, :last, [c(2)], u(*tuples))
    end
  end
end
