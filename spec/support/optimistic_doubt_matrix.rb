# frozen_string_literal: true

require "prism"
require "tmpdir"
require "rigor/source/prism_node_classes"
require_relative "optimistic_doubt_forms"
require_relative "ruby_run"

# Issue #3773 S1 — the carrier × form × consumer matrix behind spec/integration/optimistic_doubt_matrix_spec.rb,
# included into its example group (which also includes RunnerHelpers for `analyze`).
#
# A *carrier* is a read whose nil-freeness is a bet (docs/internal-spec/inference-engine.md § "That deferred-to
# answer is nil-free for a lookup that can miss"). A *form* is a way the carrier's value reaches a local `v`: a
# binding, a value form, a container slot, a call, a store. A *consumer* is a certainty judgment over `v`. One
# program per carrier holds a method per (form, consumer); each method returns `:hit` or `:miss`, and the consumer
# is written so that the engine's judgment says which of the two it admits.
#
# Each program runs three ways:
#
# - under the engine with the optimistic carrier (the cell's answer);
# - under the engine with a *control* of the same type whose nil-freeness is declared (what the consumer concludes
#   from proof, so a silent cell is told apart from a consumer that cannot conclude through the form at all);
# - under CRuby with the optimistic carrier on a real miss (the witness: what the method answers when the lookup
#   finds nothing).
#
# The cell is computed from the three (see {.state}), then compared with the pinned letter.
module OptimisticDoubtMatrix
  # The declared half: every reader's return type. The bodies below make each lookup miss under CRuby.
  SIG = <<~RBS
    class DoubtSource
      def strings: () -> Array[String]
      def ones: () -> Hash[Symbol, 1]
      def mixed: () -> Hash[Symbol, Integer | String]
      def key: () -> Symbol
      def string: () -> String
      def one: () -> 1
      def either: () -> (Integer | String)
      def maybe: () -> String?
    end
    class Object
      def present?: () -> bool
    end
    class NilClass
      def present?: () -> false
    end
    class String
      def present?: () -> true
    end
    class Integer
      def present?: () -> true
    end
  RBS

  SOURCE = <<~RUBY
    require "rigor/testing"
    class DoubtSource
      def strings = []
      def ones = {}
      def mixed = {}
      def key = :absent
      def string = "s"
      def one = 1
      def either = 1
      def maybe = "m"
    end
  RUBY

  ENGINE_CONFIG = { "bundler" => { "auto_detect" => false }, "rbs_collection" => { "auto_detect" => false } }.freeze

  # `optimistic` is the carrier and `control` the proof of the same type. `klass` is what `when` covers the type
  # with, `literal` a value of the type and `member` a class a narrowing
  # tests for: one the type holds where it holds several, so the narrowing removes it, and otherwise one it excludes.
  Carrier = Data.define(:name, :optimistic, :control, :klass, :literal, :member)

  CARRIERS = [
    Carrier.new(name: :nominal, optimistic: "DoubtSource.new.strings.first", control: "DoubtSource.new.string",
                klass: "String", literal: '"s"', member: "Symbol"),
    Carrier.new(name: :constant, optimistic: "DoubtSource.new.ones[DoubtSource.new.key]",
                control: "DoubtSource.new.one", klass: "Integer", literal: "1", member: "Symbol"),
    Carrier.new(name: :union, optimistic: "DoubtSource.new.mixed[DoubtSource.new.key]",
                control: "DoubtSource.new.either", klass: "Integer, String", literal: "1",
                member: "String")
  ].freeze

  # A consumer reads `v` and answers `:hit` or `:miss`. `kind` says where the engine's judgment is read: the type a
  # `Rigor.dump_type` reports, or a rule's diagnostic on the consumer's lines.
  Consumer = Data.define(:name, :code, :kind, :rule)

  CONSUMERS = [
    # The `if` / ternary branch elision (ADR-101).
    Consumer.new(name: :if_elision, code: "Rigor.dump_type(v ? :hit : :miss)", kind: :arms, rule: nil),
    # The `||` right operand (`StatementEvaluator#dead_operand_side`).
    Consumer.new(name: :or_operand, code: "Rigor.dump_type(v || :miss) == :miss ? :miss : :hit", kind: :or,
                 rule: nil),
    # A value-position `case`/`when` (`ExpressionTyper#case_when_branch_certainty`).
    Consumer.new(name: :case_when, code: "Rigor.dump_type(case v when nil then :miss else :hit end)", kind: :arms,
                 rule: nil),
    # The predicate fold standing as the predicate's own type.
    Consumer.new(name: :nil_fold, code: "Rigor.dump_type(v.nil?) ? :miss : :hit", kind: :nil, rule: nil),
    # An arm in predicate position whose type settles it (`Narrowing`'s `settled_edges`, #1017): with the arm's
    # falsey edge dropped, the `else` is reached through a `nil` selector only.
    Consumer.new(name: :arm_edge, kind: :arms, rule: nil,
                 code: "c = DoubtSource.new.maybe\n" \
                       "if (c ? v : false) then :hit else Rigor.dump_type(c ? :miss : :hit) end"),
    Consumer.new(name: :truthy_rule, code: "return :miss unless v\n:hit", kind: :rule,
                 rule: "flow.always-truthy-condition"),
    Consumer.new(name: :dead_clause, code: "case v\nwhen %<klass>s then :hit\nelse :miss\nend", kind: :rule,
                 rule: "flow.unreachable-clause")
  ].freeze

  Form = OptimisticDoubtForms::Form
  HELPERS = OptimisticDoubtForms::HELPERS
  FORMS = OptimisticDoubtForms::FORMS
  UNCOVERED = OptimisticDoubtForms::UNCOVERED

  # #3773 S2 — the forms whose value is the carrier's own, or holds it where a miss leaves `nil`: each must admit at
  # least what the bare read admits (the metamorphic example in the matrix spec).
  IDENTITY_FORMS = %i[
    copy chain_assign write_value paren paren_multi begin_value begin_ensure and_value safe_navigation itself dup
    then_block then_it then_numbered tap tuple_index tuple_first tuple_local tuple_last hash_slot hash_fetch hash_dig
    hash_values struct_member range_end block_return block_then next_value while_break until_break parameter
    keyword_parameter yield_value
  ].freeze

  # The identity forms whose value a reader that types the program sees as computed from the carrier, not a copy of
  # it: such a reader keeps the type's verdict there until #3773 slice S8 (docs/internal-spec/inference-engine.md
  # § "Typing readers and reporting readers"), so the metamorphic gate holds them to the bare read in the rule
  # columns only.
  COMPUTED_IDENTITY_FORMS = (IDENTITY_FORMS - %i[
    copy chain_assign write_value paren paren_multi begin_value and_value safe_navigation
  ]).freeze
  TYPING_CONSUMERS = %i[if_elision or_operand case_when nil_fold arm_edge].freeze

  # What reads or carries the mark and no cell of the matrix senses, with where it is held instead.
  NOT_SENSED = {
    "OptimisticOrigin.resolve_or_write" =>
      "`v = (w ||= c)` leaks through the binding (#2922), so the arm shows only in condition position: " \
      "spec/rigor/inference/optimistic_origin_spec.rb",
    "CheckRules::InferredParamGuard#predicate_certainty" =>
      "needs the `parameter_inference:` gate and a call-site seed: spec/rigor/analysis/" \
      "parameter_inference_check_walk_spec.rb",
    "DefReturnTyper.lookup_mark?" => "read by `rigor sig-gen` only: spec/rigor/inference/def_return_typer_spec.rb",
    "OptimisticOrigin::PLUGIN_NIL_FREE" =>
      "needs a plugin's `dynamic_return`: spec/rigor/inference/optimistic_origin_spec.rb"
  }.freeze

  module_function

  def carrier(name) = CARRIERS.find { |carrier| carrier.name == name } || raise(KeyError, name.to_s)
  def memo = (@memo ||= {})

  # A class only one Prism major defines is listed for both and dropped here on the other; any other unknown name
  # raises in {.node_class}.
  def uncovered_classes
    names = UNCOVERED.flat_map { |_, listed| listed.is_a?(Hash) ? listed.keys : listed }
    Rigor::Source::PrismNodeClasses.loaded(names.map { |short| :"#{short}Node" }).map { |name| Prism.const_get(name) }
  end

  def node_class(short) = Prism.const_get(:"#{short}Node")

  def substitutions(carrier, variant)
    { c: variant == :control ? carrier.control : carrier.optimistic, d: carrier.control, klass: carrier.klass,
      klass_pattern: carrier.klass.gsub(", ", " | "), klass_one: carrier.klass.split(", ").first,
      literal: carrier.literal, member: carrier.member }
  end

  def form_code(form, carrier, variant) = format(form.code, substitutions(carrier, variant))

  def helper_code(key, carrier, variant) = format(HELPERS.fetch(key), substitutions(carrier, variant))

  # `[source, { [form, consumer] => first_line..last_line }]`: the program for one carrier and variant, and the lines
  # each cell's consumer occupies.
  def program(carrier, variant)
    memo[[:program, carrier.name, variant]] ||= begin
      text = +SOURCE
      FORMS.filter_map(&:helper).uniq.each { |key| text << helper_code(key, carrier, variant) }
      lines = FORMS.product(CONSUMERS).to_h do |form, consumer|
        [[form.name, consumer.name], append_cell(text, form, consumer, carrier, variant)]
      end
      [text.freeze, lines.freeze]
    end
  end

  # Appends one cell's method to `text` and answers the lines its consumer occupies.
  def append_cell(text, form, consumer, carrier, variant)
    text << "def cell_#{form.name}_#{consumer.name}(k)\n#{form_code(form, carrier, variant)}\n"
    first = text.count("\n") + 1
    text << format(consumer.code, klass: carrier.klass) << "\nend\n"
    first..(text.count("\n") - 1)
  end

  # Runs every cell of the optimistic program under CRuby, where each lookup misses: `{ [form, consumer] =>
  # "hit" | "miss" | "other" | "raises" }`. The driver is a second file, so the engine never sees a call site.
  def witness(carrier)
    memo[[:witness, carrier.name]] ||= Dir.mktmpdir("rigor-doubt-matrix-") do |dir|
      File.write(File.join(dir, "program.rb"), program(carrier, :optimistic).first)
      File.write(File.join(dir, "driver.rb"), driver)
      out, err, status = RubyRun.capture("-W0", "-I", File.expand_path("../../lib", __dir__), "-e",
                                         "load ARGV[0]; load ARGV[1]", File.join(dir, "program.rb"),
                                         File.join(dir, "driver.rb"))
      raise "the witness failed: #{err}" unless status.success? && out.include?("DOUBT_DONE")

      out.lines.grep(/\ADOUBT /).to_h do |line|
        _, form, consumer, answer = line.split
        [[form.to_sym, consumer.to_sym], answer]
      end
    end
  end

  def driver
    calls = FORMS.flat_map do |form|
      CONSUMERS.map do |consumer|
        "doubt_cell(#{form.name.inspect}, #{consumer.name.inspect}) { cell_#{form.name}_#{consumer.name}(true) }\n"
      end
    end
    <<~RUBY
      def doubt_cell(form, consumer)
        answer = begin
          yield.to_s
        rescue StandardError
          "raises"
        end
        puts "DOUBT \#{form} \#{consumer} \#{answer}"
      end
      #{calls.join}puts "DOUBT_DONE"
    RUBY
  end

  # The outcomes (`"hit"`, `"miss"`) the engine's judgment admits for a cell, read off `diagnostics`.
  def admitted(consumer, lines, diagnostics)
    here = diagnostics.select { |diagnostic| lines.cover?(diagnostic.line) }
    return admitted_by_rule(consumer, here) if consumer.kind == :rule

    dump = here.find { |diagnostic| diagnostic.qualified_rule == "dump.type" }
    raise "no dump on lines #{lines}" if dump.nil?

    admitted_by_type(consumer, dump.message.delete_prefix("dump_type: "))
  end

  def admitted_by_type(consumer, type)
    case consumer.kind
    when :arms then %w[hit miss].select { |arm| type.include?(":#{arm}") }
    when :or then [type == ":miss" ? nil : "hit", type.include?(":miss") ? "miss" : nil].compact
    else [type == "true" ? nil : "hit", type == "false" ? nil : "miss"].compact
    end
  end

  # A reported always-truthy condition, or an unreachable `else`, says the method never answers `:miss`; an
  # always-falsey condition or an unreachable `when` says it never answers `:hit`.
  def admitted_by_rule(consumer, here)
    fired = here.find { |diagnostic| diagnostic.qualified_rule == consumer.rule }
    return %w[hit miss] if fired.nil?

    fired.message.match?(/always truthy|`else'/) ? %w[hit] : %w[miss]
  end

  # The cell's state, as one letter:
  #
  # - `b` (blind): the consumer concludes nothing from the control either, so the cell says nothing.
  # - `h` (held): the consumer concludes from the control and declines on the carrier, and the miss answers what
  #   the conclusion rules out. The decline is the mark at work.
  # - `o` (over-declined): it declines on the carrier, yet the miss answers as the conclusion says (or raises):
  #   precision given up.
  # - `p` (proof): it concludes on the carrier and the miss agrees (or raises): the conclusion is true.
  # - `L` (leak): it concludes on the carrier what the miss refutes: a false statement about a correct program.
  def state(optimistic, control, miss)
    return "b" unless control.size == 1

    agrees = %w[raises other].include?(miss) || optimistic.include?(miss)
    if optimistic.size == 1
      agrees ? "p" : "L"
    else
      control.include?(miss) || %w[raises other].include?(miss) ? "o" : "h"
    end
  end
end

# The engine runs, for an example group that includes RunnerHelpers. Memoised per process: the per-form examples
# and the table checks read the same answers.
module OptimisticDoubtMatrix
  module Runs
    def diagnostics(carrier, variant)
      OptimisticDoubtMatrix.memo[[:engine, carrier.name, variant]] ||=
        analyze(OptimisticDoubtMatrix.program(carrier, variant).first,
                sig: { "doubt_source.rbs" => SIG }, config: ENGINE_CONFIG).diagnostics
    end

    # What the engine admits for one cell of `variant`'s program.
    def admitted(carrier, variant, form, consumer)
      lines = OptimisticDoubtMatrix.program(carrier, variant).last.fetch([form.name, consumer.name])
      OptimisticDoubtMatrix.admitted(consumer, lines, diagnostics(carrier, variant))
    end

    # One carrier's row for `form`: a letter per consumer, in CONSUMERS' order.
    def row(form, carrier)
      CONSUMERS.map do |consumer|
        OptimisticDoubtMatrix.state(admitted(carrier, :optimistic, form, consumer),
                                    admitted(carrier, :control, form, consumer),
                                    OptimisticDoubtMatrix.witness(carrier).fetch([form.name, consumer.name]))
      end.join
    end

    # The form's cells as the pins spell them: a row per carrier, in CARRIERS' order.
    def cells(form) = CARRIERS.map { |carrier| row(form, carrier) }.join(" ")
  end
end
