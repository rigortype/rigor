# frozen_string_literal: true

require "prism"

require_relative "../../reflection"
require_relative "../../type"
require_relative "../optimistic_origin"

module Rigor
  module Inference
    class StatementEvaluator
      # The two walks over an `&&` / `||` left operand that {StatementEvaluator#dead_operand_proven?} asks before the
      # other operand is dropped (issue #3856): whether the operand reads a binding ({.bare_read?}), and whether it is
      # a call chain that carries its own proof ({.proof_carrying_call?}), which types a receiver through the
      # evaluator it is given.
      module OperandProof
        module_function

        # Whether the outermost call's method is declared in RBS (core, stdlib, a gem, or the project's
        # own sig) for its receiver's class -- instance side for a value receiver, singleton side for a
        # class-object receiver. Anything else (an inferred project method, a receiver whose type names
        # no single class) is not proof. Evaluating the receiver again is typing-only and runs only
        # behind the type gate, so the common `||` pays nothing.
        def setter_call_name?(name)
          text = name.to_s
          text.end_with?("=") && !%w[== === =~ != <= >=].include?(text)
        end

        def outermost_call_declared?(call_node, scope, evaluator)
          return false if call_node.receiver.nil?

          receiver_type, _post = evaluator.sub_eval(call_node.receiver, scope)
          class_name, singleton = receiver_class_name(receiver_type)
          return false if class_name.nil?
          return false if singleton && call_node.name == :new

          definition = if singleton
                         Reflection.singleton_definition(class_name, scope: scope)
                       else
                         Reflection.instance_definition(class_name, scope: scope)
                       end
          !definition&.methods&.[](call_node.name).nil?
        end

        # Round 5 (M4) -- the receiver's single class for the declaration check: a nominal, a singleton
        # (class-object) receiver, a literal's class, a refined/difference base, or a union whose members
        # are all that one nominal class. Anything else names no single class and declines.
        def receiver_class_name(type)
          case type
          when Type::Singleton then [type.class_name, true]
          when Type::Constant then [type.value.class.name, false]
          when Type::Nominal then [type.class_name, false]
          when Type::Refined, Type::Difference then receiver_class_name(type.base)
          when Type::Union
            names = type.members.map { |member| member.is_a?(Type::Nominal) ? member.class_name : nil }
            names.uniq.size == 1 && !names.first.nil? ? [names.first, false] : [nil, false]
          else [nil, false]
          end
        end

        def proof_carrying_call?(node, scope, evaluator)
          current = unwrap_value_node(node)
          return false unless current.is_a?(Prism::CallNode)
          # Round 5 (Severe): the OUTERMOST call's return must not be an inferred one. A project-defined
          # method's body can re-export a leaky value verbatim (`def m(x); x; end` called as `o.m(v)`,
          # a constant returned from a singleton), and the inferred return carries no mark to decline
          # on. An RBS-declared return is trusted by design (the issue's `o.key` case; a sig-declared
          # project method such as the doubt matrix's `DoubtSource#string` proves), so the check is
          # declaration-shaped, not name-shaped. Inner links need no such check: the outermost call
          # raising on a nil receiver covers them.
          # Round 5 (M1/M2): a setter call's value is its right-hand side verbatim (`[]=`/`foo=`), so it
          # can carry a leaky value through a declared signature; and `new` on a class-object receiver
          # is declined outright -- its RBS entry is `Class#new` inherited, which a source-only
          # `def self.new` shadows at runtime where the declaration check still finds the RBS entry.
          return false if setter_call_name?(current.name)
          # Round 6 (F1): `fetch`/`store` with a default or block answer the ARGUMENT verbatim on a
          # miss under a declared signature -- the same verbatim-RHS shape as a setter, spelled as a
          # call. (One-argument `fetch` raises on a miss and would prove; declining it too is the
          # cheaper uniform rule.)
          return false if %i[fetch store].include?(current.name)
          # Round 7 (finding 4): a block-taking declared verbatim call (`Hash#delete`/`Array#delete`
          # with a block, `class_eval`/`module_exec` with a block) answers the BLOCK's value verbatim
          # on a miss -- the fetch/store shape through a block instead of an argument.
          return false if !current.block.nil? && %i[delete class_eval module_exec].include?(current.name)
          return false unless outermost_call_declared?(current, scope, evaluator)

          while current.is_a?(Prism::CallNode)
            return false if current.receiver.nil? || current.safe_navigation?
            return false if Inference::OptimisticOrigin.nil_answers?(current.name, scope, current)

            current = unwrap_value_node(current.receiver)
          end
          !container_or_write_node?(current)
        end

        def unwrap_value_node(node)
          while node.is_a?(Prism::ParenthesesNode) || node.is_a?(Prism::StatementsNode)
            node = node.is_a?(Prism::ParenthesesNode) ? node.body : node.body.last
            return node if node.nil?
          end
          node
        end

        def container_or_write_node?(node)
          node.is_a?(Prism::ArrayNode) || node.is_a?(Prism::HashNode) ||
            node.class.name.to_s.end_with?("WriteNode")
        end

        BARE_VARIABLE_READS = [
          Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode,
          Prism::GlobalVariableReadNode, Prism::ConstantReadNode, Prism::ConstantPathNode
        ].freeze
        private_constant :BARE_VARIABLE_READS

        def bare_read?(node)
          case node
          when Prism::ParenthesesNode
            bare_read?(node.body)
          when Prism::StatementsNode
            last = node.body.last
            !last.nil? && bare_read?(last)
          when Prism::BeginNode
            begin_bare_read?(node)
          when Prism::ElseNode
            bare_read?(node.statements)
          when Prism::IfNode, Prism::UnlessNode
            conditional_bare_read?(node)
          when Prism::CaseNode, Prism::CaseMatchNode
            case_bare_read?(node)
          when Prism::RescueModifierNode
            bare_read?(node.expression) || bare_read?(node.rescue_expression)
          else
            BARE_VARIABLE_READS.any? { |klass| node.is_a?(klass) }
          end
        end

        def begin_bare_read?(node)
          bare_read?(node.statements) || rescue_chain_bare_read?(node.rescue_clause) ||
            bare_read?(node.else_clause)
        end

        def conditional_bare_read?(node)
          other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
          bare_read?(node.statements) || bare_read?(other)
        end

        def case_bare_read?(node)
          node.conditions.any? { |clause| bare_read?(clause.statements) } ||
            bare_read?(node.else_clause)
        end

        def rescue_chain_bare_read?(node)
          while node
            return true if bare_read?(node.statements)

            node = node.next_rescue_node
          end
          false
        end

        private_class_method :setter_call_name?, :outermost_call_declared?, :receiver_class_name, :unwrap_value_node,
                             :container_or_write_node?, :begin_bare_read?, :conditional_bare_read?, :case_bare_read?,
                             :rescue_chain_bare_read?
      end
    end
  end
end
