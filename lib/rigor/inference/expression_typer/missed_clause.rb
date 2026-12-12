# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../certainty_gate"
require_relative "../error_info"
require_relative "../narrowing"
require_relative "../optimistic_origin"

module Rigor
  module Inference
    class ExpressionTyper
      # What the miss of a marked `case` subject does at a `when` clause (#3773 S3): `:yes` when the clause surely takes
      # it, `:no` when it surely does not, `:maybe` otherwise. The value-position `case` types the arm a miss can take
      # beside the arms its type can ({ExpressionTyper#type_of_case}). Every answer is read off the test alone.
      # Stateless: `typer` types a test, `scope` is the one the `case` is typed in.
      module MissedClause
        # The classes whose `===` is run on a constant test.
        TESTS = [*Narrowing::VALUE_EQUALITY_CLASSES, Range, Regexp].freeze
        # The literals no `nil`, `true` or `false` matches, whatever they hold.
        REFUSING_LITERALS = Set[
          Prism::InterpolatedRegularExpressionNode, Prism::InterpolatedStringNode, Prism::ArrayNode
        ].freeze
        RANGE_BOUNDS = Set[Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::StringNode].freeze
        private_constant :TESTS, :REFUSING_LITERALS, :RANGE_BOUNDS

        module_function

        # The miss is the subject's own miss answer where one is known (`v.nil?` answers `true`), and `nil` otherwise.
        # A boolean miss {OptimisticOrigin.miss_answer} cannot tell is in the subject's type already
        # (`ExpressionTyper#widen_optimistic_predicate_constant`).
        def certainty(subject, when_node, scope, typer)
          answer = OptimisticOrigin.miss_answer(subject, scope)
          answer = nil if answer.equal?(OptimisticOrigin::UNKNOWN_MISS)
          join(when_node.conditions.map { |test| test_certainty(answer, test, scope, typer) })
        end

        # The certainty of a clause from its tests' (`when a, b, c` ≡ `a === s || b === s || c === s`).
        def join(results)
          return :yes if results.include?(:yes)

          results.all?(:no) ? :no : :maybe
        end

        # What `test === answer` gives: `:maybe` for a test whose `===` is not one of these core ones, or that may
        # itself be a miss.
        def test_certainty(answer, test, scope, typer)
          return :no if refusing_literal?(test)

          class_name = Narrowing.lexical_class_name(test, scope)
          return class_certainty(answer, class_name, scope) if class_name && core_case_equality?(class_name, scope)

          type = typer.type_of(test)
          return :maybe unless type.is_a?(Type::Constant) && TESTS.any? { |klass| type.value.is_a?(klass) }
          return :maybe if CertaintyGate.doubtful?(test, scope, declines_on: :any_doubt)

          type.value === answer ? :yes : :no # rubocop:disable Style/CaseEquality
        end

        # One of {REFUSING_LITERALS}, or a range with one bound that is a number or a String, whatever the other is.
        def refusing_literal?(test)
          test = test.body.body.first while test.is_a?(Prism::ParenthesesNode) && test.body&.body&.size == 1
          return true if REFUSING_LITERALS.include?(test.class)

          test.is_a?(Prism::RangeNode) && [test.left, test.right].any? { RANGE_BOUNDS.include?(it.class) }
        end

        def class_certainty(answer, class_name, scope)
          Narrowing.class_pattern_certainty(Type::Combinator.constant_of(answer), class_name,
                                            environment: scope.environment, scope: scope)
        end

        # Whether `class_name` is a core class or module the project gives no `===` of its own.
        def core_case_equality?(class_name, scope)
          loader = scope.environment.rbs_loader
          !loader.nil? && loader.core_class?(class_name) && !ErrorInfo.own_case_equality?(class_name, scope)
        end
        private_class_method :test_certainty, :refusing_literal?, :class_certainty, :core_case_equality?
      end
    end
  end
end
