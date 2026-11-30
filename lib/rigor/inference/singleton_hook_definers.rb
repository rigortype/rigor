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

      # The calls that define, or may define, a singleton method on their receiver or a receiver they reach.
      SINGLETON_DEFINER_CALLS = %i[
        define_singleton_method singleton_class class_eval module_eval class_exec module_exec instance_eval
        instance_exec send public_send __send__
      ].to_set.freeze
      # The calls a hook passes its includer to without defining a singleton method on it directly: `extend` and
      # the mixins add a module, which the chain reads as a hook-extended entry (#1592).
      MIXIN_CALLS = %i[extend include prepend].to_set.freeze
      private_constant :SINGLETON_DEFINER_CALLS, :MIXIN_CALLS

      # Whether an `included` hook's body may define a singleton method on the includer. The common hook that only
      # runs `base.extend(ClassMethods)` cannot, and withholding for it would leave every inherited `def self.x`
      # and every hook-extended method untyped. Any other shape may: a singleton definer call
      # ({SINGLETON_DEFINER_CALLS}), a `def` with a receiver, a `class << …` body, `super`, or the includer handed
      # to a call other than a mixin, which may define on it out of sight. A node that is not a `def` reads as one
      # that may.
      def may_define_singleton?(hook)
        return true unless hook.is_a?(Prism::DefNode)

        includer = hook.parameters&.requireds&.first
        includer = includer.name if includer.respond_to?(:name)
        defining_node?(hook.body, includer)
      end

      def defining_node?(node, includer)
        return false unless node.is_a?(Prism::Node)

        case node
        when Prism::DefNode then return true unless node.receiver.nil?
        when Prism::SingletonClassNode, Prism::SuperNode, Prism::ForwardingSuperNode then return true
        when Prism::CallNode then return true if defining_call?(node, includer)
        end
        node.compact_child_nodes.any? { |child| defining_node?(child, includer) }
      end

      def defining_call?(call, includer)
        return true if SINGLETON_DEFINER_CALLS.include?(call.name)
        return false if includer.nil? || MIXIN_CALLS.include?(call.name)

        (call.arguments&.arguments || []).any? do |arg|
          arg.is_a?(Prism::LocalVariableReadNode) && arg.name == includer
        end
      end
    end
  end
end
