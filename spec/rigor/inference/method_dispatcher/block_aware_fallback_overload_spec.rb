# frozen_string_literal: true

require "spec_helper"

# Issue #2429 — when no overload matches a call's arguments, a call with a block answers by the block-declaring
# overloads whose positional parameters admit it (by arity, and by a bare-`nil` parameter, #4112): the one such arm,
# or the return every such arm agrees on. Otherwise
# #2379's per-value selection may still answer, and failing that the RBS tier declines. The fallback took the first
# overload not requiring a block, so `URI.open(url, read_timeout: 3) { |io| ... }` (the keyword hash lands on
# `?String mode`, which matches neither arm) answered the block-less arm's `StringIO | Tempfile` rather than the
# block's value. Ruby: `URI.open("/etc/hosts", read_timeout: 3) { |io| 42 }`
# is `42`; `[3, 1, 2].max_by(2.0) { |x| x }` is `[3, 2]`.
RSpec.describe "Block-aware no-match overload fallback (#2429)", type: :runner do
  let(:sig) do
    { "r.rbs" => <<~RBS }
      class R
        def self.f: (String) -> Integer
                  | [T] (String) { () -> T } -> T
      end
      class S
        def self.h: (Integer) -> Symbol
                  | (Integer, ?Integer) { (Integer) -> void } -> Integer
                  | (String, ?String) { (String) -> void } -> String
        def self.g: (Integer) -> Symbol
                  | (Integer) { (Integer) -> void } -> String
                  | (String) { (String) -> void } -> String
      end
    RBS
  end

  let(:fetch_sig) do
    { "fetch.rbs" => <<~RBS }
      class Fetch
        def fetch: (String) -> String
        def control: (String) -> Integer
      end
    RBS
  end

  def dumped_types(source, sig: {})
    result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig)
    result.diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  def return_mismatches(source)
    analyze(source, sig: fetch_sig).diagnostics.select { |d| d.qualified_rule == "def.return-type-mismatch" }
  end

  it "binds a no-match block call to the one block overload's return" do
    expect(dumped_types(<<~RUBY, sig: sig)).to eq([%("s")])
      dump_type(R.f(1) { "s" })
    RUBY
  end

  it "keeps the block-less overload for a no-match call without a block" do
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(%w[Integer])
      dump_type(R.f(1))
    RUBY
  end

  # Both block arms admit two positionals and disagree, so position does not decide between them: the RBS tier
  # declines, which on a method only RBS declares ends at `Dynamic[top]`.
  it "declines when the admissible block overloads disagree" do
    result = analyze(<<~RUBY, sig: sig)
      require "rigor/testing"
      include Rigor::Testing
      r = S.h("a", strict: true) { |s| s.upcase }
      dump_type(r)
      r.upcase
    RUBY
    expect(result.diagnostics.map(&:qualified_rule)).to eq(%w[dump.type])
    expect(result.diagnostics.first.message).to eq("dump_type: Dynamic[top]")
  end

  # The decline lets the project's own definition answer, and a wrong call on its value still reports.
  it "lets the project's definition answer a call the block overloads do not decide" do
    result = analyze(<<~RUBY, sig: sig)
      require "rigor/testing"
      include Rigor::Testing
      class S
        def self.h(x, y = nil) = (yield x; x.to_s)
      end
      r = S.h("a", strict: true) { |s| s }
      dump_type(r)
      r.no_such_method
      dump_type(S.h(1.5) { |s| s })
    RUBY
    # `1.5` against the RBS arms is the argument mismatch the RBS reports anyway.
    expect(result.diagnostics.map(&:qualified_rule))
      .to eq(%w[dump.type call.undefined-method dump.type call.argument-type-mismatch])
    # Issue #3340 — `yield x` hands the String to the block, which may mutate it, so `x.to_s` reads `String`.
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq([%(dump_type: String), %(dump_type: "1.5")])
  end

  # #2379's per-value selection still answers before the decline: `"s"` takes the String arm and `1` the Integer arm.
  it "selects per argument value before declining" do
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(["Integer | String"])
      c = rand < 0.5 ? "s" : 1
      dump_type(S.h(c) { |x| x })
    RUBY
  end

  # `1.5` selects no overload and the block arms disagree for it, so the per-value selection has no answer either.
  it "declines when an argument value selects nothing" do
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(["Dynamic[top]", "Dynamic[top]"])
      c = rand < 0.5 ? 1.5 : "s"
      dump_type(S.h(c) { |x| x })
      d = rand < 0.5 ? Float(gets) : gets.to_s
      dump_type(S.h(d) { |x| x })
    RUBY
  end

  it "uses the return the admissible block overloads agree on" do
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(%w[String])
      dump_type(S.g(1.0) { |x| x })
    RUBY
  end

  it "takes the block overload whose arity admits the call (max_by(2.0))" do
    result = analyze(<<~RUBY)
      require "rigor/testing"
      include Rigor::Testing
      top = [3, 1, 2].max_by(2.0) { |x| x }
      dump_type(top)
      top.size
    RUBY
    expect(result.diagnostics.map(&:qualified_rule)).not_to include("call.possible-nil-receiver")
    expect(result.diagnostics.filter_map { |d| d.message[/dump_type: (.*)/, 1] }).to eq(["Array[1 | 2 | 3]"])
  end

  # Issue #4112 — rbs 4.3 declares `(?nil) { } -> E?` beside `(Integer) { } -> Array[E]`, and a `Float` cannot be
  # `nil`. Ruby: `[3, 1, 2].min_by(2.0) { |x| x }` is `[1, 2]` and `ARGV.max_by(2.0) { |x| x }` is an Array.
  it "leaves out a nil-only parameter's overload for an argument that cannot be nil" do
    expect(dumped_types(<<~RUBY)).to eq(["Array[1 | 2 | 3]", "Array[1 | 2 | 3]", "Array[String]"])
      dump_type([3, 1, 2].min_by(2.0) { |x| x })
      n = ARGV.size.to_f
      dump_type([3, 1, 2].max_by(n) { |x| x })
      dump_type(ARGV.max_by(2.0) { |x| x })
    RUBY
  end

  # Guard: each call matches in the passes or has no argument, so the fallback never drops an arm for it.
  it "keeps the answers for max_by with an Integer, nil or no argument, and without a block" do
    expected = ["Array[1 | 2 | 3]", "1 | 2 | 3", "1 | 2 | 3", "Enumerator[1 | 2 | 3, 1 | 2 | 3 | nil]"]
    expect(dumped_types(<<~RUBY)).to eq(expected)
      dump_type([3, 1, 2].max_by(2) { |x| x })
      dump_type([3, 1, 2].max_by { |x| x })
      dump_type([3, 1, 2].max_by(nil) { |x| x })
      dump_type([3, 1, 2].max_by(2.0))
    RUBY
  end

  context "with a project overload taking only nil beside one taking an Integer" do
    let(:nil_sig) do
      { "n.rbs" => <<~RBS }
        class N
          def m: (?nil) { (Integer) -> void } -> Symbol
               | (Integer) { (Integer) -> void } -> String
          def only: (?nil) { (Integer) -> void } -> Symbol
          def f: () -> Float?
          def o: () -> Object
        end
      RBS
    end

    it "answers the Integer overload for a Float, and leaves an untyped argument's answer alone" do
      expect(dumped_types(<<~RUBY, sig: nil_sig)).to eq(%w[String String])
        dump_type(N.new.m(2.0) { |x| x })
        def untyped_argument(x) = dump_type(N.new.m(x) { |y| y })
      RUBY
    end

    # `Object` includes `nil`, so the `nil` arm stays admitted and the two disagree.
    it "keeps the nil arm for an argument that may be nil" do
      expect(dumped_types(<<~RUBY, sig: nil_sig)).to eq(["Dynamic[top]"])
        dump_type(N.new.m(N.new.o) { |x| x })
      RUBY
    end

    # The whole union keeps both arms, which disagree, and the per-value selection (#2379) then answers each member:
    # `nil` takes the `nil` arm, `Float` the Integer one.
    it "selects each member of an optional argument" do
      expect(dumped_types(<<~RUBY, sig: nil_sig)).to eq(["String | Symbol", "1 | 2 | 3 | Array[1 | 2 | 3]"])
        dump_type(N.new.m(N.new.f) { |x| x })
        dump_type([3, 1, 2].max_by(N.new.f) { |x| x })
      RUBY
    end

    # The call is still reported; with the one arm dropped nothing is left to answer with.
    it "declines when the only block overload takes nil and the argument cannot be nil" do
      result = analyze(<<~RUBY, sig: nil_sig)
        require "rigor/testing"
        include Rigor::Testing
        dump_type(N.new.only(2.0) { |x| x })
      RUBY
      expect(result.diagnostics.map(&:qualified_rule)).to eq(%w[dump.type call.argument-type-mismatch])
      expect(result.diagnostics.first.message).to eq("dump_type: Dynamic[top]")
    end
  end

  context "with a module RBS mixes into Object, which the analyzer's process has not loaded" do
    let(:mix_sig) do
      { "mix.rbs" => <<~RBS }
        module Mix : BasicObject
        end
        class Object
          include Mix
        end
        class K
        end
        class M
          def lit: (?nil) { (Integer) -> void } -> Symbol
                 | (:a) { (Integer) -> void } -> String
          def tup: (?nil) { (Integer) -> void } -> Symbol
                 | ([Integer]) { (Integer) -> void } -> String
          def run: (Mix z, Mix | String u, Unstated w, K k, String s, Comparable c, Enumerable[Integer] en, Rigor::Scope h) -> void
        end
      RBS
    end

    # `nil.is_a?(Mix)` is true in Ruby, so the `String` arm alone would be wrong.
    it "keeps the nil arm for a module-typed or undeclared argument" do
      expect(dumped_types(<<~RUBY, sig: mix_sig)).to eq(["Dynamic[top]"] * 4)
        class M
          def run(z, u, w, k, s, c, en, h)
            dump_type(lit(z) { |e| e })
            dump_type(tup(z) { |e| e })
            dump_type(lit(u) { |e| e })
            dump_type(lit(w) { |e| e })
          end
        end
      RUBY
    end

    # RBS declares `K` and `String` as classes; `nil` is an instance of neither.
    it "still drops the nil arm for an argument of a class RBS declares" do
      expect(dumped_types(<<~RUBY, sig: mix_sig)).to eq(%w[String String Symbol String])
        class M
          def run(z, u, w, k, s, c, en, h)
            dump_type(lit(k) { |e| e })
            dump_type(lit(s) { |e| e })
          end
        end
        dump_type(M.new.lit(nil) { |e| e })
        dump_type(M.new.lit(:a) { |e| e })
      RUBY
    end

    # `Rigor::Scope` is a class the analyzer's own process has loaded and RBS only stubs: the host is not asked.
    it "keeps the nil arm for a class only the analyzer's process has loaded" do
      expect(dumped_types(<<~RUBY, sig: mix_sig)).to eq(["Dynamic[top]"])
        class M
          def run(z, u, w, k, s, c, en, h)
            dump_type(lit(h) { |e| e })
          end
        end
      RUBY
    end

    # Ruby: after `class NilClass; include Comparable; end`, `nil.is_a?(Comparable)` is true.
    it "keeps the nil arm for a core module" do
      expect(dumped_types(<<~RUBY, sig: mix_sig)).to eq(["Dynamic[top]"] * 2)
        class NilClass
          include Comparable
        end
        class M
          def run(z, u, w, k, s, c, en, h)
            dump_type(lit(c) { |e| e })
            dump_type(lit(en) { |e| e })
          end
        end
      RUBY
    end

    # A module only Ruby source declares is neither loaded nor in RBS, so it is not known to be a class.
    it "keeps the nil arm for the self of a module only Ruby declares" do
      expect(dumped_types(<<~RUBY, sig: mix_sig)).to eq(["Dynamic[top]"])
        module SrcMod
          def helper = dump_type(M.new.lit(self) { |e| e })
        end
        class NilClass
          include SrcMod
        end
      RUBY
    end
  end

  context "with nil parameters beside other positions" do
    let(:positions_sig) do
      { "p.rbs" => <<~RBS }
        class P
          def opt: (Integer?) { (Integer) -> void } -> Symbol
                 | (String) { (Integer) -> void } -> String
          def two_nil: (nil, nil) { (Integer) -> void } -> Symbol
                     | (Integer, nil) { (Integer) -> void } -> String
                     | (Integer, Integer) { (Integer) -> void } -> Float
          def req2: (nil, Integer) { (Integer) -> void } -> Symbol
                  | (Integer, Integer) { (Integer) -> void } -> String
          def floats: () -> Array[Float]
        end
      RBS
    end

    it "leaves an optional parameter that is not exactly nil admitted" do
      expect(dumped_types(<<~RUBY, sig: positions_sig)).to eq(["Dynamic[top]"])
        dump_type(P.new.opt(2.0) { |x| x })
      RUBY
    end

    it "reads a nil parameter past the first position" do
      expect(dumped_types(<<~RUBY, sig: positions_sig)).to eq(["Float"])
        dump_type(P.new.two_nil(2, 2.0) { |x| x })
      RUBY
    end

    it "reads a nil parameter against a splat's arguments" do
      expect(dumped_types(<<~RUBY, sig: positions_sig)).to eq(["String"])
        dump_type(P.new.req2(2.0, *P.new.floats) { |x| x })
      RUBY
    end
  end

  # The RBS tier declines; on these RBS-only methods that ends at `Dynamic[top]`, beside the arity error alone.
  it "declines when no block overload's arity admits the call" do
    result = analyze(<<~RUBY)
      require "rigor/testing"
      include Rigor::Testing
      dump_type(File.open("x", "r", 1, 2, 3) { |f| 1 })
      dump_type(1.then(2) { |x| x })
    RUBY
    expect(result.diagnostics.map(&:qualified_rule)).to eq(%w[dump.type call.wrong-arity dump.type call.wrong-arity])
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: Dynamic[top]"] * 2)
  end

  it "leaves a no-match call's block parameters untyped" do
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(["Dynamic[top]"] * 4)
      [3, 1, 2].max_by(2.0) { |x| dump_type(x) }
      File.open("x", "r", 1, 2, 3) { |f| dump_type(f) }
      S.g(1.0) { |x| dump_type(x) }
      R.f(1) { |*a| dump_type(a.first) }
    RUBY
  end

  # The second call, without keywords, matches the block arm in the passes and was `1` before #2429 too (guard).
  it "types URI.open with keywords and a block by the block's value" do
    expect(dumped_types(<<~RUBY)).to eq(%w[1 1])
      require "open-uri"
      dump_type(URI.open("u", read_timeout: 3) { |io| 1 })
      dump_type(URI.open("u") { |io| 1 })
    RUBY
  end

  # Guard: each call matches in the passes, so the fallback never runs; the types are base's.
  it "keeps the matched block and block-less selections" do
    expected = ["decimal-int-string", "Array[Integer]", "Enumerator[Array[1 | 2 | 3], Array[Integer]]",
                "Enumerator[1 | 2, Array[1 | 2]]"]
    expect(dumped_types(<<~RUBY)).to eq(expected)
      dump_type(1.then { |x| x.to_s })
      dump_type([1, 2, 3].each_slice(2) { |s| s })
      dump_type([1, 2, 3].each_slice(2))
      dump_type([1, 2].filter)
    RUBY
  end

  it "reports no return-type mismatch on a block URI.open whose block answers the declared type" do
    expect(return_mismatches(<<~RUBY)).to eq([])
      require "open-uri"

      class Fetch
        def fetch(url)
          URI.open(url, read_timeout: 3) { |io| io.read.to_s }
        end
      end
    RUBY
  end

  # Guard: the block-less call matches its arm in the passes, so the fallback never runs; it must stay a true positive.
  it "still reports a block-less URI.open against a declared Integer" do
    expect(return_mismatches(<<~RUBY).map(&:message)).to contain_exactly(include("StringIO | Tempfile"))
      require "open-uri"

      class Fetch
        def control(url) = URI.open(url)
      end
    RUBY
  end

  # An argument value the block fallback selects no overload for leaves the per-value selection without an answer,
  # and the call reads as undistributed (nil) rather than handing `nil` on as an overload. A dispatcher `rescue`
  # would otherwise turn the resulting `NoMethodError` into the same decline, so no type shows it.
  it "answers nil from the per-value selection when an argument value selects no overload" do
    loader = Rigor::Environment::RbsLoader.new(virtual_rbs: [["(spec: #2429)", <<~RBS]])
      class S
        def self.h: (Integer) -> Symbol
                  | (Integer, ?Integer) { (Integer) -> void } -> Integer
                  | (String, ?String) { (String) -> void } -> String
      end
    RBS
    definition = loader.singleton_definition("S").methods[:h]
    args = [Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Float"),
                                          Rigor::Type::Combinator.nominal_of("String"))]
    lists = Rigor::Inference::MethodDispatcher::ArgumentDistribution.lists(args)
    dispatch = Rigor::Inference::MethodDispatcher::RbsDispatch
    context = Rigor::Inference::MethodDispatcher::CallContext.build(
      receiver: Rigor::Type::Combinator.singleton_of("S"), method_name: :h, args: args,
      environment: Rigor::Environment.new(rbs_loader: loader)
    )
    resolved = dispatch::Resolved.for_return(definition, ["S", :singleton, []], context.receiver, {}, context, args,
                                             nil)
    picked = dispatch::Reach.send(:argument_distribution_matches, resolved, nil, args, lists, true)
    expect(picked).to be_nil
  end
end
