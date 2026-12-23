# frozen_string_literal: true

require "spec_helper"

# Issue #3532 (3487-B3, ADR-116 WD15) — a method-level type variable binds the argument Ruby lands in its parameter,
# as `Inference::SlotLanding.fixed` answers for a method call, and not the argument at the parameter's index in
# `required + optional`. spec/rigor/inference/slot_landing_sites_spec.rb holds the two binding zips to the kernel over
# every stated count; these are the issue's rows and the supplies whose count the argument list does not state.
#
# The Ruby answers are CRuby 4.0.5's, with each signature's method defined as `def m(...) = <the T parameter>`.
RSpec.describe Rigor::Inference::MethodDispatcher::RbsDispatch::TypeVarBinding, type: :runner do
  let(:sig) do
    <<~RBS
      class K
        def opt_t: [T] (?T, Integer) -> T?
        def vt: [T] (T, T) -> T
        def rest_t: [T] (*Integer, T) -> T
        def mid: [T, U] (T, ?Integer, U) -> [T, U]
        def pair: [T] (T, ?T) -> T
        def opt_class: [T] (?singleton(T), untyped) { (T) -> void } -> void
        def last_class: [T] (*Integer, singleton(T)) { (T) -> void } -> void
        def two: [T] (T, Integer) -> T
        def kw_pair: [T] (T, ?T, **untyped) -> T
        def pick_last: [T] (*T, T) -> T
        def pick_ends: [T] (T, *T, T) -> T
        def arr_last: [T] (*Integer, Array[T], T) -> T
        def opt_arr: [T] (?Array[T], T) -> T
        def pick: [T] (T, *T) -> T
        def kw_t: [T] (T, k: T) -> T
        def arr_t: [T] (Array[T], T) -> T
        def class_and_value: [T] (singleton(T), T) { (T) -> void } -> T
        def class_and_rest: [T] (singleton(T), *T) { (T) -> void } -> void
        def two_classes: [T] (singleton(T), singleton(T)) { (T) -> void } -> void
      end
    RBS
  end

  def dumped_types(source)
    result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\nk = K.new\n#{source}), sig: { "k.rbs" => sig })
    result.diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  describe "the argument position" do
    it "leaves an optional variable unbound when its argument lands in the trailing positional" do
      # Ruby: `opt_t(1)` lands 1 in the Integer and the optional keeps its default; `opt_t("x", 2)` lands "x" in it.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]?", %("x"?)])
        dump_type(k.opt_t(1))
        dump_type(k.opt_t("x", 2))
      RUBY
    end

    it "binds a trailing positional after a rest to the last argument" do
      # Ruby: `rest_t(1, "s")` and `rest_t("s")` both land "s" in the trailing T.
      expect(dumped_types(<<~RUBY)).to eq([%("s"), %("s")])
        dump_type(k.rest_t(1, "s"))
        dump_type(k.rest_t("s"))
      RUBY
    end

    it "binds a trailing positional after an unfilled optional" do
      # Ruby: `mid(:a, "b")` lands "b" in U and leaves the optional; `mid(:a, 1, "b")` lands 1 in the optional.
      expect(dumped_types(<<~RUBY)).to eq([%([:a, "b"]), %([:a, "b"])])
        dump_type(k.mid(:a, "b"))
        dump_type(k.mid(:a, 1, "b"))
      RUBY
    end

    it "binds nothing when a splat hides the count" do
      # Ruby: `vt(1, *xs)` passes "a" second, so T covers `"a" | 1`; a splat that is empty raises.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]", "Dynamic[top]", %("a" | 1)])
        xs = ["a"]
        dump_type(k.vt(1, *xs))
        dump_type(k.vt(1, *["a"]))
        dump_type(k.vt(1, "a"))
      RUBY
    end

    it "binds nothing when a keyword splat may be one more positional value" do
      # Ruby: `pair(1, **opts)` passes one argument for an empty `opts` and two otherwise.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]", "1"])
        opts = {}
        dump_type(k.pair(1, **opts))
        dump_type(k.pair(1))
      RUBY
    end

    it "binds from the positionals when the overload takes the keyword splat as its keywords" do
      # Ruby: `kw_pair(1, **opts)` passes one positional argument whatever `opts` holds.
      expect(dumped_types(<<~RUBY)).to eq(["1"])
        opts = {}
        dump_type(k.kw_pair(1, **opts))
      RUBY
    end

    it "binds nothing when the arguments are forwarded" do
      # Ruby: `vt(1, ...)` passes whatever `fwd` received, after the 1.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]"])
        def fwd(...) = dump_type(K.new.vt(1, ...))
      RUBY
    end

    it "binds nothing for a count that is an arity error" do
      # Ruby: `two("x")` and `two("x", 1, 2)` raise ArgumentError.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]", "Dynamic[top]", %("x")])
        dump_type(k.two("x"))
        dump_type(k.two("x", 1, 2))
        dump_type(k.two("x", 1))
      RUBY
    end
  end

  # Review round 1 of #3649: a variable the overload also names where the binder reads nothing is bound from part of
  # what flows into it. Each call below returns, in Ruby, a value the argument the binder reads does not cover.
  describe "a variable the overload names beyond the positionals the binder reads" do
    def analysed(source)
      analyze(%(require "rigor/testing"\ninclude Rigor::Testing\nk = K.new\n#{source}), sig: { "k.rbs" => sig })
    end

    def dumps_and_rules(source)
      diagnostics = analysed(source).diagnostics
      dumps = diagnostics.select { |d| d.rule == "dump.type" }.map { |d| d.message.delete_prefix("dump_type: ") }
      [dumps, diagnostics.map(&:rule) - ["dump.type"]]
    end

    {
      "a rest before a trailing positional" => 'k.pick_last(:a, "s")',
      "a rest between two positionals" => 'k.pick_ends(1, :a, "s")',
      "an unfilled optional container" => 'k.opt_arr("s")',
      "a rest after a leading positional" => 'k.pick(:a, "s")',
      "a keyword" => 'k.kw_t(:a, k: "s")',
      "a container whose argument states no element" => 'k.arr_t([], "s")'
    }.each do |shape, call|
      it "leaves the variable unbound when the overload also names it in #{shape}" do
        # Ruby may return the `:a` (or the element) the binder never read; `"s"` alone drew `to_proc` as undefined.
        dumps, rules = dumps_and_rules(<<~RUBY)
          x = #{call}
          dump_type(x)
          x.to_proc
          puts "a" if x == :a
        RUBY

        expect(dumps).to eq(["Dynamic[top]"])
        expect(rules).to be_empty
      end
    end

    # #1795: the container is read too, so the variable covers both, and is bound where both are one class.
    it "binds a container's element and a bare positional of one class, and stays silent where they differ" do
      dumps, rules = dumps_and_rules(<<~RUBY)
        x = k.arr_t([:a], "s")
        dump_type(x)
        x.to_proc
        puts "a" if x == :a
        dump_type(k.arr_last(1, [:a], "s"))
        dump_type(k.arr_t(["a"], "s"))
      RUBY

      expect(dumps).to eq(["Dynamic[top]", "Dynamic[top]", "String"])
      expect(rules).to be_empty
    end

    it "leaves the variable unbound when another of its positionals received an argument with no evidence" do
      # Ruby: `vt(1, any)` may return `any`.
      dumps, rules = dumps_and_rules(<<~RUBY)
        def run(k, any)
          x = K.new.vt(1, any)
          dump_type(x)
          x.upcase
        end
      RUBY

      expect(dumps).to eq(["Dynamic[top]"])
      expect(rules).to be_empty
    end

    it "still unions two positionals that both bind, and binds beside an unfilled optional" do
      expect(dumped_types(<<~RUBY)).to eq([%("a" | 1), "1"])
        dump_type(k.vt(1, "a"))
        dump_type(k.pair(1))
      RUBY
    end

    it "reads a bare `T` beside `singleton(T)` on the return path, and binds no block parameter from the class alone" do
      # Ruby: the block may be yielded the `1`.
      expect(dumped_types(<<~RUBY)).to eq(["1 | String", "Dynamic[top]"])
        dump_type(k.class_and_value(String, 1) { |v| dump_type(v) })
      RUBY
    end

    it "binds no block parameter from one class when the other `singleton(T)` received no class" do
      # Ruby: `any` may be another class, whose instances the block is yielded too.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]", "Integer | String"])
        def run(any)
          K.new.two_classes(String, any) { |v| dump_type(v) }
          K.new.two_classes(String, Integer) { |v| dump_type(v) }
        end
      RUBY
    end

    it "leaves the variable unbound when its `singleton(T)` received a class built by a factory call" do
      # Ruby: the block class's instances are `T` too, and the engine types the class as `singleton(String)`.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]"])
        dump_type(k.class_and_value(Class.new(String) { def extra = 1 }, 1) { |v| v })
      RUBY
    end

    it "binds no block parameter from a class when a rest names the variable too" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]"])
        k.class_and_rest(String, 1) { |v| dump_type(v) }
      RUBY
    end
  end

  describe "the open-count test, called as the binder calls it" do
    let(:combinator) { Rigor::Type::Combinator }
    let(:one) { combinator.constant_of(1) }

    def call_node(source) = Prism.parse(source).value.statements.body.first

    it "binds across a keyword hash with a plain pair, which is certain to land as one positional" do
      # Ruby: `pair(1, k: 2)` passes `{ k: 2 }` second to a method that declares no keywords.
      method_type = RBS::Parser.parse_method_type("[T] (T, ?T) -> T")
      hash = combinator.nominal_of("Hash")
      bindings = described_class.send(:arg_type_var_bindings, method_type, {}, [one, hash], nil,
                                      call_node("m(1, k: 2)"))

      expect(bindings).to eq(T: combinator.union(one, hash))
    end

    it "binds no `singleton(T)` across a splat" do
      method_type = RBS::Parser.parse_method_type("[T] (Integer, singleton(T)) { (T) -> void } -> void")
      args = [one, combinator.singleton_of("String")]
      bind = lambda do |source|
        described_class.send(:singleton_bindings, method_type, method_type.type, args, [:T], {}, nil,
                             call_node(source))
      end

      expect(bind.call("m(*xs, String)")).to be_empty
      expect(bind.call("m(1, String)")).to eq(T: combinator.nominal_of("String"))
    end
  end

  describe "the `singleton(T)` block-parameter position" do
    it "leaves an optional `singleton(T)` unbound when the class lands in the trailing positional" do
      # Ruby: `opt_class(String)` lands String in the untyped parameter; `opt_class(String, 1)` in the optional.
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[top]", "String"])
        k.opt_class(String) { |v| dump_type(v) }
        k.opt_class(String, 1) { |v| dump_type(v) }
      RUBY
    end

    it "binds a trailing `singleton(T)` after a rest to the last argument" do
      expect(dumped_types(<<~RUBY)).to eq(["String"])
        k.last_class(1, 2, String) { |v| dump_type(v) }
      RUBY
    end
  end

  describe ".arguments_at_variable" do
    let(:method_type) { RBS::Parser.parse_method_type("[U] (?U) { (Integer) -> U } -> U") }
    let(:zero) { Rigor::Type::Combinator.constant_of(0) }

    def call_node(source) = Prism.parse(source).value.statements.body.first

    it "answers the argument that lands in the variable's parameter" do
      expect(described_class.send(:arguments_at_variable, method_type, :U, [zero], call_node("m(0)"))).to eq([zero])
    end

    it "declines a count that is an arity error" do
      reaching = described_class.send(:arguments_at_variable, method_type, :U, [zero, zero], call_node("m(0, 0)"))

      expect(reaching).to be_nil
    end
  end
end
