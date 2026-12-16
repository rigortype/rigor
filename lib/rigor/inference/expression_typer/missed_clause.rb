# frozen_string_literal: true

require "prism"

require_relative "../../source/constant_path"
require_relative "../../type"
require_relative "../certainty_gate"
require_relative "../error_info"
require_relative "../narrowing"
require_relative "../optimistic_origin"
require_relative "writes"

module Rigor
  module Inference
    class ExpressionTyper
      # The arm the miss of a marked `case` subject surely takes (#3773 S3). The value-position `case` types it beside
      # the arms the subject's type can take ({ExpressionTyper#type_of_case}), and row L2 drops the subject's doubt only
      # where there is one ({OptimisticOrigin.resolve_case}). Both read it off the tests alone, so they agree.
      #
      # A test is decided when Ruby's own `===` answers it: a literal, a constant of the analysed file that holds one,
      # or a core class or module read from its signature. Any other test ends the reading with no arm, and the `case`
      # keeps the verdict of its type. Carrying the miss past such a test typed arms no run takes and reported on
      # correct programs (#3988).
      module MissedClause
        # The literals a miss may match, each the one object it names.
        SINGLETONS = { Prism::NilNode => nil, Prism::TrueNode => true, Prism::FalseNode => false }.freeze
        # The literals no `nil`, `true` or `false` matches, whatever they hold.
        REFUSING_LITERALS = Set[
          Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::SymbolNode,
          Prism::StringNode, Prism::InterpolatedStringNode, Prism::RegularExpressionNode,
          Prism::InterpolatedRegularExpressionNode, Prism::ArrayNode
        ].freeze
        # A range with one of these for a bound refuses them too, whatever its other bound is.
        RANGE_BOUNDS = Set[Prism::IntegerNode, Prism::FloatNode, Prism::StringNode].freeze
        CONSTANTS = Set[Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        # The classes whose `===` is run on the value a constant of the file holds.
        VALUES = [*Narrowing::VALUE_EQUALITY_CLASSES, Range, Regexp].freeze
        private_constant :SINGLETONS, :REFUSING_LITERALS, :RANGE_BOUNDS, :CONSTANTS, :VALUES

        module_function

        # The `when` or `else` node a miss of `node`'s subject surely takes, or nil: an undecided test comes first, or
        # no clause matches and there is no `else`. The miss is the subject's own miss answer where one is known
        # (`v.nil?` answers `true`), and `nil` otherwise. A boolean miss {OptimisticOrigin.miss_answer} cannot tell is
        # in the subject's type already (`ExpressionTyper#widen_optimistic_predicate_constant`).
        def arm(node, scope)
          answer = OptimisticOrigin.miss_answer(node.predicate, scope)
          answer = nil if answer.equal?(OptimisticOrigin::UNKNOWN_MISS)
          node.conditions.each do |clause|
            case join(clause.conditions.map { |test| test_certainty(answer, test, scope) })
            when :yes then return clause
            when :maybe then return nil
            end
          end
          node.else_clause
        end

        # The certainty of a clause from its tests' (`when a, b, c` ≡ `a === s || b === s || c === s`).
        def join(results)
          return :yes if results.include?(:yes)

          results.all?(:no) ? :no : :maybe
        end

        # What `test === answer` gives, `:maybe` for an undecided test.
        def test_certainty(answer, test, scope)
          test = test.body.body.first while test.is_a?(Prism::ParenthesesNode) && test.body&.body&.size == 1
          return :no if refusing_literal?(test)
          return SINGLETONS[test.class] == answer ? :yes : :no if SINGLETONS.key?(test.class)

          return :maybe unless CONSTANTS.include?(test.class)

          constant_certainty(answer, test, scope)
        end

        def refusing_literal?(test)
          return true if REFUSING_LITERALS.include?(test.class)

          test.is_a?(Prism::RangeNode) && [test.left, test.right].any? { RANGE_BOUNDS.include?(it.class) }
        end

        # A constant, read through the typer: its ladder walks the ancestors too, so a project class that shadows a core
        # name is seen, and it files the ADR-46 edges of what it reads.
        def constant_certainty(answer, test, scope)
          type = scope.type_of(test)
          case type
          when Type::Singleton then class_certainty(answer, type.class_name, scope)
          when Type::Constant then value_certainty(answer, type.value, test, scope)
          else :maybe
          end
        end

        # A core module is never a sure miss: the project may mix it into `NilClass` or an ancestor of it, which the
        # signatures do not show. A class cannot be mixed in.
        def class_certainty(answer, class_name, scope)
          environment = scope.environment
          return :maybe unless environment.rbs_loader&.core_class?(class_name)
          return :maybe if ErrorInfo.own_case_equality?(class_name, scope)

          certainty = Narrowing.class_pattern_certainty(Type::Combinator.constant_of(answer), class_name,
                                                        environment: environment, scope: scope)
          certainty == :no && environment.rbs_module?(class_name) ? :maybe : certainty
        end

        def value_certainty(answer, value, test, scope)
          return :maybe unless VALUES.any? { |klass| value.is_a?(klass) } && file_constant?(test, scope)

          value === answer ? :yes : :no # rubocop:disable Style/CaseEquality
        end

        # Whether the analysed file assigns the constant `test` names. A signature's literal is a claim about a value
        # another file may hold otherwise, and `Scope#published_constant?` (which files the ADR-46 edge) is true of one
        # that another file assigns.
        def file_constant?(test, scope)
          name = Source::ConstantPath.qualified_name_or_nil(test)
          return false if scope.published_constant?(name, rooted: Source::ConstantPath.rooted?(test))

          Writes.in_source_types(name, scope).any?
        end
        private_class_method :test_certainty, :refusing_literal?, :constant_certainty, :class_certainty,
                             :value_certainty, :file_constant?
      end
    end
  end
end
