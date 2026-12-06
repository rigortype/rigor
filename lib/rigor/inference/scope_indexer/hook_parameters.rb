# frozen_string_literal: true

require "prism"

require_relative "mixin_effects"
require_relative "../../scope/discovery_index"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3761 — the two recognisers {ClassMixinMarks} asks about mixin hooks: whether a mixin call in a hook's
      # body is on the hook's own parameter ({.host}), and whether a call runs a hook by name ({.call?}). Neither reads
      # what a hook body installs: {.host} decides only whether one identifier is still the parameter, and a read it
      # does not recognise is a receiver no table names.
      module HookParameters
        module_function

        # The calls that can rebind a local without spelling a write.
        REBINDERS = %i[eval instance_eval class_eval module_eval local_variable_set binding].freeze
        private_constant :REBINDERS

        # The module a hook's call on `receiver` mixes into what the hook was handed, or nil. The `def` is a mixin hook
        # ({MixinEffects.hook_def_params} answers for it) written in its singleton context with no receiver or `self`
        # (`def self.included(base)`, or `def included(base)` in a `class << self` body) under a named module, and
        # `receiver` reads its hook parameter ({.parameter}). Anything else is a receiver no table names.
        def host(def_node, side, receiver, qualified_prefix)
          return nil unless side == :singleton && receiver.is_a?(Prism::LocalVariableReadNode)
          return nil if qualified_prefix.empty?
          return nil unless def_node.receiver.nil? || def_node.receiver.is_a?(Prism::SelfNode)
          return nil unless MixinEffects.hook_def_params(def_node) && parameter(def_node) == receiver.name

          qualified_prefix.join("::")
        end

        # The hook's parameter: its first required parameter, when the `def` writes that name nowhere else (no
        # assignment, multiple assignment, block or nested parameter, `rescue => base`, …) and makes no call that can
        # rebind a local without spelling a write (`eval` and the string `*_eval`s, `binding`, `local_variable_set`, or
        # a reflective call, read through {Source::ReflectiveCall}, whose name is computed or names one). Nil
        # otherwise.
        def parameter(def_node)
          first = def_node.parameters&.requireds&.first
          return nil unless first.is_a?(Prism::RequiredParameterNode)

          writes = 0
          ClassMixinMarks.each_write(def_node, first.name, true) { writes += 1 }
          return nil unless writes == 1 && !rebinding_call?(def_node)

          first.name
        end

        def rebinding_call?(node)
          return true if node.is_a?(Prism::CallNode) && rebinding_call_node?(node)

          node.compact_child_nodes.any? { |child| rebinding_call?(child) }
        end

        def rebinding_call_node?(node)
          return true if node.name == :binding || (REBINDERS.include?(node.name) && !node.arguments.nil?)

          invocation = Source::ReflectiveCall.invocation(node) || Source::ReflectiveCall.block_pass(node)
          return false if invocation.nil?

          name = invocation.method_name
          name.nil? || REBINDERS.include?(name)
        end

        # A call under a hook's name with an argument, or a reflective call ({Source::ReflectiveCall}: the `send`
        # family, a called handle) whose literal name is one and which passes an argument.
        def call?(node)
          return !node.arguments.nil? if Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(node.name)

          invocation = Source::ReflectiveCall.invocation(node)
          return false unless invocation && Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(invocation.method_name)

          arguments = Source::ReflectiveCall.argument_nodes(invocation)
          arguments.nil? || !arguments.empty?
        end

        private_class_method :parameter, :rebinding_call?, :rebinding_call_node?
      end
    end
  end
end
