# frozen_string_literal: true

require "spec_helper"
require "prism"
require "tmpdir"

RSpec.describe Rigor::Inference::Narrowing do
  let(:scope) { Rigor::Scope.empty }

  def integer_one
    Rigor::Type::Combinator.constant_of(1)
  end

  def constant_nil
    Rigor::Type::Combinator.constant_of(nil)
  end

  def constant_false
    Rigor::Type::Combinator.constant_of(false)
  end

  def integer_nominal
    Rigor::Type::Combinator.nominal_of("Integer")
  end

  def string_nominal
    Rigor::Type::Combinator.nominal_of("String")
  end

  def optional_string
    Rigor::Type::Combinator.union(string_nominal, constant_nil)
  end

  def nilclass_nominal
    Rigor::Type::Combinator.nominal_of("NilClass")
  end

  def parse_program(source, locals: %i[x y])
    Prism.parse(source, scopes: [locals]).value
  end

  def parse_predicate(source, locals: %i[x y])
    program = parse_program(source, locals: locals)
    program.statements.body.first
  end

  def with_rbs_hierarchy_env
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "hierarchy.rbs"), <<~RBS)
        module NarrowingFixture
          class Parent
          end

          class Child < Parent
          end
        end
      RBS
      yield Rigor::Environment.for_project(signature_paths: [dir])
    end
  end

  describe ".narrow_truthy" do
    it "rejects Constant[nil]" do
      expect(described_class.narrow_truthy(constant_nil)).to eq(Rigor::Type::Combinator.bot)
    end

    it "rejects Constant[false]" do
      expect(described_class.narrow_truthy(constant_false)).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves truthy Constant values" do
      expect(described_class.narrow_truthy(integer_one)).to eq(integer_one)
    end

    # Issue #3856 round 2 (m2) — the Difference truthy fragment is the base's fragment re-subtracted.
    # Issue #3856 round 7 (N2) — a Refined carrier's fragments are its base's fragments re-refined.
    it "re-refines a Refined carrier's truthy fragment" do
      combinator = Rigor::Type::Combinator
      refined = Rigor::Type::Refined.new(combinator.nominal_of("String"), :lowercase_string)

      expect(described_class.narrow_truthy(refined)).to eq(refined)
      expect(described_class.narrow_truthy(Rigor::Type::Refined.new(constant_nil, :lowercase_string)))
        .to eq(combinator.bot)
    end

    it "re-subtracts the witness from a Difference's truthy fragment" do
      combinator = Rigor::Type::Combinator
      string_or_nil = combinator.union(combinator.nominal_of("String"), combinator.constant_of(nil))

      expect(described_class.narrow_truthy(combinator.difference(string_or_nil, combinator.nominal_of("String"))))
        .to eq(combinator.difference(combinator.nominal_of("String"), combinator.nominal_of("String")))
      expect(described_class.narrow_truthy(combinator.difference(combinator.constant_of(nil),
                                                                 combinator.constant_of(nil))))
        .to eq(combinator.bot)
    end

    it "preserves a non-falsey Nominal" do
      expect(described_class.narrow_truthy(integer_nominal)).to eq(integer_nominal)
    end

    it "rejects Nominal[NilClass]" do
      expect(described_class.narrow_truthy(nilclass_nominal)).to eq(Rigor::Type::Combinator.bot)
    end

    it "drops the falsey members of a union" do
      union = Rigor::Type::Combinator.union(integer_nominal, constant_nil, constant_false)
      expect(described_class.narrow_truthy(union)).to eq(integer_nominal)
    end

    it "preserves Singleton, Tuple, and HashShape (always truthy)" do
      singleton = Rigor::Type::Combinator.singleton_of("Integer")
      tuple = Rigor::Type::Combinator.tuple_of(integer_one)
      shape = Rigor::Type::Combinator.hash_shape_of(a: integer_one)

      expect(described_class.narrow_truthy(singleton)).to eq(singleton)
      expect(described_class.narrow_truthy(tuple)).to eq(tuple)
      expect(described_class.narrow_truthy(shape)).to eq(shape)
    end

    it "leaves Dynamic and Top conservative" do
      dynamic = Rigor::Type::Combinator.untyped
      top = Rigor::Type::Combinator.top
      expect(described_class.narrow_truthy(dynamic)).to eq(dynamic)
      expect(described_class.narrow_truthy(top)).to eq(top)
    end
  end

  describe ".narrow_falsey" do
    it "rejects truthy Constant values" do
      expect(described_class.narrow_falsey(integer_one)).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves Constant[nil]" do
      expect(described_class.narrow_falsey(constant_nil)).to eq(constant_nil)
    end

    it "rejects Singleton, Tuple, and HashShape" do
      singleton = Rigor::Type::Combinator.singleton_of("Integer")
      tuple = Rigor::Type::Combinator.tuple_of(integer_one)
      shape = Rigor::Type::Combinator.hash_shape_of(a: integer_one)

      expect(described_class.narrow_falsey(singleton)).to eq(Rigor::Type::Combinator.bot)
      expect(described_class.narrow_falsey(tuple)).to eq(Rigor::Type::Combinator.bot)
      expect(described_class.narrow_falsey(shape)).to eq(Rigor::Type::Combinator.bot)
    end

    it "narrows a union to its falsey members" do
      union = Rigor::Type::Combinator.union(integer_nominal, constant_nil, string_nominal)
      expect(described_class.narrow_falsey(union)).to eq(constant_nil)
    end

    # Issue #4165. Each of these inhabits only truthy Ruby values: `0 && :x`, `Float::NAN && :x`,
    # `Data.define(:v) && :x` and `Struct.new(:v) && :x` all answer `:x`.
    {
      "IntegerRange" => -> { Rigor::Type::Combinator.integer_range(0, 5) },
      "FloatRange" => -> { Rigor::Type::Combinator.float_range(1.0, 5.0) },
      "DataClass" => -> { Rigor::Type::Combinator.data_class_of(members: [:v]) },
      "StructClass" => -> { Rigor::Type::Combinator.struct_class_of(members: [:v]) }
    }.each do |carrier, build|
      it "rejects #{carrier}" do
        type = build.call
        expect(described_class.narrow_falsey(type)).to eq(Rigor::Type::Combinator.bot)
        expect(described_class.narrow_truthy(type)).to eq(type)
      end
    end

    # Every size call is typed `non-negative-int`, and `("a".."c").size` is `nil` (#4315).
    it "keeps non_negative_int and drops positive_int" do
      size = Rigor::Type::Combinator.non_negative_int
      expect(described_class.narrow_falsey(size)).to eq(size)
      expect(described_class.narrow_falsey(Rigor::Type::Combinator.positive_int)).to eq(Rigor::Type::Combinator.bot)
    end

    # The instance is never falsey either, but `K.new` answers one even where the project's `self.new` returns `nil`
    # (#2350), so a proof here would report that correct code. #4165 stays open for it.
    {
      "DataInstance" => -> { Rigor::Type::Combinator.data_instance_of(members: {}, class_name: "D") },
      "StructInstance" => -> { Rigor::Type::Combinator.struct_instance_of(members: {}, class_name: "S") }
    }.each do |carrier, build|
      it "keeps #{carrier}" do
        type = build.call
        expect(described_class.narrow_falsey(type)).to eq(type)
      end
    end

    # `recv.method(:name)` folds to this carrier for an untyped receiver and for a class with its own `method`
    # (#4263), so it is not proof.
    it "keeps a BoundMethod" do
      type = Rigor::Type::Combinator.bound_method_of(Rigor::Type::Combinator.constant_of(1), :abs)
      expect(described_class.narrow_falsey(type)).to eq(type)
    end

    def named(name) = Rigor::Type::Combinator.nominal_of(name)

    # The Object and Kernel rows pin the exclusion of those names: counting them as proof empties the fragment.
    {
      "an Object member" => -> { [Rigor::Type::Combinator.nominal_of("Object"), optional_string] },
      "a Kernel member" => lambda do
        [Rigor::Type::Combinator.nominal_of("Kernel"),
         Rigor::Type::Combinator.union(constant_false, Rigor::Type::Combinator.constant_of(true))]
      end,
      "an untyped member beside an optional one" => -> { [Rigor::Type::Combinator.untyped, optional_string] },
      "an untyped member beside a truthy one" => -> { [Rigor::Type::Combinator.untyped, string_nominal] },
      "`BasicObject` and `Object` alone" => -> { [named("BasicObject"), named("Object")] },
      "`FalseClass` and `Object` alone" => -> { [named("FalseClass"), named("Object")] },
      "`NilClass` and `Object` alone" => -> { [named("NilClass"), named("Object")] },
      "a union one arm of which is `Object`" => lambda {
        [named("Kernel"), Rigor::Type::Combinator.union(named("Object"), string_nominal)]
      },
      "a difference over `Object`" => lambda {
        [named("Kernel"),
         Rigor::Type::Combinator.difference(named("Object"), Rigor::Type::Combinator.constant_of(""))]
      }
    }.each do |label, members|
      it "keeps an intersection with #{label}" do
        type = Rigor::Type::Combinator.intersection(*instance_exec(&members))
        expect(described_class.narrow_falsey(type)).to eq(type)
      end
    end

    it "rejects an intersection one member of which proves it, beside one that proves nothing" do
      type = Rigor::Type::Combinator.intersection(named("Object"), string_nominal)
      expect(described_class.narrow_falsey(type)).to eq(Rigor::Type::Combinator.bot)
    end

    it "rejects an intersection that has an always-truthy member" do
      type = Rigor::Type::Combinator.non_empty_lowercase_string
      expect(type).to be_a(Rigor::Type::Intersection)
      expect(described_class.narrow_falsey(type)).to eq(Rigor::Type::Combinator.bot)
    end

    it "leaves Dynamic and Top conservative" do
      dynamic = Rigor::Type::Combinator.untyped
      top = Rigor::Type::Combinator.top
      expect(described_class.narrow_falsey(dynamic)).to eq(dynamic)
      expect(described_class.narrow_falsey(top)).to eq(top)
    end
  end

  describe ".narrow_nil" do
    it "narrows Dynamic to Constant[nil]" do
      expect(described_class.narrow_nil(Rigor::Type::Combinator.untyped)).to eq(constant_nil)
    end

    it "preserves Constant[nil]" do
      expect(described_class.narrow_nil(constant_nil)).to eq(constant_nil)
    end

    it "rejects non-nil Nominal" do
      expect(described_class.narrow_nil(integer_nominal)).to eq(Rigor::Type::Combinator.bot)
    end

    it "extracts the nil member from a union" do
      union = Rigor::Type::Combinator.union(integer_nominal, constant_nil)
      expect(described_class.narrow_nil(union)).to eq(constant_nil)
    end
  end

  describe ".narrow_non_nil" do
    it "drops nil members from a union" do
      union = Rigor::Type::Combinator.union(integer_nominal, constant_nil)
      expect(described_class.narrow_non_nil(union)).to eq(integer_nominal)
    end

    it "rejects Constant[nil]" do
      expect(described_class.narrow_non_nil(constant_nil)).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves Dynamic" do
      dynamic = Rigor::Type::Combinator.untyped
      expect(described_class.narrow_non_nil(dynamic)).to eq(dynamic)
    end
  end

  describe ".narrow_equal and .narrow_not_equal" do
    it "narrows a finite String literal union to the compared literal" do
      literal_a = Rigor::Type::Combinator.constant_of("a")
      literal_b = Rigor::Type::Combinator.constant_of("b")
      union = Rigor::Type::Combinator.union(literal_a, literal_b)

      expect(described_class.narrow_equal(union, literal_a)).to eq(literal_a)
      expect(described_class.narrow_not_equal(union, literal_a)).to eq(literal_b)
    end

    it "does not manufacture a String literal from broad String" do
      literal = Rigor::Type::Combinator.constant_of("a")
      expect(described_class.narrow_equal(string_nominal, literal)).to eq(string_nominal)
      expect(described_class.narrow_not_equal(string_nominal, literal)).to eq(string_nominal)
    end

    it "extracts nil from a mixed domain without requiring a finite literal set" do
      union = Rigor::Type::Combinator.union(integer_nominal, constant_nil)
      expect(described_class.narrow_equal(union, constant_nil)).to eq(constant_nil)
      expect(described_class.narrow_not_equal(union, constant_nil)).to eq(integer_nominal)
    end

    it "refuses Float literal narrowing" do
      one = Rigor::Type::Combinator.constant_of(1.0)
      two = Rigor::Type::Combinator.constant_of(2.0)
      union = Rigor::Type::Combinator.union(one, two)
      expect(described_class.narrow_equal(union, one)).to eq(union)
    end
  end

  describe ".value_pattern_certainty" do
    it "returns :yes when a pinned value-equality Constant subject equals the pattern value" do
      expect(described_class.value_pattern_certainty(integer_one, 1)).to eq(:yes)
    end

    it "returns :no when a pinned value-equality Constant subject differs from the pattern value" do
      expect(described_class.value_pattern_certainty(integer_one, 2)).to eq(:no)
    end

    it "returns :maybe when the subject is not a pinned Constant" do
      expect(described_class.value_pattern_certainty(integer_nominal, 1)).to eq(:maybe)
    end

    it "returns :maybe for a Constant whose value class has custom `===` semantics" do
      range_constant = Rigor::Type::Combinator.constant_of(1..5)
      expect(described_class.value_pattern_certainty(range_constant, 3)).to eq(:maybe)
    end
  end

  describe ".predicate_scopes" do
    let(:union_int_nil) { Rigor::Type::Combinator.union(integer_nominal, constant_nil) }

    it "returns the entry scope twice when the predicate has no rule" do
      pred = parse_predicate("foo()")
      truthy, falsey = described_class.predicate_scopes(pred, scope)
      expect(truthy).to eq(scope)
      expect(falsey).to eq(scope)
    end

    it "returns the entry scope twice when the predicate is nil" do
      truthy, falsey = described_class.predicate_scopes(nil, scope)
      expect(truthy).to eq(scope)
      expect(falsey).to eq(scope)
    end

    it "narrows a local-variable read on truthiness" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("x")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(constant_nil)
    end

    it "narrows on x.nil?" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("x.nil?")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(constant_nil)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end

    it "reaches the declared-return polarity analyser for a Union receiver on an unrecognised predicate" do
      # `.nil?` itself is intercepted earlier (by `dispatch_call`'s dedicated unary-predicate handling), so it
      # never reaches `analyse_union_predicate_polarity` — the analyser this exercises is specifically the
      # fallback for predicates with NO dedicated handler (its own doc comment's motivating case is
      # ActiveSupport's `present?`). `.frozen?` has no dedicated handler either and no core-RBS arm resolves to
      # a literal boolean, so the analyser declines (`nil`) — but reaching that decision still calls
      # `Type::Union#members` (the `partition_arms_by_polarity` call, plus the guard's own two reads), which is
      # what this pins: the call completes and returns the union unchanged on both edges, rather than raising.
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("x.frozen?")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(union_int_nil)
      expect(falsey.local(:x)).to eq(union_int_nil)
    end

    it "swaps truthy/falsey for !x" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("!x")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(constant_nil)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end

    it "passes through parenthesised predicates" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("(x)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(constant_nil)
    end

    it "narrows two locals through a && b" do
      union_str_nil = Rigor::Type::Combinator.union(string_nominal, constant_nil)
      bound = scope
              .with_local(:x, union_int_nil)
              .with_local(:y, union_str_nil)
      pred = parse_predicate("x && y")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(truthy.local(:y)).to eq(string_nominal)
      # Falsey edge unions the LHS-falsey scope (y untouched) with the LHS-truthy/RHS-falsey scope (x narrowed, y
      # narrowed).
      expect(falsey.local(:x)).to eq(union_int_nil)
      expect(falsey.local(:y)).to eq(union_str_nil)
    end

    it "narrows two locals through a || b" do
      union_str_nil = Rigor::Type::Combinator.union(string_nominal, constant_nil)
      bound = scope
              .with_local(:x, union_int_nil)
              .with_local(:y, union_str_nil)
      pred = parse_predicate("x || y")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      # Truthy edge unions LHS-truthy (x narrowed, y untouched) with LHS-falsey/RHS-truthy (x = nil, y narrowed).
      expect(truthy.local(:x)).to eq(union_int_nil)
      expect(truthy.local(:y)).to eq(union_str_nil)
      # Falsey edge: both are nil.
      expect(falsey.local(:x)).to eq(constant_nil)
      expect(falsey.local(:y)).to eq(constant_nil)
    end

    it "narrows nested predicates: !(x.nil?)" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("!(x.nil?)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(constant_nil)
    end

    it "leaves locals unchanged when no rule applies" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("foo(x)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(union_int_nil)
      expect(falsey.local(:x)).to eq(union_int_nil)
    end

    # §4-3 — Elixir `is_map_key/2` analogue.
    def optional_foo_shape
      Rigor::Type::HashShape.new({ foo: integer_nominal }, optional_keys: [:foo])
    end

    it "promotes an optional Hash key to required on h.key?(:foo) truthy edge" do
      bound = scope.with_local(:h, optional_foo_shape)
      pred = parse_predicate("h.key?(:foo)", locals: %i[h])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:h).required_key?(:foo)).to be(true)
      expect(truthy.local(:h).optional_key?(:foo)).to be(false)
      # §4-3 falsey edge: `key?` false proves `:foo` absent, so it is dropped from the shape (a subsequent `h[:foo]`
      # reads nil).
      expect(falsey.local(:h).pairs).not_to have_key(:foo)
      expect(falsey.local(:h).optional_key?(:foo)).to be(false)
    end

    it "narrows the same way for has_key? and an ivar receiver" do
      bound = scope.with_ivar(:@h, optional_foo_shape)
      pred = parse_predicate("@h.has_key?(:foo)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.ivar(:@h).required_key?(:foo)).to be(true)
      expect(falsey.ivar(:@h).pairs).not_to have_key(:foo)
    end

    it "leaves a required key opaque on both edges (false edge is dead)" do
      required_shape = Rigor::Type::HashShape.new({ foo: integer_nominal })
      bound = scope.with_local(:h, required_shape)
      pred = parse_predicate("h.key?(:foo)", locals: %i[h])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      # `key?` on a required key is always true → the predicate is opaque, both edges keep the shape unchanged (no
      # false-edge key removal).
      expect(truthy.local(:h)).to eq(required_shape)
      expect(falsey.local(:h)).to eq(required_shape)
    end

    it "leaves the scope unchanged when the key is unknown to the shape" do
      bound = scope.with_local(:h, optional_foo_shape)
      pred = parse_predicate("h.key?(:bar)", locals: %i[h])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      # :bar is not in pairs → no value type to assert → no narrowing.
      expect(truthy.local(:h)).to eq(optional_foo_shape)
      expect(falsey.local(:h)).to eq(optional_foo_shape)
    end

    it "does not narrow a non-HashShape receiver (gradual / array include?)" do
      bound = scope.with_local(:h, integer_nominal)
      pred = parse_predicate("h.key?(:foo)", locals: %i[h])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:h)).to eq(integer_nominal)
      expect(falsey.local(:h)).to eq(integer_nominal)
    end

    it "narrows a Union of two optional-key HashShapes member-wise on both edges of key?" do
      shape_a = Rigor::Type::HashShape.new({ foo: integer_nominal }, optional_keys: [:foo])
      shape_b = Rigor::Type::HashShape.new({ foo: string_nominal }, optional_keys: [:foo])
      bound = scope.with_local(:h, Rigor::Type::Combinator.union(shape_a, shape_b))
      pred = parse_predicate("h.key?(:foo)", locals: %i[h])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      # Present edge: each member promotes :foo to required, still distinguishable by value type -> stays a Union.
      expect(truthy.local(:h)).to be_a(Rigor::Type::Union)
      truthy.local(:h).members.each { |m| expect(m.required_key?(:foo)).to be(true) }
      # Absent edge: :foo drops from both members, collapsing the (now-identical) empty shapes into one.
      expect(falsey.local(:h)).to eq(Rigor::Type::HashShape.new({}))
    end

    # §4-4 — Elixir non-empty / tuple_size analogue.
    def array_int
      Rigor::Type::Combinator.nominal_of("Array", type_args: [integer_nominal])
    end

    def non_empty_int
      Rigor::Type::Combinator.non_empty_array(integer_nominal)
    end

    it "narrows Array[T] to non-empty-array[T] on the false edge of empty?" do
      bound = scope.with_local(:arr, array_int)
      pred = parse_predicate("arr.empty?", locals: %i[arr])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:arr)).to eq(array_int)        # truthy(empty): conservative no-op
      expect(falsey.local(:arr)).to eq(non_empty_int)    # falsey: non-empty
    end

    it "narrows to non-empty-array[T] on the true edge of any?" do
      bound = scope.with_local(:arr, array_int)
      pred = parse_predicate("arr.any?", locals: %i[arr])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:arr)).to eq(non_empty_int)
      expect(falsey.local(:arr)).to eq(array_int)
    end

    it "narrows to non-empty-array[T] on the false edge of none?" do
      bound = scope.with_local(:arr, array_int)
      pred = parse_predicate("arr.none?", locals: %i[arr])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:arr)).to eq(array_int)
      expect(falsey.local(:arr)).to eq(non_empty_int)
    end

    it "does not narrow when any? is given a block (semantics differ)" do
      bound = scope.with_local(:arr, array_int)
      pred = parse_predicate("arr.any? { |x| x > 0 }", locals: %i[arr])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:arr)).to eq(array_int)
      expect(falsey.local(:arr)).to eq(array_int)
    end

    it "narrows a Union[Array[T1], Array[T2]] receiver member-wise on the false edge of empty?" do
      array_str = Rigor::Type::Combinator.nominal_of("Array", type_args: [string_nominal])
      union = Rigor::Type::Combinator.union(array_int, array_str)
      bound = scope.with_local(:arr, union)
      pred = parse_predicate("arr.empty?", locals: %i[arr])
      _truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(falsey.local(:arr)).to eq(
        Rigor::Type::Combinator.union(
          non_empty_int, Rigor::Type::Combinator.non_empty_array(string_nominal)
        )
      )
    end

    it "does not narrow a non-Array receiver (gradual)" do
      object_nominal = Rigor::Type::Combinator.nominal_of("Object")
      bound = scope.with_local(:o, object_nominal)
      pred = parse_predicate("o.any?", locals: %i[o])
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:o)).to eq(object_nominal)
      expect(falsey.local(:o)).to eq(object_nominal)
    end

    it "leaves the scope unchanged when the local is unbound" do
      pred = parse_predicate("y")
      truthy, falsey = described_class.predicate_scopes(pred, scope)
      expect(truthy).to eq(scope)
      expect(falsey).to eq(scope)
    end

    # T3 — `recv.respond_to?(sym)` truthy edge non-nil narrowing.
    describe "respond_to? non-nil narrowing (T3)" do
      it "drops nil on the truthy edge for a symbol not in NilClass's set" do
        bound = scope.with_local(:v, union_int_nil)
        pred = parse_predicate("v.respond_to?(:succ)", locals: %i[v])
        truthy, falsey = described_class.predicate_scopes(pred, bound)
        expect(truthy.local(:v)).to eq(integer_nominal)
        # Falsey edge is the conservative no-op.
        expect(falsey.local(:v)).to eq(union_int_nil)
      end

      it "does NOT narrow when the symbol is a NilClass method (nil responds)" do
        bound = scope.with_local(:v, union_int_nil)
        pred = parse_predicate("v.respond_to?(:to_s)", locals: %i[v])
        truthy, falsey = described_class.predicate_scopes(pred, bound)
        expect(truthy.local(:v)).to eq(union_int_nil)
        expect(falsey.local(:v)).to eq(union_int_nil)
      end

      it "declines on a non-literal symbol argument" do
        bound = scope.with_local(:v, union_int_nil).with_local(:m, integer_nominal)
        pred = parse_predicate("v.respond_to?(m)", locals: %i[v m])
        truthy, falsey = described_class.predicate_scopes(pred, bound)
        expect(truthy.local(:v)).to eq(union_int_nil)
        expect(falsey.local(:v)).to eq(union_int_nil)
      end

      it "narrows the same way for an ivar receiver" do
        bound = scope.with_ivar(:@v, union_int_nil)
        pred = parse_predicate("@v.respond_to?(:succ)")
        truthy, = described_class.predicate_scopes(pred, bound)
        expect(truthy.ivar(:@v)).to eq(integer_nominal)
      end

      # Issue #1429 — the truthy edge admits the method: a member whose class RBS knows to lack it is not what the
      # edge holds, and a receiver no member of which may respond reads `Dynamic[top]`, so the guarded call does not
      # report. The falsey edge stays the entry type.
      it "reads Dynamic[top] on the truthy edge when no member has the method" do
        io = Rigor::Type::Combinator.nominal_of("IO")
        bound = scope.with_local(:v, io)
        truthy, falsey = described_class.predicate_scopes(parse_predicate("v.respond_to?(:string)", locals: %i[v]),
                                                          bound)
        expect(truthy.local(:v)).to eq(Rigor::Type::Combinator.untyped)
        expect(falsey.local(:v)).to eq(io)
      end

      it "keeps the members that have the method and drops nil and the members that lack it" do
        union = Rigor::Type::Combinator.union(integer_nominal, string_nominal, constant_nil)
        bound = scope.with_local(:v, union)
        truthy, = described_class.predicate_scopes(parse_predicate("v.respond_to?(:upcase)", locals: %i[v]), bound)
        expect(truthy.local(:v)).to eq(string_nominal)
      end

      it "keeps a member it cannot judge" do
        union = Rigor::Type::Combinator.union(integer_nominal, Rigor::Type::Combinator.untyped)
        bound = scope.with_local(:v, union)
        truthy, = described_class.predicate_scopes(parse_predicate("v.respond_to?(:upcase)", locals: %i[v]), bound)
        expect(truthy.local(:v)).to eq(Rigor::Type::Combinator.untyped)
      end
    end

    # `if x = expr` — `StatementEvaluator#eval_local_write` binds `x` in `post_pred` before narrowing runs, so the write
    # narrows the bound local on truthy/falsey edges the same way a bare local read does.
    it "narrows the bound local through a bare assignment predicate" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("x = recv()")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(constant_nil)
    end

    # `if y && (x = expr)` — the Redmine-style guard. `&&` threads `truthy_left` into the right side, and the
    # `LocalVariableWriteNode` (wrapped in ParenthesesNode) now narrows `x` on both edges so callers inside the truthy
    # block see the non-falsey fragment.
    it "narrows the bound local through `cond && (var = expr)`" do
      bound = scope
              .with_local(:x, union_int_nil)
              .with_local(:y, integer_nominal)
      pred = parse_predicate("y && (x = recv())")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      # Falsey edge: LHS falsey OR (LHS truthy AND RHS falsey) — `x` falls back to its joined post-predicate binding.
      expect(falsey.local(:x)).not_to eq(integer_nominal)
    end

    # `if y && x = expr` (no parens). Ruby parses this as `y && (x = expr)` (`=` ends a complete expression inside
    # `&&`'s RHS), so the AST shape is the same as the parenthesised form modulo the wrapping ParenthesesNode.
    it "narrows the bound local through `cond && var = expr` (no parens)" do
      bound = scope
              .with_local(:x, union_int_nil)
              .with_local(:y, integer_nominal)
      pred = parse_predicate("y && x = recv()")
      truthy, _falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
    end

    it "narrows equality against a literal inside a finite domain" do
      literal_a = Rigor::Type::Combinator.constant_of("a")
      literal_b = Rigor::Type::Combinator.constant_of("b")
      union = Rigor::Type::Combinator.union(literal_a, literal_b)
      bound = scope.with_local(:x, union)
      pred = parse_predicate('x == "a"')

      truthy, falsey = described_class.predicate_scopes(pred, bound)

      expect(truthy.local(:x)).to eq(literal_a)
      expect(falsey.local(:x)).to eq(literal_b)
      expect(truthy.local_facts(:x, bucket: :local_binding).first.payload).to eq(literal_a)
    end

    it "narrows inequality against a literal inside a finite domain" do
      literal_a = Rigor::Type::Combinator.constant_of("a")
      literal_b = Rigor::Type::Combinator.constant_of("b")
      union = Rigor::Type::Combinator.union(literal_a, literal_b)
      bound = scope.with_local(:x, union)
      pred = parse_predicate('x != "a"')

      truthy, falsey = described_class.predicate_scopes(pred, bound)

      expect(truthy.local(:x)).to eq(literal_b)
      expect(falsey.local(:x)).to eq(literal_a)
    end

    it "records a relational fact without narrowing Dynamic[Top]" do
      literal = Rigor::Type::Combinator.constant_of("a")
      bound = scope.with_local(:x, Rigor::Type::Combinator.untyped)
      pred = parse_predicate('x == "a"')

      truthy, falsey = described_class.predicate_scopes(pred, bound)

      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.untyped)
      expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.untyped)
      expect(truthy.local_facts(:x, bucket: :relational).first.payload).to eq(literal)
    end

    it "narrows nil equality from a mixed domain" do
      bound = scope.with_local(:x, union_int_nil)
      pred = parse_predicate("x == nil")

      truthy, falsey = described_class.predicate_scopes(pred, bound)

      expect(truthy.local(:x)).to eq(constant_nil)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end

    it "also recognises literal == local" do
      literal_a = Rigor::Type::Combinator.constant_of("a")
      literal_b = Rigor::Type::Combinator.constant_of("b")
      bound = scope.with_local(:x, Rigor::Type::Combinator.union(literal_a, literal_b))
      pred = parse_predicate('"a" == x')

      truthy, falsey = described_class.predicate_scopes(pred, bound)

      expect(truthy.local(:x)).to eq(literal_a)
      expect(falsey.local(:x)).to eq(literal_b)
    end

    # v0.1.1 Track 1 slice 4 — `String#start_with?` / `#end_with?` / `#include?` against a literal needle attaches a
    # flow fact on each edge but does not change the receiver type (no "starts-with-X" carrier today).
    describe "String predicate flow facts (v0.1.1 Track 1 slice 4)" do
      %i[start_with? end_with? include?].each do |sel|
        it "attaches a #{sel} relational fact with the needle on both edges" do
          bound = scope.with_local(:s, string_nominal)
          pred = parse_predicate(%(s.#{sel}("foo")), locals: %i[s])

          truthy, falsey = described_class.predicate_scopes(pred, bound)

          truthy_fact = truthy.local_facts(:s, bucket: :relational).find { |f| f.predicate == sel }
          falsey_fact = falsey.local_facts(:s, bucket: :relational).find { |f| f.predicate == sel }
          expect(truthy_fact.payload).to eq("foo")
          expect(truthy_fact.polarity).to eq(:positive)
          expect(falsey_fact.payload).to eq("foo")
          expect(falsey_fact.polarity).to eq(:negative)
        end

        it "leaves the receiver type unchanged for #{sel}" do
          bound = scope.with_local(:s, string_nominal)
          pred = parse_predicate(%(s.#{sel}("foo")), locals: %i[s])

          truthy, falsey = described_class.predicate_scopes(pred, bound)

          expect(truthy.local(:s)).to eq(string_nominal)
          expect(falsey.local(:s)).to eq(string_nominal)
        end
      end

      it "declines when the needle is not a Constant<String>" do
        bound = scope.with_local(:s, string_nominal).with_local(:n, string_nominal)
        pred = parse_predicate("s.start_with?(n)", locals: %i[s n])

        truthy, falsey = described_class.predicate_scopes(pred, bound)

        expect(truthy.local_facts(:s, bucket: :relational)).to be_empty
        expect(falsey.local_facts(:s, bucket: :relational)).to be_empty
      end

      it "declines when the receiver is not a LocalVariableReadNode" do
        pred = parse_predicate('"foo".start_with?("f")')

        truthy, falsey = described_class.predicate_scopes(pred, scope)

        expect(truthy).to eq(scope)
        expect(falsey).to eq(scope)
      end

      it "declines when the call has zero or multiple positional arguments" do
        bound = scope.with_local(:s, string_nominal)

        zero = described_class.predicate_scopes(parse_predicate("s.start_with?", locals: %i[s]), bound)
        expect(zero[0].local_facts(:s, bucket: :relational)).to be_empty

        multi = described_class.predicate_scopes(
          parse_predicate(%(s.start_with?("a", "b")), locals: %i[s]), bound
        )
        expect(multi[0].local_facts(:s, bucket: :relational)).to be_empty
      end
    end
  end

  # Issue #1468 — the operands of `x&.m(…) { … }` run only once `x` is non-nil.
  describe ".safe_navigation_scope and .safe_navigation_block_scope" do
    let(:union_int_nil) { Rigor::Type::Combinator.union(integer_nominal, constant_nil) }
    let(:bound) { scope.with_local(:x, union_int_nil) }

    it "removes nil from a local receiver, and nothing else" do
      call = parse_predicate("x&.foo(x)")
      expect(described_class.safe_navigation_scope(call, bound).local(:x)).to eq(integer_nominal)

      with_false = scope.with_local(:x, Rigor::Type::Combinator.union(integer_nominal, constant_false, constant_nil))
      expect(described_class.safe_navigation_scope(call, with_false).local(:x))
        .to eq(Rigor::Type::Combinator.union(integer_nominal, constant_false))
    end

    it "answers the entry scope itself for a plain call and for a receiver that cannot be nil" do
      expect(described_class.safe_navigation_scope(parse_predicate("x.foo(x)"), bound)).to equal(bound)

      non_nil = scope.with_local(:x, Rigor::Type::Combinator.union(integer_nominal, string_nominal))
      expect(described_class.safe_navigation_scope(parse_predicate("x&.foo(x)"), non_nil)).to equal(non_nil)
    end

    it "narrows through the `&.` links of a chain whose operands write nothing" do
      chain = parse_predicate("x&.foo(x)&.bar(x)")
      expect(described_class.safe_navigation_scope(chain, bound).local(:x)).to eq(integer_nominal)

      rebinding = parse_predicate("x&.foo(x = nil)&.bar(x)")
      expect(described_class.safe_navigation_scope(rebinding, bound)).to equal(bound)

      plain_link = parse_predicate("x&.foo.bar&.baz(x)")
      expect(described_class.safe_navigation_scope(plain_link, bound)).to equal(bound)
    end

    it "enters a block narrowed unless an argument or the block itself writes the receiver" do
      reads = parse_predicate("x&.each { x.to_s }")
      expect(described_class.safe_navigation_block_scope(reads, bound).local(:x)).to eq(integer_nominal)

      shadowed = parse_predicate("x&.each { |x| x = nil }")
      expect(described_class.safe_navigation_block_scope(shadowed, bound).local(:x)).to eq(integer_nominal)

      rebinds = parse_predicate("x&.each { x.to_s; x = nil }")
      expect(described_class.safe_navigation_block_scope(rebinds, bound)).to equal(bound)

      argument_writes = parse_predicate("x&.each(y = 1) { x.to_s }")
      expect(described_class.safe_navigation_block_scope(argument_writes, bound)).to equal(bound)
    end
  end

  describe ".narrow_for_fact (ADR-7 Slice 4-A public Fact-shaped narrowing entry)" do
    let(:env) { Rigor::Environment.default }
    let(:union_int_string) { Rigor::Type::Combinator.union(integer_nominal, string_nominal) }

    it "narrows down to a Nominal-typed Fact's class on the positive edge" do
      fact = Rigor::FlowContribution::Fact.new(target_kind: :local, target_name: :x, type: integer_nominal)
      expect(described_class.narrow_for_fact(union_int_string, fact, env)).to eq(integer_nominal)
    end

    it "removes a Nominal-typed Fact's class on the negative edge" do
      fact = Rigor::FlowContribution::Fact.new(
        target_kind: :local, target_name: :x, type: integer_nominal, negative: true
      )
      expect(described_class.narrow_for_fact(union_int_string, fact, env)).to eq(string_nominal)
    end
  end

  describe ".narrow_class (Slice 6 phase 2 sub-phase 1)" do
    let(:numeric_nominal) { Rigor::Type::Combinator.nominal_of("Numeric") }

    it "preserves Constant[v] when v.class is the asked class" do
      expect(described_class.narrow_class(integer_one, "Integer")).to eq(integer_one)
    end

    it "preserves Constant[v] when v.class is a subclass of the asked class" do
      # Integer < Numeric; `1.is_a?(Numeric)` is true.
      expect(described_class.narrow_class(integer_one, "Numeric")).to eq(integer_one)
    end

    it "rejects Constant[v] when v.class is unrelated to the asked class" do
      expect(described_class.narrow_class(integer_one, "String")).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves Nominal[C] when C matches the asked class" do
      expect(described_class.narrow_class(integer_nominal, "Integer")).to eq(integer_nominal)
    end

    it "preserves Nominal[Integer] under is_a?(Numeric)" do
      expect(described_class.narrow_class(integer_nominal, "Numeric")).to eq(integer_nominal)
    end

    it "narrows Nominal[Numeric] under is_a?(Integer) DOWN to Nominal[Integer]" do
      expect(described_class.narrow_class(numeric_nominal, "Integer")).to eq(integer_nominal)
    end

    it "rejects Nominal[String] under is_a?(Integer)" do
      expect(described_class.narrow_class(string_nominal, "Integer")).to eq(Rigor::Type::Combinator.bot)
    end

    it "narrows Union element-wise, dropping disjoint members" do
      union = Rigor::Type::Combinator.union(integer_nominal, string_nominal)
      result = described_class.narrow_class(union, "Integer")
      expect(result).to eq(integer_nominal)
    end

    it "narrows Top to Nominal[asked class]" do
      expect(described_class.narrow_class(Rigor::Type::Combinator.top, "Integer")).to eq(integer_nominal)
    end

    it "narrows Dynamic[Top] to Nominal[asked class]" do
      expect(described_class.narrow_class(Rigor::Type::Combinator.untyped, "Integer")).to eq(integer_nominal)
    end

    it "preserves Tuple under is_a?(Array)" do
      tuple = Rigor::Type::Combinator.tuple_of(integer_nominal)
      expect(described_class.narrow_class(tuple, "Array")).to eq(tuple)
    end

    it "rejects Tuple under is_a?(Hash)" do
      tuple = Rigor::Type::Combinator.tuple_of(integer_nominal)
      expect(described_class.narrow_class(tuple, "Hash")).to eq(Rigor::Type::Combinator.bot)
    end

    it "uses exact equality under instance_of?" do
      # `Integer.new(...).instance_of?(Numeric)` is FALSE in Ruby (instance_of? is exact, not inclusive of subclasses).
      expect(described_class.narrow_class(integer_nominal, "Numeric", exact: true)).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves Nominal[C] under instance_of?(C) when names match exactly" do
      expect(described_class.narrow_class(integer_nominal, "Integer", exact: true)).to eq(integer_nominal)
    end

    it "widens to Dynamic when the asked class is unknown to the host Ruby (#533)" do
      # `Foo::Bar` is not defined in the test environment, so the ordering check returns `:unknown`. The
      # guard proved membership in a class the environment cannot order against the bound; KEEPING the
      # bound licensed `undefined-method` on the guard-proven branch (concurrent-ruby's
      # `done.is_a?(Concurrent::Maybe)` kept `Array` and fired on `.value`), so the honest join is
      # Dynamic — the guard destroyed the old knowledge.
      narrowed = described_class.narrow_class(integer_nominal, "Foo::Bar")
      expect(narrowed).to be_a(Rigor::Type::Dynamic)
    end

    it "uses the analyzer environment for RBS-only hierarchy lookups" do
      with_rbs_hierarchy_env do |env|
        child = Rigor::Type::Combinator.nominal_of("NarrowingFixture::Child")
        parent = Rigor::Type::Combinator.nominal_of("NarrowingFixture::Parent")

        expect(described_class.narrow_class(child, "NarrowingFixture::Parent", environment: env)).to eq(child)
        expect(described_class.narrow_class(parent, "NarrowingFixture::Child", environment: env)).to eq(
          Rigor::Type::Combinator.nominal_of("NarrowingFixture::Child")
        )
      end
    end
  end

  describe ".narrow_not_class (Slice 6 phase 2 sub-phase 1)" do
    it "rejects Constant whose class is the asked class (or its subclass)" do
      expect(described_class.narrow_not_class(integer_one, "Integer")).to eq(Rigor::Type::Combinator.bot)
      expect(described_class.narrow_not_class(integer_one, "Numeric")).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves Constant whose class is unrelated to the asked class" do
      expect(described_class.narrow_not_class(integer_one, "String")).to eq(integer_one)
    end

    it "rejects Nominal that already matches the asked class" do
      expect(described_class.narrow_not_class(integer_nominal, "Integer")).to eq(Rigor::Type::Combinator.bot)
    end

    it "preserves Nominal[Numeric] under !is_a?(Integer)" do
      # The narrower cannot prove a Numeric is NOT an Integer, so it stays conservative and preserves the type.
      numeric = Rigor::Type::Combinator.nominal_of("Numeric")
      expect(described_class.narrow_not_class(numeric, "Integer")).to eq(numeric)
    end

    it "removes only the matching union member" do
      union = Rigor::Type::Combinator.union(integer_nominal, string_nominal)
      result = described_class.narrow_not_class(union, "Integer")
      expect(result).to eq(string_nominal)
    end

    it "preserves Constant under instance_of? when v.class is a subclass of the asked class but not equal" do
      # `1.instance_of?(Numeric)` is FALSE, so the falsey edge KEEPS Constant[1] (it does not satisfy the predicate, so
      # it belongs to the not-class fragment).
      expect(described_class.narrow_not_class(integer_one, "Numeric", exact: true)).to eq(integer_one)
    end
  end

  describe "class-membership predicate narrowing through predicate_scopes" do
    let(:union_int_str) { Rigor::Type::Combinator.union(integer_nominal, string_nominal) }

    it "narrows x.is_a?(Integer) on a Union[Integer, String]" do
      bound = scope.with_local(:x, union_int_str)
      pred = parse_predicate("x.is_a?(Integer)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(string_nominal)
    end

    it "treats kind_of? identically to is_a?" do
      bound = scope.with_local(:x, union_int_str)
      pred = parse_predicate("x.kind_of?(String)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(string_nominal)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end

    it "uses exact matching for instance_of?" do
      numeric = Rigor::Type::Combinator.nominal_of("Numeric")
      bound = scope.with_local(:x, numeric)
      # `instance_of?(Integer)` requires the class to be exactly Integer, a class below `Numeric`, so the truthy edge
      # holds an `Integer` (issue #1429; it collapsed to Bot before). The falsey edge keeps the entry type.
      pred = parse_predicate("x.instance_of?(Integer)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(numeric)
    end

    # The rest of `instance_of?`'s truthy edge is Bot: a module is never an object's class, and a class that is not
    # below the receiver's leaves no class the object can have.
    it "keeps Bot for instance_of? against a module, a superclass or a disjoint class" do
      bound = scope.with_local(:x, integer_nominal)
      %w[Comparable Numeric String].each do |class_name|
        truthy, = described_class.predicate_scopes(parse_predicate("x.instance_of?(#{class_name})"), bound)
        expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.bot), class_name
      end
    end

    it "narrows nested constants like x.is_a?(::String)" do
      bound = scope.with_local(:x, union_int_str)
      pred = parse_predicate("x.is_a?(::String)")
      truthy, _falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(string_nominal)
    end

    it "falls through when the receiver is not a local" do
      pred = parse_predicate("foo.is_a?(Integer)")
      truthy, falsey = described_class.predicate_scopes(pred, scope)
      expect(truthy).to eq(scope)
      expect(falsey).to eq(scope)
    end

    it "falls through when the argument is not a static constant" do
      bound = scope.with_local(:x, union_int_str)
      bound = bound.with_local(:y, integer_nominal)
      pred = parse_predicate("x.is_a?(y)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      expect(truthy.local(:x)).to eq(union_int_str)
      expect(falsey.local(:x)).to eq(union_int_str)
    end

    it "composes with the unary `!` inverter" do
      bound = scope.with_local(:x, union_int_str)
      pred = parse_predicate("!x.is_a?(Integer)")
      truthy, falsey = described_class.predicate_scopes(pred, bound)
      # `!x.is_a?(Integer)` is true exactly when x is not an Integer, so the truthy edge is the falsey edge of
      # `x.is_a?(Integer)`.
      expect(truthy.local(:x)).to eq(string_nominal)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end

    # Issue #1446 — the class guards narrow an instance variable as they narrow a local, and record the binding they
    # narrowed so code that may rebind it restores it. The truthiness and `nil?` guards record nothing.
    it "narrows an instance-variable receiver under is_a?, === and case/when, recording the pre-guard binding" do
      bound = scope.with_ivar(:@x, union_int_str)
      ["@x.is_a?(Integer)", "Integer === @x"].each do |source|
        truthy, falsey = described_class.predicate_scopes(parse_predicate(source), bound)
        expect([truthy.ivar(:@x), falsey.ivar(:@x)]).to eq([integer_nominal, string_nominal]), source
        expect([truthy.guard_narrowed_ivar?(:@x), falsey.guard_narrowed_ivar?(:@x)]).to eq([true, true]), source
        expect(truthy.forget_guard_narrowings.ivar(:@x)).to eq(union_int_str), source
      end

      case_node = parse_program("case @x\nwhen Integer then @x\nend").statements.body.first
      body, rest = described_class.case_when_scopes(case_node.predicate, case_node.conditions.first.conditions, bound)
      expect([body.ivar(:@x), rest.ivar(:@x)]).to eq([integer_nominal, string_nominal])
      expect(body.guard_narrowed_ivar?(:@x)).to be(true)

      nilable = scope.with_ivar(:@x, Rigor::Type::Combinator.union(integer_nominal, constant_nil))
      nil_guarded, = described_class.predicate_scopes(parse_predicate("@x.nil?"), nilable)
      expect(nil_guarded.guard_narrowed?).to be(false)
    end

    describe "case-equality (===) narrowing (Slice 7 phase 4)" do
      it "Class === local narrows like is_a?" do
        bound = scope.with_local(:x, union_int_str)
        pred = parse_predicate("Integer === x")
        truthy, falsey = described_class.predicate_scopes(pred, bound)
        expect(truthy.local(:x)).to eq(integer_nominal)
        expect(falsey.local(:x)).to eq(string_nominal)
      end

      it "Regexp literal === local narrows the truthy edge to String" do
        bound = scope.with_local(:x, union_int_str)
        pred = parse_predicate("/foo/ === x")
        truthy, falsey = described_class.predicate_scopes(pred, bound)
        expect(truthy.local(:x)).to eq(string_nominal)
        # Falsey edge keeps the entry type — Regexp#=== returns false for non-Strings AND non-matching Strings.
        expect(falsey.local(:x)).to eq(union_int_str)
      end

      it "Integer-endpoint Range literal === local narrows to Numeric on the truthy edge" do
        bound = scope.with_local(:x, union_int_str)
        pred = parse_predicate("(1..10) === x")
        truthy, _falsey = described_class.predicate_scopes(pred, bound)
        # x must be Numeric on the truthy edge; the Integer member of the union survives, String is dropped.
        expect(truthy.local(:x)).to eq(integer_nominal)
      end

      it "falls through (no narrowing) when the LHS argument is not a local read" do
        pred = parse_predicate("Integer === foo")
        truthy, falsey = described_class.predicate_scopes(pred, scope)
        expect(truthy).to eq(scope)
        expect(falsey).to eq(scope)
      end
    end
  end

  describe ".narrow_integer_comparison (Slice 6 phase D — range narrowing)" do
    def positive_int = Rigor::Type::Combinator.positive_int
    def non_negative_int = Rigor::Type::Combinator.non_negative_int
    def negative_int = Rigor::Type::Combinator.negative_int
    def non_positive_int = Rigor::Type::Combinator.non_positive_int

    describe "Nominal[Integer] receivers" do
      it "narrows `x > 0` to positive_int" do
        expect(described_class.narrow_integer_comparison(integer_nominal, :>, 0)).to eq(positive_int)
      end

      it "narrows `x >= 0` to non_negative_int" do
        expect(described_class.narrow_integer_comparison(integer_nominal, :>=, 0)).to eq(non_negative_int)
      end

      it "narrows `x < 0` to negative_int" do
        expect(described_class.narrow_integer_comparison(integer_nominal, :<, 0)).to eq(negative_int)
      end

      it "narrows `x <= 0` to non_positive_int" do
        expect(described_class.narrow_integer_comparison(integer_nominal, :<=, 0)).to eq(non_positive_int)
      end
    end

    describe "IntegerRange receivers" do
      it "intersects with the comparison half-line" do
        range = Rigor::Type::Combinator.integer_range(-5, 5)
        expect(described_class.narrow_integer_comparison(range, :>, 0))
          .to eq(Rigor::Type::Combinator.integer_range(1, 5))
      end

      it "is a no-op when the range is already on the satisfying side" do
        range = Rigor::Type::Combinator.integer_range(1, 10)
        expect(described_class.narrow_integer_comparison(range, :>, 0)).to eq(range)
      end

      it "collapses to Bot when the intersection is empty" do
        range = Rigor::Type::Combinator.integer_range(-10, -1)
        expect(described_class.narrow_integer_comparison(range, :>, 0))
          .to be_a(Rigor::Type::Bot)
      end

      it "collapses a single-point intersection to Constant" do
        # Integer[-1..1] & (>= 1) = Integer[1..1] -> Constant[1]
        range = Rigor::Type::Combinator.integer_range(-1, 1)
        expect(described_class.narrow_integer_comparison(range, :>=, 1))
          .to eq(Rigor::Type::Combinator.constant_of(1))
      end
    end

    describe "Constant receivers" do
      it "preserves a Constant that satisfies the comparison" do
        c = Rigor::Type::Combinator.constant_of(5)
        expect(described_class.narrow_integer_comparison(c, :>, 0)).to eq(c)
      end

      it "drops a Constant that does not satisfy the comparison" do
        c = Rigor::Type::Combinator.constant_of(-3)
        expect(described_class.narrow_integer_comparison(c, :>, 0))
          .to be_a(Rigor::Type::Bot)
      end

      it "leaves non-Integer Constants untouched (Bot rather than widen)" do
        # `Constant["foo"]` cannot satisfy `> 0`; collapses to Bot rather than the analyser silently leaving a
        # non-numeric value on the truthy edge of an integer comparison.
        c = Rigor::Type::Combinator.constant_of("foo")
        expect(described_class.narrow_integer_comparison(c, :>, 0))
          .to be_a(Rigor::Type::Bot)
      end
    end

    describe "Union receivers" do
      it "narrows each member independently" do
        union = Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.constant_of(-3),
          Rigor::Type::Combinator.constant_of(0),
          Rigor::Type::Combinator.constant_of(5)
        )
        result = described_class.narrow_integer_comparison(union, :>, 0)
        expect(result).to eq(Rigor::Type::Combinator.constant_of(5))
      end
    end

    describe "non-numeric receivers" do
      it "leaves Nominal[String] untouched" do
        expect(described_class.narrow_integer_comparison(string_nominal, :>, 0))
          .to eq(string_nominal)
      end
    end
  end

  describe ".narrow_integer_equal / .narrow_integer_not_equal" do
    it "preserves a Constant equal to the value, drops a different one" do
      expect(described_class.narrow_integer_equal(Rigor::Type::Combinator.constant_of(0), 0))
        .to eq(Rigor::Type::Combinator.constant_of(0))
      expect(described_class.narrow_integer_equal(Rigor::Type::Combinator.constant_of(5), 0))
        .to be_a(Rigor::Type::Bot)
    end

    it "narrows IntegerRange covers? value to Constant[value]" do
      range = Rigor::Type::Combinator.integer_range(-5, 5)
      expect(described_class.narrow_integer_equal(range, 0))
        .to eq(Rigor::Type::Combinator.constant_of(0))
    end

    it "narrows IntegerRange not covering value to Bot" do
      range = Rigor::Type::Combinator.integer_range(1, 10)
      expect(described_class.narrow_integer_equal(range, 0)).to be_a(Rigor::Type::Bot)
    end

    it "narrows Nominal[Integer] to Constant[value]" do
      expect(described_class.narrow_integer_equal(integer_nominal, 0))
        .to eq(Rigor::Type::Combinator.constant_of(0))
    end

    it "narrows each member of a Union receiver independently via narrow_integer_equal" do
      union = Rigor::Type::Combinator.union(integer_nominal, Rigor::Type::Combinator.integer_range(-5, 5))
      expect(described_class.narrow_integer_equal(union, 0))
        .to eq(Rigor::Type::Combinator.constant_of(0))
    end

    it "drops the value at a range endpoint via not_equal" do
      # Integer[0..10] != 0  → Integer[1..10]
      range = Rigor::Type::Combinator.integer_range(0, 10)
      expect(described_class.narrow_integer_not_equal(range, 0))
        .to eq(Rigor::Type::Combinator.integer_range(1, 10))

      # Integer[-5..0] != 0  → Integer[-5..-1]
      range2 = Rigor::Type::Combinator.integer_range(-5, 0)
      expect(described_class.narrow_integer_not_equal(range2, 0))
        .to eq(Rigor::Type::Combinator.integer_range(-5, -1))
    end

    it "preserves a range that already excludes the value" do
      range = Rigor::Type::Combinator.integer_range(1, 10)
      expect(described_class.narrow_integer_not_equal(range, 0)).to eq(range)
    end

    it "preserves a range that straddles the value (two-piece domain)" do
      # Integer[-5..5] != 0 cannot be expressed precisely as a single range.
      range = Rigor::Type::Combinator.integer_range(-5, 5)
      expect(described_class.narrow_integer_not_equal(range, 0)).to eq(range)
    end

    it "drops a Constant equal to the value to Bot, preserves a different one" do
      expect(described_class.narrow_integer_not_equal(Rigor::Type::Combinator.constant_of(0), 0))
        .to be_a(Rigor::Type::Bot)
      expect(described_class.narrow_integer_not_equal(Rigor::Type::Combinator.constant_of(5), 0))
        .to eq(Rigor::Type::Combinator.constant_of(5))
    end

    it "narrows each Union member independently via not_equal" do
      union = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(0), Rigor::Type::Combinator.constant_of(5)
      )
      expect(described_class.narrow_integer_not_equal(union, 0))
        .to eq(Rigor::Type::Combinator.constant_of(5))
    end
  end

  describe "zero-class predicate narrowing (positive? / negative? / zero? / nonzero?)" do
    let(:integer_nominal_scope) { scope.with_local(:x, integer_nominal) }

    def expect_truthy_falsey(predicate, expected_truthy, expected_falsey, base = integer_nominal_scope)
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x.#{predicate}"), base)
      expect(truthy.local(:x)).to eq(expected_truthy)
      expect(falsey.local(:x)).to eq(expected_falsey)
    end

    it "narrows positive? to positive_int / non_positive_int" do
      expect_truthy_falsey(
        :positive?,
        Rigor::Type::Combinator.positive_int,
        Rigor::Type::Combinator.non_positive_int
      )
    end

    it "narrows negative? to negative_int / non_negative_int" do
      expect_truthy_falsey(
        :negative?,
        Rigor::Type::Combinator.negative_int,
        Rigor::Type::Combinator.non_negative_int
      )
    end

    it "narrows zero? to Constant[0] / Nominal[Integer]" do
      # truthy: Nominal[Integer] -> Constant[0] falsey: Nominal[Integer] -> preserved (cannot punch a hole)
      expect_truthy_falsey(
        :zero?,
        Rigor::Type::Combinator.constant_of(0),
        integer_nominal
      )
    end

    it "narrows nonzero? to Nominal[Integer] / Constant[0]" do
      expect_truthy_falsey(
        :nonzero?,
        integer_nominal,
        Rigor::Type::Combinator.constant_of(0)
      )
    end

    it "drops impossible truthy edges via covers? on a finite range" do
      base = scope.with_local(:x, Rigor::Type::Combinator.integer_range(1, 10))
      # x.zero? on Integer[1..10] -> truthy = Bot
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x.zero?"), base)
      expect(truthy.local(:x)).to be_a(Rigor::Type::Bot)
      expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.integer_range(1, 10))
    end

    it "tightens an IntegerRange via positive?" do
      base = scope.with_local(:x, Rigor::Type::Combinator.integer_range(-5, 5))
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x.positive?"), base)
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.integer_range(1, 5))
      expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.integer_range(-5, 0))
    end
  end

  describe "between? predicate narrowing" do
    let(:integer_nominal_scope) { scope.with_local(:x, integer_nominal) }

    it "narrows the truthy edge to Integer[a..b] for `x.between?(a, b)`" do
      truthy, falsey = described_class.predicate_scopes(
        parse_predicate("x.between?(0, 100)"), integer_nominal_scope
      )
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.integer_range(0, 100))
      # Falsey edge is preserved (two-piece domain not modeled).
      expect(falsey.local(:x)).to eq(integer_nominal)
    end

    it "intersects with an existing IntegerRange" do
      base = scope.with_local(:x, Rigor::Type::Combinator.integer_range(-50, 50))
      truthy, _falsey = described_class.predicate_scopes(
        parse_predicate("x.between?(0, 100)"), base
      )
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.integer_range(0, 50))
    end

    it "passes through unchanged when arguments are non-Integer literals" do
      truthy, falsey = described_class.predicate_scopes(
        parse_predicate("x.between?('a', 'z')"), integer_nominal_scope
      )
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end
  end

  describe "comparison predicate narrowing through predicate_scopes" do
    let(:integer_nominal_scope) { scope.with_local(:x, integer_nominal) }

    it "narrows `if x > 0` to positive_int / non_positive_int on each edge" do
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x > 0"), integer_nominal_scope)
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.positive_int)
      expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.non_positive_int)
    end

    it "narrows `if x >= 0` to non_negative_int / negative_int" do
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x >= 0"), integer_nominal_scope)
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.non_negative_int)
      expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.negative_int)
    end

    it "narrows the reversed form `0 < x` (literal-on-left)" do
      truthy, falsey = described_class.predicate_scopes(parse_predicate("0 < x"), integer_nominal_scope)
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.positive_int)
      expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.non_positive_int)
    end

    it "intersects with an existing IntegerRange bound" do
      bound = scope.with_local(:x, Rigor::Type::Combinator.integer_range(-10, 10))
      truthy, _falsey = described_class.predicate_scopes(parse_predicate("x > 5"), bound)
      expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.integer_range(6, 10))
    end

    it "passes through unchanged when the local has no current type" do
      empty = scope
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x > 0"), empty)
      expect(truthy).to eq(empty)
      expect(falsey).to eq(empty)
    end

    it "passes through unchanged when the bound is non-Integer" do
      truthy, falsey = described_class.predicate_scopes(parse_predicate("x > 'a'"), integer_nominal_scope)
      expect(truthy.local(:x)).to eq(integer_nominal)
      expect(falsey.local(:x)).to eq(integer_nominal)
    end
  end

  describe "case-when integer-range narrowing" do
    let(:integer_nominal_scope) { scope.with_local(:n, integer_nominal) }

    def parse_case_of_n(source)
      program = parse_program(source, locals: %i[n])
      program.statements.body.first
    end

    def first_when_body_scope(case_node, base)
      first_when = case_node.conditions.first
      body, _falsey = described_class.case_when_scopes(case_node.predicate, first_when.conditions, base)
      body
    end

    it "narrows `case n when 1..10` to Integer[1..10]" do
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 1..10 then n
        end
      RUBY
      body = first_when_body_scope(case_node, integer_nominal_scope)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.integer_range(1, 10))
    end

    it "narrows exclusive `case n when 1...10` to Integer[1..9]" do
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 1...10 then n
        end
      RUBY
      body = first_when_body_scope(case_node, integer_nominal_scope)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.integer_range(1, 9))
    end

    it "narrows endless `(100..)` to Integer[100..]" do
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when (100..) then n
        end
      RUBY
      body = first_when_body_scope(case_node, integer_nominal_scope)
      expect(body.local(:n)).to eq(
        Rigor::Type::Combinator.integer_range(100, Rigor::Type::IntegerRange::POS_INFINITY)
      )
    end

    it "narrows beginless `(..-1)` to negative_int" do
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when (..-1) then n
        end
      RUBY
      body = first_when_body_scope(case_node, integer_nominal_scope)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.negative_int)
    end

    it "narrows an integer literal `case n when 0` to Constant[0]" do
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 0 then n
        end
      RUBY
      body = first_when_body_scope(case_node, integer_nominal_scope)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.constant_of(0))
    end

    it "intersects with an existing IntegerRange bound" do
      bound = scope.with_local(:n, Rigor::Type::Combinator.integer_range(-10, 10))
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 5..15 then n
        end
      RUBY
      body = first_when_body_scope(case_node, bound)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.integer_range(5, 10))
    end

    it "leaves Range narrowing as Numeric for non-integer-rooted subjects" do
      bound = scope.with_local(:n, string_nominal)
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 1..10 then n
        end
      RUBY
      body = first_when_body_scope(case_node, bound)
      # `Nominal[String]` is not integer-rooted; the existing class-narrowing path runs and produces
      # `narrow_class(String, "Numeric")`, which collapses to Bot since String is disjoint from Numeric.
      expect(body.local(:n)).to be_a(Rigor::Type::Bot)
    end

    it "treats a pinned Constant[Integer] subject as integer-rooted" do
      bound = scope.with_local(:n, Rigor::Type::Combinator.constant_of(5))
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 1..10 then n
        end
      RUBY
      body = first_when_body_scope(case_node, bound)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.constant_of(5))
    end

    it "treats a Union of integer-rooted members as integer-rooted (member-wise range intersect)" do
      bound = scope.with_local(
        :n, Rigor::Type::Combinator.union(integer_nominal, Rigor::Type::Combinator.integer_range(-10, 10))
      )
      case_node = parse_case_of_n(<<~RUBY)
        case n
        when 1..10 then n
        end
      RUBY
      body = first_when_body_scope(case_node, bound)
      expect(body.local(:n)).to eq(Rigor::Type::Combinator.integer_range(1, 10))
    end
  end

  describe ".case_when_scopes (Slice 7 phase 5)" do
    let(:union_int_str) do
      Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of("Integer"),
        Rigor::Type::Combinator.nominal_of("String")
      )
    end

    let(:integer_nominal) { Rigor::Type::Combinator.nominal_of("Integer") }
    let(:string_nominal) { Rigor::Type::Combinator.nominal_of("String") }

    # Parses a `case` statement with `x` declared as a local (via the existing `parse_program(locals:)` helper) so Prism
    # resolves the bare `x` subject as a `LocalVariableReadNode` rather than the variable-call `CallNode` that an
    # unbound bare read parses to.
    def parse_case_of_x(case_source)
      parse_program(case_source).statements.body.first
    end

    it "narrows the body scope to the when-clause class" do
      bound = scope.with_local(:x, union_int_str)
      case_node = parse_case_of_x(<<~RUBY)
        case x
        when Integer then x
        when String then x
        end
      RUBY
      first_when = case_node.conditions.first
      body, _falsey = described_class.case_when_scopes(case_node.predicate, first_when.conditions, bound)
      expect(body.local(:x)).to eq(integer_nominal)
    end

    it "subtracts every prior matched class from the falsey edge so subsequent branches see the narrowed type" do
      bound = scope.with_local(:x, union_int_str)
      case_node = parse_case_of_x(<<~RUBY)
        case x
        when Integer then x
        when String then x
        end
      RUBY
      first_when = case_node.conditions.first
      _body, falsey = described_class.case_when_scopes(case_node.predicate, first_when.conditions, bound)
      expect(falsey.local(:x)).to eq(string_nominal)
    end

    it "unions multiple matchers in a single when clause on the truthy edge" do
      union_int_str_nil = Rigor::Type::Combinator.union(
        union_int_str,
        Rigor::Type::Combinator.nominal_of("NilClass")
      )
      bound = scope.with_local(:x, union_int_str_nil)
      case_node = parse_case_of_x(<<~RUBY)
        case x
        when Integer, String then x
        end
      RUBY
      first_when = case_node.conditions.first
      body, _falsey = described_class.case_when_scopes(case_node.predicate, first_when.conditions, bound)
      expect(body.local(:x)).to eq(union_int_str)
    end

    it "falls through with no narrowing when the subject is not a local read" do
      bound = scope.with_local(:x, union_int_str)
      case_node = parse_case_of_x(<<~RUBY)
        case x.length
        when 1 then 1
        end
      RUBY
      first_when = case_node.conditions.first
      body, falsey = described_class.case_when_scopes(case_node.predicate, first_when.conditions, bound)
      expect(body).to eq(bound)
      expect(falsey).to eq(bound)
    end
  end

  describe ".narrow_not_refinement (v0.0.5)" do
    def nes = Rigor::Type::Combinator.non_empty_string
    def nominal(name, type_args: []) = Rigor::Type::Combinator.nominal_of(name, type_args: type_args)
    def empty_string = Rigor::Type::Combinator.constant_of("")

    it "narrows String to Constant[\"\"] under ~non-empty-string" do
      expect(described_class.narrow_not_refinement(nominal("String"), nes)).to eq(empty_string)
    end

    it "narrows String | nil to Constant[\"\"] | NilClass — preserving the part disjoint from String" do
      union = Rigor::Type::Combinator.union(nominal("String"), nominal("NilClass"))
      result = described_class.narrow_not_refinement(union, nes)
      expect(result).to be_a(Rigor::Type::Union)
      expect(result.members).to contain_exactly(empty_string, nominal("NilClass"))
    end

    it "leaves an Integer-only domain unchanged (the refinement was never reachable)" do
      expect(described_class.narrow_not_refinement(nominal("Integer"), nes)).to eq(nominal("Integer"))
    end

    it "narrows Nominal[String] under ~lowercase-string to non-lowercase-string (v0.0.9 paired complement)" do
      lc = Rigor::Type::Combinator.lowercase_string
      result = described_class.narrow_not_refinement(nominal("String"), lc)
      expect(result).to eq(Rigor::Type::Combinator.non_lowercase_string)
    end

    it "narrows Nominal[String] under ~non-lowercase-string back to lowercase-string" do
      not_lc = Rigor::Type::Combinator.non_lowercase_string
      result = described_class.narrow_not_refinement(nominal("String"), not_lc)
      expect(result).to eq(Rigor::Type::Combinator.lowercase_string)
    end

    it "narrows Nominal[String] under ~uppercase-string to non-uppercase-string" do
      uc = Rigor::Type::Combinator.uppercase_string
      result = described_class.narrow_not_refinement(nominal("String"), uc)
      expect(result).to eq(Rigor::Type::Combinator.non_uppercase_string)
    end

    it "narrows Nominal[String] under ~numeric-string to non-numeric-string" do
      ns = Rigor::Type::Combinator.numeric_string
      result = described_class.narrow_not_refinement(nominal("String"), ns)
      expect(result).to eq(Rigor::Type::Combinator.non_numeric_string)
    end

    it "falls back to Difference[String, refined] when no complement pair is registered" do
      # decimal-int-string has no complement pair registered today, so the carrier-of-last-resort still applies.
      di = Rigor::Type::Combinator.decimal_int_string
      result = described_class.narrow_not_refinement(nominal("String"), di)
      expect(result).to eq(Rigor::Type::Combinator.difference(nominal("String"), di))
    end

    it "drops the negated refinement itself from a union" do
      lc = Rigor::Type::Combinator.lowercase_string
      union = Rigor::Type::Combinator.union(lc, nominal("Integer"))
      # ~lowercase-string within (lowercase-string | Integer) = Integer (Integer is disjoint from String; the
      # lowercase-string member is the exact negated subset and drops).
      expect(described_class.narrow_not_refinement(union, lc)).to eq(nominal("Integer"))
    end

    it "keeps disjoint union members under ~Refined and routes the base through the paired complement" do
      lc = Rigor::Type::Combinator.lowercase_string
      union = Rigor::Type::Combinator.union(nominal("String"), nominal("Integer"))
      result = described_class.narrow_not_refinement(union, lc)
      expect(result).to be_a(Rigor::Type::Union)
      # The Integer member is disjoint from String and survives; the String member becomes non-lowercase-string via the
      # paired-complement registry.
      expect(result.members).to contain_exactly(
        nominal("Integer"),
        Rigor::Type::Combinator.non_lowercase_string
      )
    end

    it "is conservative when the Difference's removed value is not a Constant" do
      array_difference = Rigor::Type::Combinator.non_empty_array(nominal("Integer"))
      array_nominal = nominal("Array", type_args: [nominal("Integer")])
      expect(described_class.narrow_not_refinement(array_nominal, array_difference)).to eq(array_nominal)
    end

    describe "IntegerRange complement" do
      def positive_int = Rigor::Type::Combinator.positive_int
      def integer_range(min, max) = Rigor::Type::Combinator.integer_range(min, max)
      def constant_of(value) = Rigor::Type::Combinator.constant_of(value)

      it "splits a finite range complement into two open halves over Nominal[Integer]" do
        # ~Integer[5..10] within Integer = Integer[..4] | Integer[11..]
        result = described_class.narrow_not_refinement(nominal("Integer"), integer_range(5, 10))
        expect(result).to be_a(Rigor::Type::Union)
        expect(result.members).to contain_exactly(
          integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 4),
          integer_range(11, Rigor::Type::IntegerRange::POS_INFINITY)
        )
      end

      it "drops the right half when the range extends to +∞ (positive-int)" do
        # ~positive-int (= Integer[1..]) within Integer = Integer[..0] = non-positive-int
        result = described_class.narrow_not_refinement(nominal("Integer"), positive_int)
        expect(result).to eq(integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 0))
      end

      it "preserves non-integer parts of a Union receiver" do
        union = Rigor::Type::Combinator.union(nominal("Integer"), nominal("NilClass"))
        result = described_class.narrow_not_refinement(union, integer_range(5, 10))
        expect(result).to be_a(Rigor::Type::Union)
        expect(result.members).to include(nominal("NilClass"))
        expect(result.members).to include(integer_range(Rigor::Type::IntegerRange::NEG_INFINITY, 4))
        expect(result.members).to include(integer_range(11, Rigor::Type::IntegerRange::POS_INFINITY))
      end

      it "narrows an existing IntegerRange to its meet with the complement halves" do
        # current = Integer[0..20], refinement = Integer[5..10]
        # ~Integer[5..10] ∩ Integer[0..20] = Integer[0..4] | Integer[11..20]
        result = described_class.narrow_not_refinement(integer_range(0, 20), integer_range(5, 10))
        expect(result).to be_a(Rigor::Type::Union)
        expect(result.members).to contain_exactly(integer_range(0, 4), integer_range(11, 20))
      end

      it "drops a Constant[Integer] outside both complement halves" do
        # current = Constant[7], refinement = Integer[5..10]; 7 is in [5,10] so its complement against [5,10] is empty —
        # return current_type unchanged.
        result = described_class.narrow_not_refinement(constant_of(7), integer_range(5, 10))
        expect(result).to eq(constant_of(7))
      end
    end

    describe "Intersection complement (De Morgan)" do
      it "unions per-member complements within the current type" do
        # ~(non-empty-string ∩ lowercase-string) within String =
        #   (~non-empty-string within String) ∪ (~lowercase-string within String)
        # = Constant[""] ∪ non-lowercase-string.
        # The v0.0.9 paired-complement registry routes the second
        # arm through Refined[String, :not_lowercase] instead of the
        # legacy Difference[String, lowercase-string] fallback.
        composite = Rigor::Type::Combinator.non_empty_lowercase_string
        result = described_class.narrow_not_refinement(nominal("String"), composite)
        expect(result).to be_a(Rigor::Type::Union)
        expect(result.members).to contain_exactly(
          empty_string,
          Rigor::Type::Combinator.non_lowercase_string
        )
      end
    end
  end

  describe ".predicate_scopes — C1 regex match-data globals" do
    def string_t = Rigor::Type::Combinator.nominal_of("String")
    def matchdata_t = Rigor::Type::Combinator.nominal_of("MatchData")
    def string_or_nil = Rigor::Type::Combinator.union(string_t, constant_nil)

    def edges(source)
      predicate = parse_predicate(source, locals: %i[x])
      described_class.predicate_scopes(predicate, scope)
    end

    it "binds $~/$&/$1 non-nil on the truthy edge of `/re/ =~ x`" do
      truthy, falsey = edges("/(\\d+)/ =~ x")
      expect(truthy.global(:$~)).to eq(matchdata_t)
      expect(truthy.global(:$&)).to eq(string_t)
      expect(truthy.global(:$1)).to eq(string_t)
      expect(falsey.global(:$~)).to eq(constant_nil)
      expect(falsey.global(:$1)).to eq(constant_nil)
    end

    it "narrows the same regardless of `=~` receiver order" do
      truthy, = edges("x =~ /(\\d+)/")
      expect(truthy.global(:$1)).to eq(string_t)
    end

    it "leaves an optional group `(y)?` nilable on the truthy edge" do
      truthy, = edges("/x(y)?/ =~ x")
      expect(truthy.global(:$1)).to be_nil # falls back to default String | nil
    end

    it "leaves every group nilable when the pattern contains alternation" do
      truthy, = edges("/(a)|(b)/ =~ x")
      expect(truthy.global(:$1)).to be_nil
      expect(truthy.global(:$2)).to be_nil
    end

    it "promotes only the unconditional sibling of an optional group" do
      truthy, = edges("/(\\d+)x(y)?/ =~ x")
      expect(truthy.global(:$1)).to eq(string_t)
      expect(truthy.global(:$2)).to be_nil
    end

    it "treats `+`-quantified groups as unconditional" do
      truthy, = edges("/(a)+/ =~ x")
      expect(truthy.global(:$1)).to eq(string_t)
    end

    it "disqualifies a group nested under an optional ancestor" do
      truthy, = edges("/((a))?/ =~ x")
      expect(truthy.global(:$1)).to be_nil
      expect(truthy.global(:$2)).to be_nil
    end

    it "leaves a `{,n}`-quantified group and its nested groups nilable (#1475)" do
      truthy, = edges("/((a)){,2}/ =~ x")
      expect(truthy.global(:$1)).to be_nil
      expect(truthy.global(:$2)).to be_nil
    end

    it "promotes only the unconditional sibling of a `{,n}`-quantified group" do
      truthy, = edges("/(a){,3}(b)/ =~ x")
      expect(truthy.global(:$1)).to be_nil
      expect(truthy.global(:$2)).to eq(string_t)
    end

    it "keeps a group before literal `{,}` braces unconditional (#1475)" do
      truthy, = edges("/(a){,}(b)/ =~ x")
      expect(truthy.global(:$1)).to eq(string_t)
      expect(truthy.global(:$2)).to eq(string_t)
    end

    it "does not narrow on `x.match?(/re/)` (match? sets no globals)" do
      truthy, falsey = edges("x.match?(/(z)/)")
      expect(truthy.global(:$1)).to be_nil
      expect(falsey.global(:$1)).to be_nil
    end
  end

  # Issue #1359 — a condition whose value is a reader's binds `$_` on each edge to the line it returned.
  describe ".predicate_scopes — `$_` on a reader condition" do
    def string_t = Rigor::Type::Combinator.nominal_of("String")

    def reader_scope = Rigor::Scope.empty(environment: Rigor::Environment.default)

    def edges(source, entry = reader_scope)
      described_class.predicate_scopes(parse_predicate(source, locals: %i[x line]), entry)
    end

    it "binds `$_` on the edges of a bare reader, a written one, and `!` of one" do
      readers = ["$stdin.gets", "($stdin.gets)", "line = $stdin.gets", "@line = STDIN.gets", "$line = Kernel.gets"]
      readers.each do |source|
        truthy, falsey = edges(source)
        expect(truthy.global(:$_)).to eq(string_t), source
        expect(falsey.global(:$_)).to eq(constant_nil), source
      end
      truthy, falsey = edges("!$stdin.gets")
      expect([truthy.global(:$_), falsey.global(:$_)]).to eq([constant_nil, string_t])
    end

    # An implicit-self reader narrows on the evidence a file index gathers (issue #1415), which `reader_scope` lacks.
    it "binds nothing for a reader it cannot name, an unindexed implicit-self one, or a value read otherwise" do
      ["io.gets", "gets", "self.gets", "$stdin.gets.nil?", "(line = $stdin.gets).nil?", "x"].each do |source|
        truthy, falsey = edges(source)
        expect([truthy.global(:$_), falsey.global(:$_)]).to eq([nil, nil]), source
      end
    end

    # The right operand runs after the left one's edge, so a `$_` the left operand narrowed is forgotten when the
    # right one may set it, and a right reader narrows it again.
    it "forgets the left operand's `$_` where a right operand that may set it ran" do
      truthy, falsey = edges("$stdin.gets && x.each { |i| i.gets }")
      expect(truthy.global(:$_)).to be_nil
      expect(falsey.global(:$_)).to be_nil

      # The falsey edge joins the arm where `gets` returned nil with the arm where `x` was falsey after a line: `$_`
      # is unbound there, never `String?`.
      truthy, falsey = edges("$stdin.gets && x")
      expect(truthy.global(:$_)).to eq(string_t)
      expect(falsey.global(:$_)).to be_nil

      truthy, = edges("$stdin.gets && $stdin.gets")
      expect(truthy.global(:$_)).to eq(string_t)
      _, falsey = edges("$stdin.gets || x.each { |i| i.gets }")
      expect(falsey.global(:$_)).to be_nil
    end
  end

  describe ".predicate_scopes — #1477 guards on numbered and back-reference reads" do
    def string_t = Rigor::Type::Combinator.nominal_of("String")

    def reader_scope = Rigor::Scope.empty(environment: Rigor::Environment.default)

    def edges(source, entry = reader_scope, locals: %i[s])
      described_class.predicate_scopes(parse_predicate(source, locals: locals), entry)
    end

    it "narrows `$1` to String on the truthy edge and nil on the falsey edge" do
      truthy, falsey = edges("$1")
      expect(truthy.global(:$1)).to eq(string_t)
      expect(falsey.global(:$1)).to eq(constant_nil)
    end

    it "narrows the back-references the same way" do
      { "$&" => :$&, "$`" => :$`, "$'" => :$', "$+" => :$+ }.each do |source, name|
        truthy, falsey = edges(source)
        expect(truthy.global(name)).to eq(string_t), source
        expect(falsey.global(name)).to eq(constant_nil), source
      end
    end

    it "narrows `$10`, which the numbered forget rule also covers" do
      truthy, falsey = edges("$10")
      expect(truthy.global(:$10)).to eq(string_t)
      expect(falsey.global(:$10)).to eq(constant_nil)
    end

    it "leaves no guard record: the match machinery forgets the binding itself" do
      truthy, = edges("$1")
      expect(truthy.guard_narrowed?).to be(false)
    end

    it "forgets the narrowing where a later call may match, and keeps it otherwise" do
      truthy, = edges("$1 && s.sub(/x/, '')", reader_scope.with_local(:s, string_t))
      expect(truthy.global(:$1)).to be_nil

      truthy, = edges("$1 && s.strip", reader_scope.with_local(:s, string_t))
      expect(truthy.global(:$1)).to eq(string_t)
    end
  end

  describe ".predicate_scopes — #172 constant-operand regex match" do
    # `x` is a String: `NilClass#=~` and an untyped subject leave the no-match edge unbound (#1494).
    def string_t = Rigor::Type::Combinator.nominal_of("String")
    def matchdata_t = Rigor::Type::Combinator.nominal_of("MatchData")

    def const_scope(constants)
      index = Rigor::Scope::DiscoveryIndex::EMPTY.with(in_source_constants: constants)
      Rigor::Scope.empty.with_discovery(index).with_local(:x, string_t)
    end

    def edges_with(source, constants)
      predicate = parse_predicate(source, locals: %i[x])
      described_class.predicate_scopes(predicate, const_scope(constants))
    end

    def const_regexp(regexp)
      Rigor::Type::Combinator.constant_of(regexp)
    end

    it "narrows through a `Constant[Regexp]` constant operand (`x =~ RE`)" do
      truthy, falsey = edges_with("x =~ RE", { "RE" => const_regexp(/\n([ \t]+)\z/) })
      expect(truthy.global(:$~)).to eq(matchdata_t)
      expect(truthy.global(:$1)).to eq(string_t)
      expect(falsey.global(:$1)).to eq(constant_nil)
    end

    it "narrows regardless of operand order (`RE =~ x`)" do
      truthy, = edges_with("RE =~ x", { "RE" => const_regexp(/(\d+)/) })
      expect(truthy.global(:$1)).to eq(string_t)
    end

    it "resolves a `Regexp.new`-built constant the same way (already folded to Constant[Regexp])" do
      truthy, = edges_with("x =~ RE", { "RE" => const_regexp(Regexp.new("(\\d+)")) })
      expect(truthy.global(:$1)).to eq(string_t)
    end

    it "keeps optional-group participation through a constant operand" do
      truthy, = edges_with("x =~ RE", { "RE" => const_regexp(/x(y)?/) })
      expect(truthy.global(:$1)).to be_nil
    end

    it "bails when a constant operand types as a Union (twice-assigned)" do
      constants = { "RE" => Rigor::Type::Combinator.union(const_regexp(/a/), const_regexp(/b/)) }
      truthy, = edges_with("x =~ RE", constants)
      expect(truthy.global(:$~)).to be_nil
    end

    it "does not narrow when a constant operand is not a Regexp" do
      truthy, = edges_with("x =~ COUNT", { "COUNT" => Rigor::Type::Combinator.constant_of(3) })
      expect(truthy.global(:$~)).to be_nil
    end

    it "does not narrow when an unresolved constant operand yields no type" do
      truthy, = edges_with("x =~ UNKNOWN_RE", {})
      expect(truthy.global(:$~)).to be_nil
    end

    it "bails when both operands resolve to a regexp" do
      truthy, = edges_with("RE =~ OTHER", { "RE" => const_regexp(/a/), "OTHER" => const_regexp(/b/) })
      expect(truthy.global(:$~)).to be_nil
    end

    # #3735 — an extended-mode pattern is read without its comments, so the comment's `(` is no group.
    it "reads an extended-mode (`//x`) constant operand without the comment's `(`" do
      truthy, = edges_with("x =~ RE", { "RE" => const_regexp(/a(b)c # comment with ( paren/x) })
      expect([truthy.global(:$1)&.describe, truthy.global(:$2)]).to eq(["String", nil])
    end

    it "reads an extended-mode (`//x`) regex literal operand without the comment's `(`" do
      predicate = parse_predicate("x =~ /a(b)c # comment with ( paren/x", locals: %i[x])
      truthy, = described_class.predicate_scopes(predicate, scope)
      expect([truthy.global(:$1)&.describe, truthy.global(:$2)]).to eq(["String", nil])
    end

    it "binds no group of a pattern with an inline extended toggle, whose comments the walk does not follow" do
      truthy, = edges_with("x =~ RE", { "RE" => const_regexp(/a(b)c(?x) # comment with ( paren/) })
      expect([truthy.global(:$~)&.describe, truthy.global(:$1)]).to eq(["MatchData", nil])
    end
  end

  describe ".predicate_scopes — #177 `$+` participation gate" do
    def string_t = Rigor::Type::Combinator.nominal_of("String")
    def matchdata_t = Rigor::Type::Combinator.nominal_of("MatchData")

    def edges(source)
      predicate = parse_predicate(source, locals: %i[x])
      described_class.predicate_scopes(predicate, scope)
    end

    it "narrows `$+` to String when at least one group is unconditional" do
      truthy, falsey = edges("/\\n([ \\t]+)\\z/ =~ x")
      expect(truthy.global(:$+)).to eq(string_t)
      expect(falsey.global(:$+)).to eq(constant_nil)
    end

    it "leaves `$+` unbound (nilable) when every group is optional" do
      truthy, = edges("/(a)?b/ =~ x")
      expect(truthy.global(:$+)).to be_nil
    end

    it "leaves `$+` unbound (nilable) when every group carries `{,n}` (#1475)" do
      truthy, = edges("/(a){,3}/ =~ x")
      expect(truthy.global(:$+)).to be_nil
    end

    it "leaves `$+` unbound (nilable) when the pattern has no capture group" do
      truthy, = edges("/abc/ =~ x")
      expect(truthy.global(:$+)).to be_nil
    end

    it "leaves `$~`/`$&`/`` $` ``/`$'` non-nil regardless of grouping" do
      truthy, = edges("/abc/ =~ x")
      expect(truthy.global(:$~)).to eq(matchdata_t)
      expect(truthy.global(:$&)).to eq(string_t)
      expect(truthy.global(:$`)).to eq(string_t)
      expect(truthy.global(:$')).to eq(string_t)
    end
  end

  describe ".predicate_scopes — #164 whole-receiver anchored refinement" do
    def string_t = Rigor::Type::Combinator.nominal_of("String")
    def decimal_int = Rigor::Type::Combinator.decimal_int_string
    def lowercase = Rigor::Type::Combinator.lowercase_string
    def matchdata_t = Rigor::Type::Combinator.nominal_of("MatchData")

    def edges(source)
      bound = scope.with_local(:s, string_t)
      predicate = parse_predicate(source, locals: %i[s])
      described_class.predicate_scopes(predicate, bound)
    end

    context "with String#match? (receiver narrows on the truthy edge only)" do
      it "narrows `s.match?(/\\A\\d+\\z/)` to decimal-int-string" do
        truthy, falsey = edges('s.match?(/\A\d+\z/)')
        expect(truthy.local(:s)).to eq(decimal_int)
        expect(falsey.local(:s)).to eq(string_t)
      end

      it "narrows `s.match?(/\\A[0-9]+\\z/)` to decimal-int-string" do
        truthy, = edges('s.match?(/\A[0-9]+\z/)')
        expect(truthy.local(:s)).to eq(decimal_int)
      end

      it "narrows `s.match?(/\\A[a-z]+\\z/)` to lowercase-string" do
        truthy, = edges('s.match?(/\A[a-z]+\z/)')
        expect(truthy.local(:s)).to eq(lowercase)
      end

      it "does NOT narrow `/\\A[a-z]+\\z/i` — casefold widens the class past lowercase (#4064)" do
        truthy, = edges('s.match?(/\A[a-z]+\z/i)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "does NOT narrow `/\\A(?i:[a-z]+)\\z/` — an inline directive the bitmask cannot see (#4064)" do
        truthy, = edges('s.match?(/\\A(?i:[a-z]+)\\z/)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "resolves an anchored `Constant[Regexp]` argument the same way" do
        bound = scope.with_local(:s, string_t)
        predicate = parse_predicate("s.match?(RE)", locals: %i[s])
        index = Rigor::Scope::DiscoveryIndex::EMPTY.with(
          in_source_constants: { "RE" => Rigor::Type::Combinator.constant_of(/\A\d+\z/) }
        )
        truthy, = described_class.predicate_scopes(predicate, bound.with_discovery(index))
        expect(truthy.local(:s)).to eq(decimal_int)
      end

      it "does NOT narrow the unanchored `/\\d+/` (matches a substring)" do
        truthy, = edges('s.match?(/\d+/)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "does NOT narrow `/\\A\\d+\\Z/` (capital `\\Z` admits a trailing newline)" do
        truthy, = edges('s.match?(/\A\d+\Z/)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "does NOT narrow the line-anchored `/^\\d+$/`" do
        truthy, = edges('s.match?(/^\d+$/)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "does NOT narrow one-sided `/\\A\\d+/` or `/\\d+\\z/`" do
        expect(edges('s.match?(/\A\d+/)').first.local(:s)).to eq(string_t)
        expect(edges('s.match?(/\d+\z/)').first.local(:s)).to eq(string_t)
      end

      it "does NOT narrow the unrecognised `/\\A\\w+\\z/` body" do
        truthy, = edges('s.match?(/\A\w+\z/)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "does NOT narrow an empty-admitting `/\\A\\d*\\z/`" do
        truthy, = edges('s.match?(/\A\d*\z/)')
        expect(truthy.local(:s)).to eq(string_t)
      end

      it "does NOT narrow an extended-mode (`//x`) anchored pattern" do
        truthy, = edges('s.match?(/\A \d+ \z/x)')
        expect(truthy.local(:s)).to eq(string_t)
      end
    end

    context "with String#=~ (receiver refinement layered onto match-global narrowing)" do
      it "narrows the string operand on `s =~ /\\A\\d+\\z/` (and keeps `$~`)" do
        truthy, falsey = edges('s =~ /\A\d+\z/')
        expect(truthy.local(:s)).to eq(decimal_int)
        expect(truthy.global(:$~)).to eq(matchdata_t)
        expect(falsey.local(:s)).to eq(string_t)
      end

      it "narrows regardless of operand order (`/\\A[a-z]+\\z/ =~ s`)" do
        truthy, = edges('/\A[a-z]+\z/ =~ s')
        expect(truthy.local(:s)).to eq(lowercase)
      end

      it "does NOT narrow the operand for the unanchored `s =~ /\\d+/`" do
        truthy, = edges('s =~ /\d+/')
        expect(truthy.local(:s)).to eq(string_t)
        # The match-global narrowing is unaffected by the absent receiver refinement.
        expect(truthy.global(:$~)).to eq(matchdata_t)
      end

      it "does NOT narrow the operand for `s =~ /\\A\\d+\\Z/`" do
        truthy, = edges('s =~ /\A\d+\Z/')
        expect(truthy.local(:s)).to eq(string_t)
      end
    end
  end

  describe ".case_when_scopes — C1 regex `when` clause globals" do
    def string_t = Rigor::Type::Combinator.nominal_of("String")
    def matchdata_t = Rigor::Type::Combinator.nominal_of("MatchData")

    def when_body_scope(case_source, base = scope)
      program = parse_program(case_source, locals: %i[x re])
      case_node = program.statements.body.first
      branch = case_node.conditions.first
      body, = described_class.case_when_scopes(case_node.predicate, branch.conditions, base)
      body
    end

    it "narrows $~/$1 on a `when /re(x)/` body edge" do
      body = when_body_scope("case x\nwhen /a(b)c/ then 1\nend")
      expect(body.global(:$~)).to eq(matchdata_t)
      expect(body.global(:$1)).to eq(string_t)
    end

    it "leaves optional groups nilable in a `when` body" do
      body = when_body_scope("case x\nwhen /(p)(q)?/ then 1\nend")
      expect(body.global(:$1)).to eq(string_t)
      expect(body.global(:$2)).to be_nil
    end

    it "promotes only $~/$& with multiple regex conditions" do
      body = when_body_scope("case x\nwhen /a(b)/, /c(d)/ then 1\nend")
      expect(body.global(:$~)).to eq(matchdata_t)
      expect(body.global(:$1)).to be_nil
    end

    # Issue #1474 — `when /(a)(b)/, "lit"` is also entered through `"lit"`, after the regex's `===`
    # failed and left the globals nil, so the body joins the match globals of every way in.
    it "joins the match globals across a mixed regex and literal clause" do
      body = when_body_scope("case x\nwhen /(a)(b)/, \"lit\" then 1\nend")
      expect(body.global(:$~)).to eq(Rigor::Type::Combinator.union(matchdata_t, constant_nil))
      expect(body.global(:$1)).to eq(Rigor::Type::Combinator.union(string_t, constant_nil))
      expect(body.global(:$2)).to eq(Rigor::Type::Combinator.union(string_t, constant_nil))
      expect(body.global(:$&)).to eq(Rigor::Type::Combinator.union(string_t, constant_nil))
    end

    it "leaves the match globals unbound when no regex ran before the matching condition" do
      body = when_body_scope("case x\nwhen \"lit\", /(a)/ then 1\nend")
      expect(body.global(:$~)).to be_nil
      expect(body.global(:$1)).to be_nil
    end

    it "does not keep an earlier match's narrowing where a failed regex cleared it" do
      bound = scope.with_global(:$1, string_t).with_global(:$~, matchdata_t)
      body = when_body_scope("case x\nwhen /(a)/, \"lit\" then 1\nend", bound)
      expect(body.global(:$~)).to eq(Rigor::Type::Combinator.union(matchdata_t, constant_nil))
      expect(body.global(:$1)).to eq(Rigor::Type::Combinator.union(string_t, constant_nil))
    end

    it "keeps an earlier match's narrowing where every way in preserves it" do
      bound = scope.with_global(:$1, string_t).with_global(:$2, string_t).with_global(:$~, matchdata_t)
      body = when_body_scope("case x\nwhen \"lit\", /(a)/ then 1\nend", bound)
      expect(body.global(:$~)).to eq(matchdata_t)
      expect(body.global(:$1)).to eq(string_t)
      expect(body.global(:$2)).to be_nil
    end

    it "joins the unknown-match edges for a condition that may be a Regexp" do
      body = when_body_scope("case x\nwhen /(a)/, re then 1\nend")
      expect(body.global(:$~)).to eq(Rigor::Type::Combinator.union(matchdata_t, constant_nil))
      expect(body.global(:$1)).to be_nil
      expect(body.global(:$&)).to eq(Rigor::Type::Combinator.union(string_t, constant_nil))
    end

    def when_falsey_scope(case_source, base)
      program = parse_program(case_source, locals: %i[x re])
      case_node = program.statements.body.first
      _body, falsey = described_class.case_when_scopes(case_node.predicate, case_node.conditions.first.conditions, base)
      falsey
    end

    # Issue #3147 — the next clause is reached only after the clause's regex `===` ran and failed, so it forgets the
    # entry narrowing rather than claiming the failed match's `nil`.
    it "forgets an earlier match's narrowing on the edge past a regex clause" do
      bound = scope.with_global(:$1, string_t).with_global(:$~, matchdata_t)
      falsey = when_falsey_scope("case x\nwhen /(b)/ then 1\nend", bound)
      expect(falsey.global(:$1)).to be_nil
      expect(falsey.global(:$~)).to be_nil
    end

    it "forgets it past a condition whose type is a Regexp" do
      bound = scope.with_global(:$1, string_t).with_local(:re, Rigor::Type::Combinator.nominal_of("Regexp"))
      expect(when_falsey_scope("case x\nwhen re then 1\nend", bound).global(:$1)).to be_nil
    end

    # The statement walk evaluates such a condition and forgets through the call itself; this pins the narrowing's
    # own answer, which a caller that does not evaluate the condition reads.
    it "forgets it past a condition that runs a match itself" do
      bound = scope.with_global(:$1, string_t)
      expect(when_falsey_scope("case x\nwhen re =~ /(z)/ then 1\nend", bound).global(:$1)).to be_nil
      expect(when_falsey_scope("case x\nwhen re.match(/(z)/) then 1\nend", bound).global(:$1)).to be_nil
    end

    # Issue #4085 — nothing is kept narrowed past a `===` that names no regex literal.
    it "reads it as untyped past a condition the analyzer cannot type" do
      bound = scope.with_global(:$1, string_t)
      expect(when_falsey_scope("case x\nwhen re then 1\nend", bound).global(:$1)).to eq(Rigor::Type::Combinator.untyped)
    end

    it "reads it as untyped past a clause none of whose conditions can match" do
      bound = scope.with_global(:$1, string_t)
      falsey = when_falsey_scope("case x\nwhen Integer, \"lit\" then 1\nend", bound)
      expect(falsey.global(:$1)).to eq(Rigor::Type::Combinator.untyped)
    end

    it "keeps $~ matched when every condition of the clause matches" do
      body = when_body_scope("case x\nwhen /(a)/, /\#{x}/ then 1\nend")
      expect(body.global(:$~)).to eq(matchdata_t)
      expect(body.global(:$1)).to be_nil
    end
  end

  # Issue #614 — `static_class_name` de-roots the `is_a?` argument, so a rooted `::Foo` used to walk the
  # lexical nesting like a bare name. The guard then disagreed with the value it guards: `::Foo.new` typed
  # as the top-level `Foo` while `if x.is_a?(::Foo)` narrowed to `MyApp::Foo`.
  describe "rooted `is_a?` arguments (#614)" do
    # `class Foo` at top level AND `MyApp::Foo` shadowing it. Declared in RBS rather than only in
    # `discovered_classes` because the narrowing itself consults `class_ordering`, which is environment-level.
    def with_shadowed_foo_env(toplevel: true)
      nested = <<~RBS
        module MyApp
          class Foo
          end
        end
      RBS
      shadow = toplevel ? "class Foo\nend\n#{nested}" : nested
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "shadow.rbs"), shadow)
        yield Rigor::Environment.for_project(signature_paths: [dir])
      end
    end

    # `self` is `MyApp`, and `x` could be either `Foo`, so a correct narrowing has something to choose.
    def scope_inside_myapp(environment)
      Rigor::Scope.empty(environment: environment)
                  .with_self_type(Rigor::Type::Combinator.nominal_of("MyApp"))
                  .with_local(
                    :x,
                    Rigor::Type::Combinator.union(
                      Rigor::Type::Combinator.nominal_of("Foo"),
                      Rigor::Type::Combinator.nominal_of("MyApp::Foo"),
                      Rigor::Type::Combinator.nominal_of("String")
                    )
                  )
    end

    it "narrows `x.is_a?(::Foo)` to the top-level class, not the shadow" do
      with_shadowed_foo_env do |env|
        bound = scope_inside_myapp(env)
        truthy, = described_class.predicate_scopes(parse_predicate("x.is_a?(::Foo)"), bound)
        expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.nominal_of("Foo"))
      end
    end

    it "still narrows a bare `x.is_a?(Foo)` lexically to the shadow (control)" do
      with_shadowed_foo_env do |env|
        bound = scope_inside_myapp(env)
        truthy, = described_class.predicate_scopes(parse_predicate("x.is_a?(Foo)"), bound)
        expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.nominal_of("MyApp::Foo"))
      end
    end

    # No top-level `Foo` at all: the answer is to DECLINE, keeping the pre-state on both edges. Narrowing
    # to the shadow would be the one wrong answer, and it is what the un-marked walk produced.
    it "declines narrowing when no top-level class owns the rooted name" do
      with_shadowed_foo_env(toplevel: false) do |env|
        bound = scope_inside_myapp(env)
        entry = bound.local(:x)
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x.is_a?(::Foo)"), bound)
        expect(truthy.local(:x)).to eq(entry)
        expect(falsey.local(:x)).to eq(entry)
      end
    end
  end

  describe "Float comparison narrowing (ADR-109 WD5)" do
    let(:float_nominal) { Rigor::Type::Combinator.nominal_of("Float") }
    let(:float_scope) { scope.with_local(:x, float_nominal) }

    def float_range(min, max, exclude_end: false)
      Rigor::Type::Combinator.float_range(min, max, exclude_end: exclude_end)
    end

    describe ".narrow_float_comparison" do
      it "narrows Nominal[Float] to the half-line on each operator" do
        expect(described_class.narrow_float_comparison(float_nominal, :>, 0.0)).to eq(float_range(0.0, Float::INFINITY))
        expect(described_class.narrow_float_comparison(float_nominal, :>=, 0.0)).to eq(float_range(0.0, Float::INFINITY))
        expect(described_class.narrow_float_comparison(float_nominal, :<, 1.0))
          .to eq(float_range(-Float::INFINITY, 1.0, exclude_end: true))
        expect(described_class.narrow_float_comparison(float_nominal, :<=, 1.0))
          .to eq(float_range(-Float::INFINITY, 1.0))
      end

      it "accepts an Integer literal bound and reads it as a double" do
        expect(described_class.narrow_float_comparison(float_nominal, :>, 0)).to eq(float_range(0.0, Float::INFINITY))
      end

      it "intersects a FloatRange, keeping the tighter end and its exclusivity" do
        unit = float_range(0.0, 1.0)
        expect(described_class.narrow_float_comparison(unit, :>, 0.5)).to eq(float_range(0.5, 1.0))
        expect(described_class.narrow_float_comparison(unit, :<, 0.5)).to eq(float_range(0.0, 0.5, exclude_end: true))
        expect(described_class.narrow_float_comparison(unit, :<, 2.0)).to eq(unit)
        half_open = float_range(0.0, 1.0, exclude_end: true)
        expect(described_class.narrow_float_comparison(half_open, :<=, 1.0)).to eq(half_open)
        expect(described_class.narrow_float_comparison(half_open, :<=, 1.5)).to eq(half_open)
      end

      it "collapses an empty intersection to Bot" do
        expect(described_class.narrow_float_comparison(float_range(0.0, 1.0), :>, 2.0)).to be_a(Rigor::Type::Bot)
        expect(described_class.narrow_float_comparison(float_range(0.0, 1.0), :<, 0.0)).to be_a(Rigor::Type::Bot)
      end

      it "keeps a Float constant that satisfies the comparison and drops one that does not" do
        half = Rigor::Type::Combinator.constant_of(0.5)
        expect(described_class.narrow_float_comparison(half, :>, 0.0)).to eq(half)
        expect(described_class.narrow_float_comparison(half, :>, 1.0)).to be_a(Rigor::Type::Bot)
        expect(described_class.narrow_float_comparison(Rigor::Type::Combinator.constant_of(Float::NAN), :>, 0.0))
          .to be_a(Rigor::Type::Bot)
      end

      it "leaves Integer-rooted members, nil, and other carriers untouched" do
        int = Rigor::Type::Combinator.nominal_of("Integer")
        expect(described_class.narrow_float_comparison(int, :>, 0.5)).to eq(int)
        expect(described_class.narrow_float_comparison(Rigor::Type::Combinator.positive_int, :>, 0.5))
          .to eq(Rigor::Type::Combinator.positive_int)
        expect(described_class.narrow_float_comparison(Rigor::Type::Combinator.nominal_of("String"), :>, 0.5))
          .to eq(Rigor::Type::Combinator.nominal_of("String"))
        union = Rigor::Type::Combinator.union(float_nominal, Rigor::Type::Combinator.constant_of(nil))
        expect(described_class.narrow_float_comparison(union, :>, 0.0))
          .to eq(Rigor::Type::Combinator.union(float_range(0.0, Float::INFINITY), Rigor::Type::Combinator.constant_of(nil)))
      end

      it "declines an infinite or NaN bound and a non-ordering comparator" do
        expect(described_class.narrow_float_comparison(float_nominal, :>, Float::INFINITY)).to eq(float_nominal)
        expect(described_class.narrow_float_comparison(float_nominal, :>, Float::NAN)).to eq(float_nominal)
        expect(described_class.narrow_float_comparison(float_nominal, :==, 1.0)).to eq(float_nominal)
      end
    end

    describe "predicate_scopes" do
      it "narrows the truthy edge of `x > 0.0` and keeps the entry type on the falsy edge" do
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x > 0.0"), float_scope)
        expect(truthy.local(:x)).to eq(float_range(0.0, Float::INFINITY))
        expect(falsey.local(:x)).to eq(float_nominal)
      end

      it "transposes a literal on the left" do
        truthy, _falsey = described_class.predicate_scopes(parse_predicate("1.0 > x"), float_scope)
        expect(truthy.local(:x)).to eq(float_range(-Float::INFINITY, 1.0, exclude_end: true))
      end

      it "narrows `x.between?(0.0, 1.0)` on the truthy edge only" do
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x.between?(0.0, 1.0)"), float_scope)
        expect(truthy.local(:x)).to eq(float_range(0.0, 1.0))
        expect(falsey.local(:x)).to eq(float_nominal)
      end

      it "narrows the falsy edge of `x.nan?` to non-nan-float and keeps the truthy edge" do
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x.nan?"), float_scope)
        expect(truthy.local(:x)).to eq(float_nominal)
        expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.non_nan_float)
      end

      it "narrows the truthy edge of `x.finite?` to finite-float and keeps the falsy edge" do
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x.finite?"), float_scope)
        expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.finite_float)
        expect(falsey.local(:x)).to eq(float_nominal)
      end

      it "intersects `finite?` with an existing range and drops a non-finite constant on that edge" do
        bounded = scope.with_local(:x, float_range(0.0, Float::INFINITY))
        truthy, = described_class.predicate_scopes(parse_predicate("x.finite?"), bounded)
        expect(truthy.local(:x)).to eq(float_range(0.0, Float::MAX))
        inf = scope.with_local(:x, Rigor::Type::Combinator.constant_of(Float::INFINITY))
        truthy, = described_class.predicate_scopes(parse_predicate("x.finite?"), inf)
        expect(truthy.local(:x)).to be_a(Rigor::Type::Bot)
      end

      it "leaves an Integer local alone under a Float bound on both edges" do
        int_scope = scope.with_local(:x, Rigor::Type::Combinator.non_negative_int)
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x > 0.5"), int_scope)
        expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.non_negative_int)
        expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.non_negative_int)
      end

      it "still narrows an Integer local under an Integer bound on both edges" do
        int_scope = scope.with_local(:x, Rigor::Type::Combinator.nominal_of("Integer"))
        truthy, falsey = described_class.predicate_scopes(parse_predicate("x > 0"), int_scope)
        expect(truthy.local(:x)).to eq(Rigor::Type::Combinator.positive_int)
        expect(falsey.local(:x)).to eq(Rigor::Type::Combinator.non_positive_int)
      end
    end
  end

  # Issue #2002 — a member with several classes (an intersection) is kept whole on the `/re/ === x` match edge when
  # any of them may convert with `to_str`: `Enumerable` is a module String does not include, so a matching value may
  # include it, while `Comparable` alone reads `String | Symbol`. A guard for the intersection row: narrowing an
  # intersection to String's parts returns it unchanged too, so `any?` and `all?` agree there.
  describe "Regexp#=== match edge over an intersection (#2002)" do
    let(:combinator) { Rigor::Type::Combinator }

    it "keeps the intersection when one of its classes may convert" do
      both = combinator.intersection(combinator.nominal_of("Comparable"), combinator.nominal_of("Enumerable"))
      expect(described_class.send(:regexp_case_equality_type, both, scope)).to eq(both)
      expect(described_class.send(:regexp_case_equality_type, combinator.nominal_of("Comparable"), scope).describe)
        .to eq("String | Symbol")
    end
  end
end
