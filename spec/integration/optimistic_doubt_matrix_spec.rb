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
# Every `L` is tied to the open issue whose fix removes it.
#
# What reads the mark and no cell senses is listed in `OptimisticDoubtMatrix::NOT_SENSED`.
# The spellings the slice S2 programs share.
module S2Programs
  TRUTHY = "flow.always-truthy-condition"
  CLAUSE = "flow.unreachable-clause"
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

  # No issue: the mark holds, the conclusion is true on a miss, or the consumer is blind. The value-position
  # `case`/`when` (the third letter) holds since it takes its verdict from the certainty gate (#1177 part 2, #3773
  # slice S3). It is blind on `array_conversion`, as every column there is: `Array(x).first` is itself a read that
  # can miss, so the control is marked too, and the engine answers both arms for either. The copies through control
  # flow (a ternary, `if` / `unless`, a sequence, a `begin` body) hold since the resolver became total (#3773 slice
  # S2); the value forms of #3760 and the container slots of #3767 hold in the two rule columns, and their typing
  # columns are in the group of values computed from a carrier below.
  describe "forms no consumer leaks through" do
    it_behaves_like "pinned rows", nil, {
      direct: "hbbhhbh hhhhhhh hbbhhbh",
      copy: "hbbhhbh hhhhhhh hbbhhbh",
      chain_assign: "hbbhhbh hhhhhhh hbbhhbh",
      write_value: "hbbhhbh hhhhhhh hbbhhbh",
      and_write_value: "hbbhhbh hhhhhhh hbbhhbh",
      attribute_write_value: "hbbhhbh hhhhhhh hbbhhbh",
      paren: "hbbhhbh hhhhhhh hbbhhbh",
      multi_literal: "hbbhhbh hhhhhhh hbbhhbh",
      splat: "bbbbbbb bbbbbbb bbbbbbb",
      nested_target: "hbbhhbh hhhhhhh hbbhhbh",
      operator_write: "pbbppbp ppppppp pbbppbp",
      ivar: "hbbhhbh hhhhhhh hbbhhbh",
      ivar_other_method: "bbbbbbb bbbbbbb bbbbbbb",
      class_variable: "bbbbbbb bbbbbbb bbbbbbb",
      index_write: "bbbbbbb bbbbbbb bbbbbbb",
      attribute_write: "bbbbbbb bbbbbbb bbbbbbb",
      attribute_or_write: "bbbbbbb bbbbbbb bbbbbbb",
      push: "bbbbbbb bbbbbbb bbbbbbb",
      hash_store: "bbbbbbb bbbbbbb bbbbbbb",
      modifier_if: "hbbhhbh hhhhhhh hbbhhbh",
      and_value: "hbbhhbh hhhhhhh hbbhhbh",
      or_nil: "hbbhhbh hhhhhhh hbbhhbh",
      for_index: "bbbbbbb bbbbbbb bbbbbbb",
      capture_pattern: "bbbbbbb bbbbbbb bbbbbbb",
      array_conversion: "bbbbbbb bbbbbbb bbbbbbb",
      interpolated_symbol: "pbbppbb pbbppbb pbbppbb",
      interpolated_regexp: "pbbppbb pbbppbb pbbppbb",
      safe_navigation: "hbbhhbh hhhhhhh hbbhhbh",
      block_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      block_destructure: "bbbbbbb bbbbbbb bbbbbbb",
      element_call: "pbbppbp ppppppp pbbppbp",
      nil_predicate: "hhopbho hhopbho hhopbho",
      presence_predicate: "hhophho hhophho hhophho",
      negation: "bbbpbbo bbbpbbo bbbpbbo",
      nil_comparison: "bbbpbbo hhopbho bbbpbbo",
      defined: "bbbbbbb bbbbbbb bbbbbbb",
      narrow_respond_to: "hbbhhbh hhhhhhh hbbhhbh",
      forwarding_super: "bbbbbbb bbbbbbb bbbbbbb",
      super_call: "bbbbbbb bbbbbbb bbbbbbb",
      lambda_call: "bbbbbbb bbbbbbb bbbbbbb",
      default_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      default_keyword_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      lambda_literal: "pbbppbb pbbppbb pbbppbb",
      nested_def: "ppppppp ppppppp ppppppp",
      paren_multi: "hbbhhbh hhhhhhh hbbhhbh",
      ternary: "hbbhhbh hhhhhhh hbbhhbh",
      if_value: "hbbhhbh hhhhhhh hbbhhbh",
      unless_value: "hbbhhbh hhhhhhh hbbhhbh",
      begin_value: "hbbhhbh hhhhhhh hbbhhbh"
    }
  end

  # A value computed from a carrier: a call's result, a slot read, a block's value, a parameter. A reader that types
  # the program keeps the type's verdict on it, as before slice S2, since the miss answer is unknown and declining
  # would itself be a verdict (docs/internal-spec/inference-engine.md § "Typing readers and reporting readers");
  # the two rule columns decline. Flip these when #3773 slice S8 lands: each typing `L` becomes `h` where the miss
  # refutes the verdict.
  describe "values computed from a carrier, at a typing reader (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      tuple_destructure: "LbbLLbh LhLLLhh LbbLLbh",
      case_value: "LbbLLbh LhLLLhh LbbLLbh",
      case_in: "LbbLLbh LhLLLhh LbbLLbh",
      begin_rescue: "LbbLLbh LhLLLhh LbbLLbh",
      begin_ensure: "LbbLLbh LhLLLhh LbbLLbh",
      rescue_modifier: "LbbLLbh LhLLLhh LbbLLbh",
      while_break: "LbbLLbh LhLLLhh LbbLLbh",
      until_break: "LbbLLbh LhLLLhh LbbLLbh",
      singleton_class_body: "LbbLLbb LbLLLbb LbbLLbb",
      tuple_index: "LbbLLbh LhLLLhh LbbLLbh",
      tuple_first: "LbbLLbh LhLLLhh LbbLLbh",
      tuple_local: "LbbLLbh LhLLLhh LbbLLbh",
      tuple_last: "LbbLLbh LhLLLhh LbbLLbh",
      hash_slot: "LbbLLbh LhLLLhh LbbLLbh",
      hash_fetch: "LbbLLbh LhLLLhh LbbLLbh",
      hash_dig: "LbbLLbh LhLLLhh LbbLLbh",
      hash_values: "LbbLLbh LhLLLhh LbbLLbh",
      range_end: "LbbLLbh LhLLLhh LbbLLbh",
      struct_member: "LbbLLbh LhLLLhh LbbLLbh",
      itself: "LbbLLbh LhLLLhh LbbLLbh",
      dup: "LbbLLbh LhLLLhh LbbLLbh",
      then_block: "LbbLLbh LbbLLbh bbbbbbb",
      then_it: "LbbLLbh LbbLLbh bbbbbbb",
      then_numbered: "LbbLLbh LbbLLbh bbbbbbb",
      tap: "LbbLLbh LbbLLbh LbbLLbh",
      block_return: "LbbLLbh LhLLLhh LbbLLbh",
      block_then: "LbbLLbh LhLLLhh LbbLLbh",
      next_value: "LbbLLbh LhLLLhh LbbLLbh",
      block_pass: "LbbLLbh LhLLLhh LbbLLbh",
      parameter: "LbbLLbh LhLLLhh LbbLLbh",
      keyword_parameter: "LbbLLbh LhLLLhh LbbLLbh",
      yield_value: "LbbLLbh LhLLLhh LbbLLbh"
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
  # slice S8): each `o` becomes `p`. The `case`/`when` letter is `o` since slice S3, as the `if` letters were.
  describe "the value fallback (#1299)" do
    it_behaves_like "pinned rows", 1299, { or_default: "obboobo ooooooo obboobo" }
  end

  # A verdict the resolver now declines in the rule columns because its expression carries a doubt, although the
  # miss answers the same verdict (or raises); the typing columns keep the type's verdict, which the miss refutes
  # where they read `L`. Flip these when #3773 slice S8 lands: each `o` becomes `p`, each `L` becomes `h`.
  describe "verdicts a miss agrees with (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      literal_comparison: "bbbpbbo LhppLho bbbpbbo",
      to_s_comparison: "bbbpbbo LhppLho bbbpbbo",
      argument_position: "bbbpbbo LhppLho bbbpbbo",
      reopened_nil_class: "LhppLho bbbbbbb bbbbbbb",
      class_predicate: "bbbpbbo bbbpbbo bbbpbbo",
      pattern_predicate: "bbbpbbo bbbpbbo bbbpbbo",
      interpolated_string: "pbbppbo pbbppbb pbbppbo"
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

  # A narrowing is not a write: an edge keeps the mark unless the binding's miss answer fails the same narrowing
  # (#3773 slice S5). The first rows narrow by a test `nil` passes on the edge the consumer runs on, so each answers
  # as the bare read does; before S5 every letter here that is not `b` was `L`. `respond_to?` narrows nothing and is
  # their control, in the first group. The three guards are the other half: `nil` fails each on the edge the consumer
  # runs on, so the mark is dropped and the conclusion is proof, as it was before S5.
  describe "narrowing a marked binding (#3773 S5)" do
    it_behaves_like "pinned rows", nil, {
      narrow_class: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_case: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_equality: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_then_copy: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_kind_of: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_instance_of: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_inequality: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_or: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_ivar: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_case_in: "hbbhhbh hhhhhhh hbbhhbh",
      narrow_nil_guard: "pbbppbp ppppppp pbbppbp",
      narrow_truthy_guard: "pbbppbp ppppppp pbbppbp",
      narrow_class_guard: "pbbppbp ppppppp pbbppbp"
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

    it "names an issue for every leak, and for nothing else" do
      leaking = pins.select { |_, (_, expected)| expected.include?("L") }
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
    # read admits, for every consumer. A form that lost the doubt would admit one answer where the bare read admits
    # two. A form that computes its value from the carrier is held in the two rule columns only, until
    # slice S8 (`COMPUTED_IDENTITY_FORMS`).
    it "admits through an identity form at least what the bare read admits" do
      direct = matrix::FORMS.find { |form| form.name == :direct }
      reporting = matrix::CONSUMERS.reject { |consumer| matrix::TYPING_CONSUMERS.include?(consumer.name) }
      narrower = matrix::IDENTITY_FORMS.flat_map do |name|
        form = matrix::FORMS.find { |candidate| candidate.name == name }
        consumers = matrix::COMPUTED_IDENTITY_FORMS.include?(name) ? reporting : matrix::CONSUMERS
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
        expect(concluding.map { |consumer| admitted(carrier, :optimistic, direct, consumer).size }).to all(eq(2))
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
  describe "the programs slices S2, S3 and S5 pin" do
    let(:src_sig) do
      <<~RBS
        class Src
          def strings: () -> Array[String]
          def rows: () -> Array[Array[Integer]]
          def ones: () -> Hash[Symbol, 1]
          def map: () -> Hash[Symbol, String]
          def key: () -> Symbol
          def str: () -> String
          def flag: () -> bool
          def note: (untyped) -> void
          def modes: () -> Array[:a | :b]
          def mode: () -> (:a | :b)
          def mixed: () -> Array[:a | String]
          def trues: () -> Hash[Symbol, true]
          def need: (String) -> String
          def boxes: () -> Array[Box]
          def box: () -> Box
        end

        class Box
          attr_accessor one: 1
          attr_accessor none: nil
        end

        class Plain
        end

        SIGNED: 1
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

    # Each concluded on the carrier before the default arm. The elision keeps the type's verdict on the derived
    # comparison (`dump_type: :hit`); the always-truthy rule declines where `nil` may answer `dlabel`, and reports
    # where nothing gives `nil` the method (the controls above).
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
                                                             ["dump_type: :hit"]] }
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
        "a block body that returns the binding" => [<<~RUBY, ["dump_type: :hit"]],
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

    # A truthiness or class test over a derived value whose miss agrees with the hit. A typing reader keeps the
    # type's verdict, as before slice S2 (`non-negative-int`, `:hit`); a reporting one declines since slice S2 (before
    # it: the `when Integer` report; `Integer(nil)` raises, so that report was true). Flip the reports when #3773
    # slice S8 lands.
    describe "verdicts a miss agrees with" do
      it_behaves_like "pinned programs", {
        "a to_s value tested" =>
          ["name = Src.new.strings.first.to_s\ny = name ? name.size : nil\nRigor.dump_type(y)\n",
           ["dump_type: non-negative-int"]],
        "a block's derived value" =>
          ["r = Src.new.strings.map { |s| Src.new.ones[s.to_sym] }\nRigor.dump_type(r ? :hit : :miss)\n",
           ["dump_type: :hit"]],
        "Integer(ARGV.first) under case/when" =>
          ["n = Integer(ARGV.first)\ncase n\nwhen Numeric then 1\nwhen Integer then 2\nend\n", []],
        # The shape the block-content fixtures of type_construction_spec.rb pinned as a genuine fold before slice S2
        # (they now read `fetch(-1)`): `nil == 6` is false too, so the always-falsey report was true.
        "an element read compared with a literal" =>
          ["caps = []\n[1, 2].each { |x| caps << 5 }\nputs \"six\" if caps.last == 6\n", []]
      }
    end

    # Review round 1 of #3817, finding 1: before the typing readers kept the type's verdict on a derived value
    # (docs/internal-spec/inference-engine.md § "Typing readers and reporting readers"), a derived mark kept the
    # `nil` arm of a test over a value that is never `nil` alive, and the unguarded call after it reported
    # `call.possible-nil-receiver` on these correct programs. Neither the base nor this branch reports them now.
    # A copy through control flow may be the carrier itself, so a typing reader declines on it as on the carrier:
    # the base elided the live `else` and reported `undefined method 'upcase' for 1` on each of the first four.
    describe "a copy through control flow at a typing reader" do
      it_behaves_like "pinned programs", {
        "a ternary copy under type-divergent arms" =>
          ["def m(c)\n  v = c ? Src.new.strings.first : Src.new.strings.last\n  n = if v then 1 else \"none\" end\n  " \
           "n.upcase\nend\n", []],
        "a begin copy under type-divergent arms" =>
          ["def m\n  v = begin; Src.new.strings.first; end\n  n = if v then 1 else \"none\" end\n  n.upcase\nend\n",
           []],
        "a ternary copy with a derived other arm" =>
          ["def m(c)\n  v = c ? Src.new.strings.first.to_s : Src.new.strings.last\n  " \
           "n = if v then 1 else \"none\" end\n  n.upcase\nend\n", []],
        # Parity with the per-slot destructure cause: the lookup slot keeps the lookup's cause, the derived slot
        # its own, so neither the elision on `a` nor a report over `b` follows.
        "a mixed literal destructure" =>
          ["def m\n  a, b = Src.new.strings.first, Src.new.strings.first.to_s\n  " \
           "n = if a then 1 else \"none\" end\n  m = b ? b.size : nil\n  [n.upcase, m + 1]\nend\n", []],
        # True on a miss: `x` is `nil` when the lookup misses, as for a direct read.
        "a copy under a nil guard, then an unguarded use" =>
          ["def m(c)\n  x = c ? Src.new.strings.first : \"d\"\n  y = x ? x.size : nil\n  y + 1\nend\n",
           ["call.possible-nil-receiver"]],
        # A computed value whose miss is `nil` keeps the elision it had before slice S2. FALSE: flip at #3773 S8.
        "a slot read back under type-divergent arms" =>
          ["def m\n  pair = [Src.new.strings.first, 1]\n  v = pair[0]\n  n = if v then 1 else \"none\" end\n  " \
           "n.upcase\nend\n", ["call.undefined-method"]]
      }
    end

    # Review round 2 of #3817: each arm is read under the edge it runs on, so a copy its own carrier guards holds no
    # doubt (Ruby takes the default arm on a miss) and a later redundant test keeps no dead `nil` arm.
    describe "a copy its own carrier guards (no false positive)" do
      it_behaves_like "pinned programs", {
        "a ternary" =>
          ["def m(c)\n  v = Src.new.strings.first\n  w = v ? v : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n",
           []],
        "an if/else, then a modifier-if" =>
          ["def m(c)\n  v = Src.new.strings.first\n  w = if v then v else \"d\" end\n  t = w.strip if w\n  " \
           "t.upcase\nend\n",
           []],
        "an unless/else" =>
          ["def m(c)\n  v = Src.new.strings.first\n  w = unless v then \"d\" else v end\n  t = w ? w.size : nil\n  " \
           "t + 1\nend\n",
           []],
        "an elsif chain" =>
          ["def m(c)\n  v = Src.new.strings.first\n  u = Src.new.strings.last\n  " \
           "w = if v then v elsif u then u else \"d\" end\n  t = w ? w.size : nil\n  t + 1\nend\n",
           []],
        "a predicate that binds the carrier" =>
          ["def m(c)\n  w = (v = Src.new.strings.first) ? v : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n",
           []],
        "a predicate that binds the carrier from an index" =>
          ["def m(c)\n  cache = Src.new.map\n  val = (m = cache[Src.new.key]) ? m : Src.new.str\n  " \
           "len = val.size if val\n  len + 1\nend\n",
           []],
        "an index read twice" =>
          ["def m(c)\n  m = Src.new.map\n  k = Src.new.key\n  w = m[k] ? m[k] : \"d\"\n  t = w ? w.size : nil\n  " \
           "t + 1\nend\n",
           []],
        "an index read twice in an if/else" =>
          ["def m(c)\n  opts = Src.new.map\n  name = if opts[:name] then opts[:name] else \"anon\" end\n  " \
           "short = name.strip if name\n  short.upcase\nend\n",
           []],
        "an index read twice under a negated predicate" =>
          ["def m(c)\n  m = Src.new.map\n  w = !m[:a] ? \"d\" : m[:a]\n  t = w ? w.size : nil\n  t + 1\nend\n", []],
        "an index read twice under an && predicate" =>
          ["def m(c)\n  m = Src.new.map\n  w = (c && m[:a]) ? m[:a] : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n",
           []],
        "an index read twice, parenthesised in the arm" =>
          ["def m(c)\n  m = Src.new.map\n  w = m[:a] ? (m[:a]) : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n", []],
        # True on a miss: the falsey edge, where the arm re-reads the index, is where a miss lands.
        "an index re-read on the falsey edge" =>
          ["def m(c)\n  m = Src.new.map\n  w = m[:a] ? \"d\" : m[:a]\n  t = w ? w.size : nil\n  t + 1\nend\n",
           ["call.possible-nil-receiver"]],
        # True on a miss: an `||` predicate's truthy edge proves neither operand.
        "an index re-read under an || predicate" =>
          ["def m(c)\n  m = Src.new.map\n  w = (m[:a] || c) ? m[:a] : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n",
           ["call.possible-nil-receiver"]],
        # True on a miss: the arm reads another key than the predicate proves.
        "an index arm another key than the predicate's" =>
          ["def m(c)\n  m = Src.new.map\n  w = m[:a] ? m[:b] : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n",
           ["call.possible-nil-receiver"]],
        "a negated predicate" =>
          ["def m(c)\n  v = Src.new.strings.first\n  w = !v ? \"d\" : v\n  t = w ? w.size : nil\n  t + 1\nend\n",
           []],
        "an && predicate" =>
          ["def m(c)\n  v = Src.new.strings.first\n  w = (v && c) ? v : \"d\"\n  t = w ? w.size : nil\n  t + 1\nend\n",
           []],
        "a sequence arm" =>
          ["def m(c)\n  v = Src.new.strings.first\n  w = if v\n    Src.new.note(v)\n    v\n  else\n    \"d\"\n  " \
           "end\n  t = w.strip if w\n  t.upcase\nend\n",
           []],
        # The base reports this one too, and it is true: `s` is never `nil`, so `b` is always false.
        "a nil? fold over the copy (as on the base)" =>
          ["def m\n  v = Src.new.strings.first\n  s = v ? v : \"d\"\n  b = s.nil?\n  r = b ? nil : s.size\n  " \
           "r + 1\nend\n", ["flow.always-truthy-condition"]]
      }
    end

    describe "a derived value under a redundant test (no false positive)" do
      it_behaves_like "pinned programs", {
        "a to_s value under a redundant ternary" =>
          ["def m\n  name = Src.new.strings.first.to_s\n  y = name ? name.size : nil\n  y + 1\nend\n", []],
        "a hash literal's other slot" =>
          ["def m\n  cfg = { mode: :fast, v: Src.new.strings.first }\n  label = cfg[:mode] == :fast ? \"F\" : nil\n  " \
           "label.upcase\nend\n", []],
        "a tuple's other slot" =>
          ["def m\n  pair = [Src.new.strings.first, 1]\n  n = pair[1] ? pair[1] + 1 : nil\n  n.succ\nend\n",
           []],
        "Integer(ARGV.first) under a ternary" =>
          ["def m\n  n = Integer(ARGV.first)\n  m = n ? n + 1 : nil\n  m.succ\nend\n", []],
        "a to_s value under a nil? guard" =>
          ["def m\n  y = Src.new.strings.first.to_s\n  z = y.nil? ? nil : y.size\n  z + 1\nend\n", []],
        # The base reports this one too: `||` is a precise rule, not a derived form, and its `nil` operand types `t`.
        "a to_s value or nil (as on the base)" =>
          ["def m\n  s = Src.new.strings.first.to_s\n  t = s || nil\n  t.size\nend\n", ["call.possible-nil-receiver"]],
        "an interpolation" =>
          ["def m\n  s = \"x\#{Src.new.strings.first}\"\n  t = s ? s.size : nil\n  t + 1\nend\n", []],
        "an inspect value" =>
          ["def m\n  v = Src.new.strings.first.inspect\n  w = v ? v.size : nil\n  w + 1\nend\n", []],
        # The base reports this one too: a `case` in statement position holds every arm, whatever the subject.
        "a case over a to_s value (as on the base)" =>
          ["def m\n  s = Src.new.strings.first.to_s\n  y = case s when String then 1 else nil end\n  y + 1\nend\n",
           ["call.possible-nil-receiver"]],
        "a class body's value (arm K)" =>
          ["def m\n  v = class << self; 5; end\n  w = v ? v + 1 : nil\n  w + 1\nend\n", []],
        "a modifier-if over a to_s value" =>
          ["def m\n  name = Src.new.strings.first.to_s\n  short = name.strip if name\n  short.upcase\nend\n",
           []],
        "an if without else over Integer(ARGV.first)" =>
          ["def m\n  port = Integer(ARGV.first)\n  host = if port then \"h:\#{port}\" end\n  host.size\nend\n",
           []]
      }
    end

    # #3773 slice S3 (#1177 part 2). A `case` over a marked subject holds the arm a miss takes, in the positions
    # that typed it from the subject's type alone (an argument here), as statement position did already.
    describe "a value-position case over a marked subject (S3)" do
      one = "Src.new.ones[k]"
      str = "Src.new.map[k]"
      {
        "nil over a Hash[Symbol, 1] read (#1177)" => [one, "case v when nil then 1 else 2 end", "1 | 2"],
        "NilClass" => [str, "case v when NilClass then 1 else 2 end", "1 | 2"],
        "a class the read names, with an else" => [str, "case v when String then 1 else 2 end", "1 | 2"],
        "a literal the read names, with an else" => [one, "case v when 1 then 1 else 2 end", "1 | 2"],
        "several patterns in one when" => [one, "case v when 2, nil then 1 else 2 end", "1 | 2"],
        "a splat" => [one, "case v when *[nil] then 1 else 2 end", "1 | 2"],
        "a copy" => ["(w = #{str}; w)", "case v when NilClass then 1 else 2 end", "1 | 2"],
        "the control: a declared 1" => ["Src.new.ones.fetch(k)", "case v when nil then 1 else 2 end", "2"],
        "the control: a declared String" => ["Src.new.str", "case v when NilClass then 1 else 2 end", "2"],
        "the control: a guarded read" => ["#{str}\n  return unless v", "case v when NilClass then 1 else 2 end", "2"],
        "the control: a copy its carrier guards" =>
          ["#{str}\n  v = v ? v : \"d\"", "case v when NilClass then 1 else 2 end", "2"],
        # A computed subject: a typing reader keeps the type's verdict until slice S8.
        "a to_s subject" => [str, "case v.to_s when NilClass then 1 else 2 end", "2"],
        "a container subject" => [str, "case [v, 1] when Array then 1 else 2 end", "1"]
      }.each do |label, (subject, kase, type)|
        it "#{label}: #{type}" do
          source = "def m(k)\n  v = #{subject}\n  Rigor.dump_type(#{kase})\nend\n"
          expect(findings(source)).to eq(["dump_type: #{type}"])
        end
      end
    end

    # What a miss does at each clause, read off the test alone: it stops at a clause that surely matches `nil`, and a
    # clause that surely does not keeps the verdict of the type.
    describe "what a miss does at a clause (S3)" do
      one = "Src.new.trues[k]"
      str = "Src.new.map[k]"
      {
        "stops at a nil clause" => [one, 'case v when nil then "unset" when true then "on" else nil end'],
        "stops at a nil clause of a copy" =>
          ["c ? #{one} : true", 'case v when nil then "unset" when true then "on" else nil end'],
        "stops at a nil clause after the hits" => [one, 'case v when true then "on" when nil then "unset" else 0 end'],
        "passes a literal" => [one, 'case v when false then 0 else "on-or-unset" end'],
        "passes a core class" => [str, 'case v when Integer then 0 else "x" end'],
        "does not read a project class" => [str, 'case v when Plain then 0 else "x" end'],
        "does not read a module mixed into Object" => [str,
                                                       'case v when Kern then "a" when String then "b" else nil end'],
        "does not read an unresolved constant" => [str,
                                                   'case v when Unread then "a" when String then "b" else nil end'],
        "stops at a nil clause before a project class" =>
          [one, 'case v when nil then "unset" when Plain then 1 when true then "on" else nil end']
      }.each do |label, (subject, kase)|
        it "#{label}: the argument stays a String" do
          prelude = "module Kern\nend\nclass Object\n  include Kern\nend\n"
          expect(findings("#{prelude}def m(k, c)\n  v = #{subject}\n  Src.new.need(#{kase})\nend\n")).to eq([])
        end
      end

      it "reads a predicate's own miss answer" do
        source = "def m(k)\n  v = Src.new.map[k]\n  " \
                 "Rigor.dump_type(case v.nil? when NilClass then 1 else 2 end)\nend\n"
        expect(findings(source)).to eq(["dump_type: 2"])
      end

      it "stops at a nil clause of a subject that writes" do
        kase = 'case (v = Src.new.trues[k]) when nil then "unset" when true then "on" else nil end'
        expect(findings("def m(k)\n  Src.new.need(#{kase})\n  v\nend\n")).to eq([])
      end

      # The test stands second, after a clause every hit takes: it is in the type only when a miss may take it.
      {
        "true" => ["true", "1 | 3"],
        "false" => ["false", "1 | 3"],
        "an Integer" => ["1", "1 | 3"],
        "a Float" => ["1.0", "1 | 3"],
        "a Rational" => ["1r", "1 | 3"],
        "a Complex" => ["1i", "1 | 3"],
        "a String" => ["\"a\"", "1 | 3"],
        "a Range with a Float bound" => ["(1.0..k)", "1 | 3"],
        "a constant Regexp" => ["UNSET", "1 | 3", "UNSET = /a/\n"],
        "a constant Integer" => ["UNSET", "1 | 3", "UNSET = 1\n"],
        "a Regexp" => ["/a/", "1 | 3"],
        "a Regexp with an interpolation" => ["/\#{k}/", "1 | 3"],
        "a String with an interpolation" => ["\"a\#{k}\"", "1 | 3"],
        "an Array" => ["[nil]", "1 | 3"],
        "a Range" => ["1..5", "1 | 3"],
        "a Range with one literal bound" => ["(1..k)", "1 | 3"],
        "a constant Range" => ["SPAN", "1 | 3"],
        "another core class" => ["Integer", "1 | 3"],
        "a rooted core class" => ["::Integer", "1 | 3"],
        "a core module" => %w[Comparable 1],
        "a core module NilClass includes" => ["Comparable", "1", "class NilClass\n  include Comparable\nend\n"],
        "a core module Object includes" => ["Comparable", "1", "class Object\n  include Comparable\nend\n"],
        "a core module Kernel includes" => ["Comparable", "1", "module Kernel\n  include Comparable\nend\n"],
        "a core module nil has" => ["Kernel", "1 | 2"],
        "a sure miss beside an undecided test" => ["1, Blank", "1", "class Blank\n  def self.===(other) = true\nend\n"],
        "a sure miss beside a sure match" => ["1, nil", "1 | 2"],
        "nil" => ["nil", "1 | 2"],
        "NilClass" => ["NilClass", "1 | 2"],
        "a core ancestor of NilClass" => ["Object", "1 | 2"],
        "a Range with no literal bound" => %w[k..c 1],
        "a Range with a String bound" => ["(\"a\"..k)", "1 | 3"],
        "a Symbol" => [":a", "1 | 3"],
        "a constant this file assigns nil" => ["UNSET", "1 | 2", "UNSET = nil\n"],
        "a core class whose core === is its own" => ["SystemCallError", "1 | 3"],
        "a core class with its own ===" =>
          ["Integer", "1", "class Integer\n  def self.===(other) = true\nend\n"],
        "a class with only a signature" => %w[Plain 1],
        "a class in source" => ["Mine", "1", "class Mine\nend\n"],
        "a module Object includes" => ["Mine", "1", "module Mine\nend\nclass Object\n  include Mine\nend\n"],
        "a gem class" => ["Prism::CallNode", "1"],
        "an unresolved constant" => %w[Unread 1],
        "a constant only a signature gives a value" => %w[SIGNED 1],
        "a local that holds a literal" => %w[one 1],
        "a method call" => ["c.pattern", "1"],
        "a lookup that may miss too" => ["Src.new.ones[c]", "1"],
        "a splat" => ["*[nil]", "1"]
      }.each do |label, (test, type, prelude)|
        it "#{label}: #{type}" do
          source = "#{prelude}SPAN = (1..5)\ndef m(k, c)\n  one = 1\n  v = Src.new.map[k]\n  " \
                   "Rigor.dump_type(case v when String then 1 when #{test} then 2 else 3 end)\n  one\nend\n"
          expect(findings(source)).to eq(["dump_type: #{type}"])
        end
      end
    end

    # A total `case` with no `else` drops the `nil` of matching no clause (#3445), over a marked subject too: the
    # marks are on values that cannot miss as well, so typing that `nil` reported on correct programs.
    describe "a total case over a marked subject (S3)" do
      def self.totalled(subject, kase) = "def m(k)\n  v = #{subject}\n  r = #{kase}\n  r + 1\nend\n"

      it_behaves_like "pinned programs", {
        "correct: a read or a raise" =>
          [totalled("Src.new.map[k] || raise(KeyError)", "case v when Integer then 1 when String then 2 end"), []],
        "correct: a key?-guarded read" =>
          ["def m(k)\n  h = Src.new.map\n  return 0 unless h.key?(k)\n  v = h[k]\n  " \
           "r = case v when String then 1 end\n  r + 1\nend\n", []],
        "correct: a sample of classes" =>
          [totalled('[1, "a"].sample', "case v when Integer then 1 when String then 2 end"), []],
        "correct: a sample of literals" =>
          [totalled("%i[a b].sample", "case v when :a then 1 when :b then 2 end"), []],
        "correct: a sample of a literal, then a class" =>
          [totalled("%i[a b].sample", "case v when :a then 1 when Symbol then 2 end"), []],
        "correct: a direct read as an argument" =>
          ["def m(k)\n  Src.new.need(case (Src.new.map[k] || raise) when String then \"x\" end)\nend\n", []],
        # Flip this when #3773 S8 lands: a missing key answers `nil` here, and `r + 1` raises.
        "the missed nil of a class" => [totalled("Src.new.map[k]", "case v when String then 1 end"), []],
        "the missed nil of a literal" => [totalled("Src.new.ones[k]", "case v when 1 then 1 end"), []],
        # Flip this when #3773 S8 lands: a missing key makes the condition `nil`.
        "the missed nil under a guard" =>
          ["def m(k)\n  v = Src.new.ones[k]\n  r = case v when 1 then 5 end\n  return :never unless r\n  r\nend\n",
           [S2Programs::TRUTHY]]
      }
    end

    # A project class whose `===` matches `nil`, where Rigor may not see it on the class (#3988 review, round 2). Read
    # as refusing the miss, the first condition was reported always truthy; carried past, the second argument was.
    describe "a project test that matches nil (S3)" do
      equality = "def self.===(other) = true"
      {
        "a def outside the body" => ["class Blank\nend\ndef Blank.===(other) = true\n"],
        "a define_singleton_method in another file" =>
          ["class Blank\nend\n", "Blank.define_singleton_method(:===) { |other| true }\n"],
        "an unresolved superclass" => ["class Blank < Unread::Base\nend\n"],
        "a constant found through an ancestor" =>
          ["class Up\n  class Blank\n    #{equality}\n  end\nend\nclass Reader < Up\nend\n"],
        "a core name found through an ancestor" =>
          ["class Up\n  class Integer\n    #{equality}\n  end\nend\nclass Reader < Up\nend\n", "", "Integer"],
        "a module mixed into Object" => ["module Blank\nend\nclass Object\n  include Blank\nend\n"],
        "a module mixed into NilClass in another file" =>
          ["module Blank\nend\n", "class NilClass\n  include Blank\nend\n"],
        "a constant nil in another file" => ["", "Blank = nil\n"],
        "a core module mixed into NilClass" => ["class NilClass\n  include Comparable\nend\n", "", "Comparable"],
        "a core module mixed into NilClass in another file" =>
          ["", "class NilClass\n  include Comparable\nend\n", "Comparable"],
        "a core module mixed into Kernel in another file" =>
          ["", "module Kernel\n  include Comparable\nend\n", "Comparable"],
        # Flip this when a core class's `===` is read from the program as well as from its signature.
        "a core class's === redefined outside it" =>
          ["", "def Integer.===(other) = other.nil? || super\n", "Integer",
           %w[call.argument-type-mismatch flow.always-truthy-condition]]
      }.each do |label, (prelude, other, test, reported)|
        it "#{label}: #{reported ? reported.join(', ') : 'both programs are silent'}" do
          test ||= "Blank"
          reader = <<~RUBY
            #{prelude}class Reader
              def m(k)
                v = Src.new.map[k]
                return :absent unless (case v when String then 5 when #{test} then nil else 5 end)
                v
              end

              def n(k)
                v = Src.new.map[k]
                Src.new.need(case v when #{test} then "a" when String then "b" else nil end)
              end
            end
          RUBY
          result = analyze(files: { "reader.rb" => reader, "other.rb" => other.to_s }, sig: { "src.rbs" => src_sig },
                           config: OptimisticDoubtMatrix::ENGINE_CONFIG)
          expect(result.diagnostics.map(&:rule).sort).to eq(reported || [])
        end
      end
    end

    # What the reading costs: the marks are on values that cannot miss (#1299, #3830, #3991), and a test Rigor cannot
    # decide for a miss ends it. A `false:` row flips when its issue is fixed, the `missed:` one with #3773 S8.
    describe "a case with an else over a marked subject (S3)" do
      {
        "a missing key" => ["v = h[k]", "else nil", true],
        "false: a read or a raise" => ["v = h[k] || raise(KeyError)", "else nil", true],
        "false: a key?-guarded read" => ["return unless h.key?(k)\n  v = h[k]", "else nil", true],
        "false: a sample of a literal" => ["v = [h.to_s, k.to_s].sample", "else nil", true],
        "missed: a project class tested before the else" => ["v = h[k]", "when Plain then \"p\" else nil", false]
      }.each do |label, (subject, rest, reported)|
        it label do
          source = "def m(k)\n  h = Src.new.map\n  #{subject}\n  " \
                   "Src.new.need(case v when String then v #{rest} end)\n  h\nend\n"
          expect(findings(source)).to eq(reported ? ["call.argument-type-mismatch"] : [])
        end
      end
    end

    # Launder row L2 for a `case`, read by the reporting rule: a subject's doubt is dropped only where the arm a miss
    # takes is in the type.
    describe "a case as a predicate (S3, row L2)" do
      {
        "both arms truthy, over the carrier" => ["case v when NilClass then 5 else 5 end", [S2Programs::TRUTHY]],
        "no subject" => ["case when v then 5 else 5 end", [S2Programs::TRUTHY]],
        "the arm a miss takes is nil" => ["case v when NilClass then nil else 5 end", []],
        "a computed subject, whose dropped arm is nil" => ["case [v, 1][0] when NilClass then nil else 5 end", []],
        "a total case that keeps its verdict" => ["case u when 1 then 5 end", []],
        "a test over a subject" => ["case k when v then 5 else 5 end", []],
        "a test Rigor cannot decide for a miss" =>
          ["case v when String then 5 when Plain then nil else 5 end", []],
        "a core class no miss matches" =>
          ["case v when String then 5 when Integer then nil else 5 end", [S2Programs::TRUTHY]],
        "a subject that binds the name an arm reads" => ["case (w = Src.new.ones[k]) when 2 then 1 else w end", []],
        "a test that binds the name an arm reads" => ["case when (w = Src.new.ones[k]) then 1 else w || 1 end", []],
        "a test that binds it inside an Array" => ["case when [w = Src.new.ones[k]] then w else 1 end", []],
        "a test that copies an earlier test's name" =>
          ["case when (w = Src.new.ones[k]) then 1 when (x = w) then x else 1 end", []]
      }.each do |label, (kase, expected)|
        it label do
          source = "def m(k)\n  v = Src.new.map[k]\n  u = Src.new.ones[k]\n  " \
                   "return :miss unless (#{kase})\n  [u, v]\nend\n"
          expect(findings(source)).to eq(expected)
        end
      end
    end

    # A value computed through a marked receiver is derived, so these two readers show which doubt they decline on.
    describe "an attribute's ||= and &&= (S3)" do
      it_behaves_like "pinned programs", {
        "||= through a marked receiver" => ["Rigor.dump_type(Src.new.boxes.first.one ||= :z)\n", ["dump_type: 1 | :z"]],
        "||= through a proven one" => ["Rigor.dump_type(Src.new.box.one ||= :z)\n", ["dump_type: 1"]],
        "&&= through a marked receiver" =>
          ["Rigor.dump_type(Src.new.boxes.first.none &&= :z)\n", ["dump_type: :z?"]],
        "&&= through a proven one" => ["Rigor.dump_type(Src.new.box.none &&= :z)\n", ["dump_type: nil"]]
      }
    end

    # #3773 slice S5 — a narrowing is not a write. `v` is a `Hash[Symbol, String]` read, which misses to `nil`; the
    # code after the narrowing runs on the edge named. Where `nil` passes the narrowing onto that edge the mark is
    # kept and both arms stay; where `nil` fails it the binding is proof there and the arm is elided, as before S5.
    describe "narrowing a marked binding (S5)" do
      def self.narrowed(narrowing, name = "v")
        "def m(k)\n  #{name} = Src.new.map[k]\n  #{narrowing}\n  Rigor.dump_type(#{name} ? :hit : :miss)\nend\n"
      end

      {
        "is_a?" => "return :o if v.is_a?(Symbol)",
        "kind_of?" => "return :o if v.kind_of?(Symbol)",
        "instance_of?" => "return :o if v.instance_of?(Symbol)",
        "a class's ===" => "return :o if Symbol === v",
        "== against a literal" => 'return :o if v == "a"',
        "!= against a literal" => 'return :o unless v != "a"',
        "a when clause" => "case v\n  when Symbol then return :o\n  end",
        "an in clause of a bare class" => "case v\n  in Symbol then return :o\n  else 0\n  end",
        "an || of two tests" => 'return :o if v.is_a?(Symbol) || v == "a"',
        "an && whose first operand nil fails" => "return :o if !v.nil? && v.empty?",
        "a test every hit passes" => "return :o if v.is_a?(String)"
      }.each do |label, narrowing|
        it "keeps the mark past #{label}, which nil does not take" do
          expect(findings(self.class.narrowed(narrowing))).to eq(["dump_type: :hit | :miss"])
        end
      end

      it "keeps the mark of an instance variable" do
        expect(findings(self.class.narrowed("return :o if @v.is_a?(Symbol)", "@v"))).to eq(["dump_type: :hit | :miss"])
      end

      {
        "nil?" => "return :o if v.nil?",
        "a truthiness test" => "return :o unless v",
        "a negation" => "return :o if !v",
        "is_a?" => "return :o unless v.is_a?(String)",
        "a class's ===" => "return :o unless String === v",
        "== against a literal" => 'return :o unless v == "a"',
        "an && over the binding" => "return :o unless v && v.size > 0",
        "an || with nil?" => "return :o if v.nil? || v.empty?",
        "a when clause with an else" => "case v\n  when String then 1\n  else return :o\n  end"
      }.each do |label, narrowing|
        it "drops the mark past #{label}, which nil fails" do
          expect(findings(self.class.narrowed(narrowing))).to eq(["dump_type: :hit"])
        end
      end

      # A binding that recorded no miss answer cannot be probed, so a guard proves it as before S5: each program
      # answers what the unamended engine answers. Keeping the mark there (review 1 of #4026) made `return unless v`
      # stop proving `v`, and the re-test under it typed a `nil` no run produces. Miss agreement (#3773 S8) decides
      # these; until then the guards a miss passes leak on such a binding, as they did.
      unknown = {
        "a ternary's arm" => "v = Src.new.flag ? Src.new.map[k] : Src.new.str",
        "an if's arm" => "v = if Src.new.flag then Src.new.map[k] else Src.new.str end",
        "an || default" => "v = Src.new.map[k] || Src.new.map[:default]",
        "a begin body" => "v = begin; Src.new.map[k]; end",
        "a sequence's last statement" => "v = (Src.new.note(1); Src.new.map[k])",
        "a local a block writes" => "v = Src.new.map[k]\n  [1, 2].each { v = Src.new.map[:x] }",
        "a copy of one" => "u = Src.new.flag ? Src.new.map[k] : Src.new.str\n  v = u",
        "a derived value" => "v = Src.new.map[k].to_s"
      }
      guards = {
        "return unless v" => "return :o unless v\n  Rigor.dump_type(v ? :hit : :miss)",
        "return if v.nil?" => "return :o if v.nil?\n  Rigor.dump_type(v ? :hit : :miss)",
        "return unless v.is_a?(String)" => "return :o unless v.is_a?(String)\n  Rigor.dump_type(v ? :hit : :miss)",
        "if v" => "if v\n    Rigor.dump_type(v ? :hit : :miss)\n  end"
      }
      unknown.each do |binding, write|
        guards.each do |guard, rest|
          it "leaves the mark of #{binding} dropped past `#{guard}`" do
            expect(findings("def m(k)\n  #{write}\n  #{rest}\nend\n")).to eq(["dump_type: :hit"])
          end
        end
      end

      # The correct programs review 1 found reported: a guard, then a redundant re-test, under a declared return.
      {
        "a ternary's arm, && re-test" => ["v = Src.new.flag ? Src.new.map[k] : Src.new.str",
                                          "return 0 unless v\n  n = v && v.size\n  n + 1"],
        "a ternary's arm, modifier re-test" => ["v = Src.new.flag ? Src.new.map[k] : Src.new.str",
                                                "return 0 unless v\n  v.size if v"],
        "a block-written local" => ["v = Src.new.map[k]\n  [1, 2].each { v = Src.new.map[:x] }",
                                    "return 0 unless v\n  v.size if v"],
        "a block-written local, nil? guard" =>
          ["v = Src.new.map[k]\n  [1, 2].each { |i| v = Src.new.map[:x] if i > 1 }",
           "return 0 if v.nil?\n  n = v.nil? ? nil : v.size\n  n + 1"],
        "an || default" => ["v = Src.new.map[k] || Src.new.map[:default]", "return 0 unless v\n  v.size if v"],
        "an || default, nil? guard" => ["v = Src.new.map[k] || Src.new.map[:default]",
                                        "return 0 if v.nil?\n  n = v ? v.size : nil\n  n + 1"],
        "a when of literals" =>
          ["v = Src.new.map[k]", "case v\n  when \"a\", \"b\" then (v ? v.size : nil) + 1\n  else 0\n  end"],
        "a when of literals, modifier re-test" => ["v = Src.new.map[k]",
                                                   "case v\n  when \"a\", \"b\"\n    v.size if v\n  else\n    0\n  end"]
      }.each do |label, (write, rest)|
        it "reports nothing on #{label}" do
          body = "#{write}\n  #{rest}".gsub("\n", "\n  ")
          source = "class Decl\n  def m(k)\n    #{body}\n  end\nend\n"
          sig = { "src.rbs" => src_sig, "decl.rbs" => "class Decl\n  def m: (Symbol) -> Integer\nend\n" }
          found = analyze(source, sig: sig, config: OptimisticDoubtMatrix::ENGINE_CONFIG).diagnostics
          expect(found.map { |d| "#{d.line}: #{d.rule}" }).to eq([])
        end
      end

      # Review round 2 of #4026: a clause that cannot narrow its subject reads its body as before S5. No miss enters
      # it, and keeping the mark there reported the redundant re-test under a declared return.
      {
        "a splatted list" => ["", "when *NAMES then (v.size if v)"],
        "a String local" => ["    expected = Src.new.str\n", "when expected then (v.size if v)"],
        "a call beside a literal" => ["", "when Src.new.str, \"b\" then (v.size if v)"],
        "frozen literals" => ["", "when \"a\".freeze, \"b\".freeze then (v.size if v)"]
      }.each do |label, (setup, clause)|
        it "reports nothing in the body of a when of #{label}" do
          body = "v = Src.new.map[k]\n#{setup}    case v\n    #{clause}\n    else 0\n    end"
          source = "class Decl\n  NAMES = %w[a b].freeze\n  def m(k)\n    #{body}\n  end\nend\n"
          sig = { "src.rbs" => src_sig, "decl.rbs" => "class Decl\n  def m: (Symbol) -> Integer\nend\n" }
          found = analyze(source, sig: sig, config: OptimisticDoubtMatrix::ENGINE_CONFIG).diagnostics
          expect(found.map { |d| "#{d.line}: #{d.rule}" }).to eq([])
        end
      end

      # Review round 2 of #4026: each name is probed alone. With both bound to their miss at once the guard read
      # `a` as proven; Ruby reaches the read with `a` missing whenever `b` hits.
      {
        "a class test" => "a.is_a?(String) ? b.nil? : !b.nil?",
        "a nil? test" => "a.nil? ? !b.nil? : b.nil?"
      }.each do |label, guard|
        it "keeps both marks past a ternary guard that reads one name under #{label} of the other" do
          source = "def m(k)\n  a = Src.new.map[:a]\n  b = Src.new.map[:b]\n  return :o unless (#{guard})\n  " \
                   "Rigor.dump_type(a ? :hit : :miss)\n  Rigor.dump_type(b ? :hit : :miss)\nend\n"
          expect(findings(source)).to eq(["dump_type: :hit | :miss", "dump_type: :hit | :miss"])
        end
      end

      # No `nil`, `true` or `false` matches a clause of literals, so its body drops the mark; its falsey edge, which a
      # miss takes, keeps it.
      it "drops the mark in the body of a when of literals and keeps it past the clause" do
        body = "case v\n  when \"a\", \"b\" then Rigor.dump_type(v ? :hit : :miss)\n  " \
               "else Rigor.dump_type(v ? :hit : :miss)\n  end"
        expect(findings("def m(k)\n  v = Src.new.map[k]\n  #{body}\nend\n"))
          .to eq(["dump_type: :hit", "dump_type: :hit | :miss"])
      end

      # Review rounds 3, 4 and 5 of #4026 (S1 and S2): three-valued per-condition miss verdict for `case`/`when` and
      # `===` predicates. Each example binds the nullable expression to `x` before using it (and declares every custom
      # `===` class in RBS without `def self.===`) so reverting `CaseMissVerdict` makes every example fail with
      # `call.possible-nil-receiver`.
      describe "three-valued case/when and === miss verdicts" do
        let(:custom_eq_defs) do
          <<~RUBY
            class Blank; def self.===(x) = x.nil?; end
            class SubBlank < Blank; end
            class ExtBlank; end
            def ExtBlank.===(x) = x.nil?
            class RbsParent; def self.===(x) = x.nil?; end
            module RbsBase; def ===(x) = x.nil?; end
            class RbsAM; def self.match_nil?(x) = x.nil?; singleton_class.alias_method(:===, :match_nil?); end
            BLANK = ->(x) { x.nil? }
            SET = Set[nil]
          RUBY
        end

        let(:custom_eq_rbs) do
          <<~RBS
            class ExtraSrc
              def ints: () -> Hash[Symbol, Integer]
              def int_or_sym: () -> Hash[Symbol, Integer | Symbol]
            end
            class Blank
            end
            class SubBlank < Blank
            end
            class ExtBlank
            end
            class RbsParent
            end
            class RbsChild < RbsParent
            end
            module RbsBase
            end
            module RbsMid
              include RbsBase
            end
            class RbsExt
              extend RbsMid
            end
            class RbsAM
            end
            class RbsSdm
            end
            class RbsBlank
              def self.===: (untyped) -> bool
            end
          RBS
        end

        {
          "when nil, \"\"" =>
            ["v = Src.new.map[k]", "x = case v\n  when nil, \"\" then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when ->(x) { x.nil? }" =>
            ["v = Src.new.map[k]", "x = case v\n  when ->(x) { x.nil? } then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when Blank (custom self.===)" =>
            ["v = Src.new.map[k]", "x = case v\n  when Blank then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when SubBlank (inherited self.===)" =>
            ["v = Src.new.map[k]", "x = case v\n  when SubBlank then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when ExtBlank (foreign def ExtBlank.===)" =>
            ["v = Src.new.map[k]", "x = case v\n  when ExtBlank then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when RbsBlank (RBS self.===)" =>
            ["v = Src.new.map[k]", "x = case v\n  when RbsBlank then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when RbsChild (RBS superclass reopened in Ruby)" =>
            ["v = Src.new.map[k]", "x = case v\n  when RbsChild then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when RbsExt (RBS transitive extend reopened in Ruby)" =>
            ["v = Src.new.map[k]", "x = case v\n  when RbsExt then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when RbsAM (singleton_class.alias_method)" =>
            ["v = Src.new.map[k]", "x = case v\n  when RbsAM then 0\n  else (v.size if v)\n  end\n  x + 1"],
          "when RbsSdm (cross-file singleton_class.define_method)" =>
            ["v = Src.new.map[k]", "x = case v\n  when RbsSdm then 0\n  else (v.size if v)\n  end\n  x + 1",
             "RbsSdm.singleton_class.define_method(:===) { |x| x.nil? }\n"],
          "Blank === v predicate" =>
            ["v = Src.new.map[k]", "return 0 if Blank === v\n  x = (v.size if v)\n  x + 1"],
          "RbsChild === v predicate" =>
            ["v = ExtraSrc.new.ints[k]", "return 0 if RbsChild === v\n  x = (v if v)\n  x + 1"],
          "lambda constant === v predicate" =>
            ["v = ExtraSrc.new.int_or_sym[k]",
             "return 0 if v.is_a?(Integer) || BLANK === v\n  x = (v.size if v)\n  x + 1"],
          "Set constant === v predicate" =>
            ["v = ExtraSrc.new.int_or_sym[k]",
             "return 0 if v.is_a?(Integer) || SET === v\n  x = (v.size if v)\n  x + 1"],
          "|| with lambda === v predicate" =>
            ["v = ExtraSrc.new.int_or_sym[k]",
             "return 0 if v.is_a?(Integer) || (->(x) { x.nil? }) === v\n  x = (v.size if v)\n  x + 1"],
          "when 0, 1 over Integer" =>
            ["v = ExtraSrc.new.ints[k]", "x = case v\n  when 0, 1 then (v if v)\n  else 2\n  end\n  x + 1"],
          "when 3 over Integer" =>
            ["v = ExtraSrc.new.ints[k]", "x = case v\n  when 3 then (v if v)\n  else 2\n  end\n  x + 1"]
        }.each do |label, (write, rest, extra_defs)|
          it "reports no nil or return error on #{label}" do
            body = "#{write}\n  #{rest}".gsub("\n", "\n  ")
            source = "class Decl\n  def m(k)\n    #{body}\n  end\nend\n"
            sig = {
              "src.rbs" => src_sig,
              "extra.rbs" => custom_eq_rbs,
              "decl.rbs" => "class Decl\n  def m: (Symbol) -> Integer\nend\n"
            }
            found = analyze(files: { "defs.rb" => "#{custom_eq_defs}#{extra_defs}", "decl.rb" => source },
                            sig: sig, config: OptimisticDoubtMatrix::ENGINE_CONFIG).diagnostics
            unexpected = found.reject { |d| d.rule == "flow.always-truthy-condition" }
            expect(unexpected.map { |d| "#{d.line}: #{d.rule}" }).to eq([])
          end
        end
      end

      it "keeps the mark past when 0, 1 and when 1..3 and inside when Object" do
        source = <<~RUBY
          def m_int(k)
            v = Src.new.ones[k]
            case v
            when 0, 1 then 0
            else Rigor.dump_type(v ? :hit : :miss)
            end
          end

          def m_range(k)
            v = Src.new.ones[k]
            case v
            when 1..3 then 0
            else Rigor.dump_type(v ? :hit : :miss)
            end
          end

          def m_obj(k)
            v = Src.new.map[k]
            case v
            when Object then Rigor.dump_type(v ? :hit : :miss)
            else 0
            end
          end
        RUBY
        expect(findings(source)).to eq(Array.new(3, "dump_type: :hit | :miss"))
      end

      # Review rounds 1 and 2 of #4026: the pass is applied once to a whole predicate, with one probe for each name it
      # took the mark of, and no probe comes back to the pass. A predicate over k marked names so costs at most k more
      # narrowings of itself. Run from every operand, each probe re-entering the pass, the cost was factorial: the ten
      # guards below took 67 s. The counts are of `Narrowing.analyse` over the whole program, against what the engine
      # made before the rule (79, 119 and 65) and the names the program marks (8, 10 and 8).
      describe "the cost of the probe" do
        names = ->(count) { (1..count).map { |i| "v#{i}" } }
        lookups = ->(count) { names.call(count).map { |name| "  #{name} = Src.new.mixed[k]\n" }.join }
        guards = ->(count) { names.call(count).map { |name| "#{name}.is_a?(String)" } }
        {
          "a destructure of eight, each tested" =>
            ["def m(k)\n  #{names.call(8).join(', ')} = Src.new.str.split(\",\")\n  " \
             "return nil unless #{names.call(8).join(' && ')}\n  [v1, v2, v3]\nend\n", 79, 8],
          "ten class guards in one &&" =>
            ["def m(k)\n#{lookups.call(10)}  if #{guards.call(10).join(' && ')}\n    1\n  end\nend\n", 119, 10],
          "eight class guards nested to the right" =>
            ["def m(k)\n#{lookups.call(8)}  if #{guards.call(8).join(' && (')}#{')' * 7}\n    1\n  end\nend\n", 65, 8]
        }.each do |label, (source, before, names_marked)|
          it "stays linear in the names of #{label}" do
            calls = 0
            ceiling = (names_marked + 1) * before
            # A factorial run is stopped at the first call over the bound, so the example fails and does not hang.
            allow(Rigor::Inference::Narrowing).to receive(:analyse).and_wrap_original do |original, *arguments|
              throw :over_the_bound if (calls += 1) > ceiling
              original.call(*arguments)
            end
            sig = "class Src\n  def mixed: () -> Hash[Symbol, Integer | String]\n  def str: () -> String\nend\n"
            catch(:over_the_bound) do
              analyze(source, sig: { "src.rbs" => sig }, config: OptimisticDoubtMatrix::ENGINE_CONFIG)
            end

            expect(calls).to be_between(before, ceiling)
          end
        end
      end
    end
  end
end
