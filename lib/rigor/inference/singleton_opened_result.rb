# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../source/reflective_call"
require_relative "../type"
require_relative "dynamic_origin"
require_relative "external_ancestor_resolution"

module Rigor
  module Inference
    # Issue #3847 — the calls whose answer is their receiver after it may have gained singleton methods Rigor does not
    # enumerate: `o.extend(M)` and its `send` / `public_send` / `__send__` spellings (read through
    # {Source::ReflectiveCall}), and `o.tap { |x| ... }` whose block opens `x`'s singleton. The statement form
    # `o.extend(M)` on a local is `CheckRules::LexicalMethodSites`'s lexical exemption; this covers the forms whose
    # value is used.
    #
    # The answer becomes `Dynamic` over the dispatched type, so a name the receiver's class lacks is not reported on it
    # wherever the value flows. The cost is that the class's own methods are read through `Dynamic` too: their return
    # types, arity and argument types are not checked on such a value. A precise reading has to keep the names the
    # opening may define (which override the class's, and which the class's own bodies reach through `self`) apart.
    #
    # The call counts only where it answers its receiver's own type: a project or gem `extend` or `tap` that returns
    # something else (`def extend(o) = 42`) is left alone, and so is a receiver whose class the project, or an RBS
    # owner other than `Kernel` / `Object` / `BasicObject`, gives its own `extend`.
    module SingletonOpenedResult
      # What a `tap` block calls on its parameter to open the parameter's singleton.
      PARAMETER_OPENERS = %i[extend define_singleton_method].freeze
      # The evaluators: a String argument or a block that defines on its `self` opens it. `*_exec` takes no code.
      EVALS = %i[instance_eval instance_exec class_eval class_exec module_eval module_exec].freeze
      CODE_EVALS = %i[instance_eval class_eval module_eval].freeze
      # What a call on a singleton class does that defines on it or mixes into it.
      SINGLETON_CLASS_DEFINERS = %i[
        include prepend extend define_method alias_method attr_accessor attr_reader attr_writer attr
      ].freeze
      # What an evaluated block runs on its `self` to define on it.
      SELF_DEFINERS = %i[extend define_singleton_method include prepend define_method].freeze
      # The calls whose block runs with another `self`: a new class or module body, or another receiver's evaluator.
      NEW_SELF_CONSTANTS = { new: %w[Class Module Struct].freeze, define: %w[Data].freeze }.freeze
      KERNEL_OWNERS = %w[Kernel Object BasicObject].freeze
      LOCAL_WRITES = [Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode,
                      Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
                      Prism::LocalVariableTargetNode].freeze
      private_constant :PARAMETER_OPENERS, :EVALS, :CODE_EVALS, :SINGLETON_CLASS_DEFINERS, :SELF_DEFINERS,
                       :NEW_SELF_CONSTANTS, :KERNEL_OWNERS, :LOCAL_WRITES

      module_function

      # `result` as a `Dynamic` over itself when `node` answers a receiver whose singleton it may have opened.
      def apply(node, result, scope)
        return result if result.is_a?(Type::Dynamic) || result.is_a?(Type::Bot) || node.receiver.nil?
        return result unless opens?(node)
        return result unless answers_receiver?(result, scope.type_of(node.receiver))
        return result if own_extend?(result, node, scope)

        # Withheld, not unknown: the receiver's type is precise, but a singleton mutation Rigor does not follow may have
        # added methods to it.
        DynamicOrigin.dynamic(result, DynamicOrigin::WITHHELD_MUTATION_FLOOR, scope: scope, node: node)
      end

      # `Kernel#extend` and `Kernel#tap` answer their receiver, which dispatch may widen to its class (`"lit"` to
      # `String`, `[1, 2]` to `Array[Integer]`): the answer accepts the receiver. An `extend` of the class's own that
      # answers something else (`-> Integer`) does not.
      def answers_receiver?(result, receiver)
        result == receiver || result.accepts(receiver).yes?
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
        !name.nil? && opens_local?(block.body, name, { rebound: false })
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

      # Walks in source order. A write to the parameter (`x = Object.new`) rebinds it, so an opening after it is on
      # another object.
      def opens_local?(node, name, state)
        return false if node.nil?
        return true if !state[:rebound] && opening_of?(node, name)
        return false if node.is_a?(Prism::DefNode) || shadows?(node, name)

        found = false
        node.rigor_each_child { |child| found ||= opens_local?(child, name, state) }
        state[:rebound] = true if LOCAL_WRITES.any? { |kind| node.is_a?(kind) } && node.name == name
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
          names_any?(node, PARAMETER_OPENERS) || (names_any?(node, EVALS) && eval_defines?(node))
        elsif singleton_class_of?(receiver) && local_named?(receiver.receiver, name)
          names_any?(node, SINGLETON_CLASS_DEFINERS) || (names_any?(node, EVALS) && eval_defines?(node))
        else
          false
        end
      end

      # The call's own name, or a name its `send` family spelling may reach, is one of `names`.
      def names_any?(node, names)
        return true if names.include?(node.name)

        invocation = Source::ReflectiveCall.invocation(node)
        !invocation.nil? && names.any? { |name| Source::ReflectiveCall.may_name?(invocation, name) }
      end

      # A bare `singleton_class` read, on whatever receiver.
      def singleton_class_of?(node)
        node.is_a?(Prism::CallNode) && node.name == :singleton_class && node.arguments.nil? && node.block.nil?
      end

      # An evaluator given code as a String (`instance_eval` / `class_eval` / `module_eval`, or a `send` that may name
      # one), a block it cannot read, or a block that defines, extends or mixes in on its `self`. One that only reads
      # (`x.instance_eval { @a }`), and an `instance_exec` whose arguments are only handed to its block, open nothing.
      def eval_defines?(node)
        return true if !node.arguments.nil? && (CODE_EVALS.include?(node.name) || !EVALS.include?(node.name))

        block = node.block
        return !block.nil? unless block.is_a?(Prism::BlockNode)

        defines_on_self?(block.body)
      end

      def defines_on_self?(node)
        return false if node.nil?
        return true if node.is_a?(Prism::DefNode) || node.is_a?(Prism::SingletonClassNode)
        return false if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
        return true if node.is_a?(Prism::CallNode) && self_definer?(node)

        found = false
        node.rigor_each_child do |child|
          next if node.is_a?(Prism::CallNode) && child.equal?(node.block) && new_self_block?(node)

          found ||= defines_on_self?(child)
        end
        found
      end

      # A call on the evaluated `self` (or its singleton class) that defines or mixes in.
      def self_definer?(node)
        receiver = node.receiver
        if receiver.nil? || receiver.is_a?(Prism::SelfNode)
          names_any?(node, SELF_DEFINERS)
        else
          singleton_class_of?(receiver) && (receiver.receiver.nil? || receiver.receiver.is_a?(Prism::SelfNode)) &&
            names_any?(node, SINGLETON_CLASS_DEFINERS)
        end
      end

      # `Class.new { }`, `Module.new { }`, `Struct.new { }`, `Data.define { }`, or an evaluator on another receiver:
      # its block runs with another `self`.
      def new_self_block?(node)
        return false unless node.block.is_a?(Prism::BlockNode)

        receiver = node.receiver
        return false if receiver.nil? || receiver.is_a?(Prism::SelfNode)
        return true if EVALS.include?(node.name)

        constants = NEW_SELF_CONSTANTS[node.name]
        !constants.nil? && receiver.is_a?(Prism::ConstantReadNode) && constants.include?(receiver.name.to_s)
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
