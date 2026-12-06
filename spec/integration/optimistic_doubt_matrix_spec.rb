# frozen_string_literal: true

require "spec_helper"
require "rigor/source/node_children"
require_relative "../support/optimistic_doubt_matrix"

# Issue #3773 S1 — the carrier × form × consumer matrix for the optimistic-read mark (ADR-101), pinned at today's
# answers. docs/internal-spec/inference-engine.md § "This exclusion binds every reader of the judgment" states the
# rule the matrix measures: a marked value typed `T` stands for `T | nil`.
#
# A pin is three words, one per carrier (nominal, constant, union: spec/support/optimistic_doubt_matrix.rb), and
# each word has a letter per consumer, in this order:
#
#   if_elision  or_operand  case_when  nil_fold  truthy_rule  dead_clause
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
      direct: "hbbhbh hhLhhh hbbhbh",
      copy: "hbbhbh hhLhhh hbbhbh",
      chain_assign: "hbbhbh hhLhhh hbbhbh",
      paren: "hbbhbh hhLhhh hbbhbh",
      multi_literal: "hbbhbh hhLhhh hbbhbh",
      splat: "bbbbbb bbbbbb bbbbbb",
      nested_target: "hbbhbh hhLhhh hbbhbh",
      operator_write: "pbbpbp pppppp pbbpbp",
      ivar: "hbbhbh hhLhhh hbbhbh",
      ivar_other_method: "bbbbbb bbbbbb bbbbbb",
      class_variable: "bbbbbb bbbbbb bbbbbb",
      index_write: "bbbbbb bbbbbb bbbbbb",
      attribute_write: "bbbbbb bbbbbb bbbbbb",
      attribute_or_write: "bbbbbb bbbbbb bbbbbb",
      push: "bbbbbb bbbbbb bbbbbb",
      hash_store: "bbbbbb bbbbbb bbbbbb",
      modifier_if: "hbbhbh hhLhhh hbbhbh",
      and_value: "hbbhbh hhLhhh hbbhbh",
      or_nil: "bbbbbb hhhhhh bbbbbb",
      for_index: "bbbbbb bbbbbb bbbbbb",
      capture_pattern: "bbbbbb bbbbbb bbbbbb",
      array_conversion: "bbbbbb bbLbbb bbbbbb",
      interpolated_string: "pbbpbp pbbpbb pbbpbp",
      interpolated_symbol: "pbbpbb pbbpbb pbbpbb",
      interpolated_regexp: "pbbpbb pbbpbb pbbpbb",
      safe_navigation: "hbbhbh hhLhhh hbbhbh",
      block_parameter: "bbbbbb bbbbbb bbbbbb",
      block_destructure: "bbbbbb bbbbbb bbbbbb",
      element_call: "pbbpbp pppppp pbbpbp",
      nil_predicate: "hhopho hhopho hhopho",
      negation: "bbbpbo bbbpbo bbbpbo",
      nil_comparison: "bbbpbo hhopho bbbpbo",
      class_predicate: "bbbpbp bbbpbp bbbpbp",
      pattern_predicate: "bbbpbp bbbpbp bbbpbp",
      defined: "bbbbbb bbbbbb bbbbbb",
      narrow_respond_to: "hbbhbh hhLhhh hbbhbh",
      forwarding_super: "bbbbbb bbbbbb bbbbbb",
      super_call: "bbbbbb bbbbbb bbbbbb",
      lambda_call: "bbbbbb bbbbbb bbbbbb",
      lambda_literal: "pbbpbb pbbpbb pbbpbb",
      nested_def: "pppppp pppppp pppppp"
    }
  end

  # A conditional, `begin`, `case` or sequence value drops the mark of the arm that carries one. Flip these when
  # #3760 is fixed (#3773 slice S2): each `L` becomes `h`, the third letter included only once #1177 is fixed too.
  describe "value forms (#3760)" do
    it_behaves_like "pinned rows", 3760, {
      paren_multi: "LbbLbL LLLLLL LbbLbL",
      ternary: "LbbLbL LLLLLL LbbLbL",
      if_value: "LbbLbL LLLLLL LbbLbL",
      unless_value: "LbbLbL LLLLLL LbbLbL",
      case_value: "LbbLbL LLLLLL LbbLbL",
      case_in: "LbbLbL LLLLLL LbbLbL",
      begin_value: "LbbLbL LLLLLL LbbLbL",
      begin_rescue: "LbbLbL LLLLLL LbbLbL",
      begin_ensure: "LbbLbL LLLLLL LbbLbL",
      rescue_modifier: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # A tuple or hash-shape slot holds the value without its mark, and so does the read back out of it. Flip these
  # when #3767 is fixed (#3773 slice S2): each `L` becomes `h`.
  describe "container slots (#3767)" do
    it_behaves_like "pinned rows", 3767, {
      tuple_destructure: "LbbLbL LLLLLL LbbLbL",
      tuple_index: "LbbLbL LLLLLL LbbLbL",
      tuple_first: "LbbLbL LLLLLL LbbLbL",
      tuple_local: "LbbLbL LLLLLL LbbLbL",
      tuple_last: "LbbLbL LLLLLL LbbLbL",
      hash_slot: "LbbLbL LLLLLL LbbLbL",
      hash_fetch: "LbbLbL LLLLLL LbbLbL",
      hash_dig: "LbbLbL LLLLLL LbbLbL",
      hash_values: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # A compound write and a pattern binding rebind through `Scope#with_local` and stamp no mark. Flip these when
  # #2922 is fixed (#3773 slice S6): each `L` becomes `h`.
  describe "compound writes and pattern bindings (#2922)" do
    it_behaves_like "pinned rows", 2922, {
      or_write: "LbbLbL LLLLLL LbbLbL",
      and_write: "LbbLbL LLLLLL LbbLbL",
      ivar_or_write: "LbbLbL LLLLLL LbbLbL",
      global_or_write: "LbbLbL LLLLLL LbbLbL",
      index_or_write: "LbbLbL LLLLLL LbbLbL",
      hash_pattern: "LbbLbL LLLLLL LbbLbL",
      array_pattern: "LbbLbL LLLLLL LbbLbL",
      find_pattern: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # A user method's inferred return carries no mark, whether the value is returned or yielded back. Flip these
  # when #1177 is fixed (#3773 slice S7): each `L` becomes `h`.
  describe "method returns (#1177)" do
    it_behaves_like "pinned rows", 1177, {
      method_return: "LbbLbL LLLLLL LbbLbL",
      return_keyword: "LbbLbL LLLLLL LbbLbL",
      yield_value: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # A wrapper that returns its argument is typed under the caller's optimistic argument and hands it back unmarked.
  # Flip these when #3394 is fixed (#3773 slice S7): each `L` becomes `h`.
  describe "wrappers that return their argument (#3394)" do
    it_behaves_like "pinned rows", 3394, {
      parameter: "LbbLbL LLLLLL LbbLbL",
      keyword_parameter: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # `a || b` resolves to the left operand's mark although a miss yields `b`. Flip this when #1299 is fixed (#3773
  # slice S8): each `o` becomes `p`.
  describe "the value fallback (#1299)" do
    it_behaves_like "pinned rows", 1299, { or_default: "obbobo oopooo obbobo" }
  end

  # The spellings #3773 found that no earlier issue covers. Flip these when #3773 slice S2 lands: each `L` becomes
  # `h`, and under miss agreement (slice S8) the comparison rows keep their `p`.
  describe "calls nil answers, value predicates, loops and other containers (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      itself: "LbbLbL LLLLLL LbbLbL",
      dup: "LbbLbL LLLLLL LbbLbL",
      then_block: "LbbLbL LbbLbL bbbbbb",
      then_it: "LbbLbL LbbLbL bbbbbb",
      then_numbered: "LbbLbL LbbLbL bbbbbb",
      tap: "LbbLbL LbbLbL LbbLbL",
      block_return: "LbbLbL LLLLLL LbbLbL",
      block_pass: "LbbLbL LLLLLL LbbLbL",
      literal_comparison: "bbbpbp LLppLp bbbpbp",
      to_s_comparison: "bbbpbp LLppLp bbbpbp",
      argument_position: "bbbpbp LLppLp bbbpbp",
      reopened_nil_class: "LLppLp bbbbbb bbbbbb",
      while_break: "LbbLbL LLLLLL LbbLbL",
      until_break: "LbbLbL LLLLLL LbbLbL",
      singleton_class_body: "LbbLbL LLLLLL LbbLbL",
      range_end: "LbbLbL LLLLLL LbbLbL",
      struct_member: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # A narrowing rebinds through `Scope#with_local`, which drops the mark on both edges; `respond_to?` narrows
  # nothing and is the control in the first group. Flip these when #3773 slice S5 lands: each `L` becomes `h`.
  describe "narrowing a marked binding (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      narrow_class: "LbbLbL LLLLLL LbbLbL",
      narrow_case: "LbbLbL LLLLLL LbbLbL",
      narrow_equality: "LbbLbL LLLLLL LbbLbL",
      narrow_then_copy: "LbbLbL LLLLLL LbbLbL"
    }
  end

  # A global or a constant holds the value without its mark. #3773 names no slice for these stores yet. Flip these
  # when #3773 is fixed: each `L` becomes `h`.
  describe "global and constant stores (#3773)" do
    it_behaves_like "pinned rows", 3773, {
      global: "LbbLbL LLLLLL LbbLbL",
      constant: "LbbLbL LLLLLL LbbLbL",
      constant_path: "LbbLbL LLLLLL LbbLbL"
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
    let(:covered) { OptimisticDoubtMatrix::FORMS.flat_map(&:covers).uniq }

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
