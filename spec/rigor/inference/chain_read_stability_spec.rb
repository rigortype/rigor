# frozen_string_literal: true

require "spec_helper"

require "rigor/inference/chain_read_stability"

# Issue #3807 — a method-chain fact survives a call on its root only when the call is proven a repeatable read. Every
# cell narrows a reader with `is_a?(String)`, makes one more call on the root, and dumps the reader: `String` where
# the fact is kept, the declared `String?` where it is dropped. The examples only read the engine: no cell is run
# under Ruby here. The classes of the "review S1/S2/S3" groups are the ones the review of PR #3838 ran under CRuby,
# where the second read answered `nil`; `consume_once` is a macro the project does not define, as it was there.
RSpec.describe Rigor::Inference::ChainReadStability, type: :runner do
  # A method body that answers "x" on odd calls and nil on even ones.
  flip = '(@n = @n.to_i + 1; @n.odd? ? "x" : nil)'

  # A `method_missing` that answers `r` that way.
  missing = "  def method_missing(n, *) = n == :r ? #{flip} : super\n  def respond_to_missing?(*) = true\n"

  # The classes a cell reads `r` of, each with the source that defines it. Every one declares `r` in RBS as an
  # `attr_reader r: String?`, except where `rbs:` says otherwise.
  readers = {
    # Kept: a `def` of one instance-variable read, alone in a class the project does not rewrite.
    "Plain" => { src: "class Plain\n  def r = @r\nend" },
    "Body" => { src: "class Body\n  def r\n    @r\n  end\nend" },
    # Dropped (review S1): a name the class defines with no `def`, whatever its RBS declares.
    "Attr" => { src: "class Attr\n  attr_reader :r\nend" },
    "Dm" => { src: "class Dm\n  define_method(:r) { #{flip} }\nend" },
    "Dele" => { src: "class Dele\n  extend Forwardable\n  def_delegator :@q, :shift, :r\nend" },
    "ExtAttr" => { src: "class ExtAttr\n  extend Cn\n  attr_reader :r\n  counter :r\nend" },
    "HookAttr" => { src: "class HookAttr\n  attr_reader :r\n  include Tracker2\nend" },
    "Unknown" => { src: "class Unknown\n  attr_reader :r\n  consume_once :r\nend" },
    "ParentExt" => { src: "class ParentExt < PBase\n  attr_reader :r\n  counter :r\nend",
                     rbs: "class ParentExt < PBase" },
    "SingIncl" => { src: "class SingIncl\n  class << self\n    include Cn\n  end\n  " \
                         "attr_reader :r\n  counter :r\nend" },
    "HookEval" => { src: "class HookEval\n  attr_reader :r\n  include Tracker3\nend" },
    "InhHook" => { src: "class InhHook < IBase\n  attr_reader :r\nend", rbs: "class InhHook < IBase" },
    "Rm" => { src: "class Rm\n  attr_reader :r\n  remove_method :r\n#{missing}end" },
    "XConst" => { src: "class XConst\n  attr_reader :r\nend\nK = XConst\nK.define_method(:r) { #{flip} }" },
    "XSubMacro" => { src: "class XSubMacro\n  attr_reader :r\nend\n" \
                          "class XSubMacro2 < XSubMacro\n  consume_once :r\nend" },
    # Dropped (review S2): a `def` of one instance-variable read that a hook, a macro or a subclass may replace.
    "HookDef" => { src: "class HookDef\n  def r = @r\n  include Tracker2\nend" },
    "HookEvalDef" => { src: "class HookEvalDef\n  def r = @r\n  include Tracker3\nend" },
    "HookPrep" => { src: "class HookPrep\n  include Tracker\n  def r = @r\nend" },
    "ExtDef" => { src: "class ExtDef\n  extend Cn\n  def r = @r\n  counter :r\nend" },
    "UnknownDef" => { src: "class UnknownDef\n  def r = @r\n  consume_once :r\nend" },
    "ParentExtDef" => { src: "class ParentExtDef < PBase\n  def r = @r\n  counter :r\nend",
                        rbs: "class ParentExtDef < PBase" },
    "InhHookDef" => { src: "class InhHookDef < IBase\n  def r = @r\nend", rbs: "class InhHookDef < IBase" },
    "XDefSubMacro" => { src: "class XDefSubMacro\n  def r = @r\nend\n" \
                             "class XDefSubMacro2 < XDefSubMacro\n  consume_once :r\nend" },
    "Over" => { src: "class Over\n  def r = @r\nend\nclass OverSub < Over\n  def r = #{flip}\nend" },
    "Outside" => { src: "class Outside < StandardError\n  def r = @r\nend", rbs: "class Outside < StandardError" },
    # Dropped: a `def` that is not one instance-variable read with no parameter, or not the only definition.
    "Varying" => { src: "class Varying\n  def r = [@r, nil].sample\nend" },
    "Two" => { src: "class Two\n  def r\n    @r\n    #{flip}\n  end\nend" },
    "Dflt" => { src: "class Dflt\n  def r(_x = (@n = nil)) = @r\nend", rbs_member: "def r: (?nil) -> String?" },
    "Maybe" => { src: "class Maybe\n  def r = @r\n  def r = #{flip} if ENV['X']\nend" },
    "Redef" => { src: "class Redef\n  def r = #{flip}\n  def r = @r\nend" },
    "Twice" => { src: "class Twice\n  def r = @r\nend\nTwice.class_eval { def r = #{flip} }" },
    "Mod" => { src: "module Mod\n  def r = @r\nend\nclass ModUser\n  include Mod\n  def r = #{flip}\nend",
               rbs: "module Mod" },
    "SingDef" => { src: "class SingDef\n  def self.r = @r\n#{missing}end", rbs_member: "def r: () -> String?" },
    # RBS only, and `method_missing`: nothing to prove (guards).
    "Sigged" => { src: "", rbs_member: "def r: () -> String?" },
    "Missing" => { src: "class Missing\n#{missing}end", rbs_member: "def r: () -> String?" },
    # `%a{pure}`: kept when every overload carries it.
    "Pure" => { src: "", rbs_member: "%a{pure} def r: () -> String?" },
    "PureOver" => { src: "", rbs_member: "def r: %a{pure} () -> String?\n       | %a{pure} (Integer) -> String?" },
    "PureAttr" => { src: "class PureAttr\n  define_method(:r) { @r }\nend",
                    rbs_member: "%a{pure} def r: () -> String?" },
    "HalfPure" => { src: "", rbs_member: "def r: %a{pure} () -> String?\n       | (Integer) -> String?" }
  }.freeze

  support = <<~RUBY
    require "rigor/testing"
    include Rigor::Testing

    module Cn
      def counter(name)
        define_method(name) { #{flip} }
      end
    end

    module Tracker
      def self.included(base)
        base.prepend(Module.new { def r = #{flip} })
      end
    end

    module Tracker2
      def self.included(base)
        base.define_method(:r) { #{flip} }
      end
    end

    module Tracker3
      def self.included(base)
        base.class_eval do
          def r = #{flip}
        end
      end
    end

    class PBase
      extend Cn
    end

    class IBase
      def self.inherited(sub)
        super
        sub.define_method(:r) { #{flip} }
      end
    end

    class Box
      attr_reader :q

      def d = @d
      def clobber
        @q = nil
        @d
      end
      def reset = (@d = nil)
      def one(_n = 0) = @d
    end
  RUBY

  sig_text = <<~RBS
    class PBase
    end
    class IBase
    end
    class Box
      attr_reader q: String?
      def d: () -> String?
      def clobber: () -> String?
      def reset: () -> void
      def one: (?Integer) ?{ () -> void } -> String?
    end
    #{readers.map { |name, row| "#{row[:rbs] || "class #{name}"}\n  #{row[:rbs_member] || 'attr_reader r: String?'}\nend" }.join("\n")}
    class Cells
      def box: (Box o) -> void
      def core: (Array[String?] xs) -> void
      def set: (Set[String?] xs) -> void
      #{readers.keys.map { |name| "def c_#{name.downcase}: (#{name} o) -> void" }.join("\n  ")}
    end
  RBS

  define_method(:sig) { { "chain_read_stability.rbs" => sig_text } }

  def dumps(result)
    result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map { |d| d.message.delete_prefix("dump_type: ") }
  end

  # What the engine dumps in `Cells#<method>`, whose body is `body`.
  define_method(:dumped_in) do |method, body, extra: "", files: {}|
    param = %i[core set].include?(method) ? "xs" : "o"
    source = "#{support}\n#{extra}\nclass Cells\n  def #{method}(#{param})\n#{body}\n  end\nend\n"
    result = files.empty? ? analyze(source, sig: sig) : analyze(files: files.merge("code.rb" => source), sig: sig)
    dumps(result)
  end

  # The type the engine dumps for the reader `guard` after `is_a?(String)` narrowed it and `between` ran.
  def dumped(method, guard, between, **)
    dumped_in(method, "return unless #{guard}.is_a?(String)\n#{between}\ndump_type(#{guard})", **)
  end

  # `{ class name => the type dumped for o.r after a second read of o.r }`, one cell per class of `names`.
  define_method(:reread) do |names, files: {}|
    cells = names.map do |name|
      "  def c_#{name.downcase}(o)\n    return unless o.r.is_a?(String)\n    x = o.r\n    dump_type(o.r)\n  end"
    end
    source = "#{support}\n#{names.map do |name|
      readers.fetch(name)[:src]
    end.join("\n")}\nclass Cells\n#{cells.join("\n")}\nend\n"
    result = files.empty? ? analyze(source, sig: sig) : analyze(files: files.merge("code.rb" => source), sig: sig)
    names.zip(dumps(result)).to_h
  end

  describe "a read that keeps the root's facts" do
    it "keeps the fact across a `def` whose body is one instance-variable read" do
      expect(reread(%w[Plain Body])).to eq("Plain" => "String", "Body" => "String")
    end

    it "keeps another reader's fact across such a `def`" do
      expect(dumped(:box, "o.q", "x = o.d")).to eq(["String"])
    end

    it "keeps the fact across a method every overload of which is declared `%a{pure}`, whatever defines it" do
      expect(reread(%w[Pure PureOver
                       PureAttr])).to eq("Pure" => "String", "PureOver" => "String", "PureAttr" => "String")
    end

    it "keeps the fact across a core reader the object-effects table and the effect catalogue both clear" do
      expect(dumped(:core, "xs.last", "x = xs.last")).to eq(["String"])
      expect(dumped(:core, "xs.last", "n = xs.size")).to eq(["String"])
      expect(dumped(:set, "xs.first", "x = xs.first")).to eq(["String"])
    end

    it "keeps the fact into a rescue clause whose body only read the reader" do
      expect(dumped_in(:box, <<~RUBY)).to eq(["String"])
        return unless o.d.is_a?(String)
        begin
          x = o.d
          Integer(x)
        rescue ArgumentError
          dump_type(o.d)
        end
      RUBY
    end
  end

  describe "a name the class defines with no `def` (review S1)" do
    it "drops on an attribute, a `define_method` and a delegator, whatever the RBS declares" do
      expect(reread(%w[Attr Dm Dele]).values).to all(eq("String?"))
    end

    it "drops on an attribute a macro, a mixin hook or an inherited hook redefines" do
      names = %w[ExtAttr HookAttr Unknown ParentExt SingIncl HookEval InhHook Rm]
      expect(reread(names).values).to eq(["String?"] * names.size)
    end

    it "drops on an attribute a constant alias or a subclass macro redefines" do
      expect(reread(%w[XConst XSubMacro]).values).to eq(["String?"] * 2)
    end
  end

  describe "a `def` reader the chain may replace (review S2)" do
    it "drops where a mixin hook rewrites the class" do
      expect(reread(%w[HookDef HookEvalDef HookPrep InhHookDef]).values).to eq(["String?"] * 4)
    end

    it "drops where a class-body macro is handed the name, in the class or in a subclass" do
      expect(reread(%w[ExtDef UnknownDef ParentExtDef XDefSubMacro]).values).to eq(["String?"] * 4)
    end

    it "drops where a subclass in another file is handed the name" do
      files = { "sub.rb" => "class PlainSub < Plain\n  consume_once :r\nend\n" }
      expect(reread(%w[Plain], files: files)).to eq("Plain" => "String?")
    end

    it "drops on a reader a project subclass overrides" do
      expect(reread(%w[Over])).to eq("Over" => "String?")
    end

    it "drops on a class with an ancestor outside the project" do
      expect(reread(%w[Outside])).to eq("Outside" => "String?")
    end

    it "drops on a class a second file reopens" do
      expect(reread(%w[Plain],
                    files: { "more.rb" => "class Plain\n  def other = 1\nend\n" })).to eq("Plain" => "String?")
    end

    it "drops on a `def` that may not be the one that runs" do
      expect(reread(%w[Maybe Twice]).values).to eq(["String?"] * 2)
    end

    # The proof asks for one `def`, though Ruby runs the later of two.
    it "drops on a name the class has two `def`s of" do
      expect(reread(%w[Redef])).to eq("Redef" => "String?")
    end

    it "drops on a receiver typed as a module, whose includers may define the name" do
      expect(reread(%w[Mod])).to eq("Mod" => "String?")
    end

    it "drops on a name only a singleton `def` defines" do
      expect(reread(%w[SingDef])).to eq("SingDef" => "String?")
    end
  end

  describe "a call that drops them, as before" do
    it "drops on a method whose value varies per call" do
      expect(reread(%w[Varying])).to eq("Varying" => "String?")
      expect(dumped(:core, "xs.sample", "x = xs.sample")).to eq(["String?"])
    end

    it "drops on a body whose first statement is an instance-variable read and whose value is not" do
      expect(reread(%w[Two])).to eq("Two" => "String?")
    end

    it "drops on a `def` whose parameter default may run code" do
      expect(reread(%w[Dflt])).to eq("Dflt" => "String?")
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

    it "drops on another method of the root" do
      expect(dumped(:box, "o.d", "o.reset")).to eq(["String?"])
    end

    it "drops another reader's fact on a reader whose body writes an instance variable" do
      expect(dumped(:box, "o.q", "x = o.clobber")).to eq(["String?"])
    end

    it "drops on a safe-navigation read of the same name" do
      expect(dumped(:box, "o.d", "x = o&.d")).to eq(["String?"])
    end

    it "drops on a method one overload of which is not declared `%a{pure}`" do
      expect(reread(%w[HalfPure])).to eq("HalfPure" => "String?")
    end

    it "drops on a name a refinement defines, by name or by a computed definer" do
      named = "module Patch\n  refine(Array) { def last = pop }\nend\n"
      computed = "NAMES = %i[last].freeze\nmodule Patch\n  " \
                 "refine(Array) { NAMES.each { |n| define_method(n) { pop } } }\nend\n"
      expect(dumped(:core, "xs.last", "x = xs.last", extra: named)).to eq(["String?"])
      expect(dumped(:core, "xs.last", "x = xs.last", extra: computed)).to eq(["String?"])
    end

    it "drops on a core reader a project subclass redefines" do
      extra = "class Stack < Array\n  def last = pop\nend\n"
      expect(dumped(:core, "xs.last", "x = xs.last", extra: extra)).to eq(["String?"])
    end

    it "drops on an Enumerable reader of a class whose subclass defines `each` (review S3)" do
      extra = "class DrainSet < Set\n  def each\n    to_a.each { |e| delete(e); yield e }\n  end\nend\n"
      expect(dumped(:set, "xs.first", "x = xs.first", extra: extra)).to eq(["String?"])
    end

    it "drops on an Enumerable reader of a class the project reopens to define `each` (review S3)" do
      extra = "class Set\n  def each\n    to_a.each { |e| delete(e); yield e }\n  end\nend\n"
      expect(dumped(:set, "xs.first", "x = xs.first", extra: extra)).to eq(["String?"])
    end

    # Guards: no line of the proof is what refuses these. Nothing proves them, so they stay the drop.
    it "drops on a method only RBS declares, and on one `method_missing` answers (guard)" do
      expect(reread(%w[Sigged Missing]).values).to eq(["String?"] * 2)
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
