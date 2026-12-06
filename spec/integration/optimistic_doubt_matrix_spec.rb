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
  # hold is the `case`/`when` column. Flip these when #1177 is fixed: each third-letter `L` becomes `h`.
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
      interpolated_string: "pbbppbp pbbppbb pbbppbp",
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
      class_predicate: "bbbpbbp bbbpbbp bbbpbbp",
      pattern_predicate: "bbbpbbp bbbpbbp bbbpbbp",
      defined: "bbbbbbb bbbbbbb bbbbbbb",
      narrow_respond_to: "hbbhhbh hhLhhhh hbbhhbh",
      forwarding_super: "bbbbbbb bbbbbbb bbbbbbb",
      super_call: "bbbbbbb bbbbbbb bbbbbbb",
      lambda_call: "bbbbbbb bbbbbbb bbbbbbb",
      default_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      default_keyword_parameter: "bbbbbbb bbbbbbb bbbbbbb",
      lambda_literal: "pbbppbb pbbppbb pbbppbb",
      nested_def: "ppppppp ppppppp ppppppp"
    }
  end

  # A conditional, `begin`, `case` or sequence value drops the mark of the arm that carries one. Flip these when
  # #3760 is fixed (#3773 slice S2): each `L` becomes `h`, the third letter included only once #1177 is fixed too.
  describe "value forms (#3760)" do
    it_behaves_like "pinned rows", 3760, {
      paren_multi: "LbbLLbL LLLLLLL LbbLLbL",
      ternary: "LbbLLbL LLLLLLL LbbLLbL",
      if_value: "LbbLLbL LLLLLLL LbbLLbL",
      unless_value: "LbbLLbL LLLLLLL LbbLLbL",
      case_value: "LbbLLbL LLLLLLL LbbLLbL",
      case_in: "LbbLLbL LLLLLLL LbbLLbL",
      begin_value: "LbbLLbL LLLLLLL LbbLLbL",
      begin_rescue: "LbbLLbL LLLLLLL LbbLLbL",
      begin_ensure: "LbbLLbL LLLLLLL LbbLLbL",
      rescue_modifier: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # A tuple or hash-shape slot holds the value without its mark, and so does the read back out of it. Flip these
  # when #3767 is fixed (#3773 slice S2): each `L` becomes `h`.
  describe "container slots (#3767)" do
    it_behaves_like "pinned rows", 3767, {
      tuple_destructure: "LbbLLbL LLLLLLL LbbLLbL",
      tuple_index: "LbbLLbL LLLLLLL LbbLLbL",
      tuple_first: "LbbLLbL LLLLLLL LbbLLbL",
      tuple_local: "LbbLLbL LLLLLLL LbbLLbL",
      tuple_last: "LbbLLbL LLLLLLL LbbLLbL",
      hash_slot: "LbbLLbL LLLLLLL LbbLLbL",
      hash_fetch: "LbbLLbL LLLLLLL LbbLLbL",
      hash_dig: "LbbLLbL LLLLLLL LbbLLbL",
      hash_values: "LbbLLbL LLLLLLL LbbLLbL"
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

  # A user method's inferred return carries no mark, whether the value is returned or yielded back. Flip these
  # when #1177 is fixed (#3773 slice S7): each `L` becomes `h`.
  describe "method returns (#1177)" do
    it_behaves_like "pinned rows", 1177, {
      method_return: "LbbLLbL LLLLLLL LbbLLbL",
      return_keyword: "LbbLLbL LLLLLLL LbbLLbL",
      yield_value: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # A wrapper that returns its argument is typed under the caller's optimistic argument and hands it back unmarked.
  # Flip these when #3394 is fixed (#3773 slice S7): each `L` becomes `h`.
  describe "wrappers that return their argument (#3394)" do
    it_behaves_like "pinned rows", 3394, {
      parameter: "LbbLLbL LLLLLLL LbbLLbL",
      keyword_parameter: "LbbLLbL LLLLLLL LbbLLbL"
    }
  end

  # `a || b` resolves to the left operand's mark although a miss yields `b`. Flip this when #1299 is fixed (#3773
  # slice S8): each `o` becomes `p`.
  describe "the value fallback (#1299)" do
    it_behaves_like "pinned rows", 1299, { or_default: "obboobo oopoooo obboobo" }
  end

  # The spellings #3773 found that no earlier issue covers. Flip these when #3773 slice S2 lands: each `L` becomes
  # `h`, and under miss agreement (slice S8) the comparison rows keep their `p`. `class_body` and `module_body` reach
  # `v` through a constant, so they flip only once the constant store holds too (slice S11).
  describe "calls nil answers, value predicates, block and body values, loops and other containers (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      itself: "LbbLLbL LLLLLLL LbbLLbL",
      dup: "LbbLLbL LLLLLLL LbbLLbL",
      then_block: "LbbLLbL LbbLLbL bbbbbbb",
      then_it: "LbbLLbL LbbLLbL bbbbbbb",
      then_numbered: "LbbLLbL LbbLLbL bbbbbbb",
      tap: "LbbLLbL LbbLLbL LbbLLbL",
      block_return: "LbbLLbL LLLLLLL LbbLLbL",
      block_pass: "LbbLLbL LLLLLLL LbbLLbL",
      block_then: "LbbLLbL LLLLLLL LbbLLbL",
      next_value: "LbbLLbL LLLLLLL LbbLLbL",
      literal_comparison: "bbbpbbp LLppLLp bbbpbbp",
      to_s_comparison: "bbbpbbp LLppLLp bbbpbbp",
      argument_position: "bbbpbbp LLppLLp bbbpbbp",
      reopened_nil_class: "LLppLLp bbbbbbb bbbbbbb",
      while_break: "LbbLLbL LLLLLLL LbbLLbL",
      until_break: "LbbLLbL LLLLLLL LbbLLbL",
      singleton_class_body: "LbbLLbL LLLLLLL LbbLLbL",
      class_body: "LbbLLbL LLLLLLL LbbLLbL",
      module_body: "LbbLLbL LLLLLLL LbbLLbL",
      range_end: "LbbLLbL LLLLLLL LbbLLbL",
      struct_member: "LbbLLbL LLLLLLL LbbLLbL"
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
      expect(pins.values.filter_map(&:first).uniq).to contain_exactly(1177, 1299, 2922, 3394, 3760, 3767, 3773)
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
end
