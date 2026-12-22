# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../source/node_walker"
require_relative "../../source/reflective_call"
require_relative "../../reflection/definition_answer"
require_relative "../../reflection/local_binding"
require_relative "../../source/project_parse"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S4 (issue #3564) — where the value of a typed receiver comes from, and whether its type may name a class
      # Ruby does not dispatch on. The typer types a method call from the static class's `def` (`make.label` reads
      # `Factory#make`'s `Item`, where `SubFactory#make` builds an `Other`), a block parameter from the signature of
      # the method that yields, and an instance variable from the writes the class's own file shows, so a receiver
      # is opaque ({#opaque?}) when one of its values comes from
      #
      # - a method call, but an exact `Foo.new` ({#exact_new?}); `super`, `yield` and a backtick string are calls;
      # - a block or lambda parameter, a multiple-assignment, `for`, `rescue =>` or pattern target, an operator
      #   write;
      # - a global or class variable, a constant that holds no class;
      # - an instance variable the project may write out of the typer's sight
      #   ({Reflection::DefinitionAnswer::Overrides.ivar_written_below?}), one an instance-variable read outside an
      #   instance `def` holds, or one a project file widens ({#ivar_widened?});
      # - a local that its scope reads reflectively or widens ({#widened?}).
      #
      # It reads through the syntax that passes a value on: parentheses, `begin` and its `rescue` and `else`
      # bodies, a rescue modifier, `if`, `unless` and the ternary, `&&` and `||`, and a local write's value.
      class ReceiverSource
        Answer = Reflection::DefinitionAnswer
        LocalBinding = Reflection::LocalBinding
        private_constant :Answer, :LocalBinding

        # The values whose class the typer names exactly: literals, `self` and `nil`.
        CLEAR = [
          Prism::SelfNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::IntegerNode, Prism::FloatNode,
          Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode, Prism::InterpolatedStringNode,
          Prism::SymbolNode, Prism::InterpolatedSymbolNode, Prism::RegularExpressionNode,
          Prism::InterpolatedRegularExpressionNode, Prism::ArrayNode, Prism::HashNode, Prism::RangeNode,
          Prism::LambdaNode, Prism::SourceFileNode, Prism::SourceLineNode, Prism::SourceEncodingNode
        ].freeze
        CONSTANTS = [Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        # Where `Foo.new` reaches `Class#new`: no project definer of a singleton `new` on `Foo`'s class object.
        UNANSWERED = %i[no_definer rbs_site_unavailable].freeze
        # The calls on a local that give it methods its type does not show: a module mixed into its singleton class
        # (or, for a class object, into the class), a singleton method, a body run with the local as `self`.
        WIDENING_CALLS = %i[extend include prepend define_singleton_method singleton_class instance_eval
                            instance_exec].to_set.freeze
        # The calls that widen the object passed to them: `Loud.extend_object(c)`.
        ARGUMENT_WIDENING = %i[extend_object].to_set.freeze
        NO_ARGUMENTS = [].freeze
        private_constant :CLEAR, :CONSTANTS, :UNANSWERED, :WIDENING_CALLS, :ARGUMENT_WIDENING, :NO_ARGUMENTS

        # @param index — the scope index over `root` (a {PositionIndex}'s), which types a node in its scope.
        # @param fold_paths — the paths of the project files the fold reads, which {#ivar_widened?} reads as text.
        def initialize(root:, index:, scope:, sites:, files:, fold_paths:)
          @root = root
          @index = index
          @scope = scope
          @sites = sites
          @files = files
          @fold_paths = fold_paths
        end

        # Whether a value of the receiver `node` may be of a class its type does not name.
        def opaque?(node) = opaque_value?(node, Set.new)

        # Whether `node` is `Foo.new` on a constant naming a class whose class object has no project definer of
        # `new` (its own, a superclass's, a module it or one of them extends): the value is an instance of exactly
        # `Foo`.
        def exact_new?(node)
          return false unless node.is_a?(Prism::CallNode) && node.name == :new
          return false unless CONSTANTS.include?(node.receiver.class)

          type = @index[node.receiver].type_of(node.receiver)
          return false unless type.is_a?(Type::Singleton)

          answer = Answer.for_method(type.class_name, :new, [:singleton], scope: @scope, sites: @sites)
          UNANSWERED.include?(answer.reason)
        end

        # Whether a project file widens the instance variable `name`: it is the receiver of one of {WIDENING_CALLS},
        # `self` or an argument of a reflective call ({Source::ReflectiveCall}) naming one or a name no literal
        # spells, an argument of {ARGUMENT_WIDENING}, the object of `class << @x`, or the receiver of `def @x.name`.
        # A file whose text spells the variable is parsed; one that cannot be read widens it.
        def ivar_widened?(name)
          spelled = ->(node) { node.is_a?(Prism::InstanceVariableReadNode) && node.name == name }
          @fold_paths.any? do |path|
            text = @files.bytes_of(path)
            next true if text.nil?
            next false unless text.include?(name.to_s)

            tree = Source::ProjectParse.parse(text).value
            Source::NodeWalker.each(tree) { |node| return true if widening?(node, spelled) }
            false
          end
        end

        private

        def opaque_value?(node, seen)
          passed = passed_on(node)
          return passed.any? { |value| opaque_value?(value, seen) } if passed

          case node
          when Prism::LocalVariableReadNode then local_opaque?(node, seen)
          when Prism::InstanceVariableReadNode then ivar_opaque?(node)
          when *CONSTANTS then !@index[node].type_of(node).is_a?(Type::Singleton)
          when *CLEAR then false
          when Prism::CallNode then !exact_new?(node)
          else true
          end
        end

        # The values a node passes on as its own, or nil for a node that is a value's source.
        def passed_on(node)
          case node
          when nil then []
          when Prism::ParenthesesNode then [node.body]
          when Prism::ElseNode then [node.statements]
          when Prism::StatementsNode then [node.body.last]
          when Prism::BeginNode then begin_values(node)
          when Prism::RescueModifierNode then [node.expression, node.rescue_expression]
          when Prism::IfNode then [node.statements, node.subsequent]
          when Prism::UnlessNode then [node.statements, node.else_clause]
          when Prism::AndNode, Prism::OrNode then [node.left, node.right]
          when Prism::LocalVariableWriteNode then [node.value]
          end
        end

        # A `begin`'s values: its body's, each `rescue` clause's and its `else` clause's.
        def begin_values(node)
          values = [node.statements, node.else_clause]
          clause = node.rescue_clause
          while clause
            values << clause.statements
            clause = clause.subsequent
          end
          values
        end

        def local_opaque?(node, seen)
          binding = binding_at(node.location.start_offset)
          return true if binding.nil? || binding.reflective?
          return false unless seen.add?([binding.name, binding.scope_node.location.start_offset])
          return true if widened?(binding)

          binding.occurrences.any? { |occurrence| occurrence_opaque?(occurrence, binding, seen) }
        end

        def occurrence_opaque?(occurrence, binding, seen)
          node = occurrence.node
          case occurrence.role
          when :read, :block_local then false
          when :write then opaque_value?(node.value, seen)
          when :operator_write then node.is_a?(Prism::LocalVariableOperatorWriteNode) || opaque_value?(node.value, seen)
          when :parameter then !binding.scope_node.is_a?(Prism::DefNode)
          else true
          end
        end

        # The binding the local spelled at `offset` reads, from one walk of the buffer.
        def binding_at(offset)
          @bindings ||= LocalBinding.index(@root)
          @bindings.find { |binding| binding.occurrences.any? { |occurrence| occurrence.start_offset == offset } }
        end

        # Whether the scope declaring the local widens it: an occurrence of it is the receiver of one of
        # {WIDENING_CALLS}, `self` or an argument of a reflective call ({Source::ReflectiveCall}: `send`, a
        # `method(:m)` handle, `bind_call`) naming one of them or a name no literal spells, an argument of
        # {ARGUMENT_WIDENING}, the object of `class << x`, or the receiver of `def x.name`.
        def widened?(binding)
          spellings = binding.occurrences.to_set(&:start_offset)
          spelled = ->(node) { node.is_a?(Prism::LocalVariableReadNode) && spellings.include?(node.location.start_offset) }
          Source::NodeWalker.each(binding.scope_node) { |node| return true if widening?(node, spelled) }
          false
        end

        def widening?(node, spelled)
          case node
          when Prism::CallNode then call_widens?(node, spelled)
          when Prism::SingletonClassNode then spelled.call(node.expression)
          when Prism::DefNode then spelled.call(node.receiver)
          else false
          end
        end

        def call_widens?(call, spelled)
          arguments = call.arguments&.arguments || NO_ARGUMENTS
          invocation = Source::ReflectiveCall.invocation(call)
          return sent_widens?(invocation, arguments, spelled) if invocation
          return arguments.any?(&spelled) if ARGUMENT_WIDENING.include?(call.name)

          WIDENING_CALLS.include?(call.name) && spelled.call(call.receiver)
        end

        # A reflective call ({Source::ReflectiveCall}: `send`, a `method(:m)` handle, `bind_call`) widens the object
        # that becomes `self`, or one it passes, where it names a widening call or a name no literal spells.
        def sent_widens?(invocation, arguments, spelled)
          named = invocation.method_name
          return false unless named.nil? || WIDENING_CALLS.include?(named) || ARGUMENT_WIDENING.include?(named)

          spelled.call(invocation.self_node) || arguments.any?(&spelled)
        end

        # Whether the instance variable read `node` may hold a value of a class its type does not name.
        def ivar_opaque?(node)
          type = @index[node].self_type
          classes = type.is_a?(Type::Union) ? type.members : [type]
          classes.any? do |member|
            class_name = member.is_a?(Type::Nominal) ? member.class_name : nil
            class_name.nil? || Answer::Overrides.ivar_written_below?(class_name, node.name, @scope)
          end || ivar_widened?(node.name)
        end
      end
    end
  end
end
