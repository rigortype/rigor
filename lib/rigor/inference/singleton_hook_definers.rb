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
            !scope.singleton_def_for(entry.name, :inherited).nil?
          else
            scope.discovered_method?(entry.name, :inherited, :instance)
          end
        end
      end

      def included_hook?(chain, owner, scope)
        chain.included_hook_before?(owner, scope) { |hook| may_define_singleton?(hook) }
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
      # other hook may, however it reaches the includer, so the read is an allowlist: the includer (the first
      # positional parameter, or the rest parameter that holds it) may only be read as the receiver of a mixin call
      # whose arguments are constants and that takes no block, or as an `if`/`unless` predicate; and nothing in the
      # body or a parameter default may be an opaque call or node ({OPAQUE_CALLS}, {OPAQUE_NODES}) or a `def` with a
      # receiver. A hook read from neither a `def` nor a `define_singleton_method` block may define.
      def may_define_singleton?(hook)
        parameters, body = hook_shape(hook)
        return true if parameters == :unknown

        includer = includer_names(parameters)
        defaults = parameters ? [*parameters.optionals.map(&:value), *keyword_defaults(parameters)] : []
        [*defaults, body].any? { |node| opaque?(node, includer) }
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

      def block_parameters(block)
        parameters = block.parameters
        parameters.is_a?(Prism::BlockParametersNode) ? parameters.parameters : nil
      end

      def includer_names(parameters)
        return [] if parameters.nil?

        first = parameters.requireds.first || parameters.optionals.first
        rest = parameters.rest
        [first.respond_to?(:name) ? first.name : nil, rest.respond_to?(:name) ? rest.name : nil].compact
      end

      def keyword_defaults(parameters)
        parameters.keywords.filter_map { |keyword| keyword.value if keyword.is_a?(Prism::OptionalKeywordParameterNode) }
      end

      def opaque?(node, includer)
        return false unless node.is_a?(Prism::Node)

        case node
        when *OPAQUE_NODES then true
        when Prism::DefNode then !node.receiver.nil? || opaque?(node.body, includer)
        when Prism::LocalVariableReadNode then includer.include?(node.name)
        when Prism::IfNode, Prism::UnlessNode then conditional_opaque?(node, includer)
        when Prism::CallNode then call_opaque?(node, includer)
        else node.compact_child_nodes.any? { |child| opaque?(child, includer) }
        end
      end

      def conditional_opaque?(node, includer)
        predicate = node.predicate
        bare = predicate.is_a?(Prism::LocalVariableReadNode) && includer.include?(predicate.name)
        rest = node.compact_child_nodes.reject { |child| bare && child.equal?(predicate) }
        rest.any? { |child| opaque?(child, includer) }
      end

      def call_opaque?(call, includer)
        return true if OPAQUE_CALLS.include?(call.name)
        return mixin_opaque?(call) if includer_receiver?(call, includer) && MIXIN_CALLS.include?(call.name)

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
