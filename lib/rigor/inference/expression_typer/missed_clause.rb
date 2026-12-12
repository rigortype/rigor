# frozen_string_literal: true

require "prism"

require_relative "../../reflection"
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
        # The owners of the `===` every class object, or every module's instance, answers without one of its own.
        UNIVERSAL_OWNERS = Set["Module", "Object", "Kernel", "BasicObject"].freeze
        private_constant :TESTS, :REFUSING_LITERALS, :RANGE_BOUNDS, :UNIVERSAL_OWNERS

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

        # What `test === answer` gives: `:maybe` for a test whose `===` Rigor cannot read, or that may itself be a miss.
        def test_certainty(answer, test, scope, typer)
          return :no if refusing_literal?(test)

          class_name = Narrowing.lexical_class_name(test, scope)
          return class_certainty(answer, class_name, scope) if class_name && known_class?(class_name, scope)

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

        # Whether the object a miss answers is an instance of `class_name`, where the class's `===` asks that.
        def class_certainty(answer, class_name, scope)
          return :maybe unless module_case_equality?(class_name, scope)

          certainty = Narrowing.class_pattern_certainty(Type::Combinator.constant_of(answer), class_name,
                                                        environment: scope.environment, scope: scope)
          return certainty if certainty == :yes

          mixed_in?(answer.class.name, class_name, scope) ? :maybe : :no
        end

        # Whether the project may mix `class_name` into a class `owner` inherits from: an environment orders the
        # signatures alone, so it does not see `class Object; include Plain; end`.
        def mixed_in?(owner, class_name, scope)
          [owner, "Object", "Kernel", "BasicObject"].any? do |ancestor|
            chain = Scope::ResolutionChain.for(scope, ancestor, :instance, :methods)
            chain.unnamed_mixin? || chain.entries.any? { |entry| entry_names(entry).include?(class_name) }
          end
        end

        def entry_names(entry) = entry.external? ? Array(entry.candidates) : [entry.name]

        # A class or module the project or a signature declares; a name Rigor made up to load a signature is neither.
        def known_class?(class_name, scope)
          return true if Reflection.discovered_class?(class_name, scope: scope)

          loader = scope.environment.rbs_loader
          !loader.nil? && loader.class_known?(class_name) && !loader.synthesized_type_names.include?(class_name)
        end

        # Whether `class_name === x` runs `Module#===`, as far as Rigor reads: no `===` on the class object, one of its
        # ancestors or a module it extends, in source or in a signature, and not a class a plugin answers for.
        def module_case_equality?(class_name, scope)
          return false if plugin_class?(class_name, scope) || ErrorInfo.own_case_equality?(class_name, scope)
          return false if scope.discovered_method_through_ancestors?(class_name, :===, :singleton)

          chain = Scope::ResolutionChain.for(scope, class_name, :singleton, :methods)
          return false if chain.unnamed_mixin?

          chain.entries.none? do |entry|
            on_class_object = entry.external? ? entry.superclass_edge : entry.side == :singleton
            kind = on_class_object ? :singleton : :instance
            entry_names(entry).any? { |name| declares_case_equality?(name, kind, scope) }
          end
        end

        # Whether a signature gives `name` an `===` other than the one every class object has.
        def declares_case_equality?(name, kind, scope)
          definition = if kind == :singleton then Reflection.singleton_method_definition(name, :===, scope: scope)
                       else Reflection.instance_method_definition(name, :===, scope: scope)
                       end
          owner = definition&.defined_in
          !owner.nil? && !UNIVERSAL_OWNERS.include?(owner.to_s.delete_prefix("::"))
        end

        def plugin_class?(class_name, scope)
          registry = scope.environment.plugin_registry
          return false if registry.nil?

          registry.open_receiver?(class_name) ||
            registry.contribution_index.owns_receiver?(class_name, scope.environment)
        end
        private_class_method :test_certainty, :refusing_literal?, :class_certainty, :mixed_in?, :entry_names,
                             :known_class?, :module_case_equality?, :declares_case_equality?, :plugin_class?
      end
    end
  end
end
