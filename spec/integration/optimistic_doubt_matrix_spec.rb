# frozen_string_literal: true

require "spec_helper"
require "rigor/source/node_children"
require_relative "../support/optimistic_doubt_matrix"

# Issue #3773 S1 — the carrier × form × consumer matrix for the optimistic-read mark (ADR-101), pinned at today's
# answers. docs/internal-spec/inference-engine.md § "This exclusion binds every reader of the judgment" states the
# rule the matrix measures: a marked value's type holds on a hit only, and the carrier typed `T` stands for `T | nil`.
#
# A pin is three words, one per carrier (nominal, constant, union: spec/support/optimistic_doubt_matrix.rb), and
# each word has a letter per consumer, in this order:
#
#   if_elision  or_operand  case_when  nil_fold  arm_edge  truthy_rule  dead_clause
#
# The letters (`OptimisticDoubtMatrix.state`) are computed from the engine's answer on the carrier, its answer on a
# declared control of the same type, and what CRuby answers when the lookup misses:
#
#   h  held: the consumer concludes from the control and declines on the carrier, and the miss needs the decline
#   L  leak: it concludes on the carrier what the miss refutes — a false statement about a correct program
#   p  proof: it concludes on the carrier and the miss agrees, or raises
#   o  over-declined: it declines on the carrier although the miss agrees with the control's conclusion
#   b  blind: it concludes nothing from the control either
#
# Every `L` is tied to the open issue whose fix removes it. The third letter of a word is the value-position
# `case`/`when`, which consults no mark at all (#1177, slice S3): its `L` belongs to #1177 on every row.
#
# What reads the mark and no cell senses is listed in `OptimisticDoubtMatrix::NOT_SENSED`.
# The spellings the slice S2 programs share.
module S2Programs
  TRUTHY = "flow.always-truthy-condition"
  CLAUSE = "flow.unreachable-clause"
  NIL_RECEIVER = ["call.possible-nil-receiver"].freeze
  STRING_DEF = "class String\n  def dlabel = :some\nend\n"
  DLABEL = "v = Src.new.strings.first.dlabel == :some\nRigor.dump_type(v ? :hit : :miss)\n"
end

