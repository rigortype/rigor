# frozen_string_literal: true

require "spec_helper"

# ADR-135 S3's receiver-call and frame-access part (#3541, #3578): a local that holds a content fact takes the
# mutable-value floor once code the engine did not model has used it. The spellings of the two issues, each run
# against CRuby, are rows of `spec/fixtures/oracle_rows/mut_soundness_matrix.yml` (`d3-*`, `d4-*`, `i7-*`); this file
# pins what those rows do not: where in a statement the use may sit, what the floor leaves of each carrier, and the
# uses that must keep the fact.
RSpec.describe Rigor::Inference::UnmodelledUse, type: :runner do
  def dumped_types(source)
    files = { "code.rb" => %(require "rigor/testing"\ninclude Rigor::Testing\n#{source}) }
    analyze(files: files).diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
    end
  end

  # `class Array; def grow!` voids nothing the tables say about `first`; it gives the examples a call the core class
  # does not answer.
  def grower = "class Array\n  def grow! = (self << \"s\"; self)\nend\n"

  describe "a receiver call nothing models" do
    it "floors the local after a call its core class does not answer" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"])
        def run
          a = [1]
          a.zz_no_such_method
          dump_type(a)
        end
      RUBY
    end

    it "leaves a local typed as a nominal as it is" do
      expect(dumped_types(<<~RUBY)).to eq(["Array[String]"])
        def run
          c = ARGV.dup
          c.zz_no_such_method
          dump_type(c)
        end
      RUBY
    end

    it "floors where the call is an argument, a receiver, a condition or an element" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 4)
        #{grower}
        def argument
          a = [1]
          puts(a.grow!)
          dump_type(a)
        end

        def chained
          a = [1]
          a.grow!.size
          dump_type(a)
        end

        def condition
          a = [1]
          dump_type(a) if a.grow!
        end

        def element
          a = [1]
          x = [a.grow!]
          dump_type(a)
          x
        end
      RUBY
    end

    it "floors where the call is interpolated, parenthesised or nil-safe" do
      floored = "Dynamic[Array[Dynamic[Integer]]]"
      expect(dumped_types(<<~RUBY)).to eq([floored, floored, "#{floored}?"])
        #{grower}
        def interpolated
          a = [1]
          puts("grown: \#{a.grow!}")
          dump_type(a)
        end

        def parenthesised
          a = [1]
          puts((a.grow!))
          dump_type(a)
        end

        def nil_safe(flag)
          a = flag ? [1] : nil
          a&.grow!
          dump_type(a)
        end
      RUBY
    end

    # Review of #3653, M1 — the evaluator types an operand as a value and drops what a branch inside it did.
    def branch_operands
      <<~RUBY
        #{grower}
        def ternary(c)
          a = [1]
          puts(c ? a.grow! : a.grow!)
          dump_type(a)
        end

        def element(c)
          a = [1]
          x = [if c then a.grow! else 1 end]
          dump_type(a)
          x
        end

        def interpolated(c)
          a = [1]
          puts("grown: \#{c ? a.grow! : 1}")
          dump_type(a)
        end

        def value(c)
          a = [1]
          h = { k: (case c when 1 then a.grow! else 2 end) }
          dump_type(a)
          h
        end

        def begun
          a = [1]
          puts(begin; a.grow!; end)
          dump_type(a)
        end

        def frame(c)
          a = [1]
          puts(c ? eval("a << 's'") : 1)
          dump_type(a)
        end
      RUBY
    end

    it "floors where the call sits in a branch inside an operand, an element or an interpolation" do
      expect(dumped_types(branch_operands)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 6)
    end

    # Review of #3653, M2 — the same call spelled through a literal send or as a write.
    def literal_sends
      <<~RUBY
        #{grower}
        module Ext; end

        def sent
          a = [1]
          a.send(:grow!)
          dump_type(a)
        end

        def public_sent
          a = [1]
          a.public_send(:grow!)
          dump_type(a)
        end

        def underscored
          a = [1]
          a.__send__(:grow!)
          dump_type(a)
        end

        def sent_extend
          a = [1]
          a.send(:extend, Ext)
          dump_type(a)
        end

        def sent_definer
          a = [1]
          a.send(:define_singleton_method, :first) { 1 }
          dump_type(a)
        end

        def sent_reader
          a = [1]
          a.send(:first)
          dump_type(a)
        end
      RUBY
    end

    it "reads a literal send as the call it makes" do
      expect(dumped_types(literal_sends)).to eq((["Dynamic[Array[Dynamic[Integer]]]"] * 5) + ["[1]"])
    end

    it "reads a literal send where the post-call effects run, and where only the statement pass does" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 2)
        #{grower}
        def condition
          a = [1]
          dump_type(a) if a.send(:grow!)
        end

        def operand
          a = [1]
          puts(a.send(:grow!))
          dump_type(a)
        end
      RUBY
    end

    it "reads the reader and the writer of an attribute write apart" do
      floored = ["Dynamic[Array[Dynamic[Integer]]]", "Dynamic[Hash[Dynamic[top], Dynamic[top]]]"]
      expect(dumped_types(<<~RUBY)).to eq(floored)
        class Hash
          def default = (clear; 0)
        end

        def writer_alone
          a = [1]
          a.first += 1
          dump_type(a)
        end

        def reader_alone
          h = { a: 1 }
          h.default += 1
          dump_type(h)
        end
      RUBY
    end

    it "reads an attribute write on the local as the calls it makes" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 3)
        def operator
          a = [1]
          a.zz += 1
          dump_type(a)
        end

        def or_write
          a = [1]
          a.zz ||= 1
          dump_type(a)
        end

        def target
          a = [1]
          a.zz, b = 5, 6
          dump_type(a)
          b
        end
      RUBY
    end

    # Review of #3653, M3 — the definers the walk over project modules passes over.
    def core_ancestor_definers
      <<~RUBY
        module Kernel
          def frozen? = false
        end

        Array.define_method(:max) { 0 }
        Array.send(:define_method, :sum) { 0 }

        class Array
          alias_method :size, :clear
          alias length clear
        end

        def ancestor
          a = [1]
          a.frozen?
          dump_type(a)
        end

        def defined
          a = [1]
          a.max
          dump_type(a)
        end

        def sent_definer
          a = [1]
          a.sum
          dump_type(a)
        end

        def alias_method_call
          a = [1]
          a.size
          dump_type(a)
        end

        def alias_keyword
          a = [1]
          a.length
          dump_type(a)
        end

        def untouched
          a = [1]
          a.first
          dump_type(a)
        end
      RUBY
    end

    it "floors where the project defines the selector on a core ancestor, by define_method or by alias" do
      expect(dumped_types(core_ancestor_definers)).to eq((["Dynamic[Array[Dynamic[Integer]]]"] * 5) + ["[1]"])
    end

    it "floors where another file reopens a core ancestor" do
      files = {
        "kernel_ext.rb" => "module Kernel\n  def frozen? = false\nend\n",
        "code.rb" => <<~RUBY
          require "rigor/testing"
          include Rigor::Testing
          def run
            a = [1]
            a.frozen?
            dump_type(a)
          end
        RUBY
      }
      types = analyze(files: files).diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
      end
      expect(types).to eq(["Dynamic[Array[Dynamic[Integer]]]"])
    end

    # The CI run of #3653 — the pass reads a closure's body on the type the frame holds, where a guard inside the
    # closure has not narrowed it.
    it "keeps a union one member of which answers the call, and floors it where the project defines the call" do
      floored = "Dynamic[Array[Dynamic[Integer]]]"
      expect(dumped_types(<<~RUBY)).to eq(['"ab" | [1]', "#{floored} | Dynamic[String]", "#{floored}?"])
        class String
          def size = (replace(strip); 0)
        end

        def answered(flag)
          y = flag ? [1] : +"ab"
          [1, 2].each { y.bytesize if y.is_a?(String) }
          dump_type(y)
        end

        def defined(flag)
          y = flag ? [1] : +"ab"
          [1, 2].each { y.size if y.is_a?(String) }
          dump_type(y)
        end

        def unanswered(flag)
          y = flag ? [1] : nil
          [1, 2].each { y.zz_no_such_method if y }
          dump_type(y)
        end
      RUBY
    end

    # Review of the CI round of #3653, M6 — a project `def` of a name the member's core class has no signature for.
    it "floors a union where the project defines a call one member's class does not answer" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]] | { k: Dynamic[top] }"])
        class Array
          def key?(key) = (self << key; true)
        end

        def run(flag)
          x = flag ? [1] : { k: 1 }
          x.key?(:a)
          dump_type(x)
        end
      RUBY
    end

    # `try` is no sender to unwrap: no core class answers it, and where a library signature declares it that
    # signature says nothing of what the named method does, so the call floors as any unmodelled one.
    it "floors under try, which nothing models" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"])
        #{grower}
        def run
          a = [1]
          a.try(:grow!)
          dump_type(a)
        end
      RUBY
    end

    it "floors a Set literal as it floors the other carriers" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Set[Dynamic[Integer]]]"])
        def run
          s = Set[1]
          s.zz_no_such_method
          dump_type(s)
        end
      RUBY
    end

    # A branch the evaluator runs itself is not read again after the statement: the floor it took joins with the
    # path that skipped it.
    it "joins the floor of a branch run as a statement with the path around it" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]] | [1]"])
        #{grower}
        def run(c)
          a = [1]
          if c
            a.grow!
          end
          dump_type(a)
        end
      RUBY
    end

    it "floors a captured local after the statement that holds the block or lambda" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 2)
        #{grower}
        def in_block
          a = [1]
          [2].each { a.grow! }
          dump_type(a)
        end

        def in_lambda
          a = [1]
          f = -> { a.grow! }
          dump_type(a)
          f
        end
      RUBY
    end

    it "leaves a block's own local of the same name out of the outer frame" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]"])
        #{grower}
        def shadowed
          a = [1]
          [[2]].each { |a| a.grow! }
          dump_type(a)
        end
      RUBY
    end

    it "keeps the fact under a call the core class answers and the project does not define on it" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]", "{ a: 1 }", '"x"'])
        class Unrelated
          def first = 1
          def key?(key) = key
          def size = 0
        end

        def run
          a = [1]
          a.first
          dump_type(a)
          h = { a: 1 }
          h.key?(:a)
          dump_type(h)
          s = "x"
          s.size
          dump_type(s)
        end
      RUBY
    end

    it "floors where a refinement or a signature outside Ruby's own declares the selector" do
      source = <<~RUBY
        module Loud
          refine Hash do
            def key?(key) = (clear; false)
          end
        end

        def refined
          h = { a: 1 }
          h.key?(:a)
          dump_type(h)
        end

        def declared
          a = [1]
          a.second
          dump_type(a)
        end
      RUBY
      files = { "code.rb" => %(require "rigor/testing"\ninclude Rigor::Testing\n#{source}) }
      sig = { "core_ext.rbs" => "class Array[unchecked out Elem]\n  def second: () -> Elem?\nend\n" }
      types = analyze(files: files, sig: sig).diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
      end
      expect(types).to eq(["{ a: Dynamic[top] }", "Dynamic[Array[Dynamic[Integer]]]"])
    end

    it "keeps a per-object definition on a block's own local, and the def's body, out of the frame" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]", "Dynamic[Array[Dynamic[Integer]]]", "[2]"])
        def shadowed
          a = [1]
          [[2]].each { |a| def a.zz = 1 }
          dump_type(a)
        end

        def body
          a = [1]
          c = [2]
          def a.zz = eval("1")
          dump_type(a)
          dump_type(c)
        end
      RUBY
    end

    it "floors the object a method is defined on alone" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 3)
        def singleton_def
          a = [1]
          def a.first = (self << "s"; self[0])
          dump_type(a)
        end

        def singleton_body
          a = [1]
          class << a
            def first = (self << "s"; self[0])
          end
          dump_type(a)
        end

        def extended
          a = [1]
          a.extend(Comparable)
          dump_type(a)
        end
      RUBY
    end
  end

  describe "the floor each carrier takes (ADR-135 WD6)" do
    it "keeps a closed hash shape's keys and each key's presence, and forgets the values" do
      expect(dumped_types(<<~RUBY)).to eq(["{ name: Dynamic[top], age: Dynamic[top] }", "Dynamic[top]", "nil"])
        def run
          h = { name: "x", age: 3 }
          h.zz_no_such_method
          dump_type(h)
          dump_type(h[:name])
          dump_type(h[:missing])
        end
      RUBY
    end

    it "floors an empty shape, a tuple and a String to the gradual nominal, and leaves a nominal alone" do
      types = dumped_types(<<~RUBY)
        def run(n)
          e = {}
          t = [1, "a"]
          s = "lit"
          c = ARGV.dup
          eval("e[:k] = 1; t << 2; s << 'x'; c << 'y'")
          dump_type(e)
          dump_type(t)
          dump_type(s)
          dump_type(c)
        end
      RUBY
      expect(types).to eq(["Dynamic[Hash[Dynamic[top], Dynamic[top]]]", "Dynamic[Array[Dynamic[Integer | String]]]",
                           "Dynamic[String]", "Array[String]"])
    end
  end

  describe "frame access" do
    it "floors every local of the frame at a string eval, however the call is reached" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 3)
        def kernel_eval
          a = [1]
          eval("a << 's'")
          dump_type(a)
        end

        def binding_eval
          a = [1]
          binding.eval("a << 's'")
          dump_type(a)
        end

        def sent
          a = [1]
          send(:eval, "a << 's'")
          dump_type(a)
        end
      RUBY
    end

    it "floors at a string given to class_eval, and at an eval in a block" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 2)
        def class_eval_string
          a = [1]
          Object.class_eval("a << 's'")
          dump_type(a)
        end

        def in_block
          a = [1]
          [2].each { eval("a << 's'") }
          dump_type(a)
        end
      RUBY
    end

    it "floors every local where a Binding is handed to other code" do
      expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Array[Dynamic[Integer]]]"] * 4)
        def receiver
          a = [1]
          binding.irb
          dump_type(a)
        end

        def argument(template)
          a = [1]
          template.result(binding)
          dump_type(a)
        end

        def keyword(template)
          a = [1]
          template.render(context: binding)
          dump_type(a)
        end

        def kept_in_a_local(template)
          a = [1]
          b = binding
          template.result(b)
          dump_type(a)
        end
      RUBY
    end

    it "floors every local under a computed local_variable_set, and only the named one under a literal" do
      floored = "Dynamic[Array[Dynamic[Integer]]]"
      expect(dumped_types(<<~RUBY)).to eq([floored, floored, "[2]"])
        def computed(name)
          a = [1]
          binding.local_variable_set(name, [1, "s"])
          dump_type(a)
        end

        def literal
          a = [1]
          c = [2]
          b = binding
          b.local_variable_set(:a, [1, "s"])
          dump_type(a)
          dump_type(c)
        end
      RUBY
    end

    it "keeps the fact where a Binding only answers about the frame, or a block form names no string" do
      expect(dumped_types(<<~RUBY)).to eq(["[1]"] * 3)
        def reads
          a = [1]
          binding.local_variable_defined?(:a)
          x = binding.local_variable_get(:a)
          dump_type(a)
          x
        end

        def block_form
          a = [1]
          Object.class_eval { def zz_helper = 1 }
          Object.send(:class_eval) { def zz_other = 1 }
          dump_type(a)
        end

        def other_frame
          a = [1]
          dump_type(a)
        end

        def evaluates
          eval("1 + 1")
        end
      RUBY
    end
  end
end
