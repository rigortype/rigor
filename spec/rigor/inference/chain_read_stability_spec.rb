# frozen_string_literal: true

require "spec_helper"

require "rigor/inference/chain_read_stability"

# Issue #3807 — a method-chain fact survives a call on its root only when the call is proven a repeatable read. Every
# cell narrows a reader with `is_a?(String)`, makes one more call on the root, and dumps the reader: `String` where
# the fact is kept, the declared `String?` where it is dropped. Each row's Ruby behaviour is in the issue's PR.
RSpec.describe Rigor::Inference::ChainReadStability, type: :runner do
  let(:sig) { { "chain_read_stability.rbs" => <<~RBS } }
    class Box
      attr_reader r: String?
      attr_reader q: String?
      def d: () -> String?
      def impure: () -> String?
      def clobber: () -> String?
      def dm: () -> String?
      def reset: () -> void
      def one: (?Integer) ?{ () -> void } -> String?
      def dflt: (?nil) -> String?
    end
    class Base
      attr_reader r: String?
    end
    class Kid < Base
    end
    class Over
      attr_reader r: String?
    end
    class Decl
      %a{pure} def r: () -> String?
      def over: %a{pure} () -> String?
      def half: %a{pure} () -> String?
              | (Integer) -> String?
      def plain: () -> String?
      attr_reader a: String?
    end
    class Missing
      def r: () -> String?
    end
    class Cells
      def box: (Box o) -> void
      def kid: (Kid o) -> void
      def over: (Over o) -> void
      def decl: (Decl o) -> void
      def missing: (Missing o) -> void
      def core: (Array[String?] xs) -> void
    end
  RBS

  let(:classes) { <<~RUBY }
    require "rigor/testing"
    include Rigor::Testing

    class Box
      attr_reader :r, :q

      def initialize(r) = (@r = r; @q = r; @d = r)
      def d = @d
      def impure = [@r, nil].sample
      def clobber
        @q = nil
        @r
      end
      define_method(:dm) { @r }
      def reset = (@r = nil)
      def one(_n = 0) = @r
      def dflt(_x = (@q = nil)) = @r
    end

    class Base
    end

    class Kid < Base
      define_method(:r) { [nil, "x"].sample }
    end

    class Over
      attr_reader :r
    end

    class OverSub < Over
      def r = [nil, "x"].sample
    end

    class Missing
      def method_missing(name, *) = name == :r ? [nil, "x"].sample : super
      def respond_to_missing?(*) = true
    end
  RUBY

  # What the engine dumps in `Cells#<method>`, whose body is `body`.
  def dumped_in(method, body, extra: "", files: {})
    source = <<~RUBY
      #{classes}
      #{extra}
      class Cells
        def #{method}(#{method == :core ? 'xs' : 'o'})
          #{body}
        end
      end
    RUBY
    result = files.empty? ? analyze(source, sig: sig) : analyze(files: files.merge("code.rb" => source), sig: sig)
    result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map { |d| d.message.delete_prefix("dump_type: ") }
  end

  # The type the engine dumps for the reader `guard` after `is_a?(String)` narrowed it and `between` ran.
  def dumped(method, guard, between, **)
    dumped_in(method, "return unless #{guard}.is_a?(String)\n#{between}\ndump_type(#{guard})", **)
  end

  describe "a read that keeps the root's facts" do
    it "keeps the fact across the narrowed attribute's own read" do
      expect(dumped(:box, "o.r", "x = o.r")).to eq(["String"])
    end

    it "keeps another reader's fact across an attribute read" do
      expect(dumped(:box, "o.q", "x = o.r")).to eq(["String"])
    end

    it "keeps the fact across a `def` whose body is one instance-variable read" do
      expect(dumped(:box, "o.d", "x = o.d")).to eq(["String"])
    end

    it "keeps the fact across a method every overload of which is declared `%a{pure}`" do
      expect(dumped(:decl, "o.r", "x = o.r")).to eq(["String"])
      expect(dumped(:decl, "o.over", "x = o.over")).to eq(["String"])
    end

    it "keeps the fact across a core reader the object-effects table and the effect catalogue both clear" do
      expect(dumped(:core, "xs.last", "x = xs.last")).to eq(["String"])
      expect(dumped(:core, "xs.last", "n = xs.size")).to eq(["String"])
    end

    it "keeps the fact into a rescue clause whose body only read the attribute" do
      expect(dumped_in(:box, <<~RUBY)).to eq(["String"])
        return unless o.r.is_a?(String)
        begin
          x = o.r
          Integer(x)
        rescue ArgumentError
          dump_type(o.r)
        end
      RUBY
    end
  end

  describe "a call that drops them, as before" do
    it "drops on a method whose value varies per call" do
      expect(dumped(:box, "o.impure", "x = o.impure")).to eq(["String?"])
      expect(dumped(:core, "xs.sample", "x = xs.sample")).to eq(["String?"])
    end

    it "drops on a core mutator" do
      expect(dumped(:core, "xs.last", "x = xs.shift")).to eq(["String?"])
      expect(dumped(:core, "xs.last", "x = xs.pop")).to eq(["String?"])
    end

    it "drops on the narrowed name called with an argument or a block" do
      expect(dumped(:box, "o.one", "x = o.one(1)")).to eq(["String?"])
      expect(dumped(:box, "o.one", "x = o.one { 1 }")).to eq(["String?"])
    end

    it "drops on a core reader called with an argument" do
      expect(dumped(:core, "xs.last", "x = xs.first(1)")).to eq(["String?"])
    end

    it "drops on a core reader called with a block" do
      expect(dumped(:core, "xs.last", "x = xs.map { 1 }")).to eq(["String?"])
    end

    it "drops on a `def` whose parameter default may run code" do
      expect(dumped(:box, "o.q", "x = o.dflt")).to eq(["String?"])
    end

    it "drops on a name the owner defines with no `def` while only an ancestor's RBS declares the attribute" do
      expect(dumped(:kid, "o.r", "x = o.r")).to eq(["String?"])
    end

    it "drops on another method of the root" do
      expect(dumped(:box, "o.r", "o.reset")).to eq(["String?"])
    end

    it "drops another reader's fact on a reader whose body writes an instance variable" do
      expect(dumped(:box, "o.q", "x = o.clobber")).to eq(["String?"])
    end

    it "drops on a safe-navigation read of the same name" do
      expect(dumped(:box, "o.r", "x = o&.r")).to eq(["String?"])
    end

    it "drops on a reader a project subclass overrides" do
      expect(dumped(:over, "o.r", "x = o.r")).to eq(["String?"])
    end

    it "drops on a name the class defines with no `def` and its RBS does not declare an attribute" do
      expect(dumped(:box, "o.dm", "x = o.dm")).to eq(["String?"])
    end

    it "drops on an attribute a second file of the class may redefine" do
      files = { "more.rb" => "class Box\n  define_method(:r) { [nil, 'x'].sample }\nend\n" }
      expect(dumped(:box, "o.r", "x = o.r", files: files)).to eq(["String?"])
    end

    it "drops on a method one overload of which is not declared `%a{pure}`" do
      expect(dumped(:decl, "o.half", "x = o.half")).to eq(["String?"])
    end

    it "drops on a name a refinement defines" do
      extra = "module Patch\n  refine(Box) { def r = [nil, 'x'].sample }\nend\n"
      expect(dumped(:box, "o.r", "x = o.r", extra: extra)).to eq(["String?"])
    end

    it "drops on a core reader a refinement defines" do
      extra = "module Patch\n  refine(Array) { def last = pop }\nend\n"
      expect(dumped(:core, "xs.last", "x = xs.last", extra: extra)).to eq(["String?"])
    end

    it "drops on a core reader a project subclass redefines" do
      extra = "class Stack < Array\n  def last = pop\nend\n"
      expect(dumped(:core, "xs.last", "x = xs.last", extra: extra)).to eq(["String?"])
    end

    # Guards: no line of the proof is what refuses these. Nothing proves them, so they stay the drop.
    it "drops on a method only RBS declares, and on one `method_missing` answers (guard)" do
      expect(dumped(:decl, "o.plain", "x = o.plain")).to eq(["String?"])
      expect(dumped(:decl, "o.a", "x = o.a")).to eq(["String?"])
      expect(dumped(:missing, "o.r", "x = o.r")).to eq(["String?"])
    end
  end

  describe ".core_reader?" do
    it "answers for a selector whose row only reads and whose catalogue entry is empty (control)" do
      expect(described_class.core_reader?("Array", :last)).to be(true)
      expect(described_class.core_reader?("Hash", :keys)).to be(true)
    end

    it "refuses a row that writes its receiver, whatever the catalogue says" do
      expect(described_class.core_reader?("Array", :extend)).to be(false)
    end

    it "refuses a reading row the catalogue gives a label" do
      expect(described_class.core_reader?("IO", :each_line)).to be(false)
    end

    it "refuses an Enumerable row on a class that does not hold its parts" do
      expect(described_class.core_reader?("Enumerator", :first)).to be(false)
    end

    it "refuses a module's row asked of the module itself" do
      expect(described_class.core_reader?("Kernel", :itself)).to be(false)
    end

    it "refuses a selector with no row (guard)" do
      expect(described_class.core_reader?("Array", :sample)).to be(false)
      expect(described_class.core_reader?("Enumerator", :next)).to be(false)
      expect(described_class.core_reader?("IO", :gets)).to be(false)
    end
  end
end