RSpec.describe "the optimistic-read doubt matrix (#3773 S1)", type: :runner do
  include OptimisticDoubtMatrix::Runs

  def matrix = OptimisticDoubtMatrix

  # `{ form => [issue, pinned cells] }`, read back off the examples the groups below generate.
  def pins
    examples = self.class.parent_groups.last.descendants.flat_map(&:examples)
    examples.filter_map { |example| example.metadata[:pin] }.to_h { |issue, name, expected| [name, [issue, expected]] }
  end

  shared_examples "pinned rows" do |issue, rows|
    rows.each do |name, expected|
      it "#{name} answers #{expected}", pin: [issue, name, expected] do
        form = matrix::FORMS.find { |candidate| candidate.name == name }
        expect(form).not_to be_nil, "#{name} is not a form of the matrix"
        expect(cells(form)).to eq(expected)
      end
    end
  end

  # No issue: the mark holds, the conclusion is true on a miss, or the consumer is blind. The one `L` these rows
  # hold is the `case`/`when` column. Flip these when #1177 is fixed: each third-letter `L` becomes `h`. The value
  # forms of #3760, the container slots of #3767, the wrappers that return their argument and the calls `nil`
  # answers hold since the resolver became total (#3773 slice S2); `singleton_class_body` declines on the control
  # too, since a class body's marks cannot be read from outside it (arm K).
  describe "forms no consumer leaks through" do
    it_behaves_like "pinned rows", nil, {
      direct: "hbbhhbh hhLhhhh hbbhhbh",
      copy: "hbbhhbh hhLhhhh hbbhhbh",
      chain_assign: "hbbhhbh hhLhhhh hbbhhbh",
      write_value: "hbbhhbh hhLhhhh hbbhhbh",
      and_write_value: "hbbhhbh hhLhhhh hbbhhbh",
      attribute_write_value: "hbbhhbh hhLhhhh hbbhhbh",
      paren: "hbbhhbh hhLhhhh hbbhhbh",
      multi_literal: "hbbhhbh hhLhhhh hbbhhbh",
      splat: "bbbbbbb bbbbbbb bbbbbbb",
      nested_target: "hbbhhbh hhLhhhh hbbhhbh",
      operator_write: "pbbppbp ppppppp pbbppbp",
      ivar: "hbbhhbh hhLhhhh hbbhhbh",
      ivar_other_method: "bbbbbbb bbbbbbb bbbbbbb",
      class_variable: "bbbbbbb bbbbbbb bbbbbbb",
      index_write: "bbbbbbb bbbbbbb bbbbbbb",
      attribute_write: "bbbbbbb bbbbbbb bbbbbbb",
      attribute_or_write: "bbbbbbb bbbbbbb bbbbbbb",
      push: "bbbbbbb bbbbbbb bbbbbbb",
      hash_store: "bbbbbbb bbbbbbb bbbbbbb",
      modifier_if: "hbbhhbh hhLhhhh hbbhhbh",
      and_value: "hbbhhbh hhLhhhh hbbhhbh",
      or_nil: "bbbbbbb hhhhhhh bbbbbbb",
      for_index: "bbbbbbb bbbbbbb bbbbbbb",
      capture_pattern: "bbbbbbb bbbbbbb bbbbbbb",
      array_conversion: "bbbbbbb bbLbbbb bbbbbbb",
      interpolated_symbol: "pbbppbb pbbppbb pbbppbb",
      interpolated_regexp: "pbbppbb pbbppbb pbbppbb",
      safe_navigation: "hbbhhbh hhLhhhh hbbhhbh",
      block_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      block_destructure: "bbbbbbb bbbbbbb bbbbbbb",
      element_call: "pbbppbp ppppppp pbbppbp",
      nil_predicate: "hhopbho hhopbho hhopbho",
      presence_predicate: "hhophho hhophho hhophho",
      negation: "bbbpbbo bbbpbbo bbbpbbo",
      nil_comparison: "bbbpbbo hhopbho bbbpbbo",
      defined: "bbbbbbb bbbbbbb bbbbbbb",
      narrow_respond_to: "hbbhhbh hhLhhhh hbbhhbh",
      forwarding_super: "bbbbbbb bbbbbbb bbbbbbb",
      super_call: "bbbbbbb bbbbbbb bbbbbbb",
      lambda_call: "bbbbbbb bbbbbbb bbbbbbb",
      default_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      default_keyword_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      lambda_literal: "pbbppbb pbbppbb pbbppbb",
      nested_def: "ppppppp ppppppp ppppppp",
      paren_multi: "hbbhhbh hhLhhhh hbbhhbh",
      ternary: "hbbhhbh hhLhhhh hbbhhbh",
      if_value: "hbbhhbh hhLhhhh hbbhhbh",
      unless_value: "hbbhhbh hhLhhhh hbbhhbh",
      case_value: "hbbhhbh hhLhhhh hbbhhbh",
      case_in: "hbbhhbh hhLhhhh hbbhhbh",
      begin_value: "hbbhhbh hhLhhhh hbbhhbh",
      begin_rescue: "hbbhhbh hhLhhhh hbbhhbh",
      begin_ensure: "hbbhhbh hhLhhhh hbbhhbh",
      rescue_modifier: "hbbhhbh hhLhhhh hbbhhbh",
      tuple_destructure: "hbbhhbh hhLhhhh hbbhhbh",
      tuple_index: "hbbhhbh hhLhhhh hbbhhbh",
      tuple_first: "hbbhhbh hhLhhhh hbbhhbh",
      tuple_local: "hbbhhbh hhLhhhh hbbhhbh",
      tuple_last: "hbbhhbh hhLhhhh hbbhhbh",
      hash_slot: "hbbhhbh hhLhhhh hbbhhbh",
      hash_fetch: "hbbhhbh hhLhhhh hbbhhbh",
      hash_dig: "hbbhhbh hhLhhhh hbbhhbh",
      hash_values: "hbbhhbh hhLhhhh hbbhhbh",
      yield_value: "hbbhhbh hhLhhhh hbbhhbh",
      parameter: "hbbhhbh hhLhhhh hbbhhbh",
      keyword_parameter: "hbbhhbh hhLhhhh hbbhhbh",
      itself: "hbbhhbh hhLhhhh hbbhhbh",
      dup: "hbbhhbh hhLhhhh hbbhhbh",
      then_block: "hbbhhbh hbbhhbh bbbbbbb",
      then_it: "hbbhhbh hbbhhbh bbbbbbb",
      then_numbered: "hbbhhbh hbbhhbh bbbbbbb",
      tap: "hbbhhbh hbbhhbh hbbhhbh",
      block_return: "hbbhhbh hhLhhhh hbbhhbh",
      block_pass: "hbbhhbh hhLhhhh hbbhhbh",
      block_then: "hbbhhbh hhLhhhh hbbhhbh",
      next_value: "hbbhhbh hhLhhhh hbbhhbh",
      while_break: "hbbhhbh hhLhhhh hbbhhbh",
      until_break: "hbbhhbh hhLhhhh hbbhhbh",
      singleton_class_body: "bbbbbbb bbLbbbb bbbbbbb",
      range_end: "hbbhhbh hhLhhhh hbbhhbh",
      struct_member: "hbbhhbh hhLhhhh hbbhhbh"
    }
  end

  # A compound write and a pattern binding rebind through `Scope#with_local` and stamp no mark. Flip these when
  # #2922 is fixed (#3773 slice S6): each `L` becomes `h`.
  describe "compound writes and pattern bindings (#2922)" do
    it_behaves_like "pinned rows", 2922, {
      or_write: "LbbLLbL LLLLLLL LbbLLbL",
      and_write: "LbbLLbL LLLLLLL LbbLLbL",
      ivar_or_write: "LbbLLbL LLLLLLL LbbLLbL",
      global_or_write: "LbbLLbL LLLLLLL LbbLLbL",
      index_or_write: "LbbLLbL LLLLLLL LbbLLbL",
      hash_pattern: "LbbLLbL LLLLLLL LbbLLbL",
      array_pattern: "LbbLLbL LLLLLLL LbbLLbL",
      find_pattern: "LbbLLbL LLLLLLL LbbLLbL",
      or_write_value: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # A user method's inferred return carries no mark. Flip these when #1177 is fixed (#3773 slice S7): each `L`
  # becomes `h`.
  describe "method returns (#1177)" do
    it_behaves_like "pinned rows", 1177, {
      method_return: "LbbLLbL LLLLLLL LbbLLbL",
      return_keyword: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # `a || b` resolves to the left operand's mark although a miss yields `b`. Flip this when #1299 is fixed (#3773
  # slice S8): each `o` becomes `p`.
  describe "the value fallback (#1299)" do
    it_behaves_like "pinned rows", 1299, { or_default: "obboobo oopoooo obboobo" }
  end

  # A verdict the resolver now declines because its expression carries a doubt, although the miss answers the
  # same verdict (or raises). Flip these when #3773 slice S8 lands: each `o` becomes `p`.
  describe "verdicts a miss agrees with (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      literal_comparison: "bbbobbo hhoohho bbbobbo",
      to_s_comparison: "bbbobbo hhoohho bbbobbo",
      argument_position: "bbbobbo hhoohho bbbobbo",
      reopened_nil_class: "hhoohho bbbbbbb bbbbbbb",
      class_predicate: "bbbobbo bbbobbo bbbobbo",
      pattern_predicate: "bbbobbo bbbobbo bbbobbo",
      interpolated_string: "obboobo obboobb obboobo"
    }
  end

  # A class or module body's value reaches `v` through the constant the form names, and a constant holds the
  # value without its mark. Flip these when #3773 slice S11 lands: each `L` becomes `h`.
  describe "class and module bodies (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      class_body: "LbbLLbL LLLLLLL LbbLLbL",
      module_body: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # A narrowing rebinds through `Scope#with_local`, which drops the mark on both edges; `respond_to?` narrows
  # nothing and is the control in the first group. Flip these when #3773 slice S5 lands: each `L` becomes `h`.
  describe "narrowing a marked binding (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      narrow_class: "LbbLLbL LLLLLLL LbbLLbL",
      narrow_case: "LbbLLbL LLLLLLL LbbLLbL",
      narrow_equality: "LbbLLbL LLLLLLL LbbLLbL",
      narrow_then_copy: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # A global or a constant holds the value without its mark. Flip these when #3773 slice S11 lands: each `L`
  # becomes `h`.
  describe "global and constant stores (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      global: "LbbLLbL LLLLLLL LbbLLbL",
      constant: "LbbLLbL LLLLLLL LbbLLbL",
      constant_path: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  describe "the table" do
    it "pins every form once" do
      expect(pins.keys).to match_array(matrix::FORMS.map(&:name))
    end

    it "names an issue for every leak outside the case/when column, and for nothing else" do
      case_when = matrix::CONSUMERS.index { |consumer| consumer.name == :case_when }
      leaking = pins.select do |_, (_, expected)|
        expected.split.any? { |word| word.chars.each_with_index.any? { |letter, i| letter == "L" && i != case_when } }
      end
      expect(pins.select { |_, (issue, expected)| issue && !expected.match?(/[Lo]/) }.keys).to eq([])
      expect(leaking.reject { |_, (issue, _)| issue }.keys).to eq([])
      expect(pins.values.filter_map(&:first).uniq).to contain_exactly(1177, 1299, 2922, 3773)
    end

    it "holds every state, so no letter is unreachable" do
      expect(pins.values.flat_map { |_, expected| expected.delete(" ").chars }.uniq).to match_array(%w[b h L o p])
    end

    # A consumer that neither declines nor concludes anywhere measures nothing.
    it "sees every consumer both hold and leak" do
      matrix::CONSUMERS.each_with_index do |consumer, index|
        letters = pins.values.flat_map { |_, expected| expected.split.map { |word| word[index] } }
        expect(letters).to include("h", "L"), consumer.name.to_s
      end
    end

    it "has a witness answer for every cell" do
      matrix::CARRIERS.each do |carrier|
        expect(matrix.witness(carrier).size).to eq(matrix::FORMS.size * matrix::CONSUMERS.size)
        expect(matrix.witness(carrier).values.uniq - %w[hit miss raises]).to eq([])
      end
    end

    # #3773's second gate, metamorphic: a form that only passes the carrier's value on admits at least what the bare
    # read admits, for every consumer that consults the mark (`case`/`when` does not until slice S3). A form that
    # lost the doubt would admit one answer where the bare read admits two.
    it "admits through an identity form at least what the bare read admits" do
      direct = matrix::FORMS.find { |form| form.name == :direct }
      consumers = matrix::CONSUMERS.reject { |consumer| consumer.name == :case_when }
      narrower = matrix::IDENTITY_FORMS.flat_map do |name|
        form = matrix::FORMS.find { |candidate| candidate.name == name }
        matrix::CARRIERS.flat_map do |carrier|
          consumers.filter_map do |consumer|
            missing = admitted(carrier, :optimistic, direct, consumer) - admitted(carrier, :optimistic, form, consumer)
            "#{name}/#{carrier.name}/#{consumer.name}" unless missing.empty?
          end
        end
      end
      expect(narrower).to eq([])
    end

    # The control is what tells a decline from a blind consumer: on the bare read every consumer that can conclude
    # from the type does, and declines on the carrier.
    it "reads the bare carrier as doubt wherever the control concludes" do
      direct = matrix::FORMS.find { |form| form.name == :direct }
      matrix::CARRIERS.each do |carrier|
        concluding = matrix::CONSUMERS.select { |consumer| admitted(carrier, :control, direct, consumer).size == 1 }
        expect(concluding).not_to be_empty, carrier.name.to_s
        declined = concluding.reject { |consumer| consumer.name == :case_when }
        expect(declined.map { |consumer| admitted(carrier, :optimistic, direct, consumer).size }).to all(eq(2))
      end
    end
  end

  # The form list is closed over Prism's node classes (the ADR-135 I1 gate's shape: one last arm, and a spec per
  # parser node class): a class is covered by a form or listed with the reason it needs none.
  describe "totality against Prism's node classes" do
    let(:node_classes) { Rigor::Source::NodeChildren::NODE_CLASSES }
    let(:blind_forms) { pins.select { |_, (_, expected)| expected.match?(/\A[b ]+\z/) }.keys }
    # A class counts as covered only through a form with a cell that is not blind.
    let(:covered) do
      OptimisticDoubtMatrix::FORMS.reject { |form| blind_forms.include?(form.name) }.flat_map(&:covers).uniq
    end

    def classes_in(source)
      found = []
      walk = lambda do |node|
        found << node.class
        node.rigor_each_child(&walk)
      end
      walk.call(Prism.parse(source).value)
      found.uniq
    end

    it "reads the Prism it was written against, so the closure below is not vacuous" do
      expect(node_classes.size).to be >= 151
      expect(covered.size).to be >= 60
    end

    it "decides every node class: a form covers it, or it is listed as uncovered" do
      expect((node_classes - covered - matrix.uncovered_classes).map(&:name)).to eq([])
    end

    it "lists as blind exactly the classes only blind forms cover" do
      only_blind = OptimisticDoubtMatrix::FORMS.flat_map(&:covers).uniq - covered
      listed = matrix::UNCOVERED.fetch(:blind).keys.map { |short| matrix.node_class(short) }
      expect(listed.map(&:name)).to match_array(only_blind.map(&:name))
    end

    it "decides no node class twice" do
      expect((covered & matrix.uncovered_classes).map(&:name)).to eq([])
      expect(matrix.uncovered_classes.tally.select { |_, count| count > 1 }.keys).to eq([])
    end

    it "lists no class Prism does not have" do
      expect((covered + matrix.uncovered_classes - node_classes).map(&:name)).to eq([])
    end

    it "finds each class a form covers in that form's program" do
      carrier = matrix::CARRIERS.first
      absent = matrix::FORMS.flat_map do |form|
        helper = form.helper ? matrix.helper_code(form.helper, carrier, :optimistic) : ""
        source = "#{helper}def cell(k)\n#{matrix.form_code(form, carrier, :optimistic)}\nend\n"
        (form.covers - classes_in(source)).map { |klass| "#{form.name}: #{klass.name}" }
      end
      expect(absent).to eq([])
    end

    # `1i` is the one literal with a child: the numeric literal it wraps.
    it "lists as a literal only a class with no child node, which evaluates nothing inside it" do
      with_children = (matrix::UNCOVERED.fetch(:literal) - %w[Imaginary]).reject do |short|
        Rigor::Source::NodeChildren::CHILD_READERS.fetch(matrix.node_class(short)).empty?
      end
      expect(with_children).to eq([])
    end
  end

  # Issue #3773 S2 — whole programs over a declared source. Each answer is the engine's dump and its diagnostics,
  # in source order. The false-positive guards must answer as before the default arm; the issue repros and the held
  # forms stop concluding on the carrier, while their controls still report.
  describe "the programs slice S2 pins" do
    let(:src_sig) do
      <<~RBS
        class Src
          def strings: () -> Array[String]
          def rows: () -> Array[Array[Integer]]
          def ones: () -> Hash[Symbol, 1]
          def key: () -> Symbol
          def flag: () -> bool
          def note: (untyped) -> void
        end
      RBS
    end

    def findings(source)
      analyze(source, sig: { "src.rbs" => src_sig }, config: OptimisticDoubtMatrix::ENGINE_CONFIG)
        .diagnostics.sort_by { |d| [d.line, d.column] }
        .map { |d| d.rule == "dump.type" ? d.message : d.rule }
    end

    shared_examples "pinned programs" do |rows|
      rows.each do |label, (source, expected)|
        it(label) { expect(findings(source)).to eq(expected) }
      end
    end

    describe "#3760 and #3767" do
      it_behaves_like "pinned programs", {
        "a ternary value read by case/when (#3760)" => [<<~RUBY, []],
          $work = [:parse, :emit]
          def step(c)
            x = c ? $work.shift : :none
            case x
            when Symbol then 1
            else 4
            end
          end
        RUBY
        "a begin value (#3760)" => [<<~RUBY, []],
          $w = [:a]
          def s1
            x = begin; $w.shift; end
            return :idle unless x
            x
          end
        RUBY
        "a tuple slot (#3767)" => [<<~RUBY, []],
          $pool = [:a]
          def arr_hold
            xs = $pool
            pair = [xs.shift, 1]
            return :idle unless pair[0]
            pair
          end
        RUBY
        "a hash-shape slot (#3767)" => [<<~RUBY, []],
          $pool = [:a]
          def hash_hold
            xs = $pool
            h = { v: xs.shift }
            return :idle unless h[:v]
            h
          end
        RUBY
        "the control: a literal local" => ["def c\n  x = :lit\n  return :idle unless x\n  x\nend\n", [S2Programs::TRUTHY]],
        "the control: a literal tuple" => ["def c\n  pair = [:a, 1]\n  return :idle unless pair[0]\n  pair\nend\n",
                                           [S2Programs::TRUTHY]]
      }
    end

    # Each answers as before the default arm: a launder row, the binder guard or rule O1 holds it.
    describe "false-positive guards" do
      it_behaves_like "pinned programs", {
        "a call nil does not answer (L1)" =>
          ["s = Src.new.strings.first\nn = s.upcase\nRigor.dump_type(n ? :hit : :miss)\n", ["dump_type: :hit"]],
        "a private Kernel method (L1)" =>
          ["r = Src.new.rows.first\np = r.select { |x| x }\nRigor.dump_type(p ? :hit : :miss)\n", ["dump_type: :hit"]],
        "an arm that binds then calls (B, then L1)" => [<<~RUBY, ["dump_type: :hit"]],
          def m(c)
            x = if c; y = Src.new.strings.first; y.upcase; else "z"; end
            Rigor.dump_type(x ? :hit : :miss)
          end
        RUBY
        "a block body that binds then calls" => [<<~RUBY, ["dump_type: :hit"]],
          r = [1].map { |i| row = Src.new.strings.first; row.upcase }
          Rigor.dump_type(r ? :hit : :miss)
        RUBY
        "a proof rebind (L3)" => [<<~RUBY, ["dump_type: :hit"]],
          x = begin; y = Src.new.strings.first; y = y.upcase; y; end
          Rigor.dump_type(x ? :hit : :miss)
        RUBY
        "an earlier statement that binds nothing (L3)" =>
          ["x = (Src.new.note(Src.new.strings.first); 5)\nRigor.dump_type(x ? :hit : :miss)\n",
           ["dump_type: :hit", S2Programs::TRUTHY]],
        "an earlier block that binds nothing outside it (L3)" => [<<~RUBY, ["dump_type: :hit", S2Programs::TRUTHY]],
          x = begin; Src.new.strings.each { |s| Src.new.note(Src.new.ones[s.to_sym]) }; 5; end
          Rigor.dump_type(x ? :hit : :miss)
        RUBY
        "a lambda literal (L4)" =>
          ["f = -> { Src.new.strings.first }\nRigor.dump_type(f ? :hit : :miss)\n", ["dump_type: :hit"]],
        "a ternary's predicate (L2)" =>
          ["x = Src.new.strings.first ? 1 : 2\nRigor.dump_type(x ? :hit : :miss)\n", ["dump_type: :hit"]],
        "a predicate that binds (L2, B)" => [<<~RUBY, ["dump_type: :hit"]],
          x = if (m = Src.new.strings.first) then m.upcase else "none" end
          Rigor.dump_type(x ? :hit : :miss)
        RUBY
        "an index or-write compared (O1)" =>
          ["pool = {}\nf = %w[a b].find { |s| (pool[s] ||= s) == \"b\" }\nputs f.upcase\n", []],
        "an index or-write's receiver (O1)" =>
          ["pool = Src.new.ones\nv = (pool[:k] ||= 1).succ\nRigor.dump_type(v ? :hit : :miss)\n",
           ["dump_type: :hit", S2Programs::TRUTHY]],
        "an index operator-write compared (O1)" =>
          ["counts = Src.new.ones\nRigor.dump_type((counts[:a] += 1) == 2)\n", ["dump_type: true"]],
        "an index or-write as the whole predicate" =>
          ["def m\n  pool = Src.new.ones\n  return :miss unless (pool[:k] ||= 1)\nend\n", []]
      }

      it_behaves_like "pinned programs", {
        "a top-level def, private on Object (L1)" =>
          ["#{S2Programs::STRING_DEF}def dlabel = :none\n#{S2Programs::DLABEL}", ["dump_type: :hit", S2Programs::TRUTHY]],
        "no second definer (L1)" => ["#{S2Programs::STRING_DEF}#{S2Programs::DLABEL}", ["dump_type: :hit", S2Programs::TRUTHY]]
      }
    end

    # Each concluded on the carrier before the default arm.
    describe "forms the default arm holds" do
      {
        "NilClass" => "class NilClass\n  def dlabel = :none\nend\n",
        "Object" => "class Object\n  def dlabel = :none\nend\n",
        "Kernel" => "module Kernel\n  def dlabel = :none\nend\n",
        "BasicObject" => "class BasicObject\n  def dlabel = :none\nend\n",
        "a module included into Object" =>
          "module DLbl\n  def dlabel = :none\nend\nclass Object\n  include DLbl\nend\n",
        "NilClass#method_missing" => "class NilClass\n  def method_missing(name, *args) = :none\n  " \
                                     "def respond_to_missing?(name, priv = false) = true\nend\n",
        # Review round 1 of #3817 (finding 4): each failed open before.
        "nil itself (`def nil.x`)" => "def nil.dlabel = :none\n",
        "a refinement of NilClass in effect" =>
          "module NilLbl\n  refine NilClass do\n    def dlabel = :none\n  end\nend\nusing NilLbl\n",
        "an Object mixin Rigor cannot read" => "include UnknownGemMod\n"
      }.each do |owner, definer|
        it_behaves_like "pinned programs",
                        { "a second definer on #{owner}" => ["#{S2Programs::STRING_DEF}#{definer}#{S2Programs::DLABEL}",
                                                             ["dump_type: :hit | :miss"]] }
      end

      it_behaves_like "pinned programs", {
        "the control: a refinement of NilClass not in effect" =>
          ["#{S2Programs::STRING_DEF}module NilLbl\n  refine NilClass do\n    def dlabel = :none\n  end\nend\n" \
           "#{S2Programs::DLABEL}", ["dump_type: :hit", S2Programs::TRUTHY]]
      }

      it_behaves_like "pinned programs", {
        "an arm that binds and returns the binding (premise 4)" =>
          ["def m(c)\n  return :miss unless (c ? (w = Src.new.ones[Src.new.key]; w) : 1)\nend\n", []],
        "the control: a sequence over a declared boolean" =>
          ["def m\n  return :miss unless (w = Src.new.flag; 1)\nend\n", [S2Programs::TRUTHY, "flow.dead-assignment"]],
        "a block body that returns the binding" => [<<~RUBY, ["dump_type: :hit | :miss"]],
          r = [1].map { |i| row = Src.new.strings.first; row }.first
          Rigor.dump_type(r ? :hit : :miss)
        RUBY
        "a block that writes an outer local" => [<<~RUBY, ["dump_type: :hit | :miss"]]
          t = nil
          x = begin; [1].each { |i| t = Src.new.strings.first }; t; end
          Rigor.dump_type(x ? :hit : :miss)
        RUBY
      }
    end

    # A truthiness or class test over a derived value whose miss agrees with the hit, declined since slice S2 (before
    # it: `non-negative-int`, `:hit`, and the `when Integer` report; `Integer(nil)` raises, so that report was true).
    # Flip these when #3773 slice S8 lands: each gets back its conclusion.
    describe "verdicts a miss agrees with" do
      it_behaves_like "pinned programs", {
        "a to_s value tested" =>
          ["name = Src.new.strings.first.to_s\ny = name ? name.size : nil\nRigor.dump_type(y)\n",
           ["dump_type: non-negative-int?"]],
        "a block's derived value" =>
          ["r = Src.new.strings.map { |s| Src.new.ones[s.to_sym] }\nRigor.dump_type(r ? :hit : :miss)\n",
           ["dump_type: :hit | :miss"]],
        "Integer(ARGV.first) under case/when" =>
          ["n = Integer(ARGV.first)\ncase n\nwhen Numeric then 1\nwhen Integer then 2\nend\n", []],
        # The shape the block-content fixtures of type_construction_spec.rb pinned as a genuine fold before slice S2
        # (they now read `fetch(-1)`): `nil == 6` is false too, so the always-falsey report was true.
        "an element read compared with a literal" =>
          ["caps = []\n[1, 2].each { |x| caps << 5 }\nputs \"six\" if caps.last == 6\n", []]
      }
    end

    # FALSE POSITIVES, pinned at the answer slice S2 gives them (review round 1 of #3817, finding 1): a derived
    # mark keeps the `nil` arm of a test over a value that is never `nil` alive, so the unguarded call after it
    # reports `call.possible-nil-receiver` on a correct program. Before slice S2 none of these reported. Flip these
    # when the finding-1 rule lands: each expected list becomes empty.
    describe "false positives a derived mark makes (the target to flip)" do
      it_behaves_like "pinned programs", {
        "a to_s value under a redundant ternary" =>
          ["def m\n  name = Src.new.strings.first.to_s\n  y = name ? name.size : nil\n  y + 1\nend\n", S2Programs::NIL_RECEIVER],
        "a hash literal's other slot" =>
          ["def m\n  cfg = { mode: :fast, v: Src.new.strings.first }\n  label = cfg[:mode] == :fast ? \"F\" : nil\n  " \
           "label.upcase\nend\n", S2Programs::NIL_RECEIVER],
        "a tuple's other slot" =>
          ["def m\n  pair = [Src.new.strings.first, 1]\n  n = pair[1] ? pair[1] + 1 : nil\n  n.succ\nend\n",
           S2Programs::NIL_RECEIVER],
        "Integer(ARGV.first) under a ternary" =>
          ["def m\n  n = Integer(ARGV.first)\n  m = n ? n + 1 : nil\n  m.succ\nend\n", S2Programs::NIL_RECEIVER],
        "a to_s value under a nil? guard" =>
          ["def m\n  y = Src.new.strings.first.to_s\n  z = y.nil? ? nil : y.size\n  z + 1\nend\n", S2Programs::NIL_RECEIVER],
        "a to_s value or nil" =>
          ["def m\n  s = Src.new.strings.first.to_s\n  t = s || nil\n  t.size\nend\n", S2Programs::NIL_RECEIVER],
        "an interpolation" =>
          ["def m\n  s = \"x\#{Src.new.strings.first}\"\n  t = s ? s.size : nil\n  t + 1\nend\n", S2Programs::NIL_RECEIVER],
        "an inspect value" =>
          ["def m\n  v = Src.new.strings.first.inspect\n  w = v ? v.size : nil\n  w + 1\nend\n", S2Programs::NIL_RECEIVER],
        "a case over a to_s value" =>
          ["def m\n  s = Src.new.strings.first.to_s\n  y = case s when String then 1 else nil end\n  y + 1\nend\n",
           S2Programs::NIL_RECEIVER],
        "a class body's value (arm K)" =>
          ["def m\n  v = class << self; 5; end\n  w = v ? v + 1 : nil\n  w + 1\nend\n", S2Programs::NIL_RECEIVER],
        "a modifier-if over a to_s value" =>
          ["def m\n  name = Src.new.strings.first.to_s\n  short = name.strip if name\n  short.upcase\nend\n",
           S2Programs::NIL_RECEIVER],
        "an if without else over Integer(ARGV.first)" =>
          ["def m\n  port = Integer(ARGV.first)\n  host = if port then \"h:\#{port}\" end\n  host.size\nend\n",
           S2Programs::NIL_RECEIVER]
      }
    end
  end
end
