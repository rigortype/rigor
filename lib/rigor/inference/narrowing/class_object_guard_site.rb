# frozen_string_literal: true

require "prism"

require_relative "../class_relation"
require_relative "../../scope"
require_relative "../../type"
require_relative "case_miss_verdict"
require_relative "class_object_guards"

module Rigor
  module Inference
    module Narrowing
      # Issue #4239 — whether a call is a class-object guard {ClassObjectGuards} may narrow, and its two edges. It
      # is one only when all of these hold; anything else answers nil and both edges stay as they were:
      #
      # 1. one argument, no block, no `&.`, and a selector of {ROWS};
      # 2. one operand is an exact class constant ({.exact_class_constant});
      # 3. the other is a local variable read with a binding;
      # 4. every member of the local's type is a class object, or for the identity selectors `nil`, `true` or
      #    `false` ({ClassObjectGuards.edges} answers nil otherwise);
      # 5. the built-in answers the comparison on the receiver's side ({.built_in?});
      # 6. the constant names a class wherever the answer rests on more than "is it" and "below it"
      #    ({.relation}).
      module ClassObjectGuardSite
        # Each guard selector with the {ClassObjectGuards::TABLE} row it takes when the local is the receiver. `!=`
        # is the identity row with its edges swapped.
        ROWS = {
          :== => :==, :!= => :==, :equal? => :==, :eql? => :==, :<= => :<=, :< => :<, :>= => :>=, :> => :>
        }.freeze
        REVERSED_ROW = { :< => :>, :<= => :>=, :> => :<, :>= => :<= }.freeze
        # The selectors whose redefinition changes a guard's answer. `equal?` is never redefined, and `!=` calls
        # `==`.
        ANSWERING_SELECTORS = { equal?: [].freeze, :!= => %i[!= ==].freeze }.freeze
        private_constant :ROWS, :REVERSED_ROW, :ANSWERING_SELECTORS

        module_function

        # @param node — a call node.
        # @param scope — the scope the call is read in.
        # @return `[local name, [truthy type, falsey type]]`, or nil when `node` is not such a guard.
        def edges(node, scope)
          local, class_name, row = operands(node, scope)
          current = local && scope.local(local.name)
          return nil if current.nil?

          module_operand = module?(class_name, scope)
          edges = ClassObjectGuards.edges(current, class_name, row) do |member|
            relation(member, class_name, module_operand, scope)
          end
          return nil if edges.nil?

          receivers = local.equal?(node.receiver) ? singleton_member_names(current) : [class_name]
          return nil unless built_in?(node.name, receivers, scope)

          [local.name, node.name == :!= ? edges.reverse : edges]
        end

        # `[local read, class name, row]` with the row turned to read "local OPERATOR constant", or nil when the call
        # is not a comparison of one local read with one exact class constant.
        def operands(node, scope)
          row = ROWS[node.name]
          return nil if row.nil? || !plain_comparison?(node)

          receiver = node.receiver
          argument = node.arguments.arguments.first
          if receiver.is_a?(Prism::LocalVariableReadNode)
            class_name = exact_class_constant(argument, scope)
            [receiver, class_name, row] if class_name
          elsif argument.is_a?(Prism::LocalVariableReadNode)
            class_name = exact_class_constant(receiver, scope)
            [argument, class_name, REVERSED_ROW.fetch(row, row)] if class_name
          end
        end

        def plain_comparison?(node)
          !node.block && !node.safe_navigation? && node.arguments&.arguments&.size == 1
        end

        # The class a constant reference names when it is that class's own constant: its type is a class object
        # whose name is the one the reference resolves to lexically. This is the only exact class object a guard
        # has. A constant that aliases a class (`IntAlias = Integer`), one that holds a computed class object
        # (`KLASS = value.class`) and a value constant all answer nil.
        def exact_class_constant(node, scope)
          return nil unless node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

          type = scope.type_of(node)
          return nil unless type.is_a?(Type::Singleton)

          name = Narrowing.lexical_class_name(node, scope)
          type.class_name if name && name.delete_prefix("::") == type.class_name.delete_prefix("::")
        end

        def module?(class_name, scope)
          scope.environment.rbs_module?(class_name) ||
            scope.parameter_envelopes_of(class_name).key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)
        end

        # {ClassRelation.ordering} of a member's class to the constant's. Against a module only "is it" and "below
        # it" are read: `singleton(M)` for a module is not spelled to mean "every class that includes `M`", so an
        # edge that would answer it is left unknown.
        def relation(member, class_name, module_operand, scope)
          relation = ClassRelation.ordering(member, class_name, scope: scope)
          module_operand && %i[superclass disjoint].include?(relation) ? :unknown : relation
        end

        def singleton_member_names(type)
          members = type.is_a?(Type::Union) ? type.members : [type]
          members.filter_map { |member| member.class_name if member.is_a?(Type::Singleton) }
        end

        # True when core answers the comparison for every receiver class: nothing the project or RBS shows gives a
        # class object another definition of a selector the guard runs
        # ({CaseMissVerdict.singleton_operator_overridden?}). A class below a member that the analysis does not see
        # may still define one.
        def built_in?(selector, receivers, scope)
          selectors = ANSWERING_SELECTORS.fetch(selector) { [selector] }
          receivers.none? do |class_name|
            selectors.any? { |name| CaseMissVerdict.singleton_operator_overridden?(class_name, name, scope) }
          end
        end

        private_class_method :operands, :plain_comparison?, :exact_class_constant, :module?, :relation,
                             :singleton_member_names, :built_in?
      end
    end
  end
end
