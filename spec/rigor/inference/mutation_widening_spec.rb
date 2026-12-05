# frozen_string_literal: true

require "spec_helper"
require "prism"

require "rigor/inference/mutation_widening"
require "rigor/scope"
require "rigor/type"

# Unit-level coverage for {Rigor::Inference::MutationWidening}. The integration with `eval_call` (the actual G1 / G2
# flow-folding gap closure) is exercised by the end-to-end loop-mutation spec under `spec/integration/`; this file pins
# the widening primitive in isolation.
RSpec.describe Rigor::Inference::MutationWidening do
  describe ".pure_self_returner?" do
    it "recognizes freeze, dup, clone, and itself" do
      expect(described_class.pure_self_returner?(:freeze)).to be true
      expect(described_class.pure_self_returner?(:dup)).to be true
      expect(described_class.pure_self_returner?(:clone)).to be true
      expect(described_class.pure_self_returner?(:itself)).to be true
    end

    it "declines for mutators and ordinary readers" do
      expect(described_class.pure_self_returner?(:<<)).to be false
      expect(described_class.pure_self_returner?(:push)).to be false
      expect(described_class.pure_self_returner?(:first)).to be false
      expect(described_class.pure_self_returner?(:map)).to be false
    end
  end

  # Issue #2555 — which removers may take a stored `nil` out. 135-S2 (#3719): `delete_at` is one, and the argument
  # removers come from the object-effects table.
  describe ".removes_nil?" do
    def call(source) = Prism.parse(source).value.statements.body.first

    def removes_nil(*sources) = sources.map { described_class.removes_nil?(call(it)) }

    it "reads every positional remover as one, delete_at included" do
      expect(removes_nil("a.pop", "a.shift", "a.slice!(0)", "a.delete_at(0)")).to all(be(true))
    end

    it "reads an argument remover as one unless its argument is a non-nil literal, and an adder as none" do
      expect(removes_nil("a.delete(x)", "a.delete?(nil)", "a.delete(1)", "s.delete?(:k)", "a.push(nil)"))
        .to eq([true, true, false, false, false])
    end
  end

  describe ".widen_for_mutator" do
    it "widens a single-element Tuple under `<<` to Array[T]" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      widened = described_class.widen_for_mutator(tuple, :<<)
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Array")
      expect(widened.type_args.first.class_name).to eq("String")
    end

    it "widens a multi-element Tuple to Array[union]" do
      tuple = Rigor::Type::Combinator.tuple_of(
        Rigor::Type::Combinator.nominal_of("String"),
        Rigor::Type::Combinator.nominal_of("Integer")
      )
      widened = described_class.widen_for_mutator(tuple, :push)
      expect(widened.class_name).to eq("Array")
      arg = widened.type_args.first
      expect(arg).to be_a(Rigor::Type::Union)
    end

    it "widens an empty Tuple to Array[untyped]" do
      tuple = Rigor::Type::Combinator.tuple_of
      widened = described_class.widen_for_mutator(tuple, :<<)
      expect(widened.type_args.first).to be_a(Rigor::Type::Dynamic)
    end

    it "declines when the method is not an Array mutator" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      expect(described_class.widen_for_mutator(tuple, :map)).to be_nil
      expect(described_class.widen_for_mutator(tuple, :size)).to be_nil
      expect(described_class.widen_for_mutator(tuple, :first)).to be_nil
    end

    # Issue #560 — the mutator that falsified the SHAPE can also falsify the VALUES: `t = [1, 2];
    # t[0] += 5` holds 6 at slot 0, so a surviving `Array[1 | 2]` feeds the constant-comparison fold
    # and fires a false always-falsey on `t[0] == 6`. The widened element bound is the class nominal.
    it "widens value-pinned Tuple elements to their class nominal" do
      tuple = Rigor::Type::Combinator.tuple_of(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(2)
      )
      widened = described_class.widen_for_mutator(tuple, :[]=)
      expect(widened.class_name).to eq("Array")
      expect(widened.type_args.first).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
    end

    it "widens value-pinned HashShape values to their class nominal" do
      shape = Rigor::Type::HashShape.new(headers: Rigor::Type::Combinator.constant_of(false))
      widened = described_class.widen_for_mutator(shape, :[]=)
      expect(widened.class_name).to eq("Hash")
      expect(widened.type_args.last).to eq(Rigor::Type::Combinator.nominal_of("FalseClass"))
    end

    it "keeps value pinning under an ADDING mutator (`<<` never rewrites an existing slot)" do
      # haml's `tmp = [:multi]; tmp << compiled` returns arrays that really do start with `:multi`,
      # and its handwritten sig says `Array[:multi]` — widening the pinning under `<<` drew eight
      # false `def.return-type-mismatch` on the corpus gate. The ADDED value's under-coverage is
      # covered separately, by the arg_types join below.
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of(:multi))
      widened = described_class.widen_for_mutator(tuple, :<<)
      expect(widened.class_name).to eq("Array")
      expect(widened.type_args.first).to eq(Rigor::Type::Combinator.constant_of(:multi))
    end

    it "declines when the type is already a plain Array nominal" do
      arr = Rigor::Type::Combinator.nominal_of("Array",
                                               type_args: [Rigor::Type::Combinator.nominal_of("String")])
      expect(described_class.widen_for_mutator(arr, :<<)).to be_nil
    end

    it "widens a HashShape under `[]=` to Hash[K, V]" do
      shape = Rigor::Type::HashShape.new(
        a: Rigor::Type::Combinator.nominal_of("Integer"),
        b: Rigor::Type::Combinator.nominal_of("String")
      )
      widened = described_class.widen_for_mutator(shape, :[]=)
      expect(widened.class_name).to eq("Hash")
      expect(widened.type_args.first.class_name).to eq("Symbol")
    end

    it "declines for HashShape under a non-Hash mutator" do
      shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.nominal_of("Integer"))
      expect(described_class.widen_for_mutator(shape, :<<)).to be_nil
    end

    # `Hash#shift` removes a pair exactly as `delete` does, but the name reached `SHAPE_MUTATORS` only
    # through the Array table, so this arm declined it: `k = { a: 1 }; k.shift` kept `{ a: 1 }` for a
    # hash that is empty at runtime, and `k.size == 1` folded always-truthy.
    it "widens a HashShape under `shift` as it widens it under `delete`" do
      shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.constant_of(1))
      widened = described_class.widen_for_mutator(shape, :shift)
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Hash")
      expect(widened).to eq(described_class.widen_for_mutator(shape, :delete))
    end

    # The drift guard for the defect above: a name that mutates an Array in place and that Hash also
    # defines mutates a Hash in place too, so the Hash table must not be missing it.
    it "lists every Array mutator that Hash also defines as a Hash mutator" do
      # Core's own definitions only: a gem another spec loads into this process (ActiveSupport's
      # `Hash#slice!`) reopens `Hash` in Ruby, which made the answer depend on which specs shared the worker.
      core = lambda do |name|
        next false unless Hash.method_defined?(name)

        location = Hash.instance_method(name).source_location
        location.nil? || location.first.start_with?("<internal:")
      end
      shared = described_class::ARRAY_MUTATORS.to_a.select { |name| core.call(name) }
      expect(shared.reject { |name| described_class::HASH_MUTATORS.include?(name) }).to be_empty
    end

    # Issue #645 — a straight-line mutator on a `Union` binding used to record NOTHING: the
    # `[2]` Tuple kept its arity after the mutation falsified it, so a later `out.size == 1`
    # would fold on a value the program never holds.
    context "with a Union receiver (issue #645)" do
      let(:tuple) { Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of(2)) }

      it "widens the carrier member and keeps the others whole" do
        seed = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(5), tuple)
        widened = described_class.widen_for_mutator(seed, :<<)
        expect(widened).to be_a(Rigor::Type::Union)
        expect(widened.members).to include(Rigor::Type::Combinator.constant_of(5))
        arrays = widened.members.grep(Rigor::Type::Nominal).select { |m| m.class_name == "Array" }
        expect(arrays.size).to eq(1)
        expect(widened.members.grep(Rigor::Type::Tuple)).to be_empty
      end

      it "widens every carrier member of a Union of two Tuples" do
        other = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
        seed = Rigor::Type::Combinator.union(tuple, other)
        widened = described_class.widen_for_mutator(seed, :<<)
        expect(widened.members.grep(Rigor::Type::Tuple)).to be_empty
        expect(widened.members).to all(be_a(Rigor::Type::Nominal))
      end

      it "widens a HashShape member of a Union under a Hash mutator" do
        shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.constant_of(1))
        seed = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(5), shape)
        widened = described_class.widen_for_mutator(seed, :[]=)
        expect(widened.members.grep(Rigor::Type::HashShape)).to be_empty
        hashes = widened.members.grep(Rigor::Type::Nominal).select { |m| m.class_name == "Hash" }
        expect(hashes.size).to eq(1)
      end

      it "widens a non-empty-array refinement member alongside a foreign member" do
        non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
        seed = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(5), non_empty)
        widened = described_class.widen_for_mutator(seed, :clear)
        expect(widened.members).to include(non_empty.base)
        expect(widened.members).to include(Rigor::Type::Combinator.constant_of(5))
      end

      # `shift` is in both tables, so each member widens through its own class's arm — neither
      # literal survives a removal the program really made.
      it "widens both the Tuple and the HashShape member under `shift`" do
        shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.constant_of(1))
        widened = described_class.widen_for_mutator(Rigor::Type::Combinator.union(tuple, shape), :shift)
        expect(widened.members).to all(be_a(Rigor::Type::Nominal))
        expect(widened.members.map(&:class_name)).to contain_exactly("Array", "Hash")
      end

      it "declines a Union with no carrier member for that mutator" do
        seed = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(5),
                                             Rigor::Type::Combinator.nominal_of("String"))
        expect(described_class.widen_for_mutator(seed, :<<)).to be_nil
      end

      it "declines a Union whose Tuple member is not a carrier for that mutator" do
        seed = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(5), tuple)
        expect(described_class.widen_for_mutator(seed, :[]=)).not_to be_nil
        expect(described_class.widen_for_mutator(seed, :map)).to be_nil
        expect(described_class.widen_for_mutator(seed, :store)).to be_nil
      end
    end

    it "is a no-op for non-shape types" do
      expect(described_class.widen_for_mutator(Rigor::Type::Combinator.nominal_of("String"), :<<)).to be_nil
      expect(described_class.widen_for_mutator(Rigor::Type::Combinator.constant_of(1), :<<)).to be_nil
      expect(described_class.widen_for_mutator(nil, :<<)).to be_nil
    end

    it "widens a non-empty-array refinement to its base Array nominal under a size-mutator" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      widened = described_class.widen_for_mutator(non_empty, :clear)
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Array")
      expect(widened.type_args.first.class_name).to eq("String")
    end

    it "widens a non-empty-array refinement under every Array mutator that can empty it" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      # `replace` rewrites every element too, so its base is the rewritten one.
      %i[pop shift delete_if reject! clear replace select!].each do |mutator|
        expect(described_class.widen_for_mutator(non_empty, mutator)).to(
          eq(Rigor::Inference::RewriteMutation.arm(non_empty.base, mutator)),
          "expected #{mutator} to widen non-empty-array to its base"
        )
      end
    end

    # Issue #936 — ADR-56 WD2.9's deferred branch. The `Tuple` arm joins a mutator's added element;
    # the `Difference` arm dropped it, so `xs << "s"` on a narrowed `non-empty-array[String]` read an
    # element type the array provably does not only hold.
    it "joins the added element into a non-empty-array refinement and keeps the witness" do
      # The element bound carries a gradual arm, as the narrowed local in the integration fixture
      # does, so the appended class is admitted rather than taking the seed-admissibility floor.
      element = Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Integer"),
                                              Rigor::Type::Combinator.untyped)
      non_empty = Rigor::Type::Combinator.non_empty_array(element)
      widened = described_class.widen_for_mutator(non_empty, :<<,
                                                  arg_types: [Rigor::Type::Combinator.constant_of("s")])
      expect(widened).to be_a(Rigor::Type::Difference)
      expect(widened.removes_empty_witness?).to be(true)
      expect(widened.base.type_args.first.describe).to include("String")
    end

    it "retracts the witness when the same appended element reaches an emptying mutator" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      widened = described_class.widen_for_mutator(non_empty, :replace,
                                                  arg_types: [Rigor::Type::Combinator.constant_of(1)])
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Array")
    end

    it "joins the stored pair into a non-empty-hash refinement and keeps the witness" do
      non_empty = Rigor::Type::Combinator.non_empty_hash(
        Rigor::Type::Combinator.nominal_of("Symbol"),
        Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Integer"),
                                      Rigor::Type::Combinator.untyped)
      )
      widened = described_class.widen_for_mutator(
        non_empty, :[]=,
        arg_types: [Rigor::Type::Combinator.constant_of(:k), Rigor::Type::Combinator.nominal_of("String")]
      )
      expect(widened).to be_a(Rigor::Type::Difference)
      expect(widened.removes_empty_witness?).to be(true)
      expect(widened.base.type_args.last.describe).to include("String")
    end

    # A size-preserving mutator with nothing to join leaves the binding exactly as it was, and the
    # arm must signal that as a decline rather than as a rebind to an equal type.
    it "declines a witness-preserving mutator that adds no evidence" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      expect(described_class.widen_for_mutator(non_empty, :sort!)).to be_nil
    end

    # The two halves `RefinementMutation` keeps apart, read off the tables so a witness-keeper added
    # to `EMPTY_PRESERVING` is checked against the answer its kind calls for. A reorder answers the
    # pre-state and declines; a total rewrite (`RewriteMutation::REPLACED`) keeps the witness but not
    # the element; a partial one (`RewriteMutation::JOINED`) keeps both beside a gradual arm. Only the
    # plain adders are set aside: `ContentJoin::ARRAY_CONTENT_ADDERS` also lists `fill` and `replace`,
    # and subtracting it whole would drop a rewriter from the check before it is classified.
    # Keeping the element was the #1253 review's finding: `ys.map!(&:to_sym)` left
    # `non-empty-array[String]` over Symbols, and `ys.first.to_proc` drew `call.undefined-method`.
    it "keeps the whole refinement under a reorder and only the witness under a rewrite" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      replaced = Rigor::Inference::RewriteMutation::REPLACED["Array"].keys
      joined = Rigor::Inference::RewriteMutation::JOINED["Array"].keys
      plain_adders = Rigor::Inference::ContentJoin::ARRAY_CONTENT_ADDERS.to_a - replaced - joined
      keepers = Rigor::Inference::RefinementMutation::EMPTY_PRESERVING["Array"].to_a - plain_adders
      rewriters = keepers & replaced
      joiners = keepers & joined
      reorderers = keepers - rewriters - joiners
      expect(rewriters).to include(:map!, :collect!)
      expect(reorderers).to include(:sort!, :reverse!)
      expected = reorderers.to_h { |m| [m, nil] }
                           .merge(rewriters.to_h { |m| [m, "non-empty-array[Dynamic[top]]"] })
                           .merge(joiners.to_h { |m| [m, "non-empty-array[Dynamic[top] | String]"] })
      actual = expected.keys.to_h { |m| [m, described_class.widen_for_mutator(non_empty, m)&.describe] }
      expect(actual).to eq(expected)
    end

    it "rewrites only the side a non-empty-hash refinement's transform rewrites, keeping the witness" do
      non_empty = Rigor::Type::Combinator.non_empty_hash(
        Rigor::Type::Combinator.nominal_of("Symbol"),
        Rigor::Type::Combinator.nominal_of("Integer")
      )
      expect(described_class.widen_for_mutator(non_empty, :transform_values!)&.describe).to(
        eq("non-empty-hash[Symbol, Dynamic[top]]")
      )
      expect(described_class.widen_for_mutator(non_empty, :transform_keys!)&.describe).to(
        eq("non-empty-hash[Dynamic[top], Integer]")
      )
    end

    it "keeps the non-empty-array refinement under readers and non-mutating siblings" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      expect(described_class.widen_for_mutator(non_empty, :size)).to be_nil
      expect(described_class.widen_for_mutator(non_empty, :empty?)).to be_nil
      expect(described_class.widen_for_mutator(non_empty, :map)).to be_nil
      expect(described_class.widen_for_mutator(non_empty, :first)).to be_nil
    end

    it "widens a non-empty-hash refinement to its base Hash nominal under a Hash mutator" do
      non_empty = Rigor::Type::Combinator.non_empty_hash(
        Rigor::Type::Combinator.nominal_of("Symbol"),
        Rigor::Type::Combinator.nominal_of("Integer")
      )
      widened = described_class.widen_for_mutator(non_empty, :clear)
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Hash")
      expect(widened.type_args.map(&:class_name)).to eq(%w[Symbol Integer])
    end

    # The Hash twin of the Array list above, read off the tables so a name added to either is covered.
    # `shift` is the case that matters: it removes a pair, and a witness kept past it folds
    # `h.size == 0` to `false` on a hash the shift may have emptied.
    it "widens a non-empty-hash refinement under every Hash mutator that can empty it" do
      non_empty = Rigor::Type::Combinator.non_empty_hash(
        Rigor::Type::Combinator.nominal_of("Symbol"),
        Rigor::Type::Combinator.nominal_of("Integer")
      )
      emptying = described_class::HASH_MUTATORS.to_a - Rigor::Inference::RefinementMutation::EMPTY_PRESERVING["Hash"].to_a
      expect(emptying).to include(:shift)
      # A mutator its arguments do not describe (`replace`) also gives the sides it rewrites the gradual arm.
      emptying.each do |mutator|
        expect(described_class.widen_for_mutator(non_empty, mutator)).to(
          eq(Rigor::Inference::RewriteMutation.arm(non_empty.base, mutator)),
          "expected #{mutator} to widen non-empty-hash to its base"
        )
      end
    end

    it "does not cross the mutator tables between the Array and Hash refinements" do
      non_empty_array = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      non_empty_hash = Rigor::Type::Combinator.non_empty_hash
      # `store` is Hash-only; `pop` is Array-only.
      expect(described_class.widen_for_mutator(non_empty_array, :store)).to be_nil
      expect(described_class.widen_for_mutator(non_empty_hash, :pop)).to be_nil
    end

    it "leaves the String / Integer refinements alone — their mutators are in neither table" do
      # `non-empty-string` and `non-zero-int` are empty-witness Differences too, but no method that
      # could reach them is listed as an Array / Hash mutator. Pinned so a future table addition
      # that would silently widen them fails here.
      expect(described_class.widen_for_mutator(Rigor::Type::Combinator.non_empty_string, :<<)).to be_nil
      expect(described_class.widen_for_mutator(Rigor::Type::Combinator.non_empty_string, :concat)).to be_nil
      expect(described_class.widen_for_mutator(Rigor::Type::Combinator.non_zero_int, :<<)).to be_nil
    end

    it "declines for a Difference that is not an empty-witness refinement" do
      # `Array[String] - Tuple[String]` removes a one-element witness, not the empty one: not a
      # catalogued refinement, so the widening arm must not claim it.
      odd = Rigor::Type::Combinator.difference(
        Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")]),
        Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      )
      expect(described_class.widen_for_mutator(odd, :clear)).to be_nil
    end
  end

  # Issue #560 — the ADDED-value join. `arg_types` carries the mutator call's argument types; the
  # widened carrier joins the content evidence they introduce, so the continuation covers the value
  # the mutation actually stored instead of only the seed's.
  describe ".widen_for_mutator with added-value evidence" do
    def constant(value)
      Rigor::Type::Combinator.constant_of(value)
    end

    def nominal(name)
      Rigor::Type::Combinator.nominal_of(name)
    end

    it "joins an appended value's class into the element union" do
      tuple = Rigor::Type::Combinator.tuple_of(constant(1), constant(2))
      widened = described_class.widen_for_mutator(tuple, :push, arg_types: [constant(6)])
      expect(widened.type_args.first.members).to include(nominal("Integer"))
    end

    # Without the join, `u.last` reads `1 | 2` and `u.last == 6` folds to a constant. The default
    # (no `arg_types`) is the pre-join behaviour, which is what makes this pair discriminating.
    it "leaves the element union alone when no argument evidence is supplied" do
      tuple = Rigor::Type::Combinator.tuple_of(constant(1), constant(2))
      widened = described_class.widen_for_mutator(tuple, :push)
      expect(widened.type_args.first).to eq(Rigor::Type::Combinator.union(constant(1), constant(2)))
    end

    # The added value is value-pin widened before it joins, or the join would trade an always-falsey
    # fold for an always-truthy one: `Array[1 | 2 | 6]` lets `u.last == 6` fold to `true`.
    it "widens the added value's own pinning rather than joining the constant" do
      tuple = Rigor::Type::Combinator.tuple_of(constant(1))
      widened = described_class.widen_for_mutator(tuple, :<<, arg_types: [constant(6)])
      expect(widened.type_args.first.members).to include(nominal("Integer"))
      expect(widened.type_args.first.members).not_to include(constant(6))
    end

    # The straight-line seam sees ONE store and the widening is a one-way door (a Nominal pre-state
    # is declined), so the parameter is RECORDED but never closed. `a = []; a.push(1); a.push("s");
    # a.last.upcase` is correct Ruby that a closed `Array[Integer]` rejected.
    it "records a store into an empty Array seed without closing the element type" do
      widened = described_class.widen_for_mutator(
        Rigor::Type::Combinator.tuple_of, :[]=, arg_types: [constant(0), constant(42)]
      )
      expect(widened.type_args.first)
        .to eq(Rigor::Type::Combinator.union(nominal("Integer"), Rigor::Type::Combinator.untyped))
    end

    it "keeps both Hash parameters gradual too" do
      shape = Rigor::Type::HashShape.new(a: constant(1))
      widened = described_class.widen_for_mutator(shape, :[]=, arg_types: [constant(:b), constant(2)])
      expect(widened.type_args.first).to eq(Rigor::Type::Combinator.union(nominal("Symbol"),
                                                                          Rigor::Type::Combinator.untyped))
      expect(widened.type_args.last).to eq(Rigor::Type::Combinator.union(nominal("Integer"),
                                                                         Rigor::Type::Combinator.untyped))
    end

    # The FP gate. haml's `temple = [:multi]; temple << [:static, s]` against a hand-written
    # `-> Array[:multi]`: a precise join reads `Array[:multi | [:static, String]]`, which the
    # subtype oracle rejects. A class the seed does not admit takes the gradual floor instead.
    it "floors an added member whose class the seed does not admit" do
      tuple = Rigor::Type::Combinator.tuple_of(constant(:multi))
      added = Rigor::Type::Combinator.tuple_of(constant(:static), constant("x"))
      widened = described_class.widen_for_mutator(tuple, :<<, arg_types: [added])
      expect(widened.type_args.first).to eq(Rigor::Type::Combinator.union(constant(:multi),
                                                                          Rigor::Type::Combinator.untyped))
    end

    it "admits the added member as itself when the seed's class set allows it" do
      tuple = Rigor::Type::Combinator.tuple_of(constant(:multi))
      widened = described_class.widen_for_mutator(tuple, :<<, arg_types: [constant(:static)])
      expect(widened.type_args.first.members).to include(nominal("Symbol"))
    end

    # A stored literal collection stays aliased and gets mutated through the slot
    # (`params[:f] ||= []; params[:f] << :status`), so its literal SHAPE is erased along with the
    # value pinning — `Hash[Symbol, []]` would fold `params[:f].empty?` to a wrong `true`.
    # Read on the ARRAY side, where nothing else gradualizes, so the erasure is what the assertion
    # sees: the stored `[]` joins as `Array[untyped]`, never as the literal `[]`, because the
    # program keeps mutating it through the slot (`params[:f] ||= []; params[:f] << :status`) and a
    # literal `[]` would fold `params[:f].empty?` to a wrong `true`.
    it "erases a stored literal collection's shape, keeping its class" do
      seed = Rigor::Type::Combinator.tuple_of(
        Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.untyped])
      )
      widened = described_class.widen_for_mutator(seed, :<<, arg_types: [Rigor::Type::Combinator.tuple_of])
      expect(widened.type_args.first.members).to include(Rigor::Type::Combinator.nominal_of(
                                                           "Array", type_args: [Rigor::Type::Combinator.untyped]
                                                         ))
    end

    it "joins a stored key and value into a HashShape's own evidence" do
      shape = Rigor::Type::HashShape.new(a: constant(1))
      widened = described_class.widen_for_mutator(shape, :store, arg_types: [constant(:b), constant(2)])
      expect(widened.type_args.first.members).to include(nominal("Symbol"))
      expect(widened.type_args.last.members).to include(nominal("Integer"))
    end

    # The B1 shape, at the unit. Two stores: the first opens the carrier (the gradual arm), the
    # second RE-JOINS into it (issue #580) instead of finding a closed door. The floor stays on —
    # a third store is still unseen — but the arm the second store put there is present now.
    it "re-joins a later store into a carrier it already widened" do
      first = described_class.widen_for_mutator(
        Rigor::Type::Combinator.tuple_of, :push, arg_types: [constant(1)]
      )
      expect(first.type_args.first.members).to include(Rigor::Type::Combinator.untyped)

      second = described_class.widen_for_mutator(first, :push, arg_types: [constant("s")])
      expect(second.type_args.first.members).to include(nominal("Integer"), nominal("String"),
                                                        Rigor::Type::Combinator.untyped)
    end

    # Issue #2361 — a PRECISE nominal re-grows, but its value-pinned members keep the #561 gate: a
    # store foreign to haml's declared `-> Array[:multi]` joins as the gradual floor, never as a
    # class the declaration rejects.
    it "re-grows a precise nominal carrier, flooring a member its pinned seed does not admit" do
      declared = Rigor::Type::Combinator.nominal_of("Array", type_args: [constant(:multi)])
      widened = described_class.widen_for_mutator(declared, :push, arg_types: [constant("s")])
      expect(widened.type_args.first).to eq(Rigor::Type::Combinator.union(constant(:multi),
                                                                          Rigor::Type::Combinator.untyped))
    end

    # …and a non-adder on an open carrier changes nothing, so it must not rebind the binding at all.
    it "declines a non-adder on an already-widened carrier" do
      widened = described_class.widen_for_mutator(
        Rigor::Type::Combinator.tuple_of, :push, arg_types: [constant(1)]
      )
      expect(described_class.widen_for_mutator(widened, :pop)).to be_nil
    end

    # Removers and reorderers add nothing: the arity-forget alone, byte-identical to the no-evidence
    # call. Supplying arg_types must not make them join.
    it "ignores argument evidence for a mutator that adds no content" do
      tuple = Rigor::Type::Combinator.tuple_of(constant(1))
      expect(described_class.widen_for_mutator(tuple, :delete, arg_types: [constant("x")]))
        .to eq(described_class.widen_for_mutator(tuple, :delete))
    end
  end

  # Issue #580 residual (a) — a content adder that RAN but yielded no element evidence still falsified the
  # retained constants, so they lose their value pinning. `m = [1, 2]; m.concat(xs); m.last == 6` folded to
  # false on correct code.
  describe ".widen_for_mutator with arguments that yield no evidence" do
    def constant(value)
      Rigor::Type::Combinator.constant_of(value)
    end

    let(:tuple) { Rigor::Type::Combinator.tuple_of(constant(1), constant(2)) }

    # One store the analyzer could not read is still ONE STORE: no admitted evidence, and the ordinary
    # one-store gradual arm. NOT a closed `Array[Integer]` — closing on zero evidence about what was
    # added is the thing `gradual_floor` forbids, and it cost a `def.return-type-mismatch` under haml's
    # hand-written sig plus an `undefined method` on a post-concat read.
    it "takes the one-store gradual arm when the arguments carry no extractable evidence" do
      widened = described_class.widen_for_mutator(tuple, :concat, arg_types: [Rigor::Type::Combinator.untyped])
      expect(widened.type_args.first)
        .to eq(Rigor::Type::Combinator.union(constant(1), constant(2), Rigor::Type::Combinator.untyped))
    end

    # …and the seed pinning SURVIVES, which is what keeps the declared-signature form accepting.
    it "keeps the seed's element pinning alongside the gradual arm" do
      widened = described_class.widen_for_mutator(tuple, :concat, arg_types: [Rigor::Type::Combinator.untyped])
      expect(widened.type_args.first.members).to include(constant(1), constant(2))
    end

    # The ADR-56 block-capture path passes NO argument machinery at all, because its own slice-C join re-adds
    # the appended types afterwards. Flooring there would strip seed pinning that path keeps on purpose, so
    # an empty `arg_types` must be left exactly as it was.
    it "keeps the pinning when no argument machinery was supplied at all" do
      widened = described_class.widen_for_mutator(tuple, :concat)
      expect(widened.type_args.first)
        .to eq(Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(1),
                                             Rigor::Type::Combinator.constant_of(2)))
    end
  end

  describe ".widen_after_call" do
    # Parses the last statement in `source` as a CallNode. We parse a multi-statement source so that local-variable
    # reads in the target expression resolve to `LocalVariableReadNode` — Prism's parser needs an explicit assignment to
    # a name before treating later occurrences as locals (otherwise they parse as zero-arg implicit-self calls).
    def parse_call(source)
      Prism.parse(source).value.statements.body.last
    end

    let(:scope) { Rigor::Scope.empty }

    it "widens a local-variable receiver bound to a Tuple under `<<`" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      seeded = scope.with_local(:arms, tuple)
      call = parse_call("arms = []; arms << x")
      result = described_class.widen_after_call(call_node: call, current_scope: seeded)

      widened = result.local(:arms)
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Array")
    end

    it "widens an instance-variable receiver bound to a Tuple under `<<`" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      seeded = scope.with_ivar(:@tags, tuple)
      call = parse_call("@tags << x")
      result = described_class.widen_after_call(call_node: call, current_scope: seeded)

      widened = result.ivar(:@tags)
      expect(widened.class_name).to eq("Array")
    end

    it "leaves the scope unchanged for a non-mutator call" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      seeded = scope.with_local(:arms, tuple)
      call = parse_call("arms = []; arms.first")
      result = described_class.widen_after_call(call_node: call, current_scope: seeded)

      expect(result.local(:arms)).to equal(tuple)
    end

    it "leaves the scope unchanged when the receiver is not a local/ivar read" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      seeded = scope.with_local(:arms, tuple)
      call = parse_call("[1] << 2") # array-literal receiver, not a name read
      expect(described_class.widen_after_call(call_node: call, current_scope: seeded)).to equal(seeded)
    end

    it "leaves the scope unchanged when the receiver has no current binding" do
      call = parse_call("arms = []; arms << x")
      expect(described_class.widen_after_call(call_node: call, current_scope: scope)).to equal(scope)
    end

    it "leaves the scope unchanged for pure self-returners on a Tuple" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      seeded = scope.with_local(:arms, tuple)

      %i[freeze dup clone itself].each do |meth|
        call = parse_call("arms = []; arms.#{meth}")
        result = described_class.widen_after_call(call_node: call, current_scope: seeded)
        expect(result.local(:arms)).to equal(tuple),
                                       "expected #{meth} not to widen the Tuple, but it did"
      end
    end

    it "leaves the scope unchanged for pure self-returners on a HashShape" do
      shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.nominal_of("Integer"))
      seeded = scope.with_local(:params, shape)

      %i[freeze dup clone itself].each do |meth|
        call = parse_call("params = {}; params.#{meth}")
        result = described_class.widen_after_call(call_node: call, current_scope: seeded)
        expect(result.local(:params)).to equal(shape),
                                         "expected #{meth} not to widen the HashShape, but it did"
      end
    end

    # Issue #277 — the receiver may SELECT among variables instead of naming one. Every candidate the
    # expression can evaluate to is the mutation's possible target, so every candidate must widen.
    it "widens both arms of a ternary receiver under `[]=`" do
      shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.nominal_of("Integer"))
      seeded = scope.with_local(:required, shape).with_local(:optional, shape)
      call = parse_call("required = {}; optional = {}; (flag ? required : optional)[key] = value")
      result = described_class.widen_after_call(call_node: call, current_scope: seeded)

      expect(result.local(:required).class_name).to eq("Hash")
      expect(result.local(:optional).class_name).to eq("Hash")
    end

    it "widens both arms of an `if`/`else` receiver and of a short-circuit receiver" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      seeded = scope.with_local(:head, tuple).with_local(:tail, tuple)

      if_call = parse_call("head = []; tail = []; (if flag then head else tail end) << x")
      if_result = described_class.widen_after_call(call_node: if_call, current_scope: seeded)
      expect(if_result.local(:head).class_name).to eq("Array")
      expect(if_result.local(:tail).class_name).to eq("Array")

      or_call = parse_call("head = []; tail = []; (head || tail) << x")
      or_result = described_class.widen_after_call(call_node: or_call, current_scope: seeded)
      expect(or_result.local(:head).class_name).to eq("Array")
      expect(or_result.local(:tail).class_name).to eq("Array")
    end

    it "declines for a receiver that names no binding — an index read is not an alias" do
      shape = Rigor::Type::HashShape.new(required: Rigor::Type::Combinator.tuple_of)
      seeded = scope.with_local(:declared, shape)
      call = parse_call("declared = {}; declared[kind] << key")

      expect(described_class.widen_after_call(call_node: call, current_scope: seeded)).to equal(seeded)
    end

    # A global or class variable is a binding the scope tracks as well. With only the local and ivar rows the
    # widening skipped them, and `$g << x; $g == "k"` folded always-truthy on a `$g` Ruby holds as `"kx"`.
    it "widens a global receiver and a class-variable receiver bound to a Tuple under `<<`" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))

      global = described_class.widen_after_call(call_node: parse_call("$tags << x"),
                                                current_scope: scope.with_global(:$tags, tuple))
      expect(global.global(:$tags).class_name).to eq("Array")

      cvar = described_class.widen_after_call(call_node: parse_call("@@tags << x"),
                                              current_scope: scope.with_cvar(:@@tags, tuple))
      expect(cvar.cvar(:@@tags).class_name).to eq("Array")
    end

    # Prism reads the Ruby 3.4 `it` parameter through a node with no `name`; it is the local `:it`.
    it "widens the `it` parameter bound to a Tuple under `<<`" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"))
      call = Prism.parse("items.each { it << x }").value.statements.body.first.block.body.body.first
      result = described_class.widen_after_call(call_node: call, current_scope: scope.with_local(:it, tuple))

      expect(result.local(:it).class_name).to eq("Array")
    end
  end

  describe ".widen_after_block" do
    # Parses a method body so that locals declared at method scope and read inside a block resolve as
    # LocalVariableReadNode with `depth >= 1` (the outer-scope hop count Prism records). Returns the outer-most call
    # carrying the block (the `.each do ... end` call site).
    def parse_each_call(body_source)
      source = "def m\n#{body_source}\nend\n"
      def_node = Prism.parse(source).value.statements.body.first
      def_node.body.body.last
    end

    let(:tuple) { Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("Integer")) }

    it "widens an outer-scope local mutated by `<<` inside a block body" do
      call = parse_each_call(<<~RUBY)
        arr = [1]
        items.each do |x|
          arr << x
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.local(:arr).class_name).to eq("Array")
    end

    # Issue #3340 — a literal Array's elements are the objects a symbol block's mutator runs on.
    it "widens each variable a literal Array hands a symbol block's mutator" do
      call = parse_each_call(<<~RUBY)
        arr = [1]
        other = [1]
        [arr, other.dup].each(&:clear)
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple).with_local(:other, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.local(:arr).class_name).to eq("Array")
      expect(result.local(:other)).to equal(tuple)
    end

    it "leaves a literal Array's elements alone under a symbol block that mutates nothing" do
      call = parse_each_call(<<~RUBY)
        arr = [1]
        [arr].each(&:size)
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      expect(described_class.widen_after_block(call_node: call, outer_scope: seeded).local(:arr)).to equal(tuple)
    end

    it "leaves the outer scope unchanged when the block body has no mutators on it" do
      call = parse_each_call(<<~RUBY)
        arr = [1]
        items.each do |x|
          arr.first
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.local(:arr)).to equal(tuple)
    end

    it "is a no-op when the receiver is a block-local shadow (depth 0)" do
      # `arr` in the block parameter list shadows the outer name — mutations on the shadow MUST NOT widen the outer
      # binding.
      call = parse_each_call(<<~RUBY)
        arr = [1]
        items.each do |arr|
          arr << 1
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.local(:arr)).to equal(tuple)
    end

    it "is a no-op when the receiver is the block's `it` parameter" do
      # `it` is always the parameter of the innermost block around it, never a capture, so an `it` binding in the
      # outer scope (an enclosing block's own parameter) MUST NOT widen.
      call = parse_each_call(<<~RUBY)
        items.each do
          it << 1
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:it, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.local(:it)).to equal(tuple)
    end

    it "widens an outer-scope ivar mutated by `<<` inside a block body" do
      call = parse_each_call(<<~RUBY)
        items.each do |x|
          @tags << x
        end
      RUBY
      seeded = Rigor::Scope.empty.with_ivar(:@tags, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.ivar(:@tags).class_name).to eq("Array")
    end

    it "does not descend into a nested call's own block" do
      # Outer `arr.each` carries the relevant block; the nested `[1,2].each` block also contains `acc << x` but `acc` is
      # the nested call's block scope, not ours.
      call = parse_each_call(<<~RUBY)
        arr = [1]
        items.each do |x|
          [1, 2].each do |y|
            arr << y
          end
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      # The recursive walk still finds the mutation; we just want to verify we don't crash on nesting. The widening MUST
      # apply because the inner `arr` is still an outer-scope local (depth >= 1).
      expect(result.local(:arr).class_name).to eq("Array")
    end

    it "is a no-op for a block-less call" do
      call = parse_each_call("arr = [1]; items.size")
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      expect(described_class.widen_after_block(call_node: call, outer_scope: seeded)).to equal(seeded)
    end

    it "leaves the outer scope unchanged for pure self-returners inside a block body" do
      call = parse_each_call(<<~RUBY)
        arr = [1]
        items.each do |x|
          arr.freeze
          arr.dup
          arr.clone
          arr.itself
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)
      expect(result.local(:arr)).to equal(tuple)
    end

    # Issue #277's exact shape: the block routes the mutation through a ternary over two captured hashes.
    it "widens every captured arm of a selection receiver inside a block body" do
      call = parse_each_call(<<~RUBY)
        required = {}
        optional = {}
        rows.each do |kind, key, info|
          (kind == :required ? required : optional)[key] = info
        end
      RUBY
      shape = Rigor::Type::HashShape.new(a: Rigor::Type::Combinator.nominal_of("Integer"))
      seeded = Rigor::Scope.empty.with_local(:required, shape).with_local(:optional, shape)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)

      expect(result.local(:required).class_name).to eq("Hash")
      expect(result.local(:optional).class_name).to eq("Hash")
    end

    # The depth-0 skip applies per candidate, not per receiver expression: a selection mixing an outer capture
    # with a block-local shadow widens only the capture.
    it "skips a block-local arm of a selection receiver while widening the captured arm" do
      call = parse_each_call(<<~RUBY)
        arr = [1]
        other = [1]
        items.each do |arr|
          (flag ? arr : other) << 1
        end
      RUBY
      seeded = Rigor::Scope.empty.with_local(:arr, tuple).with_local(:other, tuple)
      result = described_class.widen_after_block(call_node: call, outer_scope: seeded)

      expect(result.local(:arr)).to equal(tuple)
      expect(result.local(:other).class_name).to eq("Array")
    end
  end

  describe ".widen_hash_shape" do
    it "wraps an empty HashShape as Hash[untyped, untyped] via Combinator.nominal_of" do
      widened = described_class.widen_hash_shape(Rigor::Type::HashShape.new)
      expect(widened).to be_a(Rigor::Type::Nominal)
      expect(widened.class_name).to eq("Hash")
      expect(widened.type_args[0]).to be_a(Rigor::Type::Dynamic)
      expect(widened.type_args[1]).to be_a(Rigor::Type::Dynamic)
    end

    it "wraps a populated HashShape as Hash[key_union, value_union]" do
      int_type = Rigor::Type::Combinator.nominal_of("Integer")
      str_type = Rigor::Type::Combinator.nominal_of("String")
      shape = Rigor::Type::HashShape.new(a: int_type, b: str_type)
      widened = described_class.widen_hash_shape(shape)
      expect(widened.class_name).to eq("Hash")
      expect(widened.type_args[0]).to eq(Rigor::Type::Combinator.nominal_of("Symbol"))
      expect(widened.type_args[1]).to eq(Rigor::Type::Combinator.union(int_type, str_type))
    end

    it "widens numeric keys to their class nominal and singleton keys to their constant" do
      int_type = Rigor::Type::Combinator.nominal_of("Integer")
      shape = Rigor::Type::HashShape.new(1 => int_type, 1.0 => int_type, nil => int_type)
      widened = described_class.widen_hash_shape(shape)
      expect(widened.class_name).to eq("Hash")
      expect(widened.type_args[0]).to eq(
        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.nominal_of("Integer"),
          Rigor::Type::Combinator.nominal_of("Float"),
          Rigor::Type::Combinator.constant_of(nil)
        )
      )
    end
  end

  # Issue #2555 L3 — `synthesised:` is the binding's `:synthesised` construction fact, which the scope-level seam
  # reads off `Scope#construction_fact?`. Each example pairs it with the same call without the fact.
  describe ".widen_for_mutator on a synthesised carrier" do
    def constant(value) = Rigor::Type::Combinator.constant_of(value)
    def nominal(name, args = []) = Rigor::Type::Combinator.nominal_of(name, type_args: args)
    def untyped = Rigor::Type::Combinator.untyped
    def union(*members) = Rigor::Type::Combinator.union(*members)

    it "joins a precise Array's store as itself, without the floor or the admissibility gate" do
      carrier = nominal("Array", [nominal("Integer")])
      args = { arg_types: [constant("s")] }
      expect(described_class.widen_for_mutator(carrier, :<<, **args, synthesised: true))
        .to eq(nominal("Array", [union(nominal("Integer"), nominal("String"))]))
      expect(described_class.widen_for_mutator(carrier, :<<, **args))
        .to eq(nominal("Array", [union(nominal("Integer"), untyped)]))
    end

    it "keeps a value-pinned seed the store does not rewrite" do
      carrier = nominal("Array", [union(constant(1), constant(2))])
      expect(described_class.widen_for_mutator(carrier, :<<, arg_types: [constant("s")], synthesised: true))
        .to eq(nominal("Array", [union(constant(1), constant(2), nominal("String"))]))
    end

    it "takes a precise Hash's rewrite, which a declared one declines" do
      carrier = nominal("Hash", [nominal("Symbol"), constant(1)])
      expect(described_class.widen_for_mutator(carrier, :transform_values!, synthesised: true))
        .to eq(nominal("Hash", [nominal("Symbol"), untyped]))
      expect(described_class.widen_for_mutator(carrier, :transform_values!)).to be_nil
    end

    it "joins a precise Hash's stored pair" do
      carrier = nominal("Hash", [nominal("Symbol"), nominal("Integer")])
      widened = described_class.widen_for_mutator(carrier, :[]=, arg_types: [constant("k"), constant("v")],
                                                                 synthesised: true)
      expect(widened).to eq(nominal("Hash", [union(nominal("Symbol"), nominal("String")),
                                             union(nominal("Integer"), nominal("String"))]))
    end

    it "joins one unknown member for a store whose arguments yield no evidence, and nothing with no arguments" do
      carrier = nominal("Array", [nominal("Integer")])
      expect(described_class.widen_for_mutator(carrier, :concat, arg_types: [untyped], synthesised: true))
        .to eq(nominal("Array", [union(nominal("Integer"), untyped)]))
      expect(described_class.widen_for_mutator(carrier, :<<, synthesised: true)).to be_nil
    end

    it "leaves a carrier that is already gradual to the ordinary re-join" do
      carrier = nominal("Array", [union(nominal("Integer"), untyped)])
      expect(described_class.widen_for_mutator(carrier, :<<, arg_types: [constant("s")], synthesised: true))
        .to eq(described_class.widen_for_mutator(carrier, :<<, arg_types: [constant("s")]))
    end

    it "grows a constant Set without the floor" do
      set = constant(Set[1])
      expect(described_class.widen_for_mutator(set, :<<, arg_types: [constant(2)], synthesised: true))
        .to eq(nominal("Set", [nominal("Integer")]))
      expect(described_class.widen_for_mutator(set, :<<, arg_types: [constant(2)]))
        .to eq(nominal("Set", [union(nominal("Integer"), untyped)]))
    end

    it "admits a foreign member into a precise synthesised Set, and joins an unread store as one unknown member" do
      set = nominal("Set", [nominal("Integer")])
      expect(described_class.widen_for_mutator(set, :<<, arg_types: [constant("a")], synthesised: true))
        .to eq(nominal("Set", [union(nominal("Integer"), nominal("String"))]))
      expect(described_class.widen_for_mutator(set, :<<, arg_types: [constant("a")]))
        .to eq(nominal("Set", [union(nominal("Integer"), untyped)]))
      expect(described_class.widen_for_mutator(set, :<<, unread_arguments: true, synthesised: true))
        .to eq(nominal("Set", [union(nominal("Integer"), untyped)]))
    end

    # `replace` drops every old member, so a synthesised Set takes the rewrite arm a gradual one takes.
    it "drops a precise synthesised Set's old members under `replace`" do
      set = nominal("Set", [nominal("Integer")])
      replaced = described_class.widen_for_mutator(set, :replace, arg_types: [Rigor::Type::Combinator.tuple_of(constant("a"))],
                                                                  synthesised: true)
      expect(replaced).to eq(nominal("Set", [union(untyped, nominal("String"))]))
    end

    it "keeps the floor on an empty constant Set, whose members say nothing" do
      expect(described_class.widen_for_mutator(constant(Set.new), :delete, synthesised: true))
        .to eq(nominal("Set", [untyped]))
    end
  end
end
