# frozen_string_literal: true

module Rigor
  module Inference
    # The Ruby hooks that may define a singleton method on a class ahead of a `def self.x` the class only inherits,
    # read by `CallLadder::ProjectSingleton`'s withholding: when one may run, the inherited `def` is withheld and the
    # call types `Dynamic`. Neither reads which name the hook defines, as the `extended` arm does not.
    #
    # - An `inherited` hook anywhere on the chain past the receiver's own entry runs when the receiver's class is
    #   created (`def self.inherited(s) = s.define_singleton_method(:x)`): a class's `def self.inherited`, or an
    #   `inherited` an extended module defines.
    # - Issue #3373 — a module's `def self.included(base)` hook runs when a class nearer than the `def`'s owner
    #   includes it (`base.define_singleton_method(:x) { … }`), read off the chain
    #   ({Scope::ResolutionChain#included_hook_before?}) for a hook whose body may define one
    #   ({.may_define_singleton?}).
    module SingletonHookDefiners
      module_function

      def ahead?(chain, receiver, owner, scope)
        (receiver != owner && inherited_hook?(chain, receiver, scope)) || included_hook?(chain, owner, scope)
      end

      def inherited_hook?(chain, receiver, scope)
        chain.entries.any? do |entry|
          next false if entry.external? || entry.name == receiver

          if entry.side == :singleton
            !scope.singleton_def_for(entry.name, :inherited).nil? || foreign_hook?(scope, entry.name, :inherited)
          else
            scope.discovered_method?(entry.name, :inherited, :instance)
          end
        end
      end

      def included_hook?(chain, owner, scope)
        chain.included_hook_before?(owner, scope) do |mixin, hook|
          foreign_hook?(scope, mixin, :included) || (!hook.nil? && may_define_singleton?(hook))
        end
      end

      # Issue #3450 — a hook written outside its module's or class's body (`def Hk.included(base)`, `def
      # Tt.inherited(s)`, `Hk.define_singleton_method(:included) { … }`) is in no def table, only in the
      # object-singleton mark ({SingletonHookDecline.foreign_singleton_definer?}). Its body is not held, so it may
      # define.
      def foreign_hook?(scope, owner, hook_name)
        SingletonHookDecline.foreign_singleton_definer?(scope, owner, hook_name)
      end

      # The calls an `included` hook may make on its includer without defining a singleton method on it: they add a
      # module, which the chain reads as a hook-extended entry (#1592).
      MIXIN_CALLS = %i[extend include prepend].to_set.freeze
      # The calls that define, or may define, a singleton method on an object that need not be written as their
      # receiver: the definers themselves, and the eval and send families, which can reach the includer by name.
      OPAQUE_CALLS = %i[
        define_singleton_method singleton_class eval instance_eval class_eval module_eval instance_exec class_exec
        module_exec binding send public_send __send__ local_variable_get method instance_variable_get
      ].to_set.freeze
      OPAQUE_NODES = [
        Prism::SingletonClassNode, Prism::SuperNode, Prism::ForwardingSuperNode, Prism::YieldNode,
        Prism::ForwardingArgumentsNode, Prism::BlockArgumentNode
      ].freeze
      private_constant :MIXIN_CALLS, :OPAQUE_CALLS, :OPAQUE_NODES

      # Whether an `included` hook may define a singleton method on its includer. The hook that only mixes constant
      # modules into it (`base.extend(ClassMethods)`, past guards such as `raise "no" unless base`) cannot, and
      # withholding for it would leave every inherited `def self.x` and every hook-extended method untyped. Any
      # other hook may, however it reaches the includer, so the read is an allowlist: the includer, bound by the
      # hook's one positional parameter ({.includer_names}), may only be read as the receiver of a mixin call whose
      # arguments are constants, that takes no block and whose value nothing in the hook reads, or as an
      # `if`/`unless` predicate; and nothing in the body or a parameter default may be an opaque call or node
      # ({OPAQUE_CALLS}, {OPAQUE_NODES}) or a `def` with a receiver. A hook read from neither a `def` nor a
      # `define_singleton_method` block may define, and so may one whose includer no single name binds (#3451).
      def may_define_singleton?(hook)
        parameters, body = hook_shape(hook)
        return true if parameters == :unknown

        includer = includer_names(parameters)
        return true if includer.nil?

        defaults = parameters ? [*parameters.optionals.map(&:value), *keyword_defaults(parameters)] : []
        defaults.any? { |node| opaque?(node, includer) } || opaque?(body, includer, used: false)
      end

      def hook_shape(hook)
        case hook
        when Prism::DefNode then [hook.parameters, hook.body]
        when Prism::CallNode
          block = hook.block
          return :unknown unless hook.name == :define_singleton_method && block.is_a?(Prism::BlockNode)

          [block_parameters(block), block.body]
        when Prism::BlockNode, Prism::LambdaNode then [block_parameters(hook), hook.body]
        else :unknown
        end
      end

      # A block's parameter list, nil for a block with none, or `:unknown` for `it` and `_1`
      # (`ItParametersNode`, `NumberedParametersNode`), which bind the includer under no parameter name (#3451).
      def block_parameters(block)
        case block.parameters
        when nil then nil
        when Prism::BlockParametersNode then block.parameters.parameters
        else :unknown
        end
      end

      POSITIONAL_INCLUDERS = [
        Prism::RequiredParameterNode, Prism::OptionalParameterNode, Prism::RestParameterNode
      ].freeze
      private_constant :POSITIONAL_INCLUDERS

      # The names the includer is bound to: none for a hook without positional parameters, else the name of its one
      # positional parameter, which must be a required, optional or named rest one. Any other positional list (a
      # post, an anonymous `*`, a destructure, a second positional) binds it where the walk does not look, and
      # answers nil (#3451). Keywords, a keyword rest and a block parameter never receive it.
      def includer_names(parameters)
        return [] if parameters.nil?

        positional = [*parameters.requireds, *parameters.optionals, parameters.rest, *parameters.posts].compact
        return [] if positional.empty?
        return nil unless positional.one?

        sole = positional.first
        POSITIONAL_INCLUDERS.any? { |kind| sole.is_a?(kind) } && sole.name ? [sole.name] : nil
      end

      def keyword_defaults(parameters)
        parameters.keywords.filter_map { |keyword| keyword.value if keyword.is_a?(Prism::OptionalKeywordParameterNode) }
      end

      # `used:` says whether the hook may read `node`'s value. `extend`, `include` and `prepend` return their
      # receiver, so a mixin call whose value is read hands the includer on (`base.extend(M).cattr(:x)`, `k =
      # base.extend(M)`) and is opaque (#3451). Only a statement's value, passed up through the statement lists and
      # branches that end the hook, is known to be dropped; every other position counts as read.
      def opaque?(node, includer, used: true)
        return false unless node.is_a?(Prism::Node)

        case node
        when *OPAQUE_NODES then true
        when Prism::DefNode then !node.receiver.nil? || opaque?(node.body, includer)
        when Prism::LocalVariableReadNode then includer.include?(node.name)
        when Prism::StatementsNode then statements_opaque?(node, includer, used)
        when Prism::ParenthesesNode then opaque?(node.body, includer, used: used)
        when Prism::ElseNode then opaque?(node.statements, includer, used: used)
        when Prism::IfNode, Prism::UnlessNode then conditional_opaque?(node, includer, used)
        when Prism::CallNode then call_opaque?(node, includer, used)
        else node.compact_child_nodes.any? { |child| opaque?(child, includer) }
        end
      end

      def statements_opaque?(node, includer, used)
        last = node.body.last
        node.body.any? { |child| opaque?(child, includer, used: used && child.equal?(last)) }
      end

      def conditional_opaque?(node, includer, used)
        predicate = node.predicate
        bare = predicate.is_a?(Prism::LocalVariableReadNode) && includer.include?(predicate.name)
        node.compact_child_nodes.any? do |child|
          next false if bare && child.equal?(predicate)

          opaque?(child, includer, used: child.equal?(predicate) || used)
        end
      end

      def call_opaque?(call, includer, used)
        return true if OPAQUE_CALLS.include?(call.name)
        return used || mixin_opaque?(call) if includer_receiver?(call, includer) && MIXIN_CALLS.include?(call.name)

        call.compact_child_nodes.any? { |child| opaque?(child, includer) }
      end

      def includer_receiver?(call, includer)
        call.receiver.is_a?(Prism::LocalVariableReadNode) && includer.include?(call.receiver.name)
      end

      def mixin_opaque?(call)
        return true if call.block

        arguments = call.arguments&.arguments || []
        arguments.empty? || !arguments.all? { |arg| arg.is_a?(Prism::ConstantReadNode) || arg.is_a?(Prism::ConstantPathNode) }
      end
    end
  end
end
