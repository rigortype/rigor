# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Inference::MethodDispatcher::ConstantFolding do
  def fold(value, method_name, args = [])
    described_class.try_dispatch(cc(
                                   receiver: Rigor::Type::Combinator.constant_of(value),
                                   method_name: method_name,
                                   args: args.map { |v| Rigor::Type::Combinator.constant_of(v) }
                                 ))
  end

  describe "binary fold (existing surface)" do
    it "folds 1 + 2 to Constant[3]" do
      type = fold(1, :+, [2])
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(3)
    end

    it "returns nil when the method is not in the binary catalogue" do
      # `:foo_no_such_op` is purely synthetic — the existing surface gates folds via the `NUMERIC_BINARY` set, and
      # `divmod` now has its own Tuple-shaped fold path (covered separately below).
      expect(fold(1, :foo_no_such_op, [2])).to be_nil
    end
  end

  # Issue #539 — every fold here executes the BLOCKLESS form against the constant value, so a call
  # site that passes a block must decline: `SET.any? { |n| lookup(n) }` folded to the blockless
  # `Set#any?`'s `true` on any non-empty set — a wrong type the runtime contradicts whenever the
  # block answers falsey everywhere.
  describe "block-bearing call sites never value-fold" do
    def fold_with_block(source, value, method_name)
      call = Prism.parse(source).value.statements.body.first
      described_class.try_dispatch(cc(
                                     receiver: Rigor::Type::Combinator.constant_of(value),
                                     method_name: method_name,
                                     args: [],
                                     call_node: call
                                   ))
    end

    it "declines any? with a literal block on a folded Set" do
      expect(fold_with_block("s.any? { |n| lookup(n) }", Set["a", "b"], :any?)).to be_nil
    end

    it "declines with a `&proc` block argument too" do
      expect(fold_with_block("s.any?(&pred)", Set["a", "b"], :any?)).to be_nil
    end

    it "still folds the blockless form (control)" do
      type = fold(Set["a", "b"], :any?)
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to be(true)
    end
  end

  describe "per-process-non-reproducible selectors never fold" do
    # `#hash` is SipHash-salted per process; folding `"abc".hash` would bake one process's random value into a Constant
    # (and the on-disk cache), wrong in every other process. The fold must decline so the RBS tier answers with the
    # widened `Integer`.
    it "declines #hash on Integer / Float / String / Symbol / nil / true" do
      expect(fold(5, :hash)).to be_nil
      expect(fold(1.5, :hash)).to be_nil
      expect(fold("abc", :hash)).to be_nil
      expect(fold(:sym, :hash)).to be_nil
      expect(fold(nil, :hash)).to be_nil
      expect(fold(true, :hash)).to be_nil
    end

    it "declines #object_id" do
      expect(fold("abc", :object_id)).to be_nil
      expect(fold(5, :object_id)).to be_nil
    end

    it "declines String#crypt (platform crypt(3) — not reproducible across OS / libc)" do
      expect(fold("hello", :crypt, ["ab"])).to be_nil
    end
  end

  describe "unary fold (v0.0.3 C)" do
    describe "Integer" do
      it "folds Integer#odd? to a Constant boolean" do
        type = fold(3, :odd?)
        expect(type.value).to be(true)

        expect(fold(4, :odd?).value).to be(false)
      end

      it "folds Integer#even? / #zero? / #positive? / #negative?" do
        expect(fold(4, :even?).value).to be(true)
        expect(fold(0, :zero?).value).to be(true)
        expect(fold(5, :positive?).value).to be(true)
        expect(fold(-1, :negative?).value).to be(true)
      end

      it "folds Integer#succ to the next integer" do
        expect(fold(1, :succ).value).to eq(2)
        expect(fold(-1, :pred).value).to eq(-2)
      end

      it "folds Integer#to_s to a Constant String" do
        type = fold(42, :to_s)
        expect(type.value).to eq("42")
      end
    end

    describe "String" do
      it "folds String#upcase / #downcase / #reverse" do
        expect(fold("hi", :upcase).value).to eq("HI")
        expect(fold("HI", :downcase).value).to eq("hi")
        expect(fold("abc", :reverse).value).to eq("cba")
      end

      it "folds String#length / #size / #empty?" do
        expect(fold("abc", :length).value).to eq(3)
        expect(fold("", :empty?).value).to be(true)
      end

      it "folds String#to_sym to a Constant Symbol" do
        type = fold("hi", :to_sym)
        expect(type.value).to eq(:hi)
      end

      it "folds String#to_i to a Constant Integer" do
        expect(fold("42", :to_i).value).to eq(42)
        expect(fold("0", :to_i).value).to eq(0)
      end

      it "folds String#to_f to a Constant Float" do
        expect(fold("3.14", :to_f).value).to eq(3.14)
        expect(fold("0", :to_f).value).to eq(0.0)
      end

      it "folds String#ord to a Constant Integer" do
        expect(fold("A", :ord).value).to eq(65)
        expect(fold("a", :ord).value).to eq(97)
      end
    end

    describe "boolean / nil" do
      it "folds true.! to false (and vice versa)" do
        expect(fold(true, :!).value).to be(false)
        expect(fold(false, :!).value).to be(true)
      end

      it "folds nil.nil? to true and 1.nil? on Integer is unsupported (no `nil?` in INTEGER_UNARY)" do
        expect(fold(nil, :nil?).value).to be(true)
        # Integer's nil? is not in the catalogue — folding is conservative, returning nil so the RBS tier answers via
        # `Method | Bool`. The integration test below proves the engine still returns the correct precise value through
        # dispatch.
        expect(fold(1, :nil?)).to be_nil
      end

      it "folds true.=== and false.===" do
        expect(fold(true, :===, [true]).value).to be(true)
        expect(fold(true, :===, [false]).value).to be(false)
        expect(fold(false, :===, [false]).value).to be(true)
        expect(fold(false, :===, [true]).value).to be(false)
      end

      it "declines the nil converters to keep (elem | nil) unions widened" do
        # `nil.to_i` to `Constant[0]` narrows `(elem | nil).to_i` per member where
        # `forwarded_block_yield_type_spec.rb` pins the widened `Integer`. Every cut
        # converter is pinned, so re-adding any one of them fails this spec.
        expect(fold(nil, :to_i)).to be_nil
        expect(fold(nil, :to_f)).to be_nil
        expect(fold(nil, :to_r)).to be_nil
        expect(fold(nil, :to_c)).to be_nil
        expect(fold(nil, :rationalize)).to be_nil
      end

      it "folds nil.& / #| / #^ over a literal argument" do
        expect(fold(nil, :&, [true]).value).to be(false)
        expect(fold(nil, :|, [1]).value).to be(true)
        expect(fold(nil, :|, [false]).value).to be(false)
        expect(fold(nil, :^, [false]).value).to be(false)
      end
    end

    it "returns nil when the method is not in the unary catalogue" do
      expect(fold(3, :no_such_method)).to be_nil
    end

    it "returns nil when the method's result is not a foldable scalar" do
      # `Integer#coerce` returns an Array — not in the `foldable_constant_value?` envelope, and `:coerce` is not in any
      # binary allow list, so the fold declines.
      expect(fold(123, :coerce, [1])).to be_nil
    end
  end

  describe "Integer / Float mid-priority folds (coverage uplift)" do
    it "folds Integer#floor / #ceil / #round / #truncate (no-arg)" do
      expect(fold(7, :floor).value).to eq(7)
      expect(fold(7, :ceil).value).to eq(7)
      expect(fold(7, :round).value).to eq(7)
      expect(fold(7, :truncate).value).to eq(7)
    end

    it "folds Integer#chr to a Constant String" do
      expect(fold(65, :chr).value).to eq("A")
      expect(fold(97, :chr).value).to eq("a")
    end

    it "folds Integer#gcd / #lcm" do
      expect(fold(12, :gcd, [8]).value).to eq(4)
      expect(fold(4, :lcm, [6]).value).to eq(12)
    end

    it "folds Float#div / #remainder" do
      expect(fold(5.0, :div, [2]).value).to eq(2)
      expect(fold(5.0, :remainder, [2]).value).to eq(1.0)
      # Float#div(0) raises ZeroDivisionError at fold time; the invoke rescues to nil.
      expect(fold(5.0, :div, [0])).to be_nil
      # `eql?` is deliberately NOT folded: collapsing it on union receivers trips
      # `flow.always-truthy-condition` where literal_test_narrowing_spec.rb pins silence.
      expect(fold(1, :eql?, [1])).to be_nil
    end

    it "folds Float#next_float / #prev_float" do
      expect(fold(1.0, :next_float).value).to be > 1.0
      expect(fold(1.0, :prev_float).value).to be < 1.0
    end

    it "lifts Integer#digits to a per-position Tuple" do
      type = fold(123, :digits)
      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements.map(&:value)).to eq([3, 2, 1])
    end

    it "declines Integer#digits on a negative receiver" do
      expect(fold(-5, :digits)).to be_nil
    end

    it "pins the three non-finite Float spellings' #to_s / #inspect (#993) — none is a numeric literal" do
      # Refutes an unconditional `Float#to_s -> numeric-string` claim: every one of these prints as a
      # non-empty String that Ruby's own parser would not read back as a Float literal.
      expect(fold(Float::INFINITY, :to_s).value).to eq("Infinity")
      expect(fold(-Float::INFINITY, :to_s).value).to eq("-Infinity")
      expect(fold(Float::NAN, :to_s).value).to eq("NaN")

      expect(fold(Float::INFINITY, :inspect).value).to eq("Infinity")
      expect(fold(-Float::INFINITY, :inspect).value).to eq("-Infinity")
      expect(fold(Float::NAN, :inspect).value).to eq("NaN")
    end
  end

  describe "catalog-uplift additions (pure scalar + Array→Tuple)" do
    it "folds Integer#[] (bit reference) / #ceildiv" do
      expect(fold(5, :[], [0]).value).to eq(1)
      expect(fold(5, :[], [1]).value).to eq(0)
      expect(fold(7, :ceildiv, [2]).value).to eq(4)
    end

    it "folds Integer#to_r / #to_c to a Constant Rational / Complex" do
      expect(fold(5, :to_r).value).to eq(Rational(5, 1))
      expect(fold(5, :to_c).value).to eq(Complex(5, 0))
    end

    it "folds Float#quo / #to_r / #rationalize" do
      expect(fold(3.0, :quo, [2]).value).to eq(1.5)
      expect(fold(1.5, :to_r).value).to eq(Rational(3, 2))
      expect(fold(1.5, :rationalize).value).to eq(Rational(3, 2))
    end

    it "folds Integer#rationalize (0-arg) to the exact Rational" do
      expect(fold(5, :rationalize).value).to eq(Rational(5, 1))
      expect(fold(-3, :rationalize).value).to eq(Rational(-3, 1))
    end

    it "declines Integer#rationalize with an eps argument (unary-only, mirrors Float's argument surface)" do
      # `numeric.yml` carries no `rationalize` catalog entry for Integer, unlike Rational's
      # `nurat_rationalize` leaf entry — so the 1-arg form is NOT folded, only the 0-arg form.
      expect(fold(5, :rationalize, [0.1])).to be_nil
    end

    it "folds Integer#abs2 / Float#abs2 to the exact squared magnitude" do
      expect(fold(5, :abs2).value).to eq(25)
      expect(fold(-5, :abs2).value).to eq(25)
      expect(fold(0, :abs2).value).to eq(0)
      expect(fold(3.0, :abs2).value).to eq(9.0)
      expect(fold(-1.5, :abs2).value).to eq(2.25)
    end

    it "declines Integer#abs2 / Float#abs2 for a non-Constant (Dynamic/Nominal) receiver" do
      dynamic_int = Rigor::Type::Combinator.nominal_of("Integer")
      dynamic_float = Rigor::Type::Combinator.nominal_of("Float")
      expect(described_class.try_dispatch(cc(receiver: dynamic_int, method_name: :abs2, args: []))).to be_nil
      expect(described_class.try_dispatch(cc(receiver: dynamic_float, method_name: :abs2, args: []))).to be_nil
    end

    it "folds String#casecmp / #casecmp? / #sum" do
      expect(fold("a", :casecmp, ["A"]).value).to eq(0)
      expect(fold("a", :casecmp?, ["A"]).value).to be(true)
      expect(fold("abc", :sum).value).to eq(294)
    end

    it "folds Symbol#succ / #next" do
      expect(fold(:foo, :succ).value).to eq(:fop)
      expect(fold(:foo, :next).value).to eq(:fop)
    end

    it "folds Symbol#casecmp / #casecmp?" do
      expect(fold(:abc, :casecmp, [:ABD]).value).to eq(-1)
      expect(fold(:abc, :casecmp?, [:ABD]).value).to be(false)
      expect(fold(:abc, :casecmp?, [:ABC]).value).to be(true)
      # `===` is deliberately NOT folded: collapsing it on union receivers trips
      # `flow.always-truthy-condition` where literal_test_narrowing_spec.rb pins silence.
      expect(fold(:a, :===, [:a])).to be_nil
    end

    it "folds Rational arithmetic and projections" do
      expect(fold(Rational(1, 2), :+, [Rational(1, 3)]).value).to eq(Rational(5, 6))
      expect(fold(Rational(1, 2), :**, [2]).value).to eq(Rational(1, 4))
      expect(fold(Rational(1, 2), :numerator).value).to eq(1)
      expect(fold(Rational(3, 2), :to_f).value).to eq(1.5)
    end

    it "folds Complex arithmetic and projections" do
      expect(fold(Complex(1, 2), :+, [Complex(3, 4)]).value).to eq(Complex(4, 6))
      expect(fold(Complex(1, 2), :*, [Complex(3, 4)]).value).to eq(Complex(-5, 10))
      expect(fold(Complex(3, 4), :abs).value).to eq(5.0)
      expect(fold(Complex(1, 2), :conjugate).value).to eq(Complex(1, -2))
    end

    it "folds Complex#rationalize with a zero imaginary part, declines otherwise" do
      expect(fold(Complex(3, 0), :rationalize).value).to eq(Rational(3, 1))
      # A non-zero imaginary part raises RangeError at fold time.
      expect(fold(Complex(3, 1), :rationalize)).to be_nil
    end

    it "lifts Integer#digits(base) / #gcdlcm to a Tuple" do
      d = fold(255, :digits, [16])
      expect(d).to be_a(Rigor::Type::Tuple)
      expect(d.elements.map(&:value)).to eq([15, 15])

      g = fold(12, :gcdlcm, [8])
      expect(g).to be_a(Rigor::Type::Tuple)
      expect(g.elements.map(&:value)).to eq([4, 24])
    end

    it "lifts String#partition / #rpartition to a 3-slot Tuple" do
      p = fold("a-b-c", :partition, ["-"])
      expect(p).to be_a(Rigor::Type::Tuple)
      expect(p.elements.map(&:value)).to eq(["a", "-", "b-c"])

      rp = fold("a-b-c", :rpartition, ["-"])
      expect(rp.elements.map(&:value)).to eq(["a-b", "-", "c"])
    end

    it "lifts String#lines(separator) to a per-line Tuple" do
      l = fold("a\nb\n", :lines, ["\n"])
      expect(l).to be_a(Rigor::Type::Tuple)
      expect(l.elements.map(&:value)).to eq(%W[a\n b\n])
      # A non-String/Regexp separator raises TypeError at fold time.
      expect(fold("a\nb\n", :lines, [5])).to be_nil
    end

    it "folds a finite integer Range#sum (closed-form)" do
      expect(fold(1..5, :sum).value).to eq(15)
      expect(fold(1...5, :sum).value).to eq(10)
    end

    it "lifts Range#first(n) / #take(n) / #last(n) to a Tuple" do
      first = fold(1..10, :first, [3])
      expect(first).to be_a(Rigor::Type::Tuple)
      expect(first.elements.map(&:value)).to eq([1, 2, 3])

      expect(fold(1..10, :take, [3]).elements.map(&:value)).to eq([1, 2, 3])
      expect(fold(1..10, :last, [3]).elements.map(&:value)).to eq([8, 9, 10])
      # Exclusive range — the final n elements stop before `end`.
      expect(fold(1...10, :last, [3]).elements.map(&:value)).to eq([7, 8, 9])
    end

    # `(1..3).first(10**18)` is a `NoMemoryError` on the host, which would end the spec run. A count past a C long
    # raises an ordinary `RangeError` there, so it shows safely that the capped count is the one passed.
    it "asks the host for no more elements than the range holds" do
      %i[first take last min].each do |method_name|
        expect(fold(1..3, method_name, [2**70]).elements.map(&:value)).to eq([1, 2, 3])
      end
    end

    it "folds Range#first(0) to an empty Tuple and clamps n to the range size" do
      expect(fold(1..10, :first, [0]).elements).to eq([])
      # `n` larger than the range yields every element (still within cap).
      expect(fold(1..3, :first, [20]).elements.map(&:value)).to eq([1, 2, 3])
    end

    it "folds the n-arg head/tail of an empty or exclusive range as Ruby does" do
      # Ruby 4.0.5: `(5..1).first(2)` => [], `(1...10).last(2)` => [8, 9].
      expect(fold(5..1, :first, [2]).elements).to eq([])
      expect(fold(1...10, :last, [2]).elements.map(&:value)).to eq([8, 9])
    end

    it "lifts Range#min(n) / #max(n) to a Tuple (min ascending, max descending)" do
      expect(fold(1..10, :min, [3]).elements.map(&:value)).to eq([1, 2, 3])
      expect(fold(1..10, :max, [3]).elements.map(&:value)).to eq([10, 9, 8])
      # n >= size clamps to the whole range; n == 0 is the empty Tuple.
      expect(fold(1..3, :max, [9]).elements.map(&:value)).to eq([3, 2, 1])
      expect(fold(1..10, :min, [0]).elements).to eq([])
    end

    it "declines a Range head/tail projection that would exceed the materialisation cap" do
      # 50 > RANGE_TO_A_LIMIT — defer to RBS rather than materialise.
      expect(fold(1..100, :first, [50])).to be_nil
      # A tiny slice of a huge range stays cheap and folds.
      expect(fold(1..(10**9), :first, [3]).elements.map(&:value)).to eq([1, 2, 3])
    end

    it "declines a Range head/tail projection on a non-foldable argument" do
      expect(fold(1..10, :first, [-1])).to be_nil
    end

    it "folds Range#overlap? without enumerating (endless ranges too)" do
      expect(fold(1..5, :overlap?, [(3..7)]).value).to be(true)
      expect(fold(1..5, :overlap?, [(6..9)]).value).to be(false)
      expect(fold(1.., :overlap?, [(5..)]).value).to be(true)
      # A non-Range argument declines to the RBS tier.
      expect(fold(1..5, :overlap?, [3])).to be_nil
    end

    it "folds Range#count(x) with an Integer argument in O(1)" do
      expect(fold(1..3, :count, [2]).value).to eq(1)
      expect(fold(1..3, :count, [9]).value).to eq(0)
      # Exclusive end — 3 is not an element of 1...3.
      expect(fold(1...3, :count, [3]).value).to eq(0)
      # A non-Integer argument declines even though Ruby would answer 0 or 1.
      expect(fold(1..3, :count, [2.0])).to be_nil
      expect(fold(1..3, :count, ["a"])).to be_nil
    end

    it "does not fold a NaN-producing result into a Constant" do
      # 0.0 / 0.0 == NaN, which is non-reflexive under ==; the fold must decline so it never produces a Constant[NaN].
      expect(fold(0.0, :/, [0.0])).to be_nil
    end
  end

  describe "scalar / structural completeness additions (coverage uplift)" do
    it "folds Symbol#name / #id2name to Constant[String] and #intern to Constant[Symbol]" do
      expect(fold(:foo, :name).value).to eq("foo")
      expect(fold(:foo, :id2name).value).to eq("foo")
      expect(fold(:foo, :intern).value).to eq(:foo)
    end

    it "folds the Integer predicate family finite? / infinite? / nonzero?" do
      expect(fold(42, :finite?).value).to be(true)
      expect(fold(42, :infinite?).value).to be_nil
      expect(fold(42, :nonzero?).value).to eq(42)
      expect(fold(0, :nonzero?).value).to be_nil
    end

    it "folds the Integer bit-test predicates allbits? / anybits? / nobits?" do
      # 0b1010 = 10. allbits?(mask) ⇔ (self & mask) == mask.
      expect(fold(0b1010, :allbits?, [0b1000]).value).to be(true)
      expect(fold(0b1010, :allbits?, [0b0100]).value).to be(false)
      # anybits?(mask) ⇔ (self & mask) != 0.
      expect(fold(0b1010, :anybits?, [0b0010]).value).to be(true)
      expect(fold(0b1010, :anybits?, [0b0100]).value).to be(false)
      # nobits?(mask) ⇔ (self & mask) == 0.
      expect(fold(0b1010, :nobits?, [0b0101]).value).to be(true)
      expect(fold(0b1010, :nobits?, [0b0010]).value).to be(false)
    end

    it "declines the bit-test predicates on a Float receiver (no such method)" do
      # Listing them in the shared NUMERIC_BINARY set is Float-safe: the method does not exist on Float, so
      # invoke_binary rescues to nil.
      expect(fold(3.5, :allbits?, [2])).to be_nil
      expect(fold(3.5, :anybits?, [2])).to be_nil
      expect(fold(3.5, :nobits?, [2])).to be_nil
    end

    it "folds Set#& / #intersection to a Constant[Set] (the catalog flags them block-dependent)" do
      # The siblings | / - / ^ fold through the catalog; & alone was the gap.
      expect(fold(Set[1, 2, 3], :&, [Set[2, 4]]).value).to eq(Set[2])
      expect(fold(Set[1, 2, 3], :intersection, [Set[2, 4]]).value).to eq(Set[2])
    end

    it "folds Set#intersect? to a Constant boolean" do
      expect(fold(Set[1, 2, 3], :intersect?, [Set[2, 4]]).value).to be(true)
      expect(fold(Set[1, 2, 3], :intersect?, [Set[9]]).value).to be(false)
      # A non-Set argument raises ArgumentError at fold time; the invoke rescues to nil.
      expect(fold(Set[1, 2, 3], :intersect?, [5])).to be_nil
    end

    it "declines Set#& on a non-enumerable argument" do
      # Set[1,2,3] & 5 raises at fold time; invoke_binary rescues to nil.
      expect(fold(Set[1, 2, 3], :&, [5])).to be_nil
    end

    it "folds the Float predicates nonzero? / integer?" do
      expect(fold(3.14, :nonzero?).value).to eq(3.14)
      expect(fold(0.0, :nonzero?).value).to be_nil
      # Float#integer? is always false (even for 3.0), so the fold is exact.
      expect(fold(3.14, :integer?).value).to be(false)
      expect(fold(3.0, :integer?).value).to be(false)
    end

    it "lifts String#grapheme_clusters to a per-grapheme Tuple (distinct from #chars)" do
      # "e" + a combining acute accent (U+0301): one extended grapheme cluster, but two #chars. Built from codepoints so
      # the source stays ASCII and the decomposed (not precomposed) form is unambiguous.
      e_acute = [0x65, 0x301].pack("U*") # "e" + combining acute accent
      g = fold(e_acute, :grapheme_clusters)
      expect(g).to be_a(Rigor::Type::Tuple)
      expect(g.elements.map(&:value)).to eq([e_acute])
      expect(fold(e_acute, :chars).elements.size).to eq(2)
    end

    it "folds the Float rational accessors numerator / denominator" do
      # The exact rational decomposition of the float — the Float siblings of the already-folded Rational accessors.
      expect(fold(2.5, :numerator).value).to eq(5)
      expect(fold(2.5, :denominator).value).to eq(2)
      expect(fold(3.0, :numerator).value).to eq(3)
      expect(fold(3.0, :denominator).value).to eq(1)
    end

    it "keeps the non-finite Float numerator / denominator folds sound" do
      # Infinity folds to the same value Ruby returns at runtime; a NaN numerator is non-reflexive under == so the fold
      # declines.
      expect(fold(Float::INFINITY, :numerator).value).to eq(Float::INFINITY)
      expect(fold(Float::INFINITY, :denominator).value).to eq(1)
      expect(fold(Float::NAN, :numerator)).to be_nil
    end

    it "folds the Float complex-argument accessors arg / angle / phase" do
      # 0 for self >= 0, Math::PI for self < 0 — the aliases agree.
      expect(fold(2.5, :arg).value).to eq(0)
      expect(fold(2.5, :angle).value).to eq(0)
      expect(fold(2.5, :phase).value).to eq(0)
      expect(fold(-2.5, :arg).value).to eq(Math::PI)
      # A NaN receiver yields NaN, which the fold declines.
      expect(fold(Float::NAN, :arg)).to be_nil
    end

    it "folds String#shellescape (the String-receiver Shellwords.escape twin)" do
      expect(fold("foo bar", :shellescape).value).to eq("foo\\ bar")
      # Shellwords.escape("") is always the non-empty "''".
      expect(fold("", :shellescape).value).to eq("''")
    end

    it "lifts String#shellsplit to a per-token Tuple and declines on bad quotes" do
      result = fold("ls -la", :shellsplit)
      expect(result).to be_a(Rigor::Type::Tuple)
      expect(result.elements.map(&:value)).to eq(["ls", "-la"])
      # An unmatched quote raises ArgumentError at fold time → RBS tier.
      expect(fold("a 'unmatched", :shellsplit)).to be_nil
    end
  end

  # Methods unlocked by the offline numeric.yml catalog: methods whose CRuby implementation the catalog classifies as
  # `leaf` (no Ruby-level callout) or `leaf_when_numeric` (callout only on non-Numeric arg, gated upstream by the
  # literal-only fold). The hand-rolled `NUMERIC_BINARY` / `INTEGER_UNARY` sets do not cover these, so before the wiring
  # landed the fold returned nil.
  describe "catalog-driven binary fold" do
    it "folds Integer#** (power)" do
      expect(fold(2, :**, [10]).value).to eq(1024)
      expect(fold(5, :**, [3]).value).to eq(125)
    end

    it "folds Float#** (power)" do
      expect(fold(2.0, :**, [10]).value).to eq(1024.0)
    end

    it "folds bitwise & | ^ << >>" do
      expect(fold(0xff, :&, [0x0f]).value).to eq(0x0f)
      expect(fold(1, :|, [2]).value).to eq(3)
      expect(fold(0xa, :^, [0xc]).value).to eq(6)
      expect(fold(1, :<<, [3]).value).to eq(8)
      expect(fold(8, :>>, [2]).value).to eq(2)
    end

    it "folds Integer#=== (case-equality is value-equality on Integer)" do
      expect(fold(5, :===, [5]).value).to be(true)
      expect(fold(5, :===, [6]).value).to be(false)
    end

    it "folds Integer#div / #fdiv / #modulo / #remainder / #pow" do
      expect(fold(5, :div, [2]).value).to eq(2)
      expect(fold(5, :fdiv, [2]).value).to eq(2.5)
      expect(fold(5, :modulo, [2]).value).to eq(1)
      expect(fold(5, :remainder, [2]).value).to eq(1)
      expect(fold(2, :pow, [10]).value).to eq(1024)
    end
  end

  describe "STRING_BINARY fold (slice 2 additions)" do
    it "folds String#start_with?" do
      expect(fold("hello", :start_with?, ["he"]).value).to be(true)
      expect(fold("hello", :start_with?, ["x"]).value).to be(false)
    end

    it "folds String#end_with?" do
      expect(fold("hello", :end_with?, ["lo"]).value).to be(true)
      expect(fold("hello", :end_with?, ["x"]).value).to be(false)
    end

    it "folds String#include?" do
      expect(fold("hello", :include?, ["ell"]).value).to be(true)
      expect(fold("hello", :include?, ["x"]).value).to be(false)
    end

    it "folds String#delete_prefix" do
      expect(fold("hello", :delete_prefix, ["he"]).value).to eq("llo")
      expect(fold("hello", :delete_prefix, ["x"]).value).to eq("hello")
    end

    it "folds String#delete_suffix" do
      expect(fold("hello", :delete_suffix, ["lo"]).value).to eq("hel")
      expect(fold("hello", :delete_suffix, ["x"]).value).to eq("hello")
    end

    it "folds String#delete / #count / #squeeze(arg)" do
      expect(fold("aabbccdaa", :delete, ["a"]).value).to eq("bbccd")
      expect(fold("aabbccdaa", :count, ["a"]).value).to eq(4)
      expect(fold("aabbccdaa", :squeeze, ["a"]).value).to eq("abbccda")
    end
  end

  describe "String mid-priority folds (coverage uplift)" do
    it "folds String#chr / #succ / #next / #chop" do
      expect(fold("hello", :chr).value).to eq("h")
      expect(fold("az", :succ).value).to eq("ba")
      expect(fold("az", :next).value).to eq("ba")
      expect(fold("hello", :chop).value).to eq("hell")
    end

    it "folds the no-argument String#squeeze" do
      expect(fold("aaabbbcca", :squeeze).value).to eq("abca")
    end

    it "folds String#hex / #oct" do
      expect(fold("ff", :hex).value).to eq(255)
      expect(fold("0x1a", :hex).value).to eq(26)
      expect(fold("755", :oct).value).to eq(493)
    end

    it "folds String#match? against a String or Regexp argument" do
      expect(fold("hello", :match?, ["ell"]).value).to be(true)
      expect(fold("hello", :match?, ["xyz"]).value).to be(false)
      expect(fold("hello", :match?, [/l+o/]).value).to be(true)
    end

    it "folds String#index / #rindex to Integer or nil" do
      expect(fold("hello", :index, ["l"]).value).to eq(2)
      expect(fold("hello", :rindex, ["l"]).value).to eq(3)
      expect(fold("hello", :index, ["z"]).value).to be_nil
    end

    it "folds String#center / #ljust / #rjust" do
      expect(fold("hi", :center, [6]).value).to eq("  hi  ")
      expect(fold("hi", :ljust, [5]).value).to eq("hi   ")
      expect(fold("hi", :rjust, [5]).value).to eq("   hi")
    end

    it "declines String#center when the requested width would blow up" do
      expect(fold("hi", :center, [100_000])).to be_nil
    end
  end

  # #2115 — the numeric and Range twins of STRING_FOLD_BYTE_LIMIT. Folding `2 ** 100_000_000` took Ruby milliseconds,
  # but describing the folded Constant rendered it in decimal and hung the analyzer; `(1..Float::INFINITY)` folds
  # walked an endless range. A declined fold returns nil and dispatch falls through to the RBS envelope.
  describe "INTEGER_FOLD_BIT_LIMIT and RANGE_ENUMERATION_LIMIT enforcement (#2115)" do
    let(:bounds) { Rigor::Inference::MethodDispatcher::HostCallBounds }

    it "keeps the bit limit at the largest bit length whose decimal rendering fits STRING_FOLD_BYTE_LIMIT digits" do
      limit = described_class::INTEGER_FOLD_BIT_LIMIT
      expect(((2**limit) - 1).to_s.size).to be <= described_class::STRING_FOLD_BYTE_LIMIT
      expect((2**(limit + 1)).to_s.size).to be > described_class::STRING_FOLD_BYTE_LIMIT
    end

    it "folds an Integer power up to the bit limit, 2 ** 64 included" do
      expect(fold(2, :**, [64]).value).to eq(18_446_744_073_709_551_616)
      expect(fold(2, :**, [13_605]).value).to eq(2**13_605)
    end

    # A result past the limit is not dropped: the fold answers its class, so `(2 ** 20_000).even?` resolves on
    # `Integer` instead of RBS `Integer#**`'s declared `Numeric`.
    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

    it "widens an Integer result past the bit limit to Integer" do
      expect(fold(2, :**, [13_606])).to eq(nominal("Integer"))
      expect(fold(2, :**, [100_000_000])).to eq(nominal("Integer"))
      expect(fold(2**13_000, :*, [2**13_000])).to eq(nominal("Integer"))
    end

    it "widens a negative Integer power past the bit limit to Rational" do
      expect(fold(2, :**, [-13_606])).to eq(nominal("Rational"))
      expect(fold(2, :**, [-100_000_000])).to eq(nominal("Rational"))
      expect(fold(2, :**, [-3]).value).to eq(Rational(1, 8))
    end

    it "widens a Rational result whose denominator is past the bit limit to Rational" do
      expect(fold(Rational(1, 2**13_000), :*, [Rational(1, 2**13_000)])).to eq(nominal("Rational"))
      expect(fold(Rational(1, 3), :**, [100_000_000])).to eq(nominal("Rational"))
    end

    it "widens a Complex result whose real or imaginary part is past the bit limit to Complex" do
      expect(fold(Complex(2**13_000, 0), :*, [2**13_000])).to eq(nominal("Complex"))
      expect(fold(Complex(0, 2**13_000), :*, [2**13_000])).to eq(nominal("Complex"))
      expect(fold(Complex(1, 1), :**, [100_000_000])).to eq(nominal("Complex"))
    end

    it "widens a shift past the bit limit to Integer and folds one within it" do
      expect(fold(1, :<<, [100_000_000])).to eq(nominal("Integer"))
      expect(fold(1, :>>, [-100_000_000])).to eq(nominal("Integer"))
      expect(fold(1, :<<, [64]).value).to eq(2**64)
    end

    it "unions a widened result with the constants of a mixed receiver union" do
      combinator = Rigor::Type::Combinator
      receiver = combinator.union(combinator.constant_of(2**13_000), combinator.constant_of(5))
      result = described_class.try_dispatch(cc(receiver: receiver, method_name: :*,
                                               args: [combinator.constant_of(2**13_000)]))
      expect(result).to eq(combinator.union(combinator.constant_of(5 * (2**13_000)), nominal("Integer")))
    end

    it "widens a unary result past the bit limit to Integer" do
      expect(fold((2**13_606) - 1, :succ)).to eq(nominal("Integer"))
      expect(fold((2**13_606) - 2, :succ).value).to eq((2**13_606) - 1)
    end

    # The paths that do not go through the invoke helpers (`divmod`'s Tuple lift, `String#%`, the Array lifts) keep
    # declining a value past the limit: `foldable_constant_value?` carries the same bound.
    it "declines a divmod whose remainder is past the bit limit" do
      expect(fold(Rational(1, 2**13_000), :divmod, [Rational(1, 3**8_300)])).to be_nil
      expect(fold(7, :divmod, [2])).to be_a(Rigor::Type::Tuple)
    end

    # The result gate alone would also widen these, but only after computing a value `3 ** 100_000_000` takes Ruby
    # seconds to build, so the class is read from the operands.
    it "reads the class of `**` / `pow` / `<<` / `>>` from their operands before computing the result" do
      expect(bounds.numeric_blow_up_class(3, :**, 100_000_000)).to eq("Integer")
      expect(bounds.numeric_blow_up_class(3, :pow, -100_000_000)).to eq("Rational")
      expect(bounds.numeric_blow_up_class(Rational(1, 3), :**, 100_000_000)).to eq("Rational")
      expect(bounds.numeric_blow_up_class(Complex(1, 1), :**, 100_000_000)).to eq("Complex")
      expect(bounds.numeric_blow_up_class(1, :<<, 100_000_000)).to eq("Integer")
      expect(bounds.numeric_blow_up_class(1, :>>, -100_000_000)).to eq("Integer")
      expect(bounds.numeric_blow_up_class(2, :**, 64)).to be_nil
      expect(bounds.numeric_blow_up_class(2.0, :**, 100_000_000)).to be_nil
    end

    # #4212 — a regression here would hang the suite inside one C call, so the predicate is asked first and a
    # `fold` runs only where it answered.
    it "reads the class of a rounding call with a huge digit count without computing it" do
      huge = -(2**31) + 1
      %i[floor ceil round truncate].each do |method_name|
        expect(bounds.numeric_blow_up_class(42.0, method_name, huge)).to eq("Integer")
        expect(bounds.numeric_blow_up_class(42, method_name, huge)).to eq("Integer")
        expect(bounds.numeric_blow_up_class(Rational(3, 7), method_name, huge)).to eq("Integer")
        expect(bounds.numeric_blow_up_class(Rational(3, 7), method_name, -huge)).to eq("Rational")
      end
      expect(bounds.numeric_blow_up_class(42, :floor, huge.to_f)).to eq("Integer")
      expect(bounds.numeric_blow_up_class(Time.at(0), :round, -huge)).to eq("Time")
      expect(fold(42.0, :floor, [huge])).to eq(nominal("Integer"))
    end

    it "bounds a digit count at STRING_FOLD_BYTE_LIMIT" do
      expect(bounds.numeric_blow_up_class(Rational(3, 7), :round, 4096)).to be_nil
      expect(bounds.numeric_blow_up_class(Rational(3, 7), :round, 4097)).to eq("Rational")
      expect(bounds.numeric_blow_up_class(42, :ceil, -4097)).to eq("Integer")
    end

    # `NoMemoryError` is no `StandardError`, so one of these discarded the whole run's report.
    it "widens a shift or bit slice whose count is huge, however the count is spelled" do
      [1e18, Rational(10**18), Complex(10**18, 0), (10**18) + 0ri].each do |count|
        expect(bounds.numeric_blow_up_class(1, :<<, count)).to eq("Integer")
      end
      expect(bounds.numeric_blow_up_class(1, :>>, -1e18)).to eq("Integer")
      expect(bounds.numeric_blow_up_class(5, :[], 0..(10**18))).to eq("Integer")
      expect(bounds.numeric_blow_up_class(5, :[], -(10**18)..1)).to eq("Integer")
      expect(bounds.bit_slice_blow_up?(5, :[], 0, 10**18)).to be(true)
      expect(bounds.bit_slice_blow_up?(5, :[], 0, (10**18) + 0ri)).to be(true)
      expect(bounds.bit_slice_blow_up?(5, :[], -(10**18), 1)).to be(true)
      expect(fold(5, :[], [0, 13_607])).to eq(nominal("Integer"))
    end

    it "folds a shift or bit slice whose count is small" do
      expect(fold(1, :<<, [2.9]).value).to eq(4)
      expect(fold(5, :[], [0, 2]).value).to eq(1)
      expect(fold(5, :[], [0..1]).value).to eq(1)
      expect(fold(5, :[], [10**18]).value).to eq(0)
    end

    it "reads the class of a power whose exact exponent is a Rational or a Complex" do
      expect(bounds.numeric_blow_up_class(3, :**, 300_000_000r)).to eq("Rational")
      expect(bounds.numeric_blow_up_class(3, :pow, -300_000_000r)).to eq("Rational")
      expect(bounds.numeric_blow_up_class(3r, :**, 300_000_000r)).to eq("Rational")
      expect(bounds.numeric_blow_up_class(3, :**, Complex(300_000_000, 0))).to eq("Complex")
      expect(bounds.numeric_blow_up_class(3, :**, 300_000_000 + 0ri)).to eq("Complex")
      expect(bounds.numeric_blow_up_class(3, :**, Complex(300_000_000, 0.0))).to be_nil
      expect(bounds.numeric_blow_up_class(Complex(1, 1), :**, 300_000_000r)).to eq("Complex")
      expect(bounds.numeric_blow_up_class(3, :**, 600_000_001/2r)).to be_nil
      expect(fold(3, :**, [3r]).value).to eq(27r)
    end

    it "folds a rounding call whose digit count is within the limit, or costs the host nothing" do
      expect(fold(42.0, :floor, [-1]).value).to eq(40)
      expect(fold(42, :ceil, [-1]).value).to eq(50)
      expect(fold(Rational(3, 7), :round, [2]).value).to eq(Rational(43, 100))
      expect(fold(1.5, :floor, [100_000]).value).to eq(1.5)
      expect(fold(42, :floor, [100_000]).value).to eq(42)
    end

    it "declines a Range method that walks more than RANGE_ENUMERATION_LIMIT elements" do
      expect(fold(1..1024, :to_set).value.size).to eq(1024)
      expect(fold(1..1025, :to_set)).to be_nil
      expect(fold(1..Float::INFINITY, :to_set)).to be_nil
      expect(fold("a".."zzz", :include?, ["b"])).to be_nil
      expect(fold("a".."e", :include?, ["c"]).value).to be(true)
    end

    it "keeps folding the endpoint-only Range methods past the enumeration limit" do
      expect(fold(1..Float::INFINITY, :include?, [5]).value).to be(true)
      expect(fold(1..Float::INFINITY, :size).value).to eq(Float::INFINITY)
      expect(fold("a".."zzzzz", :cover?, ["b"]).value).to be(true)
      expect(fold(Time.at(0)..Time.at(10), :include?, [Time.at(5)]).value).to be(true)
      expect(fold(nil..5, :include?, [3]).value).to be(true)
    end

    it "folds the Integer-endpoint Range unary family without materialising the range" do
      expect_any_instance_of(Range).not_to receive(:to_a) # rubocop:disable RSpec/AnyInstance
      expect(fold(1..1_000_000_000, :first).value).to eq(1)
      expect(fold(1...1_000_000_000, :max).value).to eq(999_999_999)
      expect(fold(1..1_000_000_000, :count).value).to eq(1_000_000_000)
      expect(fold(1..1_000_000_000, :to_a)).to be_nil
      expect(fold(1..1_000_000_000, :minmax)).to eq(
        Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of(1),
                                         Rigor::Type::Combinator.constant_of(1_000_000_000))
      )
    end

    it "widens a Range#sum past the bit limit to Integer" do
      expect(fold(1..(2**13_605), :sum)).to eq(nominal("Integer"))
      expect(fold(1..10, :sum).value).to eq(55)
    end
  end

  describe "Date and Time results the host cannot copy or format (#4195, #4208)" do
    let(:date) { Date.new(2004, 9, 19) }
    let(:bounds) { Rigor::Inference::MethodDispatcher::HostCallBounds }

    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

    # An unguarded call aborts the spec process, so the predicate alone is asked about a format that would. The
    # wiring is pinned by one the host answers literally: `z` takes no width after a colon.
    it "does not run a format with a field width past the limit" do
      abort_format = "%99Y%924Y%1024Y%2048Y%4096Y%8192Y%16384Y%32768Y%Y"
      [date, DateTime.new(2004), Time.utc(2004)].each do |receiver|
        [abort_format, "%-32768Y", "%032768Y", "%:32768z", "%E32768Y", "%%%32768Y", "\xFF%32768Y",
         "%1%%32768Y", "%-%%32768Y", "%4097Y",
         "%_32768Y", "%^32768Y", "%#32768Y"].each do |format|
          expect(bounds.temporal_format_blow_up?(receiver, :strftime, format)).to be(true)
        end
      end
      expect(fold(date, :strftime, ["%:32768z"])).to be_nil
    end

    it "folds a format whose digits are no wide field" do
      expect(fold(date, :strftime, ["%Y-%m-%d"]).value).to eq("2004-09-19")
      expect(fold(date, :strftime, ["%6Y 99999 100% 20040919"]).value).to eq("002004 99999 100% 20040919")
      expect(bounds.temporal_format_blow_up?(date, :strftime, "%4096Y")).to be(false)
      expect(fold(Time.utc(2004), :strftime, ["%10Y"]).value).to eq("0000002004")
    end

    it "does not run a formatter asked for more fractional digits than the limit" do
      %i[iso8601 xmlschema rfc3339 jisx0301].each do |method_name|
        expect(bounds.temporal_format_blow_up?(DateTime.new(2004), method_name, 4097)).to be(true)
        expect(bounds.temporal_format_blow_up?(DateTime.new(2004), method_name, 4096)).to be(false)
      end
      expect(bounds.temporal_format_blow_up?(Time.utc(2004), :xmlschema, 100_000)).to be(true)
      expect(fold(DateTime.new(2004), :iso8601, [2]).value).to eq("2004-01-01T00:00:00.00+00:00")
    end

    it "widens a Date with a fractional day to Date" do
      expect(fold(date, :+, [Rational(1, 2)])).to eq(nominal("Date"))
      expect(fold(date, :-, [0.5])).to eq(nominal("Date"))
      expect(fold(date, :+, [1]).value).to eq(Date.new(2004, 9, 20))
      expect(described_class.foldable_constant_value?(DateTime.new(2004, 1, 1, 12))).to be(true)
    end

    it "keeps the fractional member of a union argument as Date" do
      combinator = Rigor::Type::Combinator
      argument = combinator.union(combinator.constant_of(1), combinator.constant_of(Rational(1, 2)))
      result = described_class.try_dispatch(cc(receiver: combinator.constant_of(date), method_name: :+,
                                               args: [argument]))
      expect(result).to eq(combinator.union(combinator.constant_of(Date.new(2004, 9, 20)), nominal("Date")))
    end

    it "widens a Date whose year is too long to render to Date" do
      expect(fold(date, :+, [10**4_000])).to eq(nominal("Date"))
      expect(fold(date, :+, [10**40]).value).to eq(date + (10**40))
      expect(described_class.foldable_constant_value?(Date.new((2**3_000) - 1, 1, 1))).to be(true)
      expect(described_class.foldable_constant_value?(Date.new(2**3_000, 1, 1))).to be(false)
    end
  end

  # STRING_FOLD_BYTE_LIMIT (4096) keeps a literal-string fold from materialising an unbounded result in the analyzer.
  # The three guarded paths are `*` by a count (count > limit), `*` by bytesize (receiver.bytesize * count > limit), and
  # `+` concat (left.bytesize + right.bytesize > limit). A declined fold returns nil so dispatch falls through to the
  # RBS `String` envelope — the value is still typed, just not as a literal.
  describe "STRING_FOLD_BYTE_LIMIT enforcement" do
    it "folds a small String#* within the byte budget" do
      type = fold("x", :*, [10])
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq("x" * 10)
    end

    it "declines String#* when the repeat count alone exceeds the limit" do
      expect(fold("x", :*, [5000])).to be_nil
    end

    it "declines String#* when bytesize * count exceeds the limit" do
      # 100-byte receiver * 50 = 5000 bytes > 4096, even though the count (50) is itself under the limit.
      expect(fold("y" * 100, :*, [50])).to be_nil
    end

    it "folds String#+ within the byte budget" do
      type = fold("a", :+, ["b"])
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq("ab")
    end

    it "declines String#+ when the concatenated bytesize exceeds the limit" do
      big = "x" * 3000
      expect(fold(big, :+, [big])).to be_nil
    end
  end

  # #2125 — every String-producing fold is capped at STRING_FOLD_BYTE_LIMIT, not only `*` and `+`. A result past it
  # declines (the next tier answers `literal-string` or RBS `String`), and the operands that would build a huge string
  # (a format width or precision, a pad width or repeat count, a `sub` / `gsub` replacement) are read before the
  # call. Each row's Ruby witness shows the real result really is past the limit, or within it for the controls.
  describe "String result cap (#2125)" do
    let(:limit) { described_class::STRING_FOLD_BYTE_LIMIT }

    def fold_types(receiver, method_name, args)
      described_class.try_dispatch(cc(receiver: receiver, method_name: method_name, args: args))
    end

    def constant_of(value) = Rigor::Type::Combinator.constant_of(value)
    def union_of(*values) = Rigor::Type::Combinator.union(*values.map { |v| constant_of(v) })
    # The Ruby witness, through a variable template so the literal is not folded away.
    def ruby_format(template, *) = format(template, *)

    # Wall-clock seconds and malloc'd bytes, with GC off so a string built and dropped inside the block still counts.
    def cost
      GC.start
      GC.disable
      bytes_before = GC.stat(:malloc_increase_bytes)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      [Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, GC.stat(:malloc_increase_bytes) - bytes_before]
    ensure
      GC.enable
    end

    it "declines String#% past the limit by width, precision or a `*` argument" do
      expect(ruby_format("%05000d", 1).bytesize).to be > limit
      expect(fold("%05000d", :%, [1])).to be_nil
      expect(ruby_format("%.5000f", 1.0).bytesize).to be > limit
      expect(fold("%.5000f", :%, [1.0])).to be_nil
      expect(ruby_format("%-5000s", "x").bytesize).to be > limit
      expect(fold("%-5000s", :%, ["x"])).to be_nil
      expect(ruby_format("%*d", 5000, 1).bytesize).to be > limit
      star = Rigor::Type::Combinator.tuple_of(constant_of(5000), constant_of(1))
      expect(fold_types(constant_of("%*d"), :%, [star])).to be_nil
    end

    it "keeps folding String#% within the limit, a `%%` escape included" do
      expect(fold("%05d", :%, [42]).value).to eq("00042")
      expect(fold("%.3f", :%, [1.0]).value).to eq("1.000")
      star = Rigor::Type::Combinator.tuple_of(constant_of(5), constant_of(1))
      expect(fold_types(constant_of("%*d"), :%, [star]).value).to eq("    1")
      expect(format("%%5000d %s", "x")).to eq("%5000d x")
      expect(fold("%%5000d %s", :%, ["x"]).value).to eq("%5000d x")
    end

    it "reads a format width before building the string, in bounded time and memory" do
      seconds, bytes = cost { expect(fold("%0200000000d", :%, [1])).to be_nil }
      expect(seconds).to be < 0.5
      expect(bytes).to be < 1_000_000
      tuple = Rigor::Type::Combinator.tuple_of(constant_of(200_000_000), constant_of(1))
      seconds, bytes = cost { expect(fold_types(constant_of("%0*d"), :%, [tuple])).to be_nil }
      expect(seconds).to be < 0.5
      expect(bytes).to be < 1_000_000
    end

    it "declines a padded center / ljust / rjust past the limit, and folds one within it" do
      expect("x".ljust(5000, "ab").bytesize).to be > limit
      expect(fold("x", :ljust, [5000, "ab"])).to be_nil
      expect(fold("x", :center, [5000, "ab"])).to be_nil
      expect(fold("x", :rjust, [5000, "ab"])).to be_nil
      expect(fold("x", :ljust, [5, "ab"]).value).to eq("xabab")
      seconds, bytes = cost { expect(fold("x", :ljust, [200_000_000, "ab"])).to be_nil }
      expect(seconds).to be < 0.5
      expect(bytes).to be < 1_000_000
    end

    it "declines a sub / gsub whose replacement can grow the string past the limit" do
      expect(("a" * 3000).gsub("a", "bb").bytesize).to be > limit
      expect(fold("a" * 3000, :gsub, %w[a bb])).to be_nil
      expect(("a" * 3000).gsub(/a|b/, "\\0\\0").bytesize).to be > limit
      expect(fold("a" * 3000, :gsub, [/a|b/, "\\0\\0"])).to be_nil
      expect(("a" * 3000).sub("a", "b" * 3000).bytesize).to be > limit
      expect(fold("a" * 3000, :sub, ["a", "b" * 3000])).to be_nil
      seconds, bytes = cost { expect(fold("a" * 3000, :gsub, ["a", "b" * 100_000])).to be_nil }
      expect(seconds).to be < 0.5
      expect(bytes).to be < 1_000_000
      expect(fold("hello", :gsub, %w[l L]).value).to eq("heLLo")
      expect(fold("hello", :sub, [/l/, "<\\0>"]).value).to eq("he<l>lo")
    end

    # The bound counts `gsub`'s possible match at every position and the end, and each backslash in the replacement
    # as a back-reference that may copy the whole receiver.
    it "bounds a substitution by its match count and its back-references" do
      expect(("a" * 100).gsub("", "x" * 40).bytesize).to be > limit
      expect(described_class.string_substitution_blow_up?("a" * 100, :gsub, "x" * 40)).to be(true)
      expect(described_class.string_substitution_blow_up?("a" * 100, :sub, "x" * 40)).to be(false)
      expect(("ab" * 50).sub(/.+/, "\\0" * 50).bytesize).to be > limit
      expect(described_class.string_substitution_blow_up?("ab" * 50, :sub, "\\0" * 50)).to be(true)
      expect(described_class.string_substitution_blow_up?("ab" * 50, :sub, "x0" * 50)).to be(false)
    end

    # Ruby converts a Float or Rational count or width with NUM2LONG (`"x" * 2.9` is "xx"), so it builds the string.
    it "reads a Float or Rational count or width before building the string" do
      expect(["x" * 2.9, "x" * 3r, "x".ljust(3.7), ruby_format("%*d", 3.5, 1)]).to eq(["xx", "xxx", "x  ", "  1"])
      [
        -> { fold("x", :*, [200_000_000.0]) },
        -> { fold("x", :*, [200_000_000r]) },
        -> { fold("x", :ljust, [200_000_000.0]) },
        -> { fold("x", :rjust, [200_000_000r, "ab"]) },
        -> { fold_types(constant_of("%*d"), :%, [Rigor::Type::Combinator.tuple_of(constant_of(2e8), constant_of(1))]) },
        -> { fold("x", :*, [Complex(200_000_000, 0)]) },
        -> { fold("x", :*, [Complex(200_000_000r, 0)]) },
        -> { fold("x", :ljust, [Complex(200_000_000.0, 0)]) },
        -> { fold("x", :center, [Complex(200_000_000, 0), "ab"]) },
        -> { fold_types(constant_of("%*d"), :%, [Rigor::Type::Combinator.tuple_of(constant_of(Complex(2e8, 0)), constant_of(1))]) }
      ].each do |call|
        seconds, bytes = cost { expect(call.call).to be_nil }
        expect(seconds).to be < 0.5
        expect(bytes).to be < 1_000_000
      end
      expect(fold("x", :*, [3.0]).value).to eq("xxx")
      expect(["x" * Complex(3, 0), "x" * Complex(3.5, 0)]).to eq(%w[xxx xxx])
      expect(fold("x", :*, [Complex(3, 0)]).value).to eq("xxx")
      expect { "x" * Complex(3, 0.0) }.to raise_error(RangeError)
      expect(fold("x", :*, [Complex(3, 0.0)])).to be_nil
      # An inexact-zero imaginary part raises before any string is built, so that member is skipped, not oversized.
      expect { "x" * Complex(200_000_000, 0.0) }.to raise_error(RangeError)
      expect(fold_types(constant_of("x"), :*, [union_of(2, Complex(200_000_000, 0.0))])).to eq(constant_of("xx"))
      expect(fold("x", :*, [Float::INFINITY])).to be_nil
    end

    # A negative count raises, so that member is skipped as any raising one is; the rest of the union still folds.
    it "skips a negative repeat count and folds the other members" do
      expect { "x" * -1 }.to raise_error(ArgumentError)
      expect(fold_types(constant_of("x"), :*, [union_of(2, -1)])).to eq(constant_of("xx"))
    end

    it "declines Integer#to_s(base) past the limit" do
      expect((2**13_000).to_s(2).bytesize).to be > limit
      expect(fold(2**13_000, :to_s, [2])).to be_nil
      expect(fold_types(union_of(2**13_000, 255), :to_s, [constant_of(2)])).to be_nil
      expect(fold(255, :to_s, [2]).value).to eq("11111111")
      expect(fold(2**13_000, :to_s, [36]).value).to eq((2**13_000).to_s(36))
    end

    # No operand precheck covers these: the result is built (at a few times the receiver's size) and the result gate
    # drops it.
    it "declines a result past the limit that no operand precheck sees" do
      expect(("a" * 3000).tr("a", "あ").bytesize).to be > limit
      expect(fold("a" * 3000, :tr, %w[a あ])).to be_nil
      expect(fold("a" * 1000, :tr, %w[a あ]).value).to eq("あ" * 1000)
      expect(("\x01" * 3000).dump.bytesize).to be > limit
      expect(fold("\x01" * 3000, :dump)).to be_nil
      expect(described_class.foldable_constant_value?("x" * (limit + 1))).to be(false)
      expect(described_class.foldable_constant_value?("x" * limit)).to be(true)
    end

    # Skipping only the oversized member would answer the others: `(c ? "a" : big) * 2` read `"aa"`.
    it "declines the whole union fold when one member is past the limit" do
      expect(fold_types(union_of("a", "b" * 3000), :*, [constant_of(2)])).to be_nil
      expect(fold_types(union_of("hi", "ho"), :ljust, [union_of(3, 100_000)])).to be_nil
      expect(fold_types(union_of("%05d", "%05000d"), :%, [constant_of(1)])).to be_nil
      expect(fold_types(union_of("a" * 3000, "b"), :tr, [constant_of("ab"), constant_of("あ")])).to be_nil
      expect(("b" * limit).upcase.bytesize).to eq(limit)
      expect(fold_types(union_of("a", "b" * limit), :upcase, [])).to be_nil
      expect(fold_types(union_of("a", "b"), :*, [constant_of(2)])).to eq(union_of("aa", "bb"))
    end
  end

  # Union[Constant…] folding. Each Constant in a union represents a possible runtime value; a binary op over two unions
  # is the cartesian fold, deduplicated. Bounded by the input/output cardinality caps so an analyzer-side blowup is not
  # possible.
  # Issue #1513 — the possible results of a fold are deduplicated by value, sign of zero included.
  describe "signed-zero results (#1513)" do
    it "keeps 0.0 and -0.0 as two possible results" do
      expect([0.0 * 1.0, -0.0 * 1.0].map(&:to_s)).to eq(%w[0.0 -0.0])
      receiver = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(0.0),
                                               Rigor::Type::Combinator.constant_of(-0.0))
      result = described_class.try_dispatch(cc(receiver: receiver, method_name: :*,
                                               args: [Rigor::Type::Combinator.constant_of(1.0)]))
      expect(result.members.map { |m| m.value.to_s }).to contain_exactly("0.0", "-0.0")
    end

    it "keeps Complex results that differ only in the sign of a zero part" do
      expect([Complex(0.0, 1) * 1, Complex(-0.0, 1) * 1].map(&:to_s)).to eq(["0.0+1i", "-0.0+1i"])
      receiver = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(Complex(0.0, 1)),
                                               Rigor::Type::Combinator.constant_of(Complex(-0.0, 1)))
      result = described_class.try_dispatch(cc(receiver: receiver, method_name: :*,
                                               args: [Rigor::Type::Combinator.constant_of(1)]))
      expect(result.members.map { |m| m.value.to_s }).to contain_exactly("0.0+1i", "-0.0+1i")
    end
  end

  describe "union fold" do
    def constant_union(*values)
      Rigor::Type::Combinator.union(
        *values.map { |v| Rigor::Type::Combinator.constant_of(v) }
      )
    end

    def fold_types(receiver, method_name, args = [])
      described_class.try_dispatch(cc(
                                     receiver: receiver,
                                     method_name: method_name,
                                     args: args
                                   ))
    end

    it "folds Constant[1] + Union[2, 3] to Union[3, 4]" do
      type = fold_types(
        Rigor::Type::Combinator.constant_of(1),
        :+,
        [constant_union(2, 3)]
      )
      values = type.members.map(&:value).sort
      expect(values).to eq([3, 4])
    end

    it "folds Union[1, 2] + Union[3, 4] and dedupes 5 (= 1+4 = 2+3)" do
      type = fold_types(
        constant_union(1, 2),
        :+,
        [constant_union(3, 4)]
      )
      values = type.members.map(&:value).sort
      expect(values).to eq([4, 5, 6])
    end

    it "folds Union[1, 2, 3] + Union[2, 4, 6] (the user-spec example)" do
      type = fold_types(
        constant_union(1, 2, 3),
        :+,
        [constant_union(2, 4, 6)]
      )
      values = type.members.map(&:value).sort
      expect(values).to eq([3, 4, 5, 6, 7, 8, 9])
    end

    it "collapses to a single Constant when the cartesian fold has a single result" do
      # `Union[1, 2] * Constant[0]` — every product is 0.
      type = fold_types(
        constant_union(1, 2),
        :*,
        [Rigor::Type::Combinator.constant_of(0)]
      )
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(0)
    end

    it "drops always-raising pairs and keeps the safe ones" do
      # `Union[5, 7] / Union[0, 2]` — the (·, 0) pairs are division-by-zero (caught by safe?), so only 5/2=2 and 7/2=3
      # reach the result. The fold returns the survivors.
      type = fold_types(
        constant_union(5, 7),
        :/,
        [constant_union(0, 2)]
      )
      values = type.members.map(&:value).sort
      expect(values).to eq([2, 3])
    end

    it "returns nil when every pair is unsafe" do
      type = fold_types(
        constant_union(5, 7),
        :/,
        [Rigor::Type::Combinator.constant_of(0)]
      )
      expect(type).to be_nil
    end

    it "returns nil when input cartesian exceeds UNION_FOLD_INPUT_LIMIT" do
      # 6 × 6 = 36 inputs > 32 cap.
      receiver = constant_union(*(1..6).to_a)
      arg = constant_union(*(10..15).to_a)
      expect(fold_types(receiver, :+, [arg])).to be_nil
    end

    it "widens to IntegerRange when output cardinality exceeds UNION_FOLD_OUTPUT_LIMIT" do
      # 5 × 5 = 25 inputs (under input cap), `:+` over disjoint ranges produces 25 distinct sums (>8). The graceful
      # escape valve is to return the bounding `IntegerRange[min..max]` rather than `nil`.
      receiver = constant_union(1, 2, 3, 4, 5)
      arg = constant_union(10, 20, 30, 40, 50)
      type = fold_types(receiver, :+, [arg])
      expect(type).to be_a(Rigor::Type::IntegerRange)
      expect(type.min).to eq(11)
      expect(type.max).to eq(55)
    end

    it "narrows to Union[true, false] via comparisons regardless of input width" do
      # `Union[1, 2, 3] < 2` — outputs only true/false; the output cap is 8 so this comfortably folds.
      type = fold_types(
        constant_union(1, 2, 3),
        :<,
        [Rigor::Type::Combinator.constant_of(2)]
      )
      values = type.members.map(&:value).sort_by { |v| v ? 1 : 0 }
      expect(values).to eq([false, true])
    end

    it "folds unary methods over a Union receiver" do
      type = fold_types(constant_union(1, 2, 3, 4), :odd?)
      values = type.members.map(&:value).sort_by { |v| v ? 1 : 0 }
      expect(values).to eq([false, true])
    end

    it "passes single-Constant fold through unchanged (no Union wrapping)" do
      # The Union path must not regress the simple case.
      type = fold_types(
        Rigor::Type::Combinator.constant_of(1),
        :+,
        [Rigor::Type::Combinator.constant_of(2)]
      )
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(3)
    end

    it "returns nil when a Union member is not a Constant" do
      # `Union[Constant[1], Nominal[Integer]]` is not a pure-constant union.
      receiver = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.nominal_of("Integer")
      )
      expect(fold_types(receiver, :+, [Rigor::Type::Combinator.constant_of(2)])).to be_nil
    end
  end

  # IntegerRange (positive-int, non-negative-int, Integer[a..b], …) folding. Compare to PHPStan's `int<min, max>`
  # family. The carrier never widens beyond what the inputs imply, so `Integer[5..10] + Integer[1..2]` is exactly
  # `Integer[6..12]` rather than the looser `Nominal[Integer]`.
  describe "integer range fold" do
    def positive_int = Rigor::Type::Combinator.positive_int
    def non_negative_int = Rigor::Type::Combinator.non_negative_int
    def negative_int = Rigor::Type::Combinator.negative_int
    def universal_int = Rigor::Type::Combinator.universal_int
    def constant_of(value) = Rigor::Type::Combinator.constant_of(value)
    def integer_range(low, high) = Rigor::Type::Combinator.integer_range(low, high)

    def constant_union(*values)
      Rigor::Type::Combinator.union(*values.map { |v| constant_of(v) })
    end

    def fold_types(receiver, method_name, args = [])
      described_class.try_dispatch(cc(
                                     receiver: receiver, method_name: method_name, args: args
                                   ))
    end

    describe "binary arithmetic" do
      it "adds two finite ranges by summing endpoints" do
        type = fold_types(integer_range(5, 10), :+, [integer_range(1, 2)])
        expect(type).to eq(integer_range(6, 12))
      end

      it "subtracts ranges by reflecting the right endpoints" do
        type = fold_types(integer_range(5, 10), :-, [integer_range(1, 2)])
        expect(type).to eq(integer_range(3, 9))
      end

      it "promotes a Constant to a single-point range when added to a range" do
        type = fold_types(positive_int, :+, [constant_of(3)])
        expect(type).to eq(integer_range(4, Rigor::Type::IntegerRange::POS_INFINITY))
      end

      it "promotes the receiver Constant when added to a range" do
        type = fold_types(constant_of(10), :-, [non_negative_int])
        # 10 - [0..+∞] = [-∞..10]
        expect(type).to eq(integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 10))
      end

      it "folds a Union mixing Constant<Integer> and IntegerRange members via the bounding interval" do
        # `1 | Integer[1..6]` (e.g. an accumulator's running fixpoint assumption) reduces to the bounding
        # interval Integer[1..6] rather than bailing to Dynamic — `numeric_set_of`'s union_integer_bounds path.
        mixed = Rigor::Type::Combinator.union(constant_of(1), integer_range(1, 6))
        type = fold_types(mixed, :+, [constant_of(1)])
        expect(type).to eq(integer_range(2, 7))
      end
    end

    describe "binary comparison" do
      it "is always-true when ranges are entirely ordered" do
        # Integer[1..5] < Integer[6..10] → all true
        expect(
          fold_types(integer_range(1, 5), :<, [integer_range(6, 10)])
        ).to eq(constant_of(true))
      end

      it "is always-false when ranges are reversed" do
        expect(
          fold_types(integer_range(6, 10), :<, [integer_range(1, 5)])
        ).to eq(constant_of(false))
      end

      it "produces Union[true, false] on overlap" do
        type = fold_types(integer_range(1, 5), :<, [integer_range(3, 7)])
        expect(type).to be_a(Rigor::Type::Union)
        expect(type.members.map(&:value).sort_by { |v| v ? 1 : 0 }).to eq([false, true])
      end

      it "compares positive-int < 0 as always-false" do
        expect(fold_types(positive_int, :<, [constant_of(0)])).to eq(constant_of(false))
        expect(fold_types(positive_int, :>, [constant_of(0)])).to eq(constant_of(true))
      end

      it "compares non-negative-int >= 0 as always-true" do
        expect(fold_types(non_negative_int, :>=, [constant_of(0)])).to eq(constant_of(true))
      end
    end

    describe "unary predicates" do
      it "negative_int.negative? is always-true" do
        expect(fold_types(negative_int, :negative?)).to eq(constant_of(true))
        expect(fold_types(negative_int, :positive?)).to eq(constant_of(false))
        expect(fold_types(negative_int, :zero?)).to eq(constant_of(false))
      end

      it "positive_int.positive? is always-true and zero? always-false" do
        expect(fold_types(positive_int, :positive?)).to eq(constant_of(true))
        expect(fold_types(positive_int, :zero?)).to eq(constant_of(false))
      end

      it "non-negative-int .zero? collapses to Union[true, false]" do
        type = fold_types(non_negative_int, :zero?)
        expect(type).to be_a(Rigor::Type::Union)
        expect(type.members.map(&:value).sort_by { |v| v ? 1 : 0 }).to eq([false, true])
      end
    end

    describe "to_i / to_int identity on IntegerRange" do
      it "positive-int.to_i → positive-int (identity)" do
        expect(fold_types(positive_int, :to_i)).to eq(positive_int)
      end

      it "non-negative-int.to_i → non-negative-int" do
        expect(fold_types(non_negative_int, :to_i)).to eq(non_negative_int)
      end

      it "positive-int.to_int → positive-int" do
        expect(fold_types(positive_int, :to_int)).to eq(positive_int)
      end

      it "Integer[3..7].to_i → Integer[3..7] (finite range preserved)" do
        r = integer_range(3, 7)
        expect(fold_types(r, :to_i)).to eq(r)
      end
    end

    describe "unary shifts and abs" do
      it "succ shifts the range by +1" do
        expect(fold_types(integer_range(1, 5), :succ)).to eq(integer_range(2, 6))
      end

      it "pred shifts by -1" do
        expect(fold_types(integer_range(1, 5), :pred)).to eq(integer_range(0, 4))
      end

      it "abs of a non-negative range is the range itself" do
        expect(fold_types(non_negative_int, :abs)).to eq(non_negative_int)
      end

      it "abs of a strictly-negative range reflects to non-negative" do
        expect(fold_types(integer_range(-10, -3), :abs)).to eq(integer_range(3, 10))
      end

      it "abs of a range straddling zero produces 0..max(|min|, |max|)" do
        expect(fold_types(integer_range(-3, 5), :abs)).to eq(integer_range(0, 5))
        expect(fold_types(integer_range(-7, 5), :abs)).to eq(integer_range(0, 7))
      end

      it "-@ negates the range" do
        expect(fold_types(integer_range(1, 5), :-@)).to eq(integer_range(-5, -1))
      end
    end

    describe "binary multiplication" do
      it "multiplies two finite ranges via 4-corner min/max" do
        # Integer[-2..3] * Integer[1..4] → corners {-2, -8, 3, 12} → Integer[-8..12]
        type = fold_types(integer_range(-2, 3), :*, [integer_range(1, 4)])
        expect(type).to eq(integer_range(-8, 12))
      end

      it "preserves sign for two non-negative ranges" do
        type = fold_types(integer_range(2, 5), :*, [integer_range(3, 7)])
        expect(type).to eq(integer_range(6, 35))
      end

      it "treats 0 × +∞ as 0 (algebraic, not Float arithmetic)" do
        # non_negative_int × Constant[0] = exactly Constant[0] because 0 × anything is 0 even at the +∞ endpoint.
        type = fold_types(non_negative_int, :*, [constant_of(0)])
        expect(type).to eq(constant_of(0))
      end

      it "extends to +∞ when a positive endpoint hits +∞" do
        # positive_int × Integer[2..3] → Integer[2..]
        type = fold_types(positive_int, :*, [integer_range(2, 3)])
        expect(type).to eq(integer_range(2, Rigor::Type::IntegerRange::POS_INFINITY))
      end
    end

    describe "binary integer division" do
      it "divides two non-zero ranges via corner quotients" do
        # Integer[10..20] / Integer[2..5] → corners {2, 5, 4, 10} → Integer[2..10]
        type = fold_types(integer_range(10, 20), :/, [integer_range(2, 5)])
        expect(type).to eq(integer_range(2, 10))
      end

      it "bails when the divisor range covers 0" do
        expect(fold_types(positive_int, :/, [integer_range(-1, 1)])).to be_nil
        expect(fold_types(positive_int, :/, [non_negative_int])).to be_nil
      end

      it "narrows positive_int / Constant[2] to non_negative_int" do
        # 1/2 = 0, ∞/2 = ∞ → Integer[0..] = non-negative-int
        type = fold_types(positive_int, :/, [constant_of(2)])
        expect(type).to eq(non_negative_int)
      end
    end

    describe "binary modulo" do
      it "narrows `range % positive Constant` to Integer[0..n-1]" do
        type = fold_types(integer_range(-100, 100), :%, [constant_of(5)])
        expect(type).to eq(integer_range(0, 4))
      end

      it "narrows `range % negative Constant` to Integer[n+1..0]" do
        type = fold_types(integer_range(-100, 100), :%, [constant_of(-3)])
        expect(type).to eq(integer_range(-2, 0))
      end

      it "bails on divisor 0" do
        expect(fold_types(integer_range(-3, 3), :%, [constant_of(0)])).to be_nil
      end

      it "bails on non-point divisor (conservative)" do
        expect(fold_types(positive_int, :%, [integer_range(2, 5)])).to be_nil
      end
    end

    # Signed-infinity edges: arithmetic where one or both endpoints are ±∞. The corner computations (with safe_mul's `0
    # × ∞ = 0`) must produce algebraically correct bounded/half-bounded results rather than NaN-corrupted ranges.
    describe "signed-infinity arithmetic edges" do
      it "negative-int * positive-int is negative-int" do
        # (-∞, -1] × [1, +∞): max corner is (-1)(1) = -1, min is -∞.
        expect(fold_types(negative_int, :*, [positive_int])).to eq(negative_int)
      end

      it "negative-int * negative-int is positive-int" do
        # (-∞, -1] × (-∞, -1]: all products positive, min (-1)(-1)=1.
        expect(fold_types(negative_int, :*, [negative_int])).to eq(positive_int)
      end

      it "negative-int + positive-int widens to the universal int (mixed infinities)" do
        # (-∞, -1] + [1, +∞) = (-∞, +∞).
        expect(fold_types(negative_int, :+, [positive_int])).to eq(universal_int)
      end

      it "negative-int / positive-int is the non-positive int (-∞, 0]" do
        # -∞ / 1 = -∞; -1 / +∞ rounds toward 0.
        expect(fold_types(negative_int, :/, [positive_int]))
          .to eq(integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 0))
      end
    end

    describe "even?/odd? precision" do
      it "is exact on a single-point range" do
        expect(fold_types(integer_range(4, 4), :even?)).to eq(constant_of(true))
        expect(fold_types(integer_range(4, 4), :odd?)).to eq(constant_of(false))
        expect(fold_types(integer_range(7, 7), :odd?)).to eq(constant_of(true))
      end

      it "produces Union[true, false] on any range with cardinality >= 2" do
        type = fold_types(integer_range(1, 2), :even?)
        expect(type).to be_a(Rigor::Type::Union)
        expect(type.members.map(&:value).sort_by { |v| v ? 1 : 0 }).to eq([false, true])
      end

      it "produces Union[true, false] for unbounded ranges" do
        type = fold_types(positive_int, :odd?)
        expect(type).to be_a(Rigor::Type::Union)
      end
    end

    describe "bit_length" do
      it "narrows finite ranges to Integer[0..max_bit_length]" do
        # 0..255 → bit_length 0..8
        type = fold_types(integer_range(0, 255), :bit_length)
        expect(type).to eq(integer_range(0, 8))
      end

      it "considers magnitude on the negative side" do
        # Integer[-256..100] → max bit_length is bit_length(256)=9 (for negatives, bit_length(-256)=8;
        # but we use [|min|, |max|].max .bit_length per Ruby semantics here,
        # which gives max(bit_length(-256), bit_length(100)) = max(8, 7) = 8.
        type = fold_types(integer_range(-256, 100), :bit_length)
        expect(type.min).to eq(0)
        expect(type.max).to eq([-256.bit_length, 100.bit_length].max)
      end

      it "widens to non_negative_int for unbounded ranges" do
        expect(fold_types(positive_int, :bit_length)).to eq(non_negative_int)
      end
    end

    describe "divmod (Tuple-shaped result)" do
      it "folds 5.divmod(3) to Tuple[Constant[1], Constant[2]]" do
        type = fold_types(constant_of(5), :divmod, [constant_of(3)])
        expect(type).to be_a(Rigor::Type::Tuple)
        expect(type.elements.size).to eq(2)
        expect(type.elements[0]).to eq(constant_of(1))
        expect(type.elements[1]).to eq(constant_of(2))
      end

      it "uses Ruby's floor-division semantics for negatives" do
        # (-7).divmod(3) is [-3, 2] in Ruby (floor toward −∞), not [-2, -1].
        type = fold_types(constant_of(-7), :divmod, [constant_of(3)])
        expect(type.elements[0]).to eq(constant_of(-3))
        expect(type.elements[1]).to eq(constant_of(2))
      end

      it "handles negative divisor" do
        # 7.divmod(-3) → [-3, -2]
        type = fold_types(constant_of(7), :divmod, [constant_of(-3)])
        expect(type.elements[0]).to eq(constant_of(-3))
        expect(type.elements[1]).to eq(constant_of(-2))
      end

      it "folds Float divmod to Tuple[Constant[Integer], Constant[Float]]" do
        # 5.0.divmod(2.5) → [2, 0.0]
        type = fold_types(constant_of(5.0), :divmod, [constant_of(2.5)])
        expect(type).to be_a(Rigor::Type::Tuple)
        expect(type.elements[0]).to eq(constant_of(2))
        expect(type.elements[1]).to eq(constant_of(0.0))
      end

      it "folds 5.divmod(2.5) to a mixed Integer/Float tuple" do
        # 5.divmod(2.5) → [2, 0.0]
        type = fold_types(constant_of(5), :divmod, [constant_of(2.5)])
        expect(type.elements[0]).to eq(constant_of(2))
        expect(type.elements[1]).to eq(constant_of(0.0))
      end

      it "bails on integer divmod by 0 (always raises)" do
        expect(fold_types(constant_of(5), :divmod, [constant_of(0)])).to be_nil
      end

      it "rejects non-Numeric arguments" do
        expect(fold_types(constant_of(5), :divmod, [constant_of("3")])).to be_nil
      end

      it "projects union receivers per tuple position" do
        # Union[5, 7].divmod(3) → 5.divmod(3) = [1, 2]; 7.divmod(3) = [2, 1] → Tuple[Union[Constant[1], Constant[2]],
        # Union[Constant[1], Constant[2]]]
        type = fold_types(constant_union(5, 7), :divmod, [constant_of(3)])
        expect(type).to be_a(Rigor::Type::Tuple)
        expect(type.elements.size).to eq(2)
        q = type.elements[0]
        r = type.elements[1]
        expect(q).to be_a(Rigor::Type::Union)
        expect(q.members.map(&:value).sort).to eq([1, 2])
        expect(r).to be_a(Rigor::Type::Union)
        expect(r.members.map(&:value).sort).to eq([1, 2])
      end

      it "drops always-raising pairs and keeps the safe ones in a union" do
        # Union[5, 7].divmod(Union[0, 3]) — (·, 0) raises ZDE; (5,3)=[1,2], (7,3)=[2,1]
        type = fold_types(
          constant_union(5, 7), :divmod, [constant_union(0, 3)]
        )
        expect(type).to be_a(Rigor::Type::Tuple)
        expect(type.elements[0]).to be_a(Rigor::Type::Union)
        expect(type.elements[0].members.map(&:value).sort).to eq([1, 2])
        expect(type.elements[1]).to be_a(Rigor::Type::Union)
        expect(type.elements[1].members.map(&:value).sort).to eq([1, 2])
      end

      it "returns nil when every pair raises" do
        expect(
          fold_types(constant_union(5, 7), :divmod, [constant_of(0)])
        ).to be_nil
      end

      it "respects the input cardinality cap" do
        # 6 * 6 = 36 > UNION_FOLD_INPUT_LIMIT — bail before invocation.
        receiver = Rigor::Type::Combinator.union(*(1..6).map { |v| constant_of(v) })
        arg = Rigor::Type::Combinator.union(*(7..12).map { |v| constant_of(v) })
        expect(fold_types(receiver, :divmod, [arg])).to be_nil
      end

      it "does not yet fold IntegerRange divmod (returns nil)" do
        # Range divmod is a follow-up; for now the fold bails so the caller can fall back to the RBS-widened result.
        expect(fold_types(positive_int, :divmod, [constant_of(3)])).to be_nil
      end
    end

    describe "graceful widening" do
      it "widens a Union[Constant<Integer>...] to a bounding IntegerRange when output cap exceeded" do
        receiver = Rigor::Type::Combinator.union(
          *(1..5).map { |v| constant_of(v) }
        )
        arg = Rigor::Type::Combinator.union(
          *(10..14).map { |v| constant_of(v) }
        )
        type = fold_types(receiver, :+, [arg])
        expect(type).to be_a(Rigor::Type::IntegerRange)
        expect(type.min).to eq(11)
        expect(type.max).to eq(19)
      end

      it "does not widen when the result set has non-Integer members" do
        # Each Float arg keeps the result a Float, so widening is not an option. The cap becomes a hard nil.
        receiver = Rigor::Type::Combinator.union(
          *(1..5).map { |v| constant_of(v) }
        )
        arg = Rigor::Type::Combinator.union(
          *(1..5).map { |v| constant_of(v.to_f) }
        )
        # 5×5 = 25 inputs (under input cap); 25 distinct Float sums (over output cap). Inputs include Float, so widening
        # to IntegerRange is rejected.
        expect(fold_types(receiver, :+, [arg])).to be_nil
      end
    end
  end

  describe "include-aware module-catalog fallthrough (v0.0.5+)" do
    def constant_of(value) = Rigor::Type::Combinator.constant_of(value)

    def fold_types(receiver, method_name, args = [])
      described_class.try_dispatch(cc(
                                     receiver: receiver,
                                     method_name: method_name,
                                     args: args
                                   ))
    end

    it "folds Integer#clamp through Comparable's catalog when Numeric has no entry" do
      # `Integer#clamp(0..10)` is provided by the included Comparable module — it is NOT registered directly on Integer
      # in `Init_Numeric`, so numeric.yml has no entry. The include-aware fallthrough consults `COMPARABLE_CATALOG`,
      # which classifies `clamp` as `:leaf`, and the fold materialises through the Ruby invocation `5.clamp(0..10) #=>
      # 5`.
      result = fold_types(constant_of(5), :clamp, [constant_of(0..10)])
      expect(result).to eq(constant_of(5))
    end

    it "folds the wider half of clamp(0..10) for Constant[100]" do
      # `100.clamp(0..10) #=> 10`.
      result = fold_types(constant_of(100), :clamp, [constant_of(0..10)])
      expect(result).to eq(constant_of(10))
    end
  end

  describe "two-argument fold dispatch (v0.0.5+)" do
    def constant_of(value) = Rigor::Type::Combinator.constant_of(value)

    def fold_types(receiver, method_name, args = [])
      described_class.try_dispatch(cc(
                                     receiver: receiver,
                                     method_name: method_name,
                                     args: args
                                   ))
    end

    it "folds Comparable#between? to Constant[true] when receiver is in range" do
      result = fold_types(constant_of(5), :between?, [constant_of(0), constant_of(10)])
      expect(result).to eq(constant_of(true))
    end

    it "folds Comparable#between? to Constant[false] when receiver is out of range" do
      result = fold_types(constant_of(100), :between?, [constant_of(0), constant_of(10)])
      expect(result).to eq(constant_of(false))
    end

    it "folds Comparable#clamp(min, max) to the lower bound when below the range" do
      result = fold_types(constant_of(-5), :clamp, [constant_of(0), constant_of(10)])
      expect(result).to eq(constant_of(0))
    end

    it "folds Comparable#clamp(min, max) to the upper bound when above the range" do
      result = fold_types(constant_of(100), :clamp, [constant_of(0), constant_of(10)])
      expect(result).to eq(constant_of(10))
    end

    it "folds Integer#pow(exp, mod) via the catalog" do
      # Modular exponentiation: `100.pow(50, 17) #=> 4`.
      result = fold_types(constant_of(100), :pow, [constant_of(50), constant_of(17)])
      expect(result).to eq(constant_of(4))
    end

    it "widens between? to a Union over a Constant union of receivers" do
      receivers = Rigor::Type::Combinator.union(constant_of(5), constant_of(100))
      result = fold_types(receivers, :between?, [constant_of(0), constant_of(10)])
      expect(result).to eq(
        Rigor::Type::Combinator.union(constant_of(true), constant_of(false))
      )
    end

    it "bails when an IntegerRange argument reaches the 2-arg path" do
      # IntegerRange args (vs IntegerRange receivers) still decline; the v0.0.6 IntegerRange-aware ternary fold only
      # triggers for IntegerRange receivers paired with scalar Constant args.
      receiver = constant_of(5)
      range_arg = Rigor::Type::Combinator.integer_range(0, 10)
      expect(fold_types(receiver, :between?, [range_arg, constant_of(20)])).to be_nil
    end

    describe "IntegerRange receiver — v0.0.6 ternary fold" do
      def integer_range(min, max) = Rigor::Type::Combinator.integer_range(min, max)

      it "folds Integer[3..7].between?(0, 10) to Constant[true] when fully inside" do
        result = fold_types(integer_range(3, 7), :between?, [constant_of(0), constant_of(10)])
        expect(result).to eq(constant_of(true))
      end

      it "folds Integer[20..30].between?(0, 10) to Constant[false] when fully outside" do
        result = fold_types(integer_range(20, 30), :between?, [constant_of(0), constant_of(10)])
        expect(result).to eq(constant_of(false))
      end

      it "widens Integer[3..15].between?(0, 10) to bool when partially overlapping" do
        result = fold_types(integer_range(3, 15), :between?, [constant_of(0), constant_of(10)])
        expect(result).to eq(
          Rigor::Type::Combinator.union(constant_of(true), constant_of(false))
        )
      end

      it "folds Integer[3..7].clamp(0, 10) to the same range (bracket contains range)" do
        result = fold_types(integer_range(3, 7), :clamp, [constant_of(0), constant_of(10)])
        expect(result).to eq(integer_range(3, 7))
      end

      it "folds Integer[3..7].clamp(4, 6) to Integer[4..6] (intersection)" do
        result = fold_types(integer_range(3, 7), :clamp, [constant_of(4), constant_of(6)])
        expect(result).to eq(integer_range(4, 6))
      end

      it "collapses single-point clamp to a Constant" do
        result = fold_types(integer_range(3, 7), :clamp, [constant_of(5), constant_of(5)])
        expect(result).to eq(constant_of(5))
      end

      it "declines clamp when bracket excludes the range entirely" do
        # Integer[10..20].clamp(0, 5) — the bracket is fully below the range, so every receiver value snaps to 5;
        # the fold declines so the RBS tier widens rather than the dispatcher inventing the snap point.
        result = fold_types(integer_range(10, 20), :clamp, [constant_of(0), constant_of(5)])
        expect(result).to be_nil
      end

      it "declines when min > max in the bracket arguments" do
        result = fold_types(integer_range(3, 7), :between?, [constant_of(10), constant_of(0)])
        expect(result).to be_nil
      end

      it "still declines when an IntegerRange argument is passed alongside the range receiver" do
        result = fold_types(integer_range(3, 7), :between?, [integer_range(0, 5), constant_of(10)])
        expect(result).to be_nil
      end
    end

    describe "String#% format-string fold (v0.0.7)" do
      def constant_of(value) = Rigor::Type::Combinator.constant_of(value)
      def tuple_of(*elems) = Rigor::Type::Combinator.tuple_of(*elems)
      def hash_shape_of(pairs) = Rigor::Type::Combinator.hash_shape_of(pairs)

      it "folds Constant<String> % Tuple of Constants to a precise String" do
        result = fold_types(constant_of("%d / %d"), :%, [tuple_of(constant_of(1), constant_of(2))])
        expect(result).to eq(constant_of("1 / 2"))
      end

      it "folds Constant<String> % HashShape of Constants for hash format specs" do
        shape = hash_shape_of(name: constant_of("Alice"), age: constant_of(30))
        # The format template uses Ruby's `%{key}` hash-format spec. Build it from String#new to keep the rubocop
        # FormatStringToken cop quiet (the cop only inspects interpolated string literals).
        template = String.new("%") << "{name} is " << "%" << "{age}"
        result = fold_types(constant_of(template), :%, [shape])
        expect(result).to eq(constant_of("Alice is 30"))
      end

      it "still folds the single-Constant arg case via the standard binary path" do
        result = fold_types(constant_of("hi %s"), :%, [constant_of("world")])
        expect(result).to eq(constant_of("hi world"))
      end

      it "declines when a Tuple element is non-Constant" do
        tup = tuple_of(constant_of(1), Rigor::Type::Combinator.nominal_of("Integer"))
        expect(fold_types(constant_of("%d / %d"), :%, [tup])).to be_nil
      end

      it "declines on a malformed format spec (no crash)" do
        # `%q` is not a recognised String#% conversion; Ruby raises `ArgumentError`. The fold catches the exception and
        # falls through.
        expect(fold_types(constant_of("%q"), :%, [tuple_of(constant_of(1))])).to be_nil
      end

      it "declines for non-String receivers" do
        # Sanity: `Constant<Integer> % Constant<Integer>` still flows through the standard numeric binary path (modulo).
        expect(fold_types(constant_of(7), :%, [constant_of(3)])).to eq(constant_of(1))
      end
    end

    describe "Constant<Pathname> delegation (v0.0.7)" do
      def constant_of(value) = Rigor::Type::Combinator.constant_of(value)

      let(:p) { constant_of(Pathname.new("/usr/bin/ruby")) }

      it "folds to_s to the underlying string" do
        expect(fold_types(p, :to_s)).to eq(constant_of("/usr/bin/ruby"))
      end

      it "folds basename / dirname / extname to Pathname / String constants" do
        expect(fold_types(p, :basename)).to eq(constant_of(Pathname.new("ruby")))
        expect(fold_types(p, :dirname)).to eq(constant_of(Pathname.new("/usr/bin")))
        expect(fold_types(p, :extname)).to eq(constant_of(""))
      end

      it "folds the absolute? / relative? / root? path predicates" do
        expect(fold_types(p, :absolute?)).to eq(constant_of(true))
        expect(fold_types(p, :relative?)).to eq(constant_of(false))
        expect(fold_types(p, :root?)).to eq(constant_of(false))
      end

      it "folds + with a String operand to a concatenated Pathname" do
        expect(fold_types(p, :+, [constant_of("lib")]))
          .to eq(constant_of(Pathname.new("/usr/bin/ruby/lib")))
      end

      it "folds / (the alias of +) with a String or Pathname operand" do
        expect(fold_types(p, :/, [constant_of("lib")]))
          .to eq(constant_of(Pathname.new("/usr/bin/ruby/lib")))
        expect(fold_types(p, :/, [constant_of(Pathname.new("lib"))]))
          .to eq(constant_of(Pathname.new("/usr/bin/ruby/lib")))
        # An absolute operand wins, exactly as `+` does.
        expect(fold_types(p, :/, [constant_of("/etc")]))
          .to eq(constant_of(Pathname.new("/etc")))
      end

      it "folds basename(suffix) — the extension-stripping binary form" do
        q = constant_of(Pathname.new("/a/b/c.rb"))
        expect(fold_types(q, :basename, [constant_of(".rb")]))
          .to eq(constant_of(Pathname.new("c")))
        expect(fold_types(q, :basename, [constant_of(".*")]))
          .to eq(constant_of(Pathname.new("c")))
      end

      it "folds <=> against another Constant<Pathname>" do
        expect(fold_types(p, :<=>, [constant_of(Pathname.new("/usr/bin/ruby"))]))
          .to eq(constant_of(0))
      end

      it "folds fnmatch / fnmatch? with a String pattern" do
        q = constant_of(Pathname.new("src/main.rb"))
        expect(fold_types(q, :fnmatch, [constant_of("*.rb")])).to eq(constant_of(true))
        expect(fold_types(q, :fnmatch?, [constant_of("*.c")])).to eq(constant_of(false))
        # A non-String/Regexp operand is not a pattern; the pathname binary gate declines.
        expect(fold_types(q, :fnmatch, [constant_of(5)])).to be_nil
      end

      it "lifts #split to a Tuple[dirname, basename] of Pathname constants" do
        # `Pathname#split` is the Array-returning sibling of the scalar `dirname` / `basename` folds — pure `@path`
        # string manipulation, no filesystem read.
        result = fold_types(constant_of(Pathname.new("/a/b/c.rb")), :split)
        expect(result).to be_a(Rigor::Type::Tuple)
        expect(result.elements).to eq([
                                        constant_of(Pathname.new("/a/b")),
                                        constant_of(Pathname.new("c.rb"))
                                      ])
        # A relative path splits to ["." , basename].
        relative = fold_types(constant_of(Pathname.new("rel.txt")), :split)
        expect(relative.elements).to eq([
                                          constant_of(Pathname.new(".")),
                                          constant_of(Pathname.new("rel.txt"))
                                        ])
      end

      it "declines on filesystem-touching methods (e.g. exist?)" do
        # `exist?` reads the host filesystem. Even on a Constant<Pathname> receiver the answer depends on the analysis
        # machine, so the fold tier MUST decline so the RBS tier widens to bool.
        expect(fold_types(p, :exist?)).to be_nil
      end
    end

    describe "Constant<String> array-returning method lift (v0.0.7)" do
      def constant_of(value) = Rigor::Type::Combinator.constant_of(value)
      def tuple_of(*elems) = Rigor::Type::Combinator.tuple_of(*elems)

      it "lifts (s).chars to a per-position Tuple of single-char Constants" do
        result = fold_types(constant_of("abc"), :chars)
        expect(result).to eq(tuple_of(constant_of("a"), constant_of("b"), constant_of("c")))
      end

      it "lifts (s).bytes to a per-position Tuple of byte Constants" do
        result = fold_types(constant_of("ab"), :bytes)
        expect(result).to eq(tuple_of(constant_of(97), constant_of(98)))
      end

      it "lifts (s).codepoints to a per-position Tuple of codepoint Constants" do
        result = fold_types(constant_of("aé"), :codepoints)
        expect(result).to eq(tuple_of(constant_of(97), constant_of(233)))
      end

      it "lifts (s).lines to a per-position Tuple of line Constants" do
        result = fold_types(constant_of("a\nb\nc"), :lines)
        expect(result).to eq(tuple_of(constant_of("a\n"), constant_of("b\n"), constant_of("c")))
      end

      it "lifts (s).split with no arg" do
        result = fold_types(constant_of("a b c"), :split)
        expect(result).to eq(tuple_of(constant_of("a"), constant_of("b"), constant_of("c")))
      end

      it "lifts (s).split(arg) with a String separator" do
        result = fold_types(constant_of("a,b,c"), :split, [constant_of(",")])
        expect(result).to eq(tuple_of(constant_of("a"), constant_of("b"), constant_of("c")))
      end

      it "declines when the result cardinality exceeds STRING_ARRAY_LIFT_LIMIT" do
        # 33 single-char elements > 32 cap.
        big = "a" * 33
        expect(fold_types(constant_of(big), :chars)).to be_nil
      end

      it "declines on a malformed split argument (no crash)" do
        # `split(nil)` raises TypeError on most String forms; the rescue catches it and the fold falls through.
        expect(fold_types(constant_of("a,b"), :split, [constant_of(nil)])).to be_nil
      end
    end

    describe "Constant<Range> unary precision (v0.0.7)" do
      def tuple_of(*elems) = Rigor::Type::Combinator.tuple_of(*elems)

      it "lifts (1..3).to_a to a per-position Tuple" do
        result = fold_types(constant_of(1..3), :to_a)
        expect(result).to eq(tuple_of(constant_of(1), constant_of(2), constant_of(3)))
      end

      it "lifts (1...4).to_a to the same Tuple (exclusive end)" do
        result = fold_types(constant_of(1...4), :to_a)
        expect(result).to eq(tuple_of(constant_of(1), constant_of(2), constant_of(3)))
      end

      it "declines (1..100).to_a when the cardinality exceeds RANGE_TO_A_LIMIT" do
        # The fold returns nil so RBS widens to `Array[Integer]`.
        expect(fold_types(constant_of(1..100), :to_a)).to be_nil
      end

      it "lifts (1..5).first to Constant[1]" do
        expect(fold_types(constant_of(1..5), :first)).to eq(constant_of(1))
      end

      it "lifts (1..5).last to Constant[5]" do
        expect(fold_types(constant_of(1..5), :last)).to eq(constant_of(5))
      end

      it "lifts (1..5).min to Constant[1]" do
        expect(fold_types(constant_of(1..5), :min)).to eq(constant_of(1))
      end

      it "lifts (1..5).max to Constant[5]" do
        expect(fold_types(constant_of(1..5), :max)).to eq(constant_of(5))
      end

      it "lifts (1..5).count / .size / .length to Constant[5]" do
        %i[count size length].each do |m|
          expect(fold_types(constant_of(1..5), m)).to eq(constant_of(5))
        end
      end

      # Ruby 4.0.5 witnesses: `(5...5).first` => 5, `(5...5).last` => 5, `(5..1).first` => 5,
      # `(5..1).last` => 1. The no-arg first/last read the endpoints; emptiness does not matter.
      it "reads the endpoints for an empty or reversed range's first/last" do
        expect(fold_types(constant_of(5...5), :first)).to eq(constant_of(5))
        expect(fold_types(constant_of(5...5), :last)).to eq(constant_of(5))
        expect(fold_types(constant_of(5..1), :first)).to eq(constant_of(5))
        expect(fold_types(constant_of(5..1), :last)).to eq(constant_of(1))
      end

      # Ruby 4.0.5 witnesses: `(5..1).min` => nil, `(5..1).max` => nil, `(5...5).min` => nil,
      # `(5...5).max` => nil. min/max do depend on emptiness.
      it "yields Constant[nil] for an empty range's min/max" do
        expect(fold_types(constant_of(5..1), :min)).to eq(constant_of(nil))
        expect(fold_types(constant_of(5..1), :max)).to eq(constant_of(nil))
        expect(fold_types(constant_of(5...5), :min)).to eq(constant_of(nil))
        expect(fold_types(constant_of(5...5), :max)).to eq(constant_of(nil))
      end

      # Ruby 4.0.5 witnesses: `(1...10).last` => 10 (the end, exclusive or not), `(1...10).max` => 9.
      it "reads the end for an exclusive range's last and the element before it for max" do
        expect(fold_types(constant_of(1...10), :last)).to eq(constant_of(10))
        expect(fold_types(constant_of(1...10), :max)).to eq(constant_of(9))
        expect(fold_types(constant_of(1...10), :first)).to eq(constant_of(1))
        expect(fold_types(constant_of(1...10), :min)).to eq(constant_of(1))
      end

      # Ruby 4.0.5: `(1..).last` raises RangeError ("cannot get the last element of endless range") and
      # `(..5).first` raises RangeError ("cannot get the first element of beginless range"). The fold
      # must not turn either into a value.
      it "declines the no-arg first/last that Ruby raises on for an endless or beginless range" do
        expect(fold_types(constant_of(1..), :last)).to be_nil
        expect(fold_types(constant_of(..5), :first)).to be_nil
      end

      it "yields the empty Tuple for an empty range's to_a" do
        expect(fold_types(constant_of(5...5), :to_a)).to eq(tuple_of)
      end

      it "still declines for non-integer-bounded ranges" do
        # Float ranges decline because the elements would not be a finite enumerable; RBS tier widens.
        expect(fold_types(constant_of(1.0..2.0), :to_a)).to be_nil
      end
    end

    describe "Constant<Complex> array-returning method lift" do
      def tuple_of(*elems) = Rigor::Type::Combinator.tuple_of(*elems)

      it "lifts (3+4i).rect to Tuple[Constant[3], Constant[4]]" do
        result = fold_types(constant_of(Complex(3, 4)), :rect)
        expect(result).to eq(tuple_of(constant_of(3), constant_of(4)))
      end

      it "treats rectangular as an alias for rect" do
        result = fold_types(constant_of(Complex(3, 4)), :rectangular)
        expect(result).to eq(tuple_of(constant_of(3), constant_of(4)))
      end

      it "lifts (3+4i).polar to Tuple[Constant[5.0], Constant[atan2(4,3)]]" do
        result = fold_types(constant_of(Complex(3, 4)), :polar)
        expect(result).to be_a(Rigor::Type::Tuple)
        expect(result.elements.size).to eq(2)
        expect(result.elements[0]).to eq(constant_of(5.0))
        expect(result.elements[1]).to eq(constant_of(Math.atan2(4, 3)))
      end

      it "lifts a purely imaginary complex rect" do
        result = fold_types(constant_of(Complex(0, 1)), :rect)
        expect(result).to eq(tuple_of(constant_of(0), constant_of(1)))
      end

      it "declines for a non-Complex receiver" do
        expect(fold_types(constant_of(3), :rect)).to be_nil
      end
    end
  end

  describe "ADR-78 reflective-send guard" do
    it "declines public_send when the method-name argument is not a Constant[Symbol]" do
      expect(fold("hello", :public_send, [42])).to be_nil
      expect(fold("hello", :public_send, [nil])).to be_nil
      expect(fold("hello", :public_send)).to be_nil
    end

    it "declines send when the method-name argument is not a Constant[Symbol]" do
      expect(fold("hello", :send, [42])).to be_nil
      expect(fold("hello", :send, [nil])).to be_nil
      expect(fold("hello", :send)).to be_nil
    end

    it "declines __send__ when the method-name argument is not a Constant[Symbol]" do
      expect(fold("hello", :__send__, [42])).to be_nil
      expect(fold("hello", :__send__, [nil])).to be_nil
      expect(fold("hello", :__send__)).to be_nil
    end

    it "does not affect non-reflective method dispatch" do
      expect(fold(1, :+, [2])).not_to be_nil
      expect(fold("abc", :upcase)).not_to be_nil
    end
  end

  describe "self-returners on a value-pinned receiver (#121)" do
    # The `Type::Constant` counterpart of ShapeDispatch's `:shape_self`. `%w[a b].freeze` (a Tuple) and
    # `"x".-@` (classified `purity: leaf`) already kept their value; `"x".freeze` did not, because the
    # catalogue classifies it `purity: mutates_self` — true of the object's flags, irrelevant to a carrier
    # that pins a value rather than an identity.
    %i[freeze itself dup clone].each do |method_name|
      it "returns the receiver carrier for ##{method_name}" do
        type = fold("hello", method_name)
        expect(type).to be_a(Rigor::Type::Constant)
        expect(type.value).to eq("hello")
      end
    end

    it "covers the scalar classes that no Object/Kernel catalogue owns" do
      expect(fold(10, :freeze).value).to eq(10)
      expect(fold(2.5, :freeze).value).to eq(2.5)
      expect(fold(:sym, :freeze).value).to eq(:sym)
      expect(fold(true, :freeze).value).to be(true)
      expect(fold(nil, :itself).value).to be_nil
    end

    it "declines when the call carries an argument" do
      # `clone(freeze: false)` is the shape that matters — its result is NOT the receiver's frozen state,
      # and Rigor has no carrier bit to disagree about, so the fold steps aside rather than guess.
      expect(fold("hello", :clone, [false])).to be_nil
      expect(fold("hello", :dup, ["x"])).to be_nil
    end

    it "leaves a non-self-returning method to the catalogue" do
      expect(fold("hello", :frozen?)).to be_nil
    end
  end

  describe "FloatRange folds (ADR-109)" do
    def float_range(min, max, exclude_end: false)
      Rigor::Type::Combinator.float_range(min, max, exclude_end: exclude_end)
    end

    def integer_range(min, max) = Rigor::Type::Combinator.integer_range(min, max)
    def constant_of(value) = Rigor::Type::Combinator.constant_of(value)
    def bool = Rigor::Type::Combinator.union(constant_of(true), constant_of(false))

    def fold_types(receiver, method_name, args = [])
      described_class.try_dispatch(cc(receiver: receiver, method_name: method_name, args: args))
    end

    describe "unary" do
      it "folds abs / magnitude to the non-negative image" do
        expect(fold_types(float_range(-2.0, 1.0), :abs)).to eq(float_range(0.0, 2.0))
        expect(fold_types(float_range(-3.0, -1.0), :magnitude)).to eq(float_range(1.0, 3.0))
        expect(fold_types(float_range(0.5, 1.0), :abs)).to eq(float_range(0.5, 1.0))
        expect(fold_types(Rigor::Type::Combinator.non_nan_float, :abs)).to eq(float_range(0.0, Float::INFINITY))
      end

      it "negates on the canonical closed bounds, dropping an exclusive end" do
        below_one = 1.0.prev_float
        expect(fold_types(float_range(0.0, 1.0, exclude_end: true), :-@)).to eq(float_range(-below_one, 0.0))
        expect(fold_types(float_range(0.0, 1.0), :+@)).to eq(float_range(0.0, 1.0))
        expect(fold_types(float_range(0.0, 1.0), :to_f)).to eq(float_range(0.0, 1.0))
      end

      it "decides nan? and finite? from the bounds" do
        expect(fold_types(float_range(0.0, 1.0), :nan?)).to eq(constant_of(false))
        expect(fold_types(float_range(0.0, 1.0), :finite?)).to eq(constant_of(true))
        expect(fold_types(Rigor::Type::Combinator.finite_float, :finite?)).to eq(constant_of(true))
        expect(fold_types(float_range(0.0, Float::INFINITY), :finite?)).to eq(bool)
        expect(fold_types(float_range(Float::INFINITY, Float::INFINITY), :finite?)).to eq(constant_of(false))
      end

      it "decides zero? / positive? / negative? where the bounds allow" do
        expect(fold_types(float_range(0.5, 1.0), :zero?)).to eq(constant_of(false))
        expect(fold_types(float_range(-1.0, 1.0), :zero?)).to eq(bool)
        expect(fold_types(float_range(0.5, 1.0), :positive?)).to eq(constant_of(true))
        expect(fold_types(float_range(-1.0, 0.0), :positive?)).to eq(constant_of(false))
        expect(fold_types(float_range(-1.0, -0.5), :negative?)).to eq(constant_of(true))
        expect(fold_types(float_range(0.0, 1.0), :negative?)).to eq(constant_of(false))
        expect(fold_types(float_range(-1.0, 1.0), :negative?)).to eq(bool)
      end

      it "maps floor / ceil / round / truncate / to_i onto an Integer range for finite bounds" do
        expect(fold_types(float_range(0.5, 2.5), :floor)).to eq(integer_range(0, 2))
        expect(fold_types(float_range(0.5, 2.5), :ceil)).to eq(integer_range(1, 3))
        expect(fold_types(float_range(0.5, 2.5), :round)).to eq(integer_range(1, 3))
        expect(fold_types(float_range(-2.5, 2.5), :truncate)).to eq(integer_range(-2, 2))
        expect(fold_types(float_range(0.0, 1.0, exclude_end: true), :to_i)).to eq(constant_of(0))
      end

      it "declines the integer conversions on an infinite bound, which raises at run time" do
        expect(fold_types(float_range(0.0, Float::INFINITY), :floor)).to be_nil
        expect(fold_types(Rigor::Type::Combinator.non_nan_float, :round)).to be_nil
      end

      it "declines methods it does not model" do
        expect(fold_types(float_range(0.0, 1.0), :next_float)).to be_nil
        expect(fold_types(float_range(0.0, 1.0), :to_s)).to be_nil
      end
    end

    describe "between? and clamp" do
      it "decides between? three-valued over the bracket" do
        expect(fold_types(float_range(0.2, 0.8), :between?, [constant_of(0.0), constant_of(1.0)]))
          .to eq(constant_of(true))
        expect(fold_types(float_range(2.0, 3.0), :between?, [constant_of(0.0), constant_of(1.0)]))
          .to eq(constant_of(false))
        expect(fold_types(float_range(0.5, 3.0), :between?, [constant_of(0), constant_of(1)])).to eq(bool)
      end

      it "narrows clamp(lo, hi) to the bracket, keeping the receiver's tighter end" do
        expect(fold_types(float_range(-1.0, 5.0), :clamp, [constant_of(0.0), constant_of(1.0)]))
          .to eq(float_range(0.0, 1.0))
        expect(fold_types(float_range(0.0, 0.5, exclude_end: true), :clamp, [constant_of(0.0), constant_of(1.0)]))
          .to eq(float_range(0.0, 0.5, exclude_end: true))
        expect(fold_types(float_range(0.0, 5.0), :clamp, [constant_of(1), constant_of(2)])).to eq(float_range(1.0, 2.0))
      end

      it "declines clamp when the bracket lies wholly outside the receiver, and on a reversed bracket" do
        expect(fold_types(float_range(10.0, 20.0), :clamp, [constant_of(0.0), constant_of(5.0)])).to be_nil
        expect(fold_types(float_range(0.0, 1.0), :clamp, [constant_of(2.0), constant_of(1.0)])).to be_nil
      end
    end

    describe "clamp(range) (#834)" do
      it "folds a closed bracket on a FloatRange and on an IntegerRange receiver" do
        expect(fold_types(float_range(-1.0, 5.0), :clamp, [constant_of(0.0..1.0)])).to eq(float_range(0.0, 1.0))
        expect(fold_types(integer_range(3, 7), :clamp, [constant_of(4..6)])).to eq(integer_range(4, 6))
        expect(fold_types(Rigor::Type::Combinator.non_negative_int, :clamp, [constant_of(1..9)]))
          .to eq(integer_range(1, 9))
      end

      it "keeps the receiver's bound on an open side" do
        expect(fold_types(integer_range(3, 7), :clamp, [constant_of(5..)])).to eq(integer_range(5, 7))
        expect(fold_types(integer_range(3, 7), :clamp, [constant_of(..5)])).to eq(integer_range(3, 5))
        expect(fold_types(float_range(0.0, 2.0), :clamp, [constant_of(1.0..)])).to eq(float_range(1.0, 2.0))
      end

      it "declines an exclusive end, which raises at run time, and a mismatched endpoint class" do
        expect(fold_types(integer_range(3, 7), :clamp, [constant_of(4...6)])).to be_nil
        expect(fold_types(float_range(0.0, 1.0), :clamp, [constant_of(0.0...0.5)])).to be_nil
        expect(fold_types(integer_range(3, 7), :clamp, [constant_of(0.5..6.5)])).to be_nil
      end
    end

    describe "clamp on an unbounded receiver (#861)" do
      def nominal_of(name) = Rigor::Type::Combinator.nominal_of(name)

      it "takes the bracket entire for a plain Integer receiver" do
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(1..9)])).to eq(integer_range(1, 9))
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(1), constant_of(9)]))
          .to eq(integer_range(1, 9))
      end

      it "keeps an open side open" do
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(1..)]))
          .to eq(integer_range(1, Rigor::Type::IntegerRange::POS_INFINITY))
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(..9)]))
          .to eq(integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 9))
      end

      it "takes the bracket entire for a plain Float receiver" do
        expect(fold_types(nominal_of("Float"), :clamp, [constant_of(0.0..1.0)])).to eq(float_range(0.0, 1.0))
        expect(fold_types(nominal_of("Float"), :clamp, [constant_of(0.0), constant_of(1.0)]))
          .to eq(float_range(0.0, 1.0))
      end

      it "declines an exclusive end and a reversed bracket, both of which raise at run time" do
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(1...9)])).to be_nil
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(9), constant_of(1)])).to be_nil
        expect(fold_types(nominal_of("Float"), :clamp, [constant_of(0.0...1.0)])).to be_nil
      end

      it "declines a bracket whose endpoints are not literals of the receiver's own class" do
        # `1.clamp(0.5, 2.5)` returns the receiver OR a bound, so the run-time class is a union.
        expect(fold_types(nominal_of("Integer"), :clamp, [constant_of(1), constant_of(9.5)])).to be_nil
        expect(fold_types(nominal_of("Float"), :clamp, [constant_of(0), constant_of(1)])).to be_nil
        expect(fold_types(nominal_of("Integer"), :clamp, [nominal_of("Integer"), constant_of(9)])).to be_nil
        expect(fold_types(nominal_of("Float"), :clamp,
                          [constant_of(Float::NAN), constant_of(1.0)])).to be_nil
      end

      it "leaves a bounded receiver on its own intersecting fold, and other methods unfolded" do
        expect(fold_types(integer_range(3, 7), :clamp, [constant_of(1..9)])).to eq(integer_range(3, 7))
        expect(fold_types(nominal_of("Integer"), :between?, [constant_of(1), constant_of(9)])).to be_nil
        expect(fold_types(nominal_of("String"), :clamp, [constant_of(1..9)])).to be_nil
      end
    end

    describe "arithmetic" do
      it "declines Float-range arithmetic for now" do
        expect(fold_types(float_range(0.0, 1.0), :+, [constant_of(1.0)])).to be_nil
        expect(fold_types(constant_of(2.0), :*, [float_range(0.0, 1.0)])).to be_nil
        expect(fold_types(integer_range(1, 2), :+, [float_range(0.0, 1.0)])).to be_nil
      end
    end
  end
end
