# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../source/reflective_call"
require_relative "../type"
require_relative "external_ancestor_resolution"

module Rigor
  module Inference
    # Issue #3847 — the calls whose answer is their receiver after it may have gained singleton methods Rigor does not
    # enumerate: `o.extend(M)` and its `send` / `public_send` / `__send__` spellings (read through
    # {Source::ReflectiveCall}), and `o.tap { |x| ... }` whose block opens `x`'s singleton. The statement form
    # `o.extend(M)` on a local is `CheckRules::LexicalMethodSites`'s lexical exemption; this covers the forms whose
    # value is used.
    #
    # A plain nominal answer becomes `Type::OpenedNominal` of the same class, which dispatches, checks arity and
    # argument types, and accepts exactly as the class does; only the rules that would prove a name absent withhold
    # on it. A union of nominals (and `nil`) has its nominal arms opened. Any other answer (a class object, a literal,
    # a shape) becomes `Dynamic` over itself, as it cannot carry the mark.
    #
    # The call counts only where it answers its receiver's own type: a project or gem `extend` or `tap` that returns
    # something else (`def extend(o) = 42`) is left alone, and so is a receiver whose class the project, or an RBS
    # owner other than `Kernel` / `Object` / `BasicObject`, gives its own `extend`.
    module SingletonOpenedResult
      # What a `tap` block calls on its parameter to open the parameter's singleton.
      PARAMETER_OPENERS = %i[extend define_singleton_method].freeze
      EVAL_CALLS = %i[instance_eval instance_exec].freeze
      # What a call on `x.singleton_class` does that defines or mixes in on it.
      SINGLETON_CLASS_OPENERS = %i[
        include prepend extend define_method alias_method attr_accessor attr_reader attr_writer attr
        class_eval class_exec module_eval module_exec instance_eval instance_exec send public_send __send__
      ].freeze
      # What an `instance_eval` block runs on its `self` to define on it.
      EVAL_BLOCK_OPENERS = %i[extend define_singleton_method include prepend define_method singleton_class].freeze
      KERNEL_OWNERS = %w[Kernel Object BasicObject].freeze
      private_constant :PARAMETER_OPENERS, :EVAL_CALLS, :SINGLETON_CLASS_OPENERS, :EVAL_BLOCK_OPENERS,
                       :KERNEL_OWNERS

      module_function

      # `result`, opened when `node` answers a receiver whose singleton it may have opened.
      def apply(node, result, scope)
        return result if result.is_a?(Type::Dynamic) || result.is_a?(Type::Bot) || node.receiver.nil?
        return result unless opens?(node)

        receiver = scope.type_of(node.receiver)
        return result unless result == receiver || opened_form(receiver) == result
        return result if own_extend?(receiver, node, scope)

        opened_form(result)
      end

      def opened_form(type)
        case type
        when Type::Nominal then Type::Combinator.singleton_opened(type)
        when Type::Union then opened_union(type)
        else Type::Combinator.dynamic(type)
        end
      end

      def opened_union(type)
        return Type::Combinator.dynamic(type) unless type.members.all? { |member| nominal_or_nil?(member) }

        Type::Combinator.union(*type.members.map do |member|
          member.is_a?(Type::Nominal) ? opened_form(member) : member
        end)
      end

      def nominal_or_nil?(member)
        member.is_a?(Type::Nominal) || (member.is_a?(Type::Constant) && member.value.nil?)
      end

      def opens?(node)
        case node.name
        when :extend then true
        when :tap then tap_opens?(node.block)
        else
          invocation = Source::ReflectiveCall.invocation(node)
          !invocation.nil? && Source::ReflectiveCall.may_name?(invocation, :extend)
        end
      end

      # A receiver whose class has an `extend` of its own, which may answer anything but its receiver.
      def own_extend?(receiver, node, scope)
        return false if node.name == :tap

        class_name = receiver.class_name if receiver.is_a?(Type::Nominal)
        return false if class_name.nil?
        return true if scope.discovered_method_through_ancestors?(class_name, :extend, :instance)

        owner = ExternalAncestorResolution.method_definition(class_name, :extend, :instance, scope: scope)&.defined_in
        !owner.nil? && !KERNEL_OWNERS.include?(owner.to_s.delete_prefix("::"))
      end

      def tap_opens?(block)
        return false unless block.is_a?(Prism::BlockNode)

        name = block_parameter(block.parameters)
        !name.nil? && opens_local?(block.body, name)
      end

      # The name the block's first parameter binds, `:it` for an `it` block, `:_1` for a numbered one.
      def block_parameter(params)
        case params
        when Prism::ItParametersNode then :it
        when Prism::NumberedParametersNode then :_1
        when Prism::BlockParametersNode
          first = params.parameters&.requireds&.first
          first.name if first.is_a?(Prism::RequiredParameterNode)
        end
      end

      def opens_local?(node, name)
        return false if node.nil?
        return true if opening_of?(node, name)
        return false if node.is_a?(Prism::DefNode) || shadows?(node, name)

        found = false
        node.rigor_each_child { |child| found ||= opens_local?(child, name) }
        found
      end

      # A nested block or lambda that binds the same name: the parameter is out of sight inside it.
      def shadows?(node, name)
        return false unless node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)

        case name
        when :it then node.parameters.is_a?(Prism::ItParametersNode)
        when :_1 then node.parameters.is_a?(Prism::NumberedParametersNode)
        else node.locals.include?(name)
        end
      end

      def opening_of?(node, name)
        case node
        when Prism::CallNode then call_opens?(node, name)
        when Prism::DefNode then local_named?(node.receiver, name)
        when Prism::SingletonClassNode then local_named?(node.expression, name)
        else false
        end
      end

      def call_opens?(node, name)
        receiver = node.receiver
        if local_named?(receiver, name)
          names_any?(node, PARAMETER_OPENERS) || (names_any?(node, EVAL_CALLS) && eval_defines?(node))
        else
          singleton_class_of?(receiver, name) && names_any?(node, SINGLETON_CLASS_OPENERS)
        end
      end

      # The call's own name, or a name its `send` family spelling may reach, is one of `names`.
      def names_any?(node, names)
        return true if names.include?(node.name)

        invocation = Source::ReflectiveCall.invocation(node)
        !invocation.nil? && names.any? { |name| Source::ReflectiveCall.may_name?(invocation, name) }
      end

      def singleton_class_of?(node, name)
        node.is_a?(Prism::CallNode) && node.name == :singleton_class && node.arguments.nil? &&
          local_named?(node.receiver, name)
      end

      # An `instance_eval` given code as a String or a block it cannot read, or whose block defines a method, extends,
      # or mixes in on its `self`. One that only reads (`x.instance_eval { @a }`) opens nothing.
      def eval_defines?(node)
        return true unless node.arguments.nil?

        block = node.block
        return !block.nil? unless block.is_a?(Prism::BlockNode)

        defines_on_self?(block.body)
      end

      def defines_on_self?(node)
        return false if node.nil?
        return true if node.is_a?(Prism::DefNode) || node.is_a?(Prism::SingletonClassNode)
        if node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) &&
           names_any?(node, EVAL_BLOCK_OPENERS)
          return true
        end

        found = false
        node.rigor_each_child { |child| found ||= defines_on_self?(child) }
        found
      end

      def local_named?(node, name)
        case node
        when Prism::LocalVariableReadNode then node.name == name
        when Prism::ItLocalVariableReadNode then name == :it
        else false
        end
      end
    end
  end
end
