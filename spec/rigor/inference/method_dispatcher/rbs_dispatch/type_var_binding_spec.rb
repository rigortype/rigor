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
