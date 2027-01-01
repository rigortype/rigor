# frozen_string_literal: true

RSpec.describe Rigor::Inference::MethodDispatcher::ShapeDispatch do
  def constant(value)
    Rigor::Type::Combinator.constant_of(value)
  end

  def tuple(*elements)
    Rigor::Type::Combinator.tuple_of(*elements)
  end

  def hash_shape(pairs)
    Rigor::Type::Combinator.hash_shape_of(pairs)
  end

  def dispatch(receiver:, method_name:, args: [], block_type: nil, call_node: nil)
    described_class.try_dispatch(
      cc(receiver: receiver, method_name: method_name, args: args, block_type: block_type, call_node: call_node)
    )
  end

  describe "Tuple element access" do
    let(:t) { tuple(constant(1), constant(2), constant(3)) }

    it "returns the precise element for `tuple[i]` with a static index" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(0)])).to eq(constant(1))
      expect(dispatch(receiver: t, method_name: :[], args: [constant(2)])).to eq(constant(3))
    end

    it "supports negative indices" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(-1)])).to eq(constant(3))
      expect(dispatch(receiver: t, method_name: :[], args: [constant(-3)])).to eq(constant(1))
    end

    it "falls through (nil) for out-of-range indices" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(3)])).to be_nil
      expect(dispatch(receiver: t, method_name: :[], args: [constant(-4)])).to be_nil
    end

    it "returns a sliced Tuple for `tuple[start, length]`" do
      result = dispatch(receiver: t, method_name: :[], args: [constant(1), constant(2)])
      expect(result).to eq(tuple(constant(2), constant(3)))
    end

    it "returns Constant[nil] for statically nil start-length slices" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(4), constant(1)])).to eq(constant(nil))
      expect(dispatch(receiver: t, method_name: :[], args: [constant(1), constant(-1)])).to eq(constant(nil))
    end

    it "returns a sliced Tuple for `tuple[range]`" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(0..1)])).to eq(tuple(constant(1), constant(2)))
      expect(dispatch(receiver: t, method_name: :[], args: [constant(1...3)])).to eq(tuple(constant(2), constant(3)))
      expect(dispatch(receiver: t, method_name: :[], args: [constant(1..)])).to eq(tuple(constant(2), constant(3)))
    end

    it "returns Constant[nil] for statically nil range slices" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(4..5)])).to eq(constant(nil))
    end

    it "does not claim fetch with Range or start-length arguments" do
      expect(dispatch(receiver: t, method_name: :fetch, args: [constant(0..1)])).to be_nil
      expect(dispatch(receiver: t, method_name: :fetch, args: [constant(0), constant(1)])).to be_nil
    end

    it "treats `fetch(i)` like `[]` when the index is in range" do
      expect(dispatch(receiver: t, method_name: :fetch, args: [constant(1)])).to eq(constant(2))
    end

    it "falls through for `fetch(out_of_range)` so RbsDispatch handles the projection" do
      expect(dispatch(receiver: t, method_name: :fetch, args: [constant(99)])).to be_nil
    end

    # `Array#slice` is an exact alias of `Array#[]`, so it folds identically across the integer / Range / start-length
    # forms.
    it "folds `tuple.slice(i)` like `tuple[i]`, including negative indices" do
      expect(dispatch(receiver: t, method_name: :slice, args: [constant(0)])).to eq(constant(1))
      expect(dispatch(receiver: t, method_name: :slice, args: [constant(-1)])).to eq(constant(3))
    end

    it "folds `tuple.slice(start, length)` and `tuple.slice(range)`" do
      expect(dispatch(receiver: t, method_name: :slice, args: [constant(1), constant(2)]))
        .to eq(tuple(constant(2), constant(3)))
      expect(dispatch(receiver: t, method_name: :slice, args: [constant(0..1)]))
        .to eq(tuple(constant(1), constant(2)))
    end

    it "falls through for `slice(out_of_range)` like `[]`" do
      expect(dispatch(receiver: t, method_name: :slice, args: [constant(3)])).to be_nil
    end

    it "returns the first element for `tuple.first`" do
      expect(dispatch(receiver: t, method_name: :first)).to eq(constant(1))
    end

    it "returns Constant[nil] for `[].first` (empty tuple)" do
      expect(dispatch(receiver: tuple, method_name: :first)).to eq(constant(nil))
    end

    it "returns the last element for `tuple.last`" do
      expect(dispatch(receiver: t, method_name: :last)).to eq(constant(3))
    end

    it "returns the size as a Constant for size/length/count" do
      expect(dispatch(receiver: t, method_name: :size)).to eq(constant(3))
      expect(dispatch(receiver: t, method_name: :length)).to eq(constant(3))
      expect(dispatch(receiver: t, method_name: :count)).to eq(constant(3))
    end

    it "falls through when the index argument is non-static" do
      dyn = Rigor::Type::Combinator.untyped
      expect(dispatch(receiver: t, method_name: :[], args: [dyn])).to be_nil
    end

    it "falls through for non-integer keys on a Tuple" do
      expect(dispatch(receiver: t, method_name: :[], args: [constant(:a)])).to be_nil
    end

    it "falls through for methods outside the catalogue" do
      # `:map` is not handled by ShapeDispatch — element-wise block re-evaluation lives in `ExpressionTyper` (v0.0.6
      # phase 2). `:reverse` IS handled by ShapeDispatch as of v0.0.7, so the existing assertion shifts to a method that
      # has not been catalogued.
      expect(dispatch(receiver: t, method_name: :map)).to be_nil
      expect(dispatch(receiver: t, method_name: :weird_method)).to be_nil
    end

    it "folds `tuple.first(n)` to the leading n-element sub-Tuple (the take/drop shape)" do
      result = dispatch(receiver: t, method_name: :first, args: [constant(2)])
      expect(result.elements.map(&:value)).to eq([1, 2])
    end

    describe "Tuple unary precision (v0.0.7)" do
      let(:numeric_t) { tuple(constant(1), constant(2), constant(3)) }
      let(:mixed_t) { tuple(constant(1), constant("x"), constant(:foo)) }

      it "folds empty? per the tuple's known arity" do
        expect(dispatch(receiver: tuple, method_name: :empty?)).to eq(constant(true))
        expect(dispatch(receiver: numeric_t, method_name: :empty?)).to eq(constant(false))
      end

      it "folds any? for an empty / non-empty tuple" do
        expect(dispatch(receiver: tuple, method_name: :any?)).to eq(constant(false))
        expect(dispatch(receiver: numeric_t, method_name: :any?)).to eq(constant(true))
      end

      # Issue #4515 — `any?` answers from the elements' truthiness, never from the arity alone.
      def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

      def union(*types) = Rigor::Type::Combinator.union(*types)

      it "folds any? to false when every element is provably falsey" do
        expect(dispatch(receiver: tuple(constant(nil)), method_name: :any?)).to eq(constant(false))
        expect(dispatch(receiver: tuple(constant(nil), constant(false)), method_name: :any?)).to eq(constant(false))
        expect(dispatch(receiver: tuple(nominal("NilClass"), union(constant(nil), constant(false))),
                        method_name: :any?)).to eq(constant(false))
      end

      it "folds any? to true on one provably truthy element, whatever the others are" do
        untyped = Rigor::Type::Combinator.untyped
        expect(dispatch(receiver: tuple(constant(nil), constant(1)), method_name: :any?)).to eq(constant(true))
        expect(dispatch(receiver: tuple(untyped, constant(1)), method_name: :any?)).to eq(constant(true))
        expect(dispatch(receiver: tuple(nominal("Integer")), method_name: :any?)).to eq(constant(true))
      end

      it "declines any? when no element is provably truthy and some element may be" do
        may_be = [
          union(nominal("Integer"), constant(nil)),
          union(constant(true), constant(false)),
          Rigor::Type::Combinator.untyped,
          nominal("Object"),
          nominal("Kernel"),
          nominal("BasicObject")
        ]
        may_be.each do |element|
          expect(dispatch(receiver: tuple(element), method_name: :any?)).to be_nil
          expect(dispatch(receiver: tuple(constant(nil), element), method_name: :any?)).to be_nil
        end
      end

      it "folds all? to true on a tuple whose every element is provably truthy" do
        expect(dispatch(receiver: numeric_t, method_name: :all?)).to eq(constant(true))
        expect(dispatch(receiver: tuple, method_name: :all?)).to eq(constant(true))
      end

      it "folds all? to false when any element is provably falsey" do
        falsey = tuple(constant(1), constant(nil), constant(2))
        expect(dispatch(receiver: falsey, method_name: :all?)).to eq(constant(false))
      end

      it "folds none? to true when every element is provably falsey" do
        all_falsey = tuple(constant(nil), constant(false))
        expect(dispatch(receiver: all_falsey, method_name: :none?)).to eq(constant(true))
        expect(dispatch(receiver: tuple, method_name: :none?)).to eq(constant(true))
      end

      it "folds include?(needle) to a precise bool when comparable to Constants" do
        expect(dispatch(receiver: numeric_t, method_name: :include?, args: [constant(2)]))
          .to eq(constant(true))
        expect(dispatch(receiver: numeric_t, method_name: :include?, args: [constant(99)]))
          .to eq(constant(false))
      end

      it "folds sum across numeric Constant elements" do
        expect(dispatch(receiver: numeric_t, method_name: :sum)).to eq(constant(6))
        expect(dispatch(receiver: tuple, method_name: :sum)).to eq(constant(0))
      end

      it "declines sum when an element is non-numeric" do
        expect(dispatch(receiver: mixed_t, method_name: :sum)).to be_nil
      end

      it "folds join with no separator and a Constant String separator" do
        expect(dispatch(receiver: numeric_t, method_name: :join)).to eq(constant("123"))
        expect(dispatch(receiver: numeric_t, method_name: :join, args: [constant("-")]))
          .to eq(constant("1-2-3"))
      end

      it "folds join across all-String Constant elements to a precise Constant" do
        string_t = tuple(constant("a"), constant("b"))
        expect(dispatch(receiver: string_t, method_name: :join)).to eq(constant("ab"))
        expect(dispatch(receiver: string_t, method_name: :join, args: [constant("-")]))
          .to eq(constant("a-b"))
      end

      it "folds join on the empty tuple to Constant<\"\">" do
        expect(dispatch(receiver: tuple, method_name: :join)).to eq(constant(""))
      end

      it "declines join with a non-Constant-String separator" do
        expect(dispatch(receiver: numeric_t, method_name: :join, args: [constant(0)])).to be_nil
      end

      it "folds min / max on comparable Constant elements" do
        expect(dispatch(receiver: numeric_t, method_name: :min)).to eq(constant(1))
        expect(dispatch(receiver: numeric_t, method_name: :max)).to eq(constant(3))
      end

      it "folds min / max to Constant[nil] on the empty tuple" do
        expect(dispatch(receiver: tuple, method_name: :min)).to eq(constant(nil))
        expect(dispatch(receiver: tuple, method_name: :max)).to eq(constant(nil))
      end

      it "folds min(n) / max(n) to a Tuple in Ruby's order (min ascending, max descending)" do
        unsorted = tuple(constant(3), constant(1), constant(4), constant(1), constant(5))
        expect(dispatch(receiver: unsorted, method_name: :min, args: [constant(2)]))
          .to eq(tuple(constant(1), constant(1)))
        expect(dispatch(receiver: unsorted, method_name: :max, args: [constant(2)]))
          .to eq(tuple(constant(5), constant(4)))
        # n >= size returns every element sorted; n == 0 is the empty Tuple.
        expect(dispatch(receiver: numeric_t, method_name: :min, args: [constant(9)]))
          .to eq(tuple(constant(1), constant(2), constant(3)))
        expect(dispatch(receiver: numeric_t, method_name: :max, args: [constant(0)])).to eq(tuple)
      end

      it "declines min(n) / max(n) on a non-static or negative count" do
        expect(dispatch(receiver: numeric_t, method_name: :min, args: [constant(-1)])).to be_nil
        expect(dispatch(receiver: numeric_t, method_name: :max, args: [Rigor::Type::Combinator.untyped]))
          .to be_nil
      end

      it "folds minmax to a Tuple[min, max] of comparable Constant elements" do
        unsorted = tuple(constant(3), constant(1), constant(2))
        expect(dispatch(receiver: unsorted, method_name: :minmax))
          .to eq(Rigor::Type::Combinator.tuple_of(constant(1), constant(3)))
      end

      it "folds minmax to Tuple[nil, nil] on the empty tuple" do
        expect(dispatch(receiver: tuple, method_name: :minmax))
          .to eq(Rigor::Type::Combinator.tuple_of(constant(nil), constant(nil)))
      end

      it "declines minmax on incomparable mixed-class Constant elements" do
        mixed = tuple(constant(1), constant("a"))
        expect(dispatch(receiver: mixed, method_name: :minmax)).to be_nil
      end

      it "folds sort to a per-position Tuple of sorted Constants" do
        unsorted = tuple(constant(3), constant(1), constant(2))
        expect(dispatch(receiver: unsorted, method_name: :sort))
          .to eq(Rigor::Type::Combinator.tuple_of(constant(1), constant(2), constant(3)))
      end

      it "folds reverse to a per-position Tuple in reversed order" do
        expect(dispatch(receiver: numeric_t, method_name: :reverse))
          .to eq(Rigor::Type::Combinator.tuple_of(constant(3), constant(2), constant(1)))
      end

      it "folds to_a to the tuple itself" do
        expect(dispatch(receiver: numeric_t, method_name: :to_a)).to eq(numeric_t)
      end
    end

    describe "Tuple#values_at (Slice 5 phase 2)" do
      let(:t) { tuple(constant(1), constant(2), constant(3)) }

      it "returns a Tuple of per-index elements for static integer indices" do
        result = dispatch(receiver: t, method_name: :values_at, args: [constant(0), constant(2)])
        expect(result).to be_a(Rigor::Type::Tuple)
        expect(result.elements.map(&:value)).to eq([1, 3])
      end

      it "supports negative indices" do
        result = dispatch(receiver: t, method_name: :values_at, args: [constant(-1)])
        expect(result.elements.map(&:value)).to eq([3])
      end

      it "fills out-of-range indices with Constant[nil]" do
        result = dispatch(receiver: t, method_name: :values_at, args: [constant(0), constant(5)])
        expect(result.elements.map(&:value)).to eq([1, nil])
      end

      it "falls through when any argument is non-static" do
        dyn = Rigor::Type::Combinator.untyped
        expect(dispatch(receiver: t, method_name: :values_at, args: [constant(0), dyn])).to be_nil
      end

      it "falls through when called with no arguments" do
        expect(dispatch(receiver: t, method_name: :values_at, args: [])).to be_nil
      end
    end

    describe "Tuple#+ (concatenation) (Slice 5 phase 2)" do
      let(:a) { tuple(constant(1), constant(2)) }
      let(:b) { tuple(constant(3), constant(4)) }

      it "concatenates two Tuples" do
        result = dispatch(receiver: a, method_name: :+, args: [b])
        expect(result).to be_a(Rigor::Type::Tuple)
        expect(result.elements.map(&:value)).to eq([1, 2, 3, 4])
      end

      it "falls through when the argument is not a Tuple" do
        nominal_arr = Rigor::Type::Combinator.nominal_of("Array", type_args: [constant(0)])
        expect(dispatch(receiver: a, method_name: :+, args: [nominal_arr])).to be_nil
      end

      it "falls through when called with no arguments" do
        expect(dispatch(receiver: a, method_name: :+, args: [])).to be_nil
      end
    end

    describe "Tuple#compact (Slice 5 phase 2)" do
      it "removes Constant[nil] entries from a Tuple" do
        t = tuple(constant(1), constant(nil), constant(3))
        result = dispatch(receiver: t, method_name: :compact)
        expect(result.elements.map(&:value)).to eq([1, 3])
      end

      it "returns the same Tuple when no nil entries" do
        t = tuple(constant(1), constant(2))
        result = dispatch(receiver: t, method_name: :compact)
        expect(result).to eq(t)
      end

      it "declines when an element is non-Constant" do
        mixed = tuple(constant(1), Rigor::Type::Combinator.nominal_of("Integer"))
        expect(dispatch(receiver: mixed, method_name: :compact)).to be_nil
      end

      context "with a non-Constant element that may be nil (#2519)" do
        def nominal(name) = Rigor::Type::Combinator.nominal_of(name)
        def union(*members) = Rigor::Type::Combinator.union(*members)
        def array_of(element) = Rigor::Type::Combinator.nominal_of("Array", type_args: [element])

        it "strips nil from a union that also carries Dynamic[top], widening to Array" do
          element = union(Rigor::Type::Combinator.untyped, nominal("Pathname"), constant(nil))
          expect(dispatch(receiver: tuple(element), method_name: :compact))
            .to eq(array_of(union(Rigor::Type::Combinator.untyped, nominal("Pathname"))))
        end

        it "strips nil from a nilable nominal: [Pathname?] → Array[Pathname], never a fixed Tuple" do
          element = union(nominal("Pathname"), constant(nil))
          expect(dispatch(receiver: tuple(element), method_name: :compact)).to eq(array_of(nominal("Pathname")))
        end

        it "joins every element without nil: [1, String?] → Array[1 | String]" do
          receiver = tuple(constant(1), union(nominal("String"), constant(nil)))
          expect(dispatch(receiver: receiver, method_name: :compact))
            .to eq(array_of(union(constant(1), nominal("String"))))
        end

        it "drops a Constant[nil] element beside a nilable one: [nil, String?] → Array[String]" do
          receiver = tuple(constant(nil), union(nominal("String"), constant(nil)))
          expect(dispatch(receiver: receiver, method_name: :compact)).to eq(array_of(nominal("String")))
        end

        it "folds to the empty Tuple when every element is only nil: [NilClass] → []" do
          expect(dispatch(receiver: tuple(nominal("NilClass")), method_name: :compact)).to eq(tuple)
        end

        it "declines for a lone Dynamic[top] element (nothing to strip; RBS answers)" do
          expect(dispatch(receiver: tuple(Rigor::Type::Combinator.untyped), method_name: :compact)).to be_nil
        end
      end
    end

    describe "Tuple#take (Slice 5 phase 2)" do
      let(:t) { tuple(constant(1), constant(2), constant(3)) }

      it "returns the first n elements" do
        result = dispatch(receiver: t, method_name: :take, args: [constant(2)])
        expect(result.elements.map(&:value)).to eq([1, 2])
      end

      it "returns the empty Tuple for n <= 0" do
        result = dispatch(receiver: t, method_name: :take, args: [constant(0)])
        expect(result.elements).to be_empty
      end

      it "returns the full Tuple when n >= size" do
        result = dispatch(receiver: t, method_name: :take, args: [constant(10)])
        expect(result.elements.map(&:value)).to eq([1, 2, 3])
      end

      it "falls through when the argument is non-static" do
        dyn = Rigor::Type::Combinator.untyped
        expect(dispatch(receiver: t, method_name: :take, args: [dyn])).to be_nil
      end

      it "falls through when called with no arguments" do
        expect(dispatch(receiver: t, method_name: :take, args: [])).to be_nil
      end

      it "falls through on a negative count (Array#take raises)" do
        expect(dispatch(receiver: t, method_name: :take, args: [constant(-1)])).to be_nil
      end
    end

    describe "Tuple#drop" do
      let(:t) { tuple(constant(1), constant(2), constant(3)) }

      it "drops the first n elements" do
        expect(dispatch(receiver: t, method_name: :drop, args: [constant(1)]).elements.map(&:value)).to eq([2, 3])
      end

      it "returns the empty Tuple when n >= size" do
        expect(dispatch(receiver: t, method_name: :drop, args: [constant(9)]).elements).to be_empty
      end

      it "falls through on a negative count (Array#drop raises)" do
        expect(dispatch(receiver: t, method_name: :drop, args: [constant(-1)])).to be_nil
      end
    end

    describe "Tuple#first(n) / #last(n)" do
      let(:t) { tuple(constant(1), constant(2), constant(3)) }

      it "returns the leading n elements for first(n)" do
        result = dispatch(receiver: t, method_name: :first, args: [constant(2)])
        expect(result.elements.map(&:value)).to eq([1, 2])
      end

      it "returns the trailing n elements for last(n)" do
        result = dispatch(receiver: t, method_name: :last, args: [constant(2)])
        expect(result.elements.map(&:value)).to eq([2, 3])
      end

      it "returns the empty Tuple for n <= 0" do
        expect(dispatch(receiver: t, method_name: :first, args: [constant(0)]).elements).to be_empty
        expect(dispatch(receiver: t, method_name: :last, args: [constant(0)]).elements).to be_empty
      end

      it "returns the full Tuple when n >= size" do
        expect(dispatch(receiver: t, method_name: :first, args: [constant(10)]).elements.map(&:value))
          .to eq([1, 2, 3])
        expect(dispatch(receiver: t, method_name: :last, args: [constant(10)]).elements.map(&:value))
          .to eq([1, 2, 3])
      end

      it "falls through when the argument is non-static" do
        dyn = Rigor::Type::Combinator.untyped
        expect(dispatch(receiver: t, method_name: :first, args: [dyn])).to be_nil
        expect(dispatch(receiver: t, method_name: :last, args: [dyn])).to be_nil
      end

      it "falls through on a negative count (Array#first/#last raise)" do
        expect(dispatch(receiver: t, method_name: :first, args: [constant(-1)])).to be_nil
        expect(dispatch(receiver: t, method_name: :last, args: [constant(-1)])).to be_nil
      end

      it "falls through on more than one argument" do
        expect(dispatch(receiver: t, method_name: :first, args: [constant(1), constant(2)])).to be_nil
        expect(dispatch(receiver: t, method_name: :last, args: [constant(1), constant(2)])).to be_nil
      end

      it "returns the empty Tuple for empty.first(n) / empty.last(n)" do
        expect(dispatch(receiver: tuple, method_name: :first, args: [constant(2)]).elements).to be_empty
        expect(dispatch(receiver: tuple, method_name: :last, args: [constant(2)]).elements).to be_empty
      end
    end

    describe "Tuple#rotate" do
      let(:t) { tuple(constant(1), constant(2), constant(3)) }

      it "rotates left by one with no argument" do
        expect(dispatch(receiver: t, method_name: :rotate, args: []).elements.map(&:value)).to eq([2, 3, 1])
      end

      it "rotates left by n" do
        expect(dispatch(receiver: t, method_name: :rotate, args: [constant(2)]).elements.map(&:value)).to eq([3, 1, 2])
      end

      it "rotates right on a negative n (Array#rotate modulo)" do
        expect(dispatch(receiver: t, method_name: :rotate, args: [constant(-1)]).elements.map(&:value)).to eq([3, 1, 2])
      end
    end

    describe "Tuple#uniq" do
      it "keeps the first occurrence of each distinct value" do
        t = tuple(constant(1), constant(2), constant(2), constant(3), constant(1))
        expect(dispatch(receiver: t, method_name: :uniq).elements.map(&:value)).to eq([1, 2, 3])
      end

      it "falls through with a block (args present) or mixed non-constant elements" do
        dyn = tuple(constant(1), Rigor::Type::Combinator.untyped)
        expect(dispatch(receiver: dyn, method_name: :uniq)).to be_nil
      end
    end

    describe "Tuple#index / #find_index / #rindex" do
      let(:t) { tuple(constant(:a), constant(:b), constant(:a)) }

      it "index / find_index return the first matching index" do
        expect(dispatch(receiver: t, method_name: :index, args: [constant(:a)])).to eq(constant(0))
        expect(dispatch(receiver: t, method_name: :find_index, args: [constant(:b)])).to eq(constant(1))
      end

      it "rindex returns the last matching index" do
        expect(dispatch(receiver: t, method_name: :rindex, args: [constant(:a)])).to eq(constant(2))
      end

      it "returns Constant[nil] when nothing matches" do
        expect(dispatch(receiver: t, method_name: :index, args: [constant(:z)])).to eq(constant(nil))
      end

      it "falls through for the block form (no argument)" do
        expect(dispatch(receiver: t, method_name: :index, args: [])).to be_nil
      end

      it "declines when the argument is a Prism::KeywordHashNode, while folding a braced Prism::HashNode" do
        entry_shape = hash_shape(offset: constant(1))
        receiver = tuple(entry_shape)
        keyword_call = Prism.parse("[{ offset: 1 }].index(offset: 1)").value.statements.body.first
        braced_call = Prism.parse("[{ offset: 1 }].index({ offset: 1 })").value.statements.body.first

        %i[index find_index rindex].each do |selector|
          expect(
            dispatch(receiver: receiver, method_name: selector, args: [entry_shape], call_node: keyword_call)
          ).to be_nil
          expect(
            dispatch(receiver: receiver, method_name: selector, args: [entry_shape], call_node: braced_call)
          ).to eq(constant(0))
        end
      end
    end

    describe "Tuple#zip per-position fold (v0.0.7)" do
      it "pairs receiver and other-Tuple per position" do
        a = tuple(constant(1), constant(2), constant(3))
        b = Rigor::Type::Combinator.tuple_of(constant(4), constant(5), constant(6))
        result = dispatch(receiver: a, method_name: :zip, args: [b])
        expect(result).to be_a(Rigor::Type::Tuple)
        expect(result.elements.map { |e| e.elements.map(&:value) })
          .to eq([[1, 4], [2, 5], [3, 6]])
      end

      it "pads short other Tuples with Constant[nil]" do
        a = tuple(constant(1), constant(2), constant(3))
        b = Rigor::Type::Combinator.tuple_of(constant(4), constant(5))
        result = dispatch(receiver: a, method_name: :zip, args: [b])
        expect(result.elements.last.elements.last).to eq(constant(nil))
      end

      it "supports multi-arg zip (3-tuple positions)" do
        a = tuple(constant(1), constant(2))
        b = Rigor::Type::Combinator.tuple_of(constant(10), constant(20))
        c = Rigor::Type::Combinator.tuple_of(constant(100), constant(200))
        result = dispatch(receiver: a, method_name: :zip, args: [b, c])
        expect(result.elements.map { |e| e.elements.map(&:value) })
          .to eq([[1, 10, 100], [2, 20, 200]])
      end

      it "declines when an arg is not a Tuple" do
        a = tuple(constant(1), constant(2))
        nominal_arr = Rigor::Type::Combinator.nominal_of("Array", type_args: [constant(0)])
        expect(dispatch(receiver: a, method_name: :zip, args: [nominal_arr])).to be_nil
      end
    end

    describe "Tuple#to_h shape conversion (v0.0.7)" do
      it "folds a Tuple of 2-Tuples whose first element is a Constant to a HashShape" do
        pair_a = Rigor::Type::Combinator.tuple_of(constant(:a), constant(1))
        pair_b = Rigor::Type::Combinator.tuple_of(constant(:b), constant(2))
        result = dispatch(receiver: tuple(pair_a, pair_b), method_name: :to_h)
        expect(result).to eq(Rigor::Type::Combinator.hash_shape_of(a: constant(1), b: constant(2)))
      end

      it "folds an empty Tuple to the empty HashShape" do
        expect(dispatch(receiver: tuple, method_name: :to_h))
          .to eq(Rigor::Type::Combinator.hash_shape_of({}))
      end

      it "declines when an inner pair is not 2-element" do
        bad = Rigor::Type::Combinator.tuple_of(constant(:a), constant(1), constant(2))
        expect(dispatch(receiver: tuple(bad), method_name: :to_h)).to be_nil
      end

      it "declines when a pair's key is non-Constant" do
        nominal_key = Rigor::Type::Combinator.nominal_of("Symbol")
        bad = Rigor::Type::Combinator.tuple_of(nominal_key, constant(1))
        expect(dispatch(receiver: tuple(bad), method_name: :to_h)).to be_nil
      end

      it "declines on duplicate keys" do
        pair_a1 = Rigor::Type::Combinator.tuple_of(constant(:a), constant(1))
        pair_a2 = Rigor::Type::Combinator.tuple_of(constant(:a), constant(2))
        expect(dispatch(receiver: tuple(pair_a1, pair_a2), method_name: :to_h)).to be_nil
      end
    end
  end

  describe "HashShape element access" do
    let(:shape) { hash_shape(a: constant(1), b: constant("two")) }

    it "returns the precise value for `shape[k]` with a static key" do
      expect(dispatch(receiver: shape, method_name: :[], args: [constant(:a)])).to eq(constant(1))
      expect(dispatch(receiver: shape, method_name: :[], args: [constant(:b)])).to eq(constant("two"))
    end

    it "returns Constant[nil] for `[]` on a missing key" do
      expect(dispatch(receiver: shape, method_name: :[], args: [constant(:missing)])).to eq(constant(nil))
    end

    it "returns Constant[nil] for `dig` on a missing key" do
      expect(dispatch(receiver: shape, method_name: :dig, args: [constant(:missing)])).to eq(constant(nil))
    end

    it "resolves `fetch(k)` to the precise value when k is present" do
      expect(dispatch(receiver: shape, method_name: :fetch, args: [constant(:a)])).to eq(constant(1))
    end

    it "falls through (nil) for `fetch(missing)` so RbsDispatch handles the projection" do
      # `fetch` raises at runtime; the precise tier defers rather than manufacturing a Constant[nil] the runtime would
      # never produce.
      expect(dispatch(receiver: shape, method_name: :fetch, args: [constant(:missing)])).to be_nil
    end

    it "supports string keys" do
      string_shape = hash_shape("k" => constant(42))
      expect(dispatch(receiver: string_shape, method_name: :[], args: [constant("k")])).to eq(constant(42))
    end

    context "with an open shape, where an undeclared key is unknown rather than missing" do
      let(:open_shape) do
        Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      end

      let(:untyped) { Rigor::Type::Combinator.untyped }

      it "still returns the precise value for a declared key" do
        expect(dispatch(receiver: open_shape, method_name: :[], args: [constant(:a)])).to eq(constant(1))
        expect(dispatch(receiver: open_shape, method_name: :fetch, args: [constant(:a)])).to eq(constant(1))
      end

      it "returns untyped — not Constant[nil] — for `[]` on an undeclared key" do
        # `:open` means keys outside `pairs` are permitted, so the value is unknown. Typing it
        # Constant[nil] would put call.undefined-method on `payload[:undeclared].upcase`.
        expect(dispatch(receiver: open_shape, method_name: :[], args: [constant(:undeclared)])).to eq(untyped)
      end

      it "returns untyped for `dig` on an undeclared key" do
        expect(dispatch(receiver: open_shape, method_name: :dig, args: [constant(:undeclared)])).to eq(untyped)
      end

      it "returns untyped for `fetch` on an undeclared key rather than deferring" do
        # The closed-shape deferral exists because Ruby would raise KeyError. On an open shape the key
        # may well be present, so there is no raise to model.
        expect(dispatch(receiver: open_shape, method_name: :fetch, args: [constant(:undeclared)])).to eq(untyped)
      end

      it "keeps a multi-key `dig` chain untyped once it passes through an undeclared key" do
        result = dispatch(receiver: open_shape, method_name: :dig, args: [constant(:undeclared), constant(:deeper)])
        expect(result).to eq(untyped)
      end

      it "fills undeclared keys with untyped in `values_at`" do
        result = dispatch(receiver: open_shape, method_name: :values_at, args: [constant(:a), constant(:undeclared)])
        expect(result).to eq(Rigor::Type::Combinator.tuple_of(constant(1), untyped))
      end

      it "leaves the closed-shape answers untouched" do
        closed = hash_shape(a: constant(1))
        expect(dispatch(receiver: closed, method_name: :[], args: [constant(:undeclared)])).to eq(constant(nil))
        expect(dispatch(receiver: closed, method_name: :fetch, args: [constant(:undeclared)])).to be_nil
      end
    end

    context "with non-(Symbol|String) scalar keys" do
      let(:numeric_shape) { hash_shape(1 => constant(2), 1.0 => constant(4)) }

      it "resolves `shape[k]` per Hash eql? semantics — 1 and 1.0 are distinct keys" do
        expect(dispatch(receiver: numeric_shape, method_name: :[], args: [constant(1)])).to eq(constant(2))
        expect(dispatch(receiver: numeric_shape, method_name: :[], args: [constant(1.0)])).to eq(constant(4))
      end

      it "returns Constant[nil] for a missing numeric key, mirroring the symbol path" do
        expect(dispatch(receiver: numeric_shape, method_name: :[], args: [constant(9)])).to eq(constant(nil))
      end

      it "resolves fetch on a present numeric key and defers on a miss" do
        expect(dispatch(receiver: numeric_shape, method_name: :fetch, args: [constant(1.0)])).to eq(constant(4))
        expect(dispatch(receiver: numeric_shape, method_name: :fetch, args: [constant(9)])).to be_nil
      end

      it "folds key? / has_key? with eql? identity (1.00 hits the 1.0 entry)" do
        expect(dispatch(receiver: numeric_shape, method_name: :key?, args: [constant(1.00)])).to eq(constant(true))
        expect(dispatch(receiver: numeric_shape, method_name: :key?, args: [constant(2)])).to eq(constant(false))
      end

      it "folds keys / values / to_a over numeric-keyed shapes" do
        keys = dispatch(receiver: numeric_shape, method_name: :keys)
        expect(keys).to eq(Rigor::Type::Combinator.tuple_of(constant(1), constant(1.0)))
        values = dispatch(receiver: numeric_shape, method_name: :values)
        expect(values).to eq(Rigor::Type::Combinator.tuple_of(constant(2), constant(4)))
        to_a = dispatch(receiver: numeric_shape, method_name: :to_a)
        expect(to_a).to eq(
          Rigor::Type::Combinator.tuple_of(
            Rigor::Type::Combinator.tuple_of(constant(1), constant(2)),
            Rigor::Type::Combinator.tuple_of(constant(1.0), constant(4))
          )
        )
      end

      it "folds slice / except / assoc / values_at with true/false/nil keys" do
        bool_shape = hash_shape(true => constant(1), nil => constant(2))
        sliced = dispatch(receiver: bool_shape, method_name: :slice, args: [constant(true)])
        expect(sliced).to eq(hash_shape(true => constant(1)))
        excepted = dispatch(receiver: bool_shape, method_name: :except, args: [constant(true)])
        expect(excepted).to eq(hash_shape(nil => constant(2)))
        assoc = dispatch(receiver: bool_shape, method_name: :assoc, args: [constant(nil)])
        expect(assoc).to eq(Rigor::Type::Combinator.tuple_of(constant(nil), constant(2)))
        at = dispatch(receiver: bool_shape, method_name: :values_at, args: [constant(nil), constant(false)])
        expect(at).to eq(Rigor::Type::Combinator.tuple_of(constant(2), constant(nil)))
      end

      it "inverts shapes whose values are scalar-key constants" do
        inverted = dispatch(receiver: numeric_shape, method_name: :invert)
        expect(inverted).to eq(hash_shape(2 => constant(1), 4 => constant(1.0)))
      end
    end

    it "returns size/length as a Constant" do
      expect(dispatch(receiver: shape, method_name: :size)).to eq(constant(2))
      expect(dispatch(receiver: shape, method_name: :length)).to eq(constant(2))
    end

    it "falls through for open-shape size because extra keys are possible" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      expect(dispatch(receiver: open_shape, method_name: :size)).to be_nil
    end

    it "adds nil for optional-key reads" do
      optional_shape = Rigor::Type::Combinator.hash_shape_of(
        { a: constant(1), b: constant("two") },
        optional_keys: [:b]
      )
      expected = Rigor::Type::Combinator.union(constant("two"), constant(nil))
      expect(dispatch(receiver: optional_shape, method_name: :[], args: [constant(:b)])).to eq(expected)
      expect(dispatch(receiver: optional_shape, method_name: :dig, args: [constant(:b)])).to eq(expected)
      expect(dispatch(receiver: optional_shape, method_name: :fetch, args: [constant(:b)])).to be_nil
      expect(dispatch(receiver: optional_shape, method_name: :size)).to be_nil
    end

    context "with a computed key (not a single value-pinned literal)" do
      let(:computed_key) { Rigor::Type::Combinator.nominal_of("Symbol") }
      let(:values_or_nil) { Rigor::Type::Combinator.union(constant(1), constant("two"), constant(nil)) }

      it "adds nil to the value union for `[]` on a closed shape, since the key may match none of the pairs" do
        # `o = { a: 1 }; o[name] == 1` — any `name` but `:a` reads nil, so the comparison is not always truthy.
        expect(dispatch(receiver: shape, method_name: :[], args: [computed_key])).to eq(values_or_nil)
        untyped = Rigor::Type::Combinator.untyped
        expect(dispatch(receiver: shape, method_name: :[], args: [untyped])).to eq(values_or_nil)
      end

      it "answers `dig` and `values_at` with the same nil-bearing step" do
        expect(dispatch(receiver: shape, method_name: :dig, args: [computed_key])).to eq(values_or_nil)
        result = dispatch(receiver: shape, method_name: :values_at, args: [constant(:a), computed_key])
        expect(result).to eq(tuple(constant(1), values_or_nil))
      end

      it "defers on the empty shape, which a computed-key read shows was filled where the analysis did not see" do
        # `h = {}; xs.each { |x| h[x] = h[x] ? h[x] + 1 : 1 }` — `Constant[nil]` would fold the guard always-falsey.
        expect(dispatch(receiver: hash_shape({}), method_name: :[], args: [computed_key])).to be_nil
        expect(dispatch(receiver: hash_shape({}), method_name: :dig, args: [computed_key])).to be_nil
      end

      it "defers `fetch`, which raises rather than returning nil on a miss" do
        expect(dispatch(receiver: shape, method_name: :fetch, args: [computed_key])).to be_nil
      end

      it "defers on an open shape, whose undeclared keys may hold any value" do
        open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
        expect(dispatch(receiver: open_shape, method_name: :[], args: [computed_key])).to be_nil
        expect(dispatch(receiver: open_shape, method_name: :dig, args: [computed_key])).to be_nil
      end

      it "keeps a union of declared literal keys exact — no key in it can miss" do
        both = Rigor::Type::Combinator.union(constant(:a), constant(:b))
        exact = Rigor::Type::Combinator.union(constant(1), constant("two"))
        expect(dispatch(receiver: shape, method_name: :[], args: [both])).to eq(exact)
        expect(dispatch(receiver: shape, method_name: :fetch, args: [both])).to eq(exact)
      end

      it "reads a union with an undeclared member as a computed key, never as a lone Constant[nil]" do
        # `counts = { total: 0 }; %i[a b a].each { |k| counts[k] = counts[k] ? counts[k] + 1 : 1 }` — the shape
        # the loop body sees omits what earlier iterations stored, so the per-member answer is a stale `nil`.
        partial = Rigor::Type::Combinator.union(constant(:a), constant(:missing))
        expect(dispatch(receiver: shape, method_name: :[], args: [partial])).to eq(values_or_nil)
        undeclared = Rigor::Type::Combinator.union(constant(:x), constant(:y))
        expect(dispatch(receiver: shape, method_name: :[], args: [undeclared])).to eq(values_or_nil)
        expect(dispatch(receiver: hash_shape({}), method_name: :[], args: [undeclared])).to be_nil
        expect(dispatch(receiver: shape, method_name: :fetch, args: [partial])).to be_nil
      end

      it "defers `fetch` on a union reaching an optional key, which may be absent" do
        optional = Rigor::Type::Combinator.hash_shape_of({ a: constant(1), b: constant(2) }, optional_keys: [:b])
        both = Rigor::Type::Combinator.union(constant(:a), constant(:b))
        expect(dispatch(receiver: optional, method_name: :fetch, args: [both])).to be_nil
      end
    end

    it "resolves a scalar key absent from the shape to Constant[nil]" do
      expect(dispatch(receiver: shape, method_name: :[], args: [constant(1)])).to eq(constant(nil))
    end

    it "falls through for multi-arg dig when the intermediate is a non-shape Constant" do
      # shape.dig(:a, :b) — :a resolves to Constant[1], which is neither nil nor a shape, so the chain cannot continue.
      expect(dispatch(receiver: shape, method_name: :dig, args: [constant(:a), constant(:b)])).to be_nil
    end

    it "folds keys to a Tuple of Constant<Symbol> for a closed shape (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :keys))
        .to eq(Rigor::Type::Combinator.tuple_of(constant(:a), constant(:b)))
    end

    it "folds values to a Tuple of per-key entry types for a closed shape (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :values))
        .to eq(Rigor::Type::Combinator.tuple_of(constant(1), constant("two")))
    end

    it "folds count to Constant<size> for a closed shape (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :count)).to eq(constant(2))
    end

    it "folds empty? to Constant<false> for a non-empty closed shape (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :empty?)).to eq(constant(false))
    end

    it "folds empty? to Constant<true> for an empty closed shape (v0.0.7)" do
      empty_shape = Rigor::Type::Combinator.hash_shape_of({})
      expect(dispatch(receiver: empty_shape, method_name: :empty?)).to eq(constant(true))
    end

    it "folds any? to Constant<true> for a non-empty closed shape (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :any?)).to eq(constant(true))
    end

    it "folds to_a to a per-entry Tuple of 2-Tuples (v0.0.7)" do
      result = dispatch(receiver: shape, method_name: :to_a)
      expect(result).to be_a(Rigor::Type::Tuple)
      expect(result.elements.map { |e| e.elements.map(&:value) })
        .to eq([[:a, 1], [:b, "two"]])
    end

    it "folds to_h to the receiver shape itself" do
      expect(dispatch(receiver: shape, method_name: :to_h)).to eq(shape)
    end

    it "folds first to a 2-Tuple of (first key, first value) (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :first))
        .to eq(Rigor::Type::Combinator.tuple_of(constant(:a), constant(1)))
    end

    it "folds first to Constant[nil] for an empty closed shape (v0.0.7)" do
      empty = Rigor::Type::Combinator.hash_shape_of({})
      expect(dispatch(receiver: empty, method_name: :first)).to eq(constant(nil))
    end

    it "folds flatten to a per-position [k_1, v_1, k_2, v_2, …] Tuple (v0.0.7)" do
      expect(dispatch(receiver: shape, method_name: :flatten))
        .to eq(Rigor::Type::Combinator.tuple_of(constant(:a), constant(1), constant(:b), constant("two")))
    end

    it "folds compact to drop Constant[nil] entries (v0.0.7)" do
      with_nil = hash_shape(a: constant(1), b: constant(nil), c: constant(3))
      expect(dispatch(receiver: with_nil, method_name: :compact))
        .to eq(hash_shape(a: constant(1), c: constant(3)))
    end

    it "declines compact when a value is non-Constant (no decidable nil set)" do
      mixed = hash_shape(a: constant(1), b: Rigor::Type::Combinator.nominal_of("Integer"))
      expect(dispatch(receiver: mixed, method_name: :compact)).to be_nil
    end

    it "folds invert to a HashShape with values as keys when values are Symbols" do
      symbol_valued = hash_shape(a: constant(:one), b: constant(:two))
      result = dispatch(receiver: symbol_valued, method_name: :invert)
      expect(result).to eq(hash_shape(one: constant(:a), two: constant(:b)))
    end

    it "folds invert when values are Integers (a valid scalar key kind)" do
      expect(dispatch(receiver: shape, method_name: :invert))
        .to eq(hash_shape(1 => constant(:a), "two" => constant(:b)))
    end

    it "declines invert when a value is not a scalar key kind" do
      range_valued = hash_shape(a: constant(1..2))
      expect(dispatch(receiver: range_valued, method_name: :invert)).to be_nil
    end

    it "declines invert on duplicate values" do
      dup = hash_shape(a: constant(:x), b: constant(:x))
      expect(dispatch(receiver: dup, method_name: :invert)).to be_nil
    end

    it "folds merge of two closed HashShapes" do
      other = hash_shape(c: constant(true))
      result = dispatch(receiver: shape, method_name: :merge, args: [other])
      expect(result).to eq(hash_shape(a: constant(1), b: constant("two"), c: constant(true)))
    end

    it "right-hand entries override left-hand entries on key collision in merge" do
      override = hash_shape(a: constant(99))
      result = dispatch(receiver: shape, method_name: :merge, args: [override])
      expect(result).to eq(hash_shape(a: constant(99), b: constant("two")))
    end

    it "falls through for unrecognised method names" do
      expect(dispatch(receiver: shape, method_name: :weird_method)).to be_nil
    end
  end

  describe "Tuple#dig (Slice 5 phase 2 sub-phase 2)" do
    it "resolves a single-arg dig identically to []" do
      t = tuple(constant(10), constant(20))
      expect(dispatch(receiver: t, method_name: :dig, args: [constant(0)])).to eq(constant(10))
    end

    it "returns Constant[nil] for an out-of-range single-arg dig" do
      t = tuple(constant(10), constant(20))
      expect(dispatch(receiver: t, method_name: :dig, args: [constant(5)])).to eq(constant(nil))
    end

    it "chains Tuple -> HashShape lookups" do
      inner = hash_shape(name: constant("Alice"))
      t = tuple(inner, constant(42))
      expect(
        dispatch(receiver: t, method_name: :dig, args: [constant(0), constant(:name)])
      ).to eq(constant("Alice"))
    end

    it "returns Constant[nil] when a chain step misses on the inner HashShape" do
      inner = hash_shape(name: constant("Alice"))
      t = tuple(inner)
      expect(
        dispatch(receiver: t, method_name: :dig, args: [constant(0), constant(:missing)])
      ).to eq(constant(nil))
    end

    it "short-circuits on a Constant[nil] member of the chain" do
      t = tuple(constant(nil), constant(42))
      expect(
        dispatch(receiver: t, method_name: :dig, args: [constant(0), constant(:any)])
      ).to eq(constant(nil))
    end

    it "falls through when an intermediate is a non-shape, non-nil Constant" do
      t = tuple(constant(1))
      expect(
        dispatch(receiver: t, method_name: :dig, args: [constant(0), constant(:k)])
      ).to be_nil
    end

    it "falls through when the first arg is non-static" do
      t = tuple(constant(1), constant(2))
      dyn = Rigor::Type::Combinator.untyped
      expect(dispatch(receiver: t, method_name: :dig, args: [dyn])).to be_nil
    end
  end

  describe "HashShape#dig (Slice 5 phase 2 sub-phase 2)" do
    it "chains HashShape -> HashShape lookups" do
      inner = hash_shape(zip: constant("00000"))
      shape = hash_shape(addr: inner)
      expect(
        dispatch(receiver: shape, method_name: :dig, args: [constant(:addr), constant(:zip)])
      ).to eq(constant("00000"))
    end

    it "chains HashShape -> Tuple lookups" do
      inner = tuple(constant("a"), constant("b"))
      shape = hash_shape(letters: inner)
      expect(
        dispatch(receiver: shape, method_name: :dig, args: [constant(:letters), constant(1)])
      ).to eq(constant("b"))
    end

    it "returns Constant[nil] for a missing top-level key in a multi-arg dig" do
      shape = hash_shape(a: constant(1))
      expect(
        dispatch(receiver: shape, method_name: :dig, args: [constant(:missing), constant(:k)])
      ).to eq(constant(nil))
    end

    it "short-circuits on a nil intermediate" do
      shape = hash_shape(addr: constant(nil))
      expect(
        dispatch(receiver: shape, method_name: :dig, args: [constant(:addr), constant(:zip)])
      ).to eq(constant(nil))
    end
  end

  describe "HashShape#values_at (Slice 5 phase 2 sub-phase 2)" do
    let(:shape) { hash_shape(a: constant(1), b: constant("two")) }

    it "returns a Tuple of per-key values for static keys" do
      result = dispatch(receiver: shape, method_name: :values_at, args: [constant(:a), constant(:b)])
      expect(result).to be_a(Rigor::Type::Tuple)
      expect(result.elements).to eq([constant(1), constant("two")])
    end

    it "fills missing keys with Constant[nil]" do
      result = dispatch(receiver: shape, method_name: :values_at, args: [constant(:a), constant(:missing)])
      expect(result.elements).to eq([constant(1), constant(nil)])
    end

    it "supports a single-key call" do
      result = dispatch(receiver: shape, method_name: :values_at, args: [constant(:a)])
      expect(result.elements).to eq([constant(1)])
    end

    it "falls through when any argument is non-static on an open shape" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      dyn = Rigor::Type::Combinator.untyped
      expect(
        dispatch(receiver: open_shape, method_name: :values_at, args: [constant(:a), dyn])
      ).to be_nil
    end

    it "falls through when called with no arguments" do
      expect(dispatch(receiver: shape, method_name: :values_at, args: [])).to be_nil
    end
  end

  describe "HashShape#none? (no-arg, no-block)" do
    it "folds none? to Constant<true> for an empty closed shape" do
      empty = Rigor::Type::Combinator.hash_shape_of({})
      expect(dispatch(receiver: empty, method_name: :none?)).to eq(constant(true))
    end

    it "folds none? to Constant<false> for a non-empty closed shape" do
      shape = hash_shape(a: constant(1), b: constant("two"))
      expect(dispatch(receiver: shape, method_name: :none?)).to eq(constant(false))
    end

    it "falls through for open shapes" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      expect(dispatch(receiver: open_shape, method_name: :none?)).to be_nil
    end

    it "falls through when called with arguments" do
      shape = hash_shape(a: constant(1))
      expect(dispatch(receiver: shape, method_name: :none?, args: [constant(:a)])).to be_nil
    end
  end

  describe "HashShape#slice (Slice 5 phase 2)" do
    let(:shape) { hash_shape(a: constant(1), b: constant("two"), c: constant(true)) }

    it "returns a sub-HashShape containing only the specified keys" do
      result = dispatch(receiver: shape, method_name: :slice, args: [constant(:a), constant(:c)])
      expect(result).to eq(hash_shape(a: constant(1), c: constant(true)))
    end

    it "omits keys not present in the shape" do
      result = dispatch(receiver: shape, method_name: :slice, args: [constant(:a), constant(:missing)])
      expect(result).to eq(hash_shape(a: constant(1)))
    end

    it "supports string keys" do
      string_shape = hash_shape("x" => constant(1), "y" => constant(2))
      result = dispatch(receiver: string_shape, method_name: :slice, args: [constant("x")])
      expect(result).to eq(hash_shape("x" => constant(1)))
    end

    it "falls through for open shapes" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      expect(dispatch(receiver: open_shape, method_name: :slice, args: [constant(:a)])).to be_nil
    end

    it "falls through when any argument is non-static" do
      dyn = Rigor::Type::Combinator.untyped
      expect(dispatch(receiver: shape, method_name: :slice, args: [constant(:a), dyn])).to be_nil
    end

    it "falls through when called with no arguments" do
      expect(dispatch(receiver: shape, method_name: :slice, args: [])).to be_nil
    end

    it "returns keys in argument order, matching Ruby's Hash#slice semantics" do
      # Ruby's Hash#slice follows argument order, not receiver insertion order: { a:, b:, c: }.slice(:c, :a) => { c:, a:
      # }
      result = dispatch(receiver: shape, method_name: :slice, args: [constant(:c), constant(:a)])
      expect(result.pairs.keys).to eq(%i[c a])
    end
  end

  describe "HashShape#except (Slice 5 phase 2)" do
    let(:shape) { hash_shape(a: constant(1), b: constant("two"), c: constant(true)) }

    it "returns a sub-HashShape with the specified keys removed" do
      result = dispatch(receiver: shape, method_name: :except, args: [constant(:a)])
      expect(result).to eq(hash_shape(b: constant("two"), c: constant(true)))
    end

    it "ignores keys not present in the shape" do
      result = dispatch(receiver: shape, method_name: :except, args: [constant(:a), constant(:missing)])
      expect(result).to eq(hash_shape(b: constant("two"), c: constant(true)))
    end

    it "supports string keys" do
      string_shape = hash_shape("x" => constant(1), "y" => constant(2))
      result = dispatch(receiver: string_shape, method_name: :except, args: [constant("x")])
      expect(result).to eq(hash_shape("y" => constant(2)))
    end

    it "falls through for open shapes" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      expect(dispatch(receiver: open_shape, method_name: :except, args: [constant(:a)])).to be_nil
    end

    it "falls through when any argument is non-static" do
      dyn = Rigor::Type::Combinator.untyped
      expect(dispatch(receiver: shape, method_name: :except, args: [constant(:a), dyn])).to be_nil
    end

    it "falls through when called with no arguments" do
      expect(dispatch(receiver: shape, method_name: :except, args: [])).to be_nil
    end
  end

  describe "HashShape#has_key? / #key? / #member? / #include? (Slice 5 phase 2)" do
    let(:shape) { hash_shape(a: constant(1), b: constant("two")) }

    it "folds has_key? to Constant<true> for a known key" do
      expect(dispatch(receiver: shape, method_name: :has_key?, args: [constant(:a)])).to eq(constant(true))
    end

    it "folds has_key? to Constant<false> for a missing key" do
      expect(dispatch(receiver: shape, method_name: :has_key?, args: [constant(:missing)])).to eq(constant(false))
    end

    it "folds key? identically to has_key?" do
      expect(dispatch(receiver: shape, method_name: :key?, args: [constant(:b)])).to eq(constant(true))
      expect(dispatch(receiver: shape, method_name: :key?, args: [constant(:missing)])).to eq(constant(false))
    end

    it "folds member? identically to has_key?" do
      expect(dispatch(receiver: shape, method_name: :member?, args: [constant(:a)])).to eq(constant(true))
      expect(dispatch(receiver: shape, method_name: :member?, args: [constant(:missing)])).to eq(constant(false))
    end

    it "folds include? identically to has_key?" do
      expect(dispatch(receiver: shape, method_name: :include?, args: [constant(:a)])).to eq(constant(true))
      expect(dispatch(receiver: shape, method_name: :include?, args: [constant(:missing)])).to eq(constant(false))
    end

    it "supports string keys" do
      string_shape = hash_shape("k" => constant(42))
      present = dispatch(receiver: string_shape, method_name: :has_key?, args: [constant("k")])
      absent  = dispatch(receiver: string_shape, method_name: :has_key?, args: [constant("missing")])
      expect(present).to eq(constant(true))
      expect(absent).to eq(constant(false))
    end

    it "falls through for open shapes" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      expect(dispatch(receiver: open_shape, method_name: :has_key?, args: [constant(:a)])).to be_nil
    end

    it "falls through when the argument is non-static" do
      dyn = Rigor::Type::Combinator.untyped
      expect(dispatch(receiver: shape, method_name: :has_key?, args: [dyn])).to be_nil
    end

    it "folds a scalar-key argument absent from the shape to Constant[false]" do
      expect(dispatch(receiver: shape, method_name: :has_key?, args: [constant(1)])).to eq(constant(false))
    end
  end

  describe "non-shape receivers" do
    it "returns nil for any non-Tuple/HashShape receiver (excluding the size tier below)" do
      expect(dispatch(receiver: constant(1), method_name: :first)).to be_nil
      nominal = Rigor::Type::Combinator.nominal_of(Array)
      expect(dispatch(receiver: nominal, method_name: :first)).to be_nil
    end
  end

  describe "Nominal#size / #length / #bytesize on container types" do
    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)
    def non_negative_int = Rigor::Type::Combinator.non_negative_int

    it "tightens Array#size / #length / #count to non_negative_int" do
      %i[size length count].each do |sel|
        expect(dispatch(receiver: nominal("Array"), method_name: sel)).to eq(non_negative_int)
      end
    end

    it "tightens String#length / #size / #bytesize to non_negative_int" do
      %i[length size bytesize].each do |sel|
        expect(dispatch(receiver: nominal("String"), method_name: sel)).to eq(non_negative_int)
      end
    end

    it "tightens Hash / Set #size to non_negative_int" do
      %w[Hash Set].each do |klass|
        expect(dispatch(receiver: nominal(klass), method_name: :size)).to eq(non_negative_int)
      end
    end

    # #4315 — Ruby: `(1..3).size # => 3`, `("a".."c").size # => nil`.
    describe "Range#size" do
      let(:environment) { Rigor::Environment.default }
      let(:scope) { Rigor::Scope.empty(environment: environment) }

      def range_of(*args) = Rigor::Type::Combinator.nominal_of("Range", type_args: args)
      def union(*members) = Rigor::Type::Combinator.union(*members)

      # The tier's answer for `receiver.method_name`, the mark a typing reader sees on the call, and the one a reader
      # that reports sees.
      def read(receiver, method_name = :size)
        node = Prism.parse("r.#{method_name}").value.statements.body.first
        context = cc(receiver: receiver, method_name: method_name, args: [], environment: environment,
                     scope: scope, call_node: node)
        [described_class.try_dispatch(context), scope.optimistic_origin(node),
         scope.optimistic_origin(node, report: true)]
      end

      def reads(elements) = elements.map { |element| read(range_of(element)) }

      it "takes no mark where every member of the element type but nil is a core number" do
        elements = %w[Integer Numeric Float Rational Complex].map { |name| nominal(name) }
        elements += [constant(nil), constant(1), Rigor::Type::Combinator.integer_range(0, 5),
                     union(nominal("Integer"), constant(nil)), union(nominal("Integer"), nominal("Float")),
                     union(nominal("Integer"), nominal("NilClass"))]
        elements += [Rigor::Type::Combinator.non_zero_int, Rigor::Type::Combinator.float_range(0.0, 1.0)]

        expect(reads(elements)).to all(eq([non_negative_int, nil, nil]))
      end

      it "takes a mark only a reader that reports sees for every other range" do
        elements = %w[String Symbol Time Object Comparable NoSuchClass].map { |name| nominal(name) }
        elements += [constant("a"), Rigor::Type::Combinator.non_empty_string, tuple(constant(1)),
                     Rigor::Type::Combinator.untyped, union(nominal("Integer"), nominal("String")),
                     union(nominal("String"), constant(nil))]

        expect(reads(elements)).to all(eq([non_negative_int, nil, :derived]))
        expect(read(nominal("Range"))).to eq([non_negative_int, nil, :derived])
      end

      it "marks neither #count nor #length" do
        expect(read(range_of(nominal("String")), :count)).to eq([non_negative_int, nil, nil])
        expect(read(range_of(nominal("String")), :length)).to eq([non_negative_int, nil, nil])
      end
    end

    it "declines for arity-bearing calls (size with an argument)" do
      expect(
        dispatch(receiver: nominal("Array"), method_name: :size, args: [constant(1)])
      ).to be_nil
    end

    it "declines for unrelated nominals" do
      expect(dispatch(receiver: nominal("Integer"), method_name: :size)).to be_nil
      expect(dispatch(receiver: nominal("Foo"), method_name: :length)).to be_nil
    end

    it "declines for non-size/length selectors on container nominals" do
      expect(dispatch(receiver: nominal("Array"), method_name: :first)).to be_nil
    end
  end

  describe "Refined<String> projections (v0.1.1 Track 1 slice 2)" do
    def universal_int = Rigor::Type::Combinator.universal_int

    context "with a decimal-int-string receiver" do
      let(:receiver) { Rigor::Type::Combinator.decimal_int_string }

      it "narrows `to_i` to universal-int (signed: `\"-7\".to_i == -7`)" do
        # The decimal-int-string predicate `/\A-?\d+\z/` admits a leading sign, so a `"-7"` inhabitant parses to a
        # negative Integer — the result is a plain (signed) Integer, NOT non-negative-int. `String#to_i` is total, so
        # the projection stays sound.
        expect(dispatch(receiver: receiver, method_name: :to_i)).to eq(universal_int)
      end

      it "narrows `to_int` to universal-int (signed)" do
        expect(dispatch(receiver: receiver, method_name: :to_int)).to eq(universal_int)
      end

      it "preserves the refinement across `#downcase` / `#upcase` (digit-only is case-invariant)" do
        expect(dispatch(receiver: receiver, method_name: :downcase)).to eq(receiver)
        expect(dispatch(receiver: receiver, method_name: :upcase)).to eq(receiver)
      end
    end

    context "with a numeric-string receiver" do
      let(:receiver) { Rigor::Type::Combinator.numeric_string }

      it "declines `to_i` / `to_int` — the full numeric-literal grammar is not non-negative-int" do
        # `"1.5".to_i` truncates, `"-3".to_i` is negative, `"2i"` is not an Integer at all, so projecting to
        # non-negative-int would be unsound; the projection falls through to RBS Integer.
        expect(dispatch(receiver: receiver, method_name: :to_i)).to be_nil
        expect(dispatch(receiver: receiver, method_name: :to_int)).to be_nil
      end

      it "preserves the refinement across `#downcase` but drops to base String on `#upcase`" do
        # downcasing a numeric literal stays a valid literal (hex digits / `0X` / `E` lowercase fine); upcasing breaks
        # the lowercase-only rational / imaginary suffixes (`"1r"` → `"1R"`), so the refinement soundly drops to plain
        # String.
        expect(dispatch(receiver: receiver, method_name: :downcase)).to eq(receiver)
        expect(dispatch(receiver: receiver, method_name: :upcase)).to eq(Rigor::Type::Combinator.nominal_of("String"))
      end
    end

    it "declines for `to_i` on non-digit refinements (lowercase/uppercase strings parse as 0)" do
      [Rigor::Type::Combinator.lowercase_string, Rigor::Type::Combinator.uppercase_string].each do |t|
        expect(dispatch(receiver: t, method_name: :to_i)).to be_nil
      end
    end

    it "declines for `to_i` with an explicit base argument (slice 2 covers no-arg only)" do
      receiver = Rigor::Type::Combinator.decimal_int_string
      expect(dispatch(receiver: receiver, method_name: :to_i, args: [constant(10)])).to be_nil
    end
  end

  describe "IntegerRange#to_s precision (v0.1.1 Track 1 slice 5b)" do
    let(:non_negative) { Rigor::Type::Combinator.non_negative_int }
    let(:positive) { Rigor::Type::Combinator.positive_int }
    let(:bounded_non_negative) { Rigor::Type::Combinator.integer_range(0, 99) }
    let(:negative) { Rigor::Type::Combinator.negative_int }
    let(:signed) { Rigor::Type::Combinator.integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 5) }

    it "narrows non-negative-int#to_s (no args) to decimal-int-string" do
      expect(dispatch(receiver: non_negative, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.decimal_int_string)
    end

    it "narrows positive-int#to_s to decimal-int-string" do
      expect(dispatch(receiver: positive, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.decimal_int_string)
    end

    it "narrows bounded non-negative range #to_s to decimal-int-string" do
      expect(dispatch(receiver: bounded_non_negative, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.decimal_int_string)
    end

    it "narrows non-negative-int#to_s(16) to non-empty-string, NEVER hex-int-string (#1004)" do
      # `hex-int-string`'s predicate REQUIRES the `0x` prefix (`refined.rb`); `255.to_s(16)` is `"ff"`,
      # with no prefix, so the old `hex-int-string` answer was false of every value this producer emits.
      expect(dispatch(receiver: non_negative, method_name: :to_s, args: [constant(16)]))
        .to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "narrows non-negative-int#to_s(8) to non-empty-string, NEVER octal-int-string (#1004)" do
      # Same unsoundness for the `0o` prefix: `64.to_s(8)` is `"100"`, no leading zero.
      expect(dispatch(receiver: non_negative, method_name: :to_s, args: [constant(8)]))
        .to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "narrows to_s for any other base to non-empty-string too, instead of declining (#1004)" do
      # Matches the `Nominal[Integer]` tier below (#993 / #1001): every non-10 base reaches the same
      # `non-empty-string` floor, so a base Rigor has no digit-alphabet carrier for (2, 36, ...) is no
      # longer a special "decline" case.
      [2, 7, 36].each do |b|
        expect(dispatch(receiver: non_negative, method_name: :to_s, args: [constant(b)]))
          .to eq(Rigor::Type::Combinator.non_empty_string)
      end
    end

    it "declines on signed ranges (the result could carry a leading `-`)" do
      expect(dispatch(receiver: negative, method_name: :to_s)).to be_nil
      expect(dispatch(receiver: signed, method_name: :to_s)).to be_nil
    end

    it "declines when the base argument is not a Constant<Integer>" do
      nominal_int = Rigor::Type::Combinator.nominal_of("Integer")
      expect(dispatch(receiver: non_negative, method_name: :to_s, args: [nominal_int])).to be_nil
    end

    it "declines for non-`to_s` selectors on IntegerRange receivers" do
      expect(dispatch(receiver: non_negative, method_name: :inspect)).to be_nil
    end
  end

  describe "to_s producer / refinement predicate soundness (#1004)" do
    # The bug #1004 fixes: a producer projected `hex-int-string` / `octal-int-string` for values
    # that predicate REJECTS (`refined.rb`'s `HEX_INT_STRING_PATTERN` / `OCTAL_INT_STRING_PATTERN`
    # require the `0x` / `0o` prefix; `Integer#to_s(base)` never emits one). A hand-picked example
    # would not have caught this — the original producer's own hand-picked examples were exactly
    # the values it got wrong. Instead this runs the REAL Ruby `to_s(base)` computation for a
    # handful of receivers and asserts the refinement the engine assigns actually accepts the
    # result, via the same `accepts` path `Inference::Acceptance` uses at runtime.
    def refinement_accepts?(refinement, value)
      constant = Rigor::Type::Combinator.constant_of(value)
      refinement.respond_to?(:matches?) ? refinement.matches?(value) : refinement.accepts(constant).yes?
    end

    it "IntegerRange#to_s(base): the assigned refinement accepts to_s's real output, for every base and receiver" do
      receivers_and_samples = {
        Rigor::Type::Combinator.non_negative_int => [0, 1, 15, 16, 64, 100, 255, 4096],
        Rigor::Type::Combinator.positive_int => [1, 8, 64, 100],
        Rigor::Type::Combinator.integer_range(0, 99) => [0, 8, 42, 99]
      }
      bases = [8, 10, 16, 2, 36]

      receivers_and_samples.each do |receiver, samples|
        bases.each do |base|
          result = dispatch(receiver: receiver, method_name: :to_s, args: [constant(base)])
          next if result.nil?

          samples.each do |n|
            actual = n.to_s(base)
            expect(refinement_accepts?(result, actual)).to be(true),
                                                           "#{receiver.describe}#to_s(#{base}) projected " \
                                                           "#{result.describe}, which rejects #{actual.inspect} " \
                                                           "(the real to_s of #{n})"
          end
        end
      end
    end

    it "Nominal[Integer]#to_s(base): the assigned refinement accepts to_s's real output, including negatives" do
      nominal_int = Rigor::Type::Combinator.nominal_of("Integer")
      bases = [8, 10, 16, 2, 36]
      samples = [-255, -7, 0, 1, 64, 255]

      bases.each do |base|
        result = dispatch(receiver: nominal_int, method_name: :to_s, args: [constant(base)])
        next if result.nil?

        samples.each do |n|
          actual = n.to_s(base)
          expect(refinement_accepts?(result, actual)).to be(true),
                                                         "Nominal[Integer]#to_s(#{base}) projected " \
                                                         "#{result.describe}, which rejects #{actual.inspect} " \
                                                         "(the real to_s of #{n})"
        end
      end
    end
  end

  describe "Nominal[Integer]#to_s / #inspect precision (#993)" do
    let(:nominal_int) { Rigor::Type::Combinator.nominal_of("Integer") }

    it "narrows to_s (no args) to decimal-int-string regardless of sign" do
      expect(dispatch(receiver: nominal_int, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.decimal_int_string)
    end

    it "narrows to_s(10) to decimal-int-string" do
      expect(dispatch(receiver: nominal_int, method_name: :to_s, args: [constant(10)]))
        .to eq(Rigor::Type::Combinator.decimal_int_string)
    end

    it "narrows to_s(base) for a non-decimal base to non-empty-string only" do
      expect(dispatch(receiver: nominal_int, method_name: :to_s, args: [constant(16)]))
        .to eq(Rigor::Type::Combinator.non_empty_string)
      expect(dispatch(receiver: nominal_int, method_name: :to_s, args: [constant(8)]))
        .to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "narrows to_s(base) to non-empty-string when the base is not statically known" do
      dynamic_base = Rigor::Type::Combinator.nominal_of("Integer")
      expect(dispatch(receiver: nominal_int, method_name: :to_s, args: [dynamic_base]))
        .to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "narrows inspect (no args) the same as the no-arg to_s" do
      expect(dispatch(receiver: nominal_int, method_name: :inspect))
        .to eq(Rigor::Type::Combinator.decimal_int_string)
    end

    it "declines inspect called with an argument" do
      expect(dispatch(receiver: nominal_int, method_name: :inspect, args: [constant(2)])).to be_nil
    end
  end

  describe "Nominal[Float]#to_s / #inspect precision (#993)" do
    let(:nominal_float) { Rigor::Type::Combinator.nominal_of("Float") }

    it "narrows to_s / inspect to non-empty-string with no finiteness proof on the receiver" do
      expect(dispatch(receiver: nominal_float, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.non_empty_string)
      expect(dispatch(receiver: nominal_float, method_name: :inspect))
        .to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "never claims numeric-string for a bare Float (Infinity/-Infinity/NaN print as non-numeric strings)" do
      expect(dispatch(receiver: nominal_float, method_name: :to_s))
        .not_to eq(Rigor::Type::Combinator.numeric_string)
    end

    it "declines to_s / inspect called with an argument" do
      expect(dispatch(receiver: nominal_float, method_name: :to_s, args: [constant(2)])).to be_nil
      expect(dispatch(receiver: nominal_float, method_name: :inspect, args: [constant(2)])).to be_nil
    end
  end

  describe "FloatRange#to_s / #inspect precision (#993)" do
    it "narrows finite-float#to_s / #inspect to numeric-string" do
      expect(dispatch(receiver: Rigor::Type::Combinator.finite_float, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.numeric_string)
      expect(dispatch(receiver: Rigor::Type::Combinator.finite_float, method_name: :inspect))
        .to eq(Rigor::Type::Combinator.numeric_string)
    end

    it "narrows a bounded finite sub-range to numeric-string" do
      range = Rigor::Type::Combinator.float_range(0.0, 10.0)
      expect(dispatch(receiver: range, method_name: :to_s)).to eq(Rigor::Type::Combinator.numeric_string)
    end

    it "does NOT narrow Float[0.0..] to numeric-string (its endless end is +Infinity)" do
      range = Rigor::Type::Combinator.float_range(0.0, Float::INFINITY)
      expect(dispatch(receiver: range, method_name: :to_s)).to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "narrows Float[0.0...Float::INFINITY] to numeric-string (the exclusive end excludes +Infinity)" do
      range = Rigor::Type::Combinator.float_range(0.0, Float::INFINITY, exclude_end: true)
      expect(dispatch(receiver: range, method_name: :to_s)).to eq(Rigor::Type::Combinator.numeric_string)
    end

    it "does NOT narrow non-nan-float to numeric-string (it still admits both infinities)" do
      expect(dispatch(receiver: Rigor::Type::Combinator.non_nan_float, method_name: :to_s))
        .to eq(Rigor::Type::Combinator.non_empty_string)
    end

    it "declines to_s / inspect called with an argument" do
      range = Rigor::Type::Combinator.finite_float
      expect(dispatch(receiver: range, method_name: :to_s, args: [constant(2)])).to be_nil
    end

    it "declines for non-`to_s`/`inspect` selectors" do
      expect(dispatch(receiver: Rigor::Type::Combinator.finite_float, method_name: :abs)).to be_nil
    end
  end

  describe "HashShape mid/low-priority handlers (coverage uplift)" do
    let(:two) { hash_shape(a: constant(1), b: constant(2)) }
    let(:one) { hash_shape(a: constant(1)) }
    let(:empty) { hash_shape({}) }

    describe "one?" do
      it "folds to true for a single-pair shape" do
        expect(dispatch(receiver: one, method_name: :one?)).to eq(constant(true))
      end

      it "folds to false for a two-pair or empty shape" do
        expect(dispatch(receiver: two, method_name: :one?)).to eq(constant(false))
        expect(dispatch(receiver: empty, method_name: :one?)).to eq(constant(false))
      end
    end

    describe "entries / to_hash aliases" do
      it "treats entries as to_a" do
        expect(dispatch(receiver: one, method_name: :entries))
          .to eq(dispatch(receiver: one, method_name: :to_a))
      end

      it "treats to_hash as to_h (the receiver shape)" do
        expect(dispatch(receiver: two, method_name: :to_hash)).to eq(two)
      end
    end

    describe "deconstruct_keys" do
      it "returns the receiver shape unchanged" do
        expect(dispatch(receiver: two, method_name: :deconstruct_keys, args: [constant(nil)])).to eq(two)
      end
    end

    describe "fetch_values" do
      it "lifts present keys to a Tuple of values" do
        expect(dispatch(receiver: two, method_name: :fetch_values, args: [constant(:a), constant(:b)]))
          .to eq(tuple(constant(1), constant(2)))
      end

      it "declines when a requested key is missing (KeyError at runtime)" do
        expect(dispatch(receiver: two, method_name: :fetch_values, args: [constant(:a), constant(:z)]))
          .to be_nil
      end
    end

    describe "assoc" do
      it "returns Tuple[key, value] for a known key" do
        expect(dispatch(receiver: two, method_name: :assoc, args: [constant(:b)]))
          .to eq(tuple(constant(:b), constant(2)))
      end

      it "returns Constant[nil] for a missing key" do
        expect(dispatch(receiver: two, method_name: :assoc, args: [constant(:z)]))
          .to eq(constant(nil))
      end
    end

    describe "key (reverse lookup)" do
      it "returns the first matching key" do
        expect(dispatch(receiver: two, method_name: :key, args: [constant(2)])).to eq(constant(:b))
      end

      it "returns Constant[nil] when no value matches" do
        expect(dispatch(receiver: two, method_name: :key, args: [constant(99)])).to eq(constant(nil))
      end
    end

    describe "rassoc (reverse of assoc)" do
      it "returns Tuple[key, value] for the first matching value" do
        expect(dispatch(receiver: two, method_name: :rassoc, args: [constant(2)]))
          .to eq(tuple(constant(:b), constant(2)))
      end

      it "returns Constant[nil] when no value matches" do
        expect(dispatch(receiver: two, method_name: :rassoc, args: [constant(99)]))
          .to eq(constant(nil))
      end
    end

    describe "has_value? / value?" do
      it "folds to true when a value is present" do
        expect(dispatch(receiver: two, method_name: :has_value?, args: [constant(1)])).to eq(constant(true))
        expect(dispatch(receiver: two, method_name: :value?, args: [constant(2)])).to eq(constant(true))
      end

      it "folds to false when no value matches" do
        expect(dispatch(receiver: two, method_name: :has_value?, args: [constant(9)])).to eq(constant(false))
      end
    end

    describe "default / default_proc" do
      it "folds to Constant[nil] for a literal shape" do
        expect(dispatch(receiver: two, method_name: :default)).to eq(constant(nil))
        expect(dispatch(receiver: two, method_name: :default_proc)).to eq(constant(nil))
      end
    end

    describe "containment comparison" do
      it "folds < (proper subset)" do
        expect(dispatch(receiver: one, method_name: :<, args: [two])).to eq(constant(true))
        expect(dispatch(receiver: two, method_name: :<, args: [two])).to eq(constant(false))
      end

      it "folds <= (subset)" do
        expect(dispatch(receiver: two, method_name: :<=, args: [two])).to eq(constant(true))
      end

      it "folds > / >= (superset)" do
        expect(dispatch(receiver: two, method_name: :>, args: [one])).to eq(constant(true))
        expect(dispatch(receiver: two, method_name: :>=, args: [two])).to eq(constant(true))
      end

      it "folds to false when a pair value differs" do
        mismatched = hash_shape(a: constant(99))
        expect(dispatch(receiver: mismatched, method_name: :<=, args: [two])).to eq(constant(false))
      end
    end
  end

  describe "non-empty-string binary operator propagation" do
    let(:non_empty_str) { Rigor::Type::Combinator.non_empty_string }
    let(:nominal_string) { Rigor::Type::Combinator.nominal_of("String") }
    let(:positive_int) { Rigor::Type::Combinator.positive_int }
    let(:non_negative_int) { Rigor::Type::Combinator.non_negative_int }

    describe "non-empty-string receiver + any-string arg → non-empty-string" do
      it "non-empty-string + Nominal[String] → non-empty-string" do
        expect(dispatch(receiver: non_empty_str, method_name: :+, args: [nominal_string])).to eq(non_empty_str)
      end

      it "non-empty-string + non-empty-string → non-empty-string" do
        expect(dispatch(receiver: non_empty_str, method_name: :+, args: [non_empty_str])).to eq(non_empty_str)
      end

      it "non-empty-string + Constant[String] → non-empty-string" do
        expect(dispatch(receiver: non_empty_str, method_name: :+, args: [constant("hi")])).to eq(non_empty_str)
      end
    end

    describe "Nominal[String] / Refined[String] receiver + non-empty-string arg → non-empty-string" do
      it "Nominal[String] + non-empty-string → non-empty-string" do
        expect(dispatch(receiver: nominal_string, method_name: :+, args: [non_empty_str])).to eq(non_empty_str)
      end

      it "lowercase-string + non-empty-string → non-empty-string" do
        lowercase = Rigor::Type::Combinator.lowercase_string
        expect(dispatch(receiver: lowercase, method_name: :+, args: [non_empty_str])).to eq(non_empty_str)
      end

      it "Nominal[String] + Nominal[String] → falls through (nil)" do
        expect(dispatch(receiver: nominal_string, method_name: :+, args: [nominal_string])).to be_nil
      end
    end

    describe "non-empty-string receiver * multiplier" do
      it "non-empty-string * Constant[0] → Constant[\"\"]" do
        expect(dispatch(receiver: non_empty_str, method_name: :*, args: [constant(0)])).to eq(constant(""))
      end

      it "non-empty-string * Constant[3] → non-empty-string" do
        expect(dispatch(receiver: non_empty_str, method_name: :*, args: [constant(3)])).to eq(non_empty_str)
      end

      it "non-empty-string * positive-int → non-empty-string" do
        expect(dispatch(receiver: non_empty_str, method_name: :*, args: [positive_int])).to eq(non_empty_str)
      end

      it "non-empty-string * non-negative-int → falls through (could be 0)" do
        expect(dispatch(receiver: non_empty_str, method_name: :*, args: [non_negative_int])).to be_nil
      end

      it "non-empty-string * Integer[0..0] (exact-zero IntegerRange) → Constant[\"\"]" do
        expect(dispatch(receiver: non_empty_str, method_name: :*,
                        args: [Rigor::Type::Combinator.integer_range(0, 0)])).to eq(constant(""))
      end

      it "non-empty-string * Integer[1..5] (positive IntegerRange) → non-empty-string" do
        expect(dispatch(receiver: non_empty_str, method_name: :*,
                        args: [Rigor::Type::Combinator.integer_range(1, 5)])).to eq(non_empty_str)
      end

      it "non-empty-string * Nominal[Integer] → falls through" do
        expect(dispatch(receiver: non_empty_str, method_name: :*,
                        args: [Rigor::Type::Combinator.nominal_of("Integer")])).to be_nil
      end
    end

    describe "Nominal[String] * Constant[0] → Constant[\"\"]" do
      it "any String * 0 is always empty" do
        expect(dispatch(receiver: nominal_string, method_name: :*, args: [constant(0)])).to eq(constant(""))
      end

      it "Nominal[String] * positive-int falls through (receiver may be empty)" do
        expect(dispatch(receiver: nominal_string, method_name: :*, args: [positive_int])).to be_nil
      end
    end

    describe "non-empty-string preserving unary methods" do
      %i[upcase downcase capitalize swapcase reverse].each do |sel|
        it "non-empty-string.#{sel} → non-empty-string" do
          expect(dispatch(receiver: non_empty_str, method_name: sel)).to eq(non_empty_str)
        end

        it "non-empty-string.#{sel}(arg) falls through (no-arg only)" do
          expect(dispatch(receiver: non_empty_str, method_name: sel, args: [nominal_string])).to be_nil
        end
      end

      it "non-empty-string.strip falls through (strip may empty a whitespace-only string)" do
        expect(dispatch(receiver: non_empty_str, method_name: :strip)).to be_nil
      end
    end
  end

  # Issue #3338 — `pop` removes an element a non-empty array holds; `pop(n)` answers an array and stays with RBS.
  describe "non-empty-array pop" do
    let(:string) { Rigor::Type::Combinator.nominal_of("String") }

    it "answers the element type for argument-free `pop`" do
      receiver = Rigor::Type::Combinator.non_empty_array(string)
      expect(dispatch(receiver: receiver, method_name: :pop)).to eq(string)
    end

    it "falls through for `pop(n)`" do
      receiver = Rigor::Type::Combinator.non_empty_array(string)
      expect(dispatch(receiver: receiver, method_name: :pop, args: [constant(1)])).to be_nil
    end

    it "falls through for a non-empty Hash, which has no `pop`" do
      receiver = Rigor::Type::Combinator.non_empty_hash(string, string)
      expect(dispatch(receiver: receiver, method_name: :pop)).to be_nil
    end
  end

  describe "non-zero-int / positive-int propagation through Integer operations" do
    let(:non_zero) { Rigor::Type::Combinator.non_zero_int }
    let(:positive_int) { Rigor::Type::Combinator.positive_int }
    let(:non_negative_int) { Rigor::Type::Combinator.non_negative_int }
    let(:nominal_integer) { Rigor::Type::Combinator.nominal_of("Integer") }

    describe "non-zero-int unary methods" do
      it "non-zero-int.abs → positive-int (|n| >= 1 for n != 0)" do
        expect(dispatch(receiver: non_zero, method_name: :abs)).to eq(positive_int)
      end

      it "non-zero-int.magnitude → positive-int" do
        expect(dispatch(receiver: non_zero, method_name: :magnitude)).to eq(positive_int)
      end

      it "non-zero-int.-@ → non-zero-int (negation of non-zero is non-zero)" do
        expect(dispatch(receiver: non_zero, method_name: :-@)).to eq(non_zero)
      end

      it "non-zero-int.+@ → non-zero-int (unary plus is identity)" do
        expect(dispatch(receiver: non_zero, method_name: :+@)).to eq(non_zero)
      end

      it "non-zero-int.to_i → non-zero-int (identity)" do
        expect(dispatch(receiver: non_zero, method_name: :to_i)).to eq(non_zero)
      end

      it "non-zero-int.to_int → non-zero-int (identity)" do
        expect(dispatch(receiver: non_zero, method_name: :to_int)).to eq(non_zero)
      end

      it "non-zero-int.zero? → Constant[false]" do
        expect(dispatch(receiver: non_zero, method_name: :zero?)).to eq(constant(false))
      end

      it "non-zero-int.succ falls through (pred/succ may cross zero)" do
        expect(dispatch(receiver: non_zero, method_name: :succ)).to be_nil
      end
    end

    describe "non-zero-int * non-zero-int → non-zero-int" do
      it "non-zero-int * non-zero-int stays non-zero-int" do
        expect(dispatch(receiver: non_zero, method_name: :*, args: [non_zero])).to eq(non_zero)
      end

      it "non-zero-int * positive-int → non-zero-int" do
        expect(dispatch(receiver: non_zero, method_name: :*, args: [positive_int])).to eq(non_zero)
      end

      it "non-zero-int * Constant[3] → non-zero-int" do
        expect(dispatch(receiver: non_zero, method_name: :*, args: [constant(3)])).to eq(non_zero)
      end

      it "non-zero-int * Constant[-2] → non-zero-int" do
        expect(dispatch(receiver: non_zero, method_name: :*, args: [constant(-2)])).to eq(non_zero)
      end

      it "non-zero-int * Nominal[Integer] falls through (receiver×0 could be zero)" do
        expect(dispatch(receiver: non_zero, method_name: :*, args: [nominal_integer])).to be_nil
      end

      it "non-zero-int * Constant[0] → Constant[0] (any n * 0 = 0)" do
        expect(dispatch(receiver: non_zero, method_name: :*, args: [constant(0)])).to eq(constant(0))
      end
    end

    describe "Nominal[Integer] * Constant[0] → Constant[0]" do
      it "any Integer * 0 is always 0" do
        expect(dispatch(receiver: nominal_integer, method_name: :*, args: [constant(0)])).to eq(constant(0))
      end

      it "Nominal[Integer] * positive-int falls through" do
        expect(dispatch(receiver: nominal_integer, method_name: :*, args: [positive_int])).to be_nil
      end
    end
  end

  describe "flatten (B6)" do
    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

    def array_of(*type_args)
      Rigor::Type::Combinator.nominal_of("Array", type_args: type_args)
    end

    describe "Tuple receiver" do
      it "flattens a tuple-of-tuples into a single Tuple" do
        recv = tuple(tuple(constant(1), constant(2)), tuple(constant(3), constant(4)))
        expect(dispatch(receiver: recv, method_name: :flatten))
          .to eq(tuple(constant(1), constant(2), constant(3), constant(4)))
      end

      it "flattens deep nesting fully with no depth argument" do
        recv = tuple(constant(1), tuple(constant(2), tuple(constant(3))))
        expect(dispatch(receiver: recv, method_name: :flatten))
          .to eq(tuple(constant(1), constant(2), constant(3)))
      end

      it "bounds the flatten to a Constant[Integer] depth argument" do
        recv = tuple(constant(1), tuple(constant(2), tuple(constant(3))))
        expect(dispatch(receiver: recv, method_name: :flatten, args: [constant(1)]))
          .to eq(tuple(constant(1), constant(2), tuple(constant(3))))
      end

      it "treats flatten(0) as an identity copy" do
        recv = tuple(tuple(constant(1)))
        expect(dispatch(receiver: recv, method_name: :flatten, args: [constant(0)]))
          .to eq(tuple(tuple(constant(1))))
      end

      it "passes non-Tuple elements through unchanged" do
        recv = tuple(constant(1), array_of(nominal("Integer")))
        expect(dispatch(receiver: recv, method_name: :flatten))
          .to eq(tuple(constant(1), array_of(nominal("Integer"))))
      end

      it "declines on a non-static depth argument" do
        recv = tuple(tuple(constant(1)))
        expect(dispatch(receiver: recv, method_name: :flatten, args: [nominal("Integer")])).to be_nil
      end
    end

    describe "Array[T] nominal receiver" do
      it "joins one nesting level: Array[Array[Integer]] → Array[Integer]" do
        recv = array_of(array_of(nominal("Integer")))
        expect(dispatch(receiver: recv, method_name: :flatten)).to eq(array_of(nominal("Integer")))
      end

      it "returns Array[T] unchanged for a non-nested element type" do
        recv = array_of(nominal("Integer"))
        expect(dispatch(receiver: recv, method_name: :flatten)).to eq(array_of(nominal("Integer")))
      end

      it "declines for a bare Array with no type argument" do
        recv = nominal("Array")
        expect(dispatch(receiver: recv, method_name: :flatten)).to be_nil
      end

      it "declines on a non-static depth argument" do
        recv = array_of(array_of(nominal("Integer")))
        expect(dispatch(receiver: recv, method_name: :flatten, args: [nominal("Integer")])).to be_nil
      end

      # Issue #2427 — `ARGV.map { |x| [x] }` is `Array[[String]]`, whose Tuple element flattens too.
      it "flattens a Tuple element into the union of its elements" do
        recv = array_of(tuple(nominal("String"), tuple(constant(1))))
        expect(dispatch(receiver: recv, method_name: :flatten))
          .to eq(array_of(Rigor::Type::Combinator.union(nominal("String"), constant(1))))
      end

      it "bounds a Tuple element's flatten to the depth argument" do
        recv = array_of(tuple(tuple(nominal("String"))))
        expect(dispatch(receiver: recv, method_name: :flatten, args: [constant(1)]))
          .to eq(array_of(tuple(nominal("String"))))
      end

      it "flattens a Union element member by member" do
        recv = array_of(Rigor::Type::Combinator.union(nominal("Symbol"), tuple(nominal("String"))))
        expect(dispatch(receiver: recv, method_name: :flatten))
          .to eq(array_of(Rigor::Type::Combinator.union(nominal("Symbol"), nominal("String"))))
      end

      # `String#scan(Regexp)`'s RBS answer: flattening the nominal member would surface its optional-group `nil`.
      it "keeps a nominal Array member of a Union element" do
        inner = array_of(Rigor::Type::Combinator.union(nominal("String"), constant(nil)))
        recv = array_of(Rigor::Type::Combinator.union(nominal("String"), inner))
        expect(dispatch(receiver: recv, method_name: :flatten)).to eq(recv)
      end
    end
  end

  describe "compact (T2)" do
    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

    def array_of(*type_args)
      Rigor::Type::Combinator.nominal_of("Array", type_args: type_args)
    end

    it "strips the nil constituent: Array[Node?] → Array[Node]" do
      nilable = Rigor::Type::Combinator.union(nominal("Node"), nominal("NilClass"))
      recv = array_of(nilable)
      expect(dispatch(receiver: recv, method_name: :compact)).to eq(array_of(nominal("Node")))
    end

    it "strips a Constant[nil] constituent" do
      nilable = Rigor::Type::Combinator.union(constant(1), constant(nil))
      recv = array_of(nilable)
      expect(dispatch(receiver: recv, method_name: :compact)).to eq(array_of(constant(1)))
    end

    it "declines (returns nil) for an Array[T] with no nil constituent" do
      recv = array_of(nominal("Integer"))
      expect(dispatch(receiver: recv, method_name: :compact)).to be_nil
    end

    it "declines for a bare Array with no type argument" do
      expect(dispatch(receiver: nominal("Array"), method_name: :compact)).to be_nil
    end

    it "declines when an argument is supplied" do
      recv = array_of(Rigor::Type::Combinator.union(nominal("Node"), nominal("NilClass")))
      expect(dispatch(receiver: recv, method_name: :compact, args: [constant(1)])).to be_nil
    end
  end

  # #121 — the Tuple carrier's set operations. Every one is evaluated by running Ruby's own operator over
  # the unwrapped values, because `Array#&` / `#|` / `#-` use `eql?` / `hash` rather than `==`: `[1] & [1.0]`
  # is empty though `1 == 1.0`, and an equality-based reimplementation folds the wrong answer.
  describe "Tuple set operations (#121)" do
    let(:t) { tuple(constant(1), constant(2), constant(3)) }

    it "folds & / intersection, | / union, and - / difference" do
      expect(dispatch(receiver: t, method_name: :&, args: [tuple(constant(2), constant(3), constant(4))]))
        .to eq(tuple(constant(2), constant(3)))
      expect(dispatch(receiver: t, method_name: :|, args: [tuple(constant(3), constant(4))]))
        .to eq(tuple(constant(1), constant(2), constant(3), constant(4)))
      expect(dispatch(receiver: t, method_name: :-, args: [tuple(constant(2))]))
        .to eq(tuple(constant(1), constant(3)))
      expect(dispatch(receiver: t, method_name: :intersection,
                      args: [tuple(constant(1), constant(2)), tuple(constant(2), constant(3))]))
        .to eq(tuple(constant(2)))
      expect(dispatch(receiver: t, method_name: :difference,
                      args: [tuple(constant(1)), tuple(constant(3))]))
        .to eq(tuple(constant(2)))
      expect(dispatch(receiver: t, method_name: :union, args: [tuple(constant(4))]))
        .to eq(tuple(constant(1), constant(2), constant(3), constant(4)))
    end

    it "reproduces Ruby's eql? membership, not ==" do
      expect(dispatch(receiver: tuple(constant(1)), method_name: :&, args: [tuple(constant(1.0))]))
        .to eq(tuple)
      expect([1] & [1.0]).to eq([])
    end

    it "folds intersect? and the no-block one?" do
      expect(dispatch(receiver: t, method_name: :intersect?, args: [tuple(constant(2))])).to eq(constant(true))
      expect(dispatch(receiver: t, method_name: :intersect?, args: [tuple(constant(9))])).to eq(constant(false))
      expect(dispatch(receiver: t, method_name: :one?)).to eq(constant(false))
      expect(dispatch(receiver: tuple(constant(1), constant(nil), constant(false)), method_name: :one?))
        .to eq(constant(true))
    end

    it "declines when membership is undecidable or the argument is not a shape" do
      opaque = tuple(constant(1), Rigor::Type::Combinator.nominal_of("Object"))
      expect(dispatch(receiver: opaque, method_name: :&, args: [tuple(constant(1))])).to be_nil
      opaque_arg = tuple(constant(1), Rigor::Type::Combinator.nominal_of("Object"))
      expect(dispatch(receiver: t, method_name: :&, args: [opaque_arg])).to be_nil
      # `Array#&` accepts anything with `to_ary`, which a non-Tuple shape cannot prove.
      expect(dispatch(receiver: t, method_name: :&, args: [Rigor::Type::Combinator.nominal_of("Array")])).to be_nil
      expect(dispatch(receiver: t, method_name: :&)).to be_nil
      expect(dispatch(receiver: t, method_name: :one?, args: [constant(1)])).to be_nil
    end
  end

  describe "Tuple#at (#121)" do
    let(:t) { tuple(constant(1), constant(2), constant(3)) }

    it "folds a single static index, including a negative one" do
      expect(dispatch(receiver: t, method_name: :at, args: [constant(0)])).to eq(constant(1))
      expect(dispatch(receiver: t, method_name: :at, args: [constant(-1)])).to eq(constant(3))
    end

    it "declines out of range, like `[]`, rather than proving a nil the RBS tier only calls optional" do
      expect(dispatch(receiver: t, method_name: :at, args: [constant(3)])).to be_nil
      expect(dispatch(receiver: t, method_name: :at, args: [constant(-4)])).to be_nil
    end

    it "declines the arities `Array#at` itself rejects, so no fold stands in for an ArgumentError" do
      expect(dispatch(receiver: t, method_name: :at)).to be_nil
      expect(dispatch(receiver: t, method_name: :at, args: [constant(0), constant(1)])).to be_nil
      expect { [1, 2, 3].at(0, 1) }.to raise_error(ArgumentError)
      # `[]` and `slice` DO take that pair, which is why `at` is not an alias of them.
      expect(dispatch(receiver: t, method_name: :slice, args: [constant(0), constant(2)]))
        .to eq(tuple(constant(1), constant(2)))
    end
  end

  describe "Tuple#inspect / #to_s and HashShape#inspect / #to_s (#121)" do
    let(:t) { tuple(constant(1), constant("a")) }

    it "folds tuple.inspect to the real Array#inspect string when every element is Constant" do
      expect(dispatch(receiver: t, method_name: :inspect)).to eq(constant('[1, "a"]'))
      expect([1, "a"].inspect).to eq('[1, "a"]')
    end

    it "folds tuple.to_s identically to tuple.inspect (Array#to_s is an exact alias)" do
      expect(dispatch(receiver: t, method_name: :to_s)).to eq(dispatch(receiver: t, method_name: :inspect))
    end

    it "folds the empty tuple's inspect to \"[]\"" do
      expect(dispatch(receiver: tuple, method_name: :inspect)).to eq(constant("[]"))
    end

    it "declines when an element is not Constant, but still folds an all-Constant sibling" do
      opaque = tuple(constant(1), Rigor::Type::Combinator.nominal_of("Object"))
      expect(dispatch(receiver: opaque, method_name: :inspect)).to be_nil
      expect(dispatch(receiver: t, method_name: :inspect)).to eq(constant('[1, "a"]'))
    end

    it "declines when called with an argument (Array#inspect takes none)" do
      expect(dispatch(receiver: t, method_name: :inspect, args: [constant(1)])).to be_nil
    end

    it "folds a result exactly at the byte cap, and declines just over it" do
      # `["aaa...a"].inspect` bytesize is element length + 4 (brackets + quotes); 4092 chars lands
      # exactly on TUPLE_JOIN_BYTE_LIMIT (4096), 4093 chars is one byte over.
      at_cap = tuple(constant("a" * 4092))
      over_cap = tuple(constant("a" * 4093))
      expect(dispatch(receiver: at_cap, method_name: :inspect)).to eq(constant(%(["#{'a' * 4092}"])))
      expect(dispatch(receiver: over_cap, method_name: :inspect)).to be_nil
    end

    it "folds hash.inspect to the real Hash#inspect string (Ruby 4.0's `{a: 1}` format) for a closed shape" do
      h = hash_shape(a: constant(1), b: constant("x"))
      expect(dispatch(receiver: h, method_name: :inspect)).to eq(constant('{a: 1, b: "x"}'))
      expect({ a: 1, b: "x" }.inspect).to eq('{a: 1, b: "x"}')
    end

    it "folds hash.to_s identically to hash.inspect (Hash#to_s is an exact alias)" do
      h = hash_shape(a: constant(1))
      expect(dispatch(receiver: h, method_name: :to_s)).to eq(dispatch(receiver: h, method_name: :inspect))
    end

    it "folds the empty closed shape's inspect to \"{}\"" do
      expect(dispatch(receiver: hash_shape({}), method_name: :inspect)).to eq(constant("{}"))
    end

    it "declines on an open shape, but still folds a same-content closed sibling" do
      open_shape = Rigor::Type::Combinator.hash_shape_of({ a: constant(1) }, extra_keys: :open)
      closed_shape = hash_shape(a: constant(1))
      expect(dispatch(receiver: open_shape, method_name: :inspect)).to be_nil
      expect(dispatch(receiver: closed_shape, method_name: :inspect)).to eq(constant("{a: 1}"))
    end

    it "declines on a shape with an optional key, but still folds once the key is required" do
      optional_shape = Rigor::Type::Combinator.hash_shape_of(
        { a: constant(1), b: constant(2) },
        optional_keys: [:b]
      )
      required_shape = hash_shape(a: constant(1), b: constant(2))
      expect(dispatch(receiver: optional_shape, method_name: :inspect)).to be_nil
      expect(dispatch(receiver: required_shape, method_name: :inspect)).to eq(constant("{a: 1, b: 2}"))
    end

    it "declines when a value is not Constant, but still folds an all-Constant sibling" do
      opaque_shape = hash_shape(a: Rigor::Type::Combinator.nominal_of("Object"))
      closed_shape = hash_shape(a: constant(1))
      expect(dispatch(receiver: opaque_shape, method_name: :inspect)).to be_nil
      expect(dispatch(receiver: closed_shape, method_name: :inspect)).to eq(constant("{a: 1}"))
    end

    it "folds a hash result exactly at the byte cap, and declines just over it" do
      # `{a: "aaa...a"}.inspect` bytesize is element length + 7 (`{a: "` + `"}`); 4089 chars lands
      # exactly on TUPLE_JOIN_BYTE_LIMIT (4096), 4090 chars is one byte over.
      at_cap = hash_shape(a: constant("a" * 4089))
      over_cap = hash_shape(a: constant("a" * 4090))
      expect(dispatch(receiver: at_cap, method_name: :inspect)).to eq(constant(%({a: "#{'a' * 4089}"})))
      expect(dispatch(receiver: over_cap, method_name: :inspect)).to be_nil
    end
  end

  describe "Tuple#* (#121)" do
    let(:t) { tuple(constant(1), constant(2)) }

    it "folds a Constant[String] argument identically to #join (the join-alias form)" do
      expect(dispatch(receiver: t, method_name: :*, args: [constant("-")]))
        .to eq(dispatch(receiver: t, method_name: :join, args: [constant("-")]))
      expect(dispatch(receiver: t, method_name: :*, args: [constant("-")])).to eq(constant("1-2"))
    end

    it "folds a Constant[Integer] argument to a repeated Tuple" do
      expect(dispatch(receiver: t, method_name: :*, args: [constant(2)]))
        .to eq(tuple(constant(1), constant(2), constant(1), constant(2)))
    end

    it "folds n == 0 to the empty Tuple" do
      expect(dispatch(receiver: t, method_name: :*, args: [constant(0)])).to eq(tuple)
    end

    it "declines a negative n, but still folds a non-negative sibling" do
      expect(dispatch(receiver: t, method_name: :*, args: [constant(-1)])).to be_nil
      expect { [1, 2] * -1 }.to raise_error(ArgumentError)
      expect(dispatch(receiver: t, method_name: :*, args: [constant(1)])).to eq(t)
    end

    it "folds the element count exactly at the 64-element cap, and declines one past it" do
      single = tuple(constant(1))
      at_cap = dispatch(receiver: single, method_name: :*, args: [constant(64)])
      over_cap = dispatch(receiver: single, method_name: :*, args: [constant(65)])
      expect(at_cap).to eq(tuple(*Array.new(64, constant(1))))
      expect(over_cap).to be_nil
    end

    it "declines a Dynamic argument, but still folds a Constant sibling" do
      dynamic = Rigor::Type::Combinator.nominal_of("Object")
      expect(dispatch(receiver: t, method_name: :*, args: [dynamic])).to be_nil
      expect(dispatch(receiver: t, method_name: :*, args: [constant(2)])).not_to be_nil
    end

    it "declines a Float argument (Array#* only accepts String or Integer)" do
      expect(dispatch(receiver: t, method_name: :*, args: [constant(2.0)])).to be_nil
    end

    it "declines with no arguments or 2+ arguments" do
      expect(dispatch(receiver: t, method_name: :*)).to be_nil
      expect(dispatch(receiver: t, method_name: :*, args: [constant(1), constant(2)])).to be_nil
    end
  end

  describe "ADR-76 WD2 / ADR-78 WD3 — pure self-returners preserve the shape carrier" do
    let(:t) { tuple(constant(1), constant(2), constant(3)) }
    let(:h) { hash_shape(reason: constant("boom")) }

    %i[freeze dup clone itself].each do |m|
      it "returns the Tuple unchanged for `tuple.#{m}`" do
        expect(dispatch(receiver: t, method_name: m)).to eq(t)
      end

      it "returns the HashShape unchanged for `hash.#{m}`" do
        expect(dispatch(receiver: h, method_name: m)).to eq(h)
      end
    end

    it "folds element access through a frozen Tuple (`[…].freeze[i]`)" do
      frozen = dispatch(receiver: t, method_name: :freeze)
      expect(dispatch(receiver: frozen, method_name: :[], args: [constant(0)])).to eq(constant(1))
    end

    it "folds element access through a frozen HashShape (the MESSAGES[reason] gap)" do
      frozen = dispatch(receiver: h, method_name: :freeze)
      expect(dispatch(receiver: frozen, method_name: :[], args: [constant(:reason)])).to eq(constant("boom"))
    end
  end

  describe "ADR-78 WD1 — shape handlers decline a block-form call (the over-fold guard)" do
    let(:t) { tuple(constant(1), constant(2), constant(3)) }
    let(:h) { hash_shape(a: constant(1)) }
    let(:block) { Rigor::Type::Combinator.nominal_of("FalseClass") }

    it "declines `tuple.any? { … }` instead of folding the no-block result" do
      expect(dispatch(receiver: t, method_name: :any?)).to eq(constant(true)) # no-block still folds
      expect(dispatch(receiver: t, method_name: :any?, block_type: block)).to be_nil
    end

    it "declines `tuple.count { … }` / `tuple.sum { … }` (block changes the result)" do
      expect(dispatch(receiver: t, method_name: :count, block_type: block)).to be_nil
      expect(dispatch(receiver: t, method_name: :sum, block_type: block)).to be_nil
    end

    it "declines `hash.any? { … }`" do
      expect(dispatch(receiver: h, method_name: :any?, block_type: block)).to be_nil
    end
  end

  describe "Type::Intersection receiver dispatch (dispatch_intersection)" do
    it "meets two IntegerRange member projections for (non_empty_string ∩ lowercase_string).size" do
      intersection = Rigor::Type::Combinator.non_empty_lowercase_string
      # non_empty_string.size projects positive-int (Integer[1..]); lowercase_string.size projects
      # non-negative-int (Integer[0..]) — the meet is the tighter bound, positive-int.
      expect(dispatch(receiver: intersection, method_name: :size))
        .to eq(Rigor::Type::Combinator.positive_int)
    end
  end

  describe "additional Array / Tuple literal and shape folds" do
    let(:t) { tuple(constant(1), constant(1), constant(2)) }

    it "folds member? identically to include? on Tuple" do
      expect(dispatch(receiver: t, method_name: :member?, args: [constant(2)])).to eq(constant(true))
      expect(dispatch(receiver: t, method_name: :member?, args: [constant(9)])).to eq(constant(false))
      expect(dispatch(receiver: tuple(constant(1), Rigor::Type::Combinator.nominal_of("Object")),
                      method_name: :member?, args: [constant(9)])).to be_nil
    end

    it "folds entries and to_ary identically to to_a on Tuple" do
      expect(dispatch(receiver: t, method_name: :entries)).to eq(t)
      expect(dispatch(receiver: t, method_name: :to_ary)).to eq(t)
      expect(dispatch(receiver: t, method_name: :entries, args: [constant(1)])).to be_nil
      expect(dispatch(receiver: t, method_name: :to_ary, args: [constant(1)])).to be_nil
    end

    it "folds count(needle) when all elements and the needle are Constant" do
      expect(dispatch(receiver: t, method_name: :count, args: [constant(1)])).to eq(constant(2))
      expect(dispatch(receiver: t, method_name: :count, args: [constant(9)])).to eq(constant(0))
      expect(dispatch(receiver: tuple(constant(1), Rigor::Type::Combinator.nominal_of("Integer")),
                      method_name: :count, args: [constant(1)])).to be_nil
      expect(dispatch(receiver: t, method_name: :count, args: [constant(1), constant(2)])).to be_nil
      expect(dispatch(receiver: t, method_name: :count, args: [constant(1)],
                      block_type: constant(true))).to be_nil
    end

    it "folds zero-arg zip, union, intersection, and difference while keeping symbolic operators strict" do
      ab = tuple(constant(1), constant(2))
      expect(dispatch(receiver: ab, method_name: :zip))
        .to eq(tuple(tuple(constant(1)), tuple(constant(2))))
      expect(dispatch(receiver: tuple, method_name: :zip)).to eq(tuple)
      expect(dispatch(receiver: t, method_name: :union)).to eq(ab)
      expect(dispatch(receiver: t, method_name: :intersection)).to eq(t)
      expect(dispatch(receiver: t, method_name: :difference)).to eq(t)
      expect(dispatch(receiver: t, method_name: :|)).to be_nil
      expect(dispatch(receiver: t, method_name: :-)).to be_nil
    end

    it "preserves eql? uniqueness in Tuple#uniq (1 and 1.0 stay distinct)" do
      mixed = tuple(constant(1), constant(1.0), constant(1))
      expect(dispatch(receiver: mixed, method_name: :uniq)).to eq(tuple(constant(1), constant(1.0)))
    end

    it "folds to_set on all-Constant Tuples and declines when any element is dynamic" do
      expect(dispatch(receiver: t, method_name: :to_set)).to eq(constant(Set[1, 2]))
      expect(dispatch(receiver: tuple, method_name: :to_set)).to eq(constant(Set[]))
      expect(dispatch(receiver: tuple(constant(1), Rigor::Type::Combinator.nominal_of("Integer")),
                      method_name: :to_set)).to be_nil
      expect(dispatch(receiver: t, method_name: :to_set, args: [constant(1)])).to be_nil
    end

    it "folds fetch_values for valid indices and empty arity, and declines out-of-bounds" do
      recv = tuple(constant(10), constant(20), constant(30))
      expect(dispatch(receiver: recv, method_name: :fetch_values, args: [constant(0), constant(-1)]))
        .to eq(tuple(constant(10), constant(30)))
      expect(dispatch(receiver: recv, method_name: :fetch_values)).to eq(tuple)
      expect(dispatch(receiver: recv, method_name: :fetch_values, args: [constant(3)])).to be_nil
      expect(dispatch(receiver: recv, method_name: :fetch_values, args: [constant(0)],
                      block_type: constant(0))).to be_nil
    end

    it "folds assoc and rassoc on nested Tuples and respects intervening unknown arrays" do
      pairs = tuple(tuple(constant(1), constant(:a)), tuple(constant(2), constant(:b)))
      expect(dispatch(receiver: pairs, method_name: :assoc, args: [constant(2)]))
        .to eq(tuple(constant(2), constant(:b)))
      expect(dispatch(receiver: pairs, method_name: :assoc, args: [constant(9)]))
        .to eq(constant(nil))
      expect(dispatch(receiver: pairs, method_name: :rassoc, args: [constant(:b)]))
        .to eq(tuple(constant(2), constant(:b)))
      expect(dispatch(receiver: pairs, method_name: :rassoc, args: [constant(:z)]))
        .to eq(constant(nil))

      with_scalar = tuple(constant("skip"), tuple(constant(2), constant(:b)))
      expect(dispatch(receiver: with_scalar, method_name: :assoc, args: [constant(2)]))
        .to eq(tuple(constant(2), constant(:b)))

      with_unknown_array = tuple(Rigor::Type::Combinator.nominal_of("Array"), tuple(constant(2), constant(:b)))
      expect(dispatch(receiver: with_unknown_array, method_name: :assoc, args: [constant(2)])).to be_nil
      expect(dispatch(receiver: tuple(tuple(constant(1))), method_name: :rassoc, args: [constant(nil)]))
        .to eq(constant(nil))
    end

    it "folds tally to a HashShape of Constant counts" do
      expect(dispatch(receiver: tuple(constant(1), constant(1), constant("a")), method_name: :tally))
        .to eq(Rigor::Type::Combinator.hash_shape_of(1 => constant(2), "a" => constant(1)))
      expect(dispatch(receiver: tuple, method_name: :tally)).to eq(hash_shape({}))
      expect(dispatch(receiver: tuple(constant(1), Rigor::Type::Combinator.nominal_of("Object")),
                      method_name: :tally)).to be_nil
    end

    it "folds transpose on rectangular nested Tuples and declines ragged or flat shapes" do
      matrix = tuple(tuple(constant(1), constant(2)), tuple(constant(3), constant(4)))
      expect(dispatch(receiver: matrix, method_name: :transpose))
        .to eq(tuple(tuple(constant(1), constant(3)), tuple(constant(2), constant(4))))
      expect(dispatch(receiver: tuple, method_name: :transpose)).to eq(tuple)
      ragged = tuple(tuple(constant(1), constant(2)), tuple(constant(3)))
      expect(dispatch(receiver: ragged, method_name: :transpose)).to be_nil
      expect(dispatch(receiver: tuple(constant(1)), method_name: :transpose)).to be_nil
    end

    it "folds product on Tuple receivers and arguments within the element cap" do
      left = tuple(constant(1), constant(2))
      right = tuple(constant(3), constant(4))
      expect(dispatch(receiver: left, method_name: :product, args: [right])).to eq(
        tuple(
          tuple(constant(1), constant(3)),
          tuple(constant(1), constant(4)),
          tuple(constant(2), constant(3)),
          tuple(constant(2), constant(4))
        )
      )
      expect(dispatch(receiver: left, method_name: :product))
        .to eq(tuple(tuple(constant(1)), tuple(constant(2))))
      expect(dispatch(receiver: tuple, method_name: :product, args: [right])).to eq(tuple)

      nine = tuple(*Array.new(9, constant(1)))
      expect(dispatch(receiver: nine, method_name: :product, args: [nine])).to be_nil
      expect(dispatch(receiver: left, method_name: :product,
                      args: [Rigor::Type::Combinator.nominal_of("Array")])).to be_nil
    end

    it "folds pack for safe directives and declines pointer or buffer forms" do
      bytes = tuple(constant(65), constant(66))
      expect(dispatch(receiver: bytes, method_name: :pack, args: [constant("C*")])).to eq(constant("AB"))
      expect(dispatch(receiver: tuple(constant("a")), method_name: :pack, args: [constant("p")])).to be_nil
      expect(dispatch(receiver: tuple(constant("a")), method_name: :pack, args: [constant("P")])).to be_nil
      expect(dispatch(receiver: bytes, method_name: :pack,
                      args: [constant("C*"), hash_shape(buffer: constant(""))])).to be_nil
      expect(dispatch(receiver: tuple(constant(65), Rigor::Type::Combinator.nominal_of("Integer")),
                      method_name: :pack, args: [constant("C*")])).to be_nil
    end

    it "folds Tuple#values_at with Constant[Range] and mixed Integer/Range arguments" do
      recv = tuple(constant(10), constant(20), constant(30), constant(40))
      expect(dispatch(receiver: recv, method_name: :values_at, args: [constant(1..2)]))
        .to eq(tuple(constant(20), constant(30)))
      expect(dispatch(receiver: recv, method_name: :values_at, args: [constant(0...2), constant(-1)]))
        .to eq(tuple(constant(10), constant(20), constant(40)))
      expect(dispatch(receiver: recv, method_name: :values_at, args: [constant(0..100)])).to be_nil
    end

    it "folds Tuple#sum(init) with a Constant numeric or string initial value" do
      nums = tuple(constant(1), constant(2), constant(3))
      expect(dispatch(receiver: nums, method_name: :sum, args: [constant(10)])).to eq(constant(16))
      expect(dispatch(receiver: tuple, method_name: :sum, args: [constant(10)])).to eq(constant(10))
      strs = tuple(constant("a"), constant("b"))
      expect(dispatch(receiver: strs, method_name: :sum, args: [constant("")])).to eq(constant("ab"))
      expect(dispatch(receiver: strs, method_name: :sum)).to be_nil
      expect(dispatch(receiver: nums, method_name: :sum, args: [constant("")])).to be_nil
    end

    it "folds value-equality and eql? Tuple methods on nested constant Tuples or HashShapes" do
      pair_a = tuple(constant(1), constant(2))
      pair_b = tuple(constant(3), constant(4))
      nested = tuple(pair_a, pair_b, pair_a)

      expect(dispatch(receiver: nested, method_name: :uniq)).to eq(tuple(pair_a, pair_b))
      expect(dispatch(receiver: nested, method_name: :include?, args: [pair_a])).to eq(constant(true))
      expect(dispatch(receiver: nested, method_name: :include?, args: [tuple(constant(9))])).to eq(constant(false))
      expect(dispatch(receiver: nested, method_name: :count, args: [pair_a])).to eq(constant(2))
      expect(dispatch(receiver: nested, method_name: :index, args: [pair_a])).to eq(constant(0))
      expect(dispatch(receiver: nested, method_name: :rindex, args: [pair_a])).to eq(constant(2))
      expect(dispatch(receiver: nested, method_name: :&, args: [tuple(pair_b)])).to eq(tuple(pair_b))
      expect(dispatch(receiver: tuple(pair_b, pair_a), method_name: :sort)).to eq(tuple(pair_a, pair_b))
      expect(dispatch(receiver: tuple(pair_a, pair_b), method_name: :inspect)).to eq(constant("[[1, 2], [3, 4]]"))
      expect(dispatch(receiver: tuple(pair_a, pair_b), method_name: :join, args: [constant("-")]))
        .to eq(constant("1-2-3-4"))

      hs_a = hash_shape(a: constant(1))
      hs_b = hash_shape(a: constant(2))
      hashes = tuple(hs_a, hs_b, hs_a)
      expect(dispatch(receiver: hashes, method_name: :uniq)).to eq(tuple(hs_a, hs_b))
      expect(dispatch(receiver: hashes, method_name: :count, args: [hs_a])).to eq(constant(2))

      open_hs = Rigor::Type::HashShape.new({ a: constant(1) }, extra_keys: :open)
      optional_hs = Rigor::Type::HashShape.new({ a: constant(1) }, optional_keys: Set[:a])
      expect(dispatch(receiver: tuple(open_hs), method_name: :uniq)).to be_nil
      expect(dispatch(receiver: tuple(optional_hs), method_name: :uniq)).to be_nil
    end

    it "declines non-shape tally keys, undecided earlier assoc slots, and oversized pack output" do
      expect(dispatch(receiver: tuple(constant(1..2)), method_name: :tally)).to be_nil
      int_nom = Rigor::Type::Combinator.nominal_of("Integer")
      pair_a = tuple(constant(1), constant(2))
      expect(dispatch(receiver: tuple(tuple(int_nom, constant(:a)), pair_a), method_name: :assoc,
                      args: [constant(1)])).to be_nil
      expect(dispatch(receiver: tuple(constant("a" * 5000)), method_name: :pack, args: [constant("a*")])).to be_nil
    end

    it "declines huge pack repeat counts and offsets before calling Array#pack" do
      expect(dispatch(receiver: tuple, method_name: :pack, args: [constant("x99999999999999")])).to be_nil
      expect(dispatch(receiver: tuple, method_name: :pack, args: [constant("x2000000000")])).to be_nil
      expect(dispatch(receiver: tuple(constant(1)), method_name: :pack, args: [constant("@1500000000C")])).to be_nil
      expect(dispatch(receiver: tuple(constant("a")), method_name: :pack, args: [constant("A1500000000")])).to be_nil
    end
  end
end
