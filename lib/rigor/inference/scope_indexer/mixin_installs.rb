# frozen_string_literal: true

require "prism"

require_relative "../../scope/discovery_index"
require_relative "../../source/node_walker"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3581 (#3732) — the spots where a module may put names on a class that mixes it in beyond its own
      # methods. `Scope::ResolutionChain::ClassMixed` reads each as every name for a listed module and each entry of
      # its closure, so nothing here reads which names: each spot files `"*"` on the module as a
      # `discovered_parameter_envelopes` entry.
      #
      # - `[ENVELOPE_HOOK_INSTALLS_KIND, "*"]` — the module defines a mixin hook
      #   ({Scope::DiscoveryIndex::MIXIN_HOOK_NAMES}) in its singleton context or on a constant receiver
      #   (`def Loud.included`), or a block or definer on `X.singleton_class` may define one
      #   (`Tpl.singleton_class.class_eval { def included(base) … }`).
      # - `[ENVELOPE_LITERAL_DEFINES_KIND, "*"]` — the class or module body calls a definer (`define_method`,
      #   `attr_*`, `alias_method`, or its `send` spelling) on `self` with a name no literal spells (`define_method(n)`,
      #   `define_method(_1)`), or a string `class_eval` / `module_eval`.
      #
      # The reader adds the rest itself: a hook defined some other way, a body call, a module macro, and a rewritten
      # or open surface. `ScopeIndexer.record_def_body_evidence` calls {.record_hook} once per `def`;
      # {ClassMixinMarks.record} and the eval-call branch of the body walk call {.record_computed}.
      module MixinInstalls
        module_function

        WILDCARD = "*"
        DEFINERS = %i[define_method attr_reader attr_writer attr_accessor attr alias_method].freeze
        STRING_EVALS = %i[class_eval module_eval].freeze
        private_constant :DEFINERS, :STRING_EVALS

        # Files every name on the module a mixin hook `def_node` is defined on: the module `qualified_prefix` names in
        # its singleton context (`side` `:singleton`), or each module its constant receiver may denote.
        def record_hook(def_node, side, qualified_prefix, tables)
          return unless Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(def_node.name)

          receiver = def_node.receiver
          owners = if constant?(receiver) then ScopeIndexer.constant_receiver_candidates(receiver, qualified_prefix)
                   elsif side == :singleton && !qualified_prefix.empty? then [qualified_prefix.join("::")]
                   else []
                   end
          owners.each { |owner| entry(tables, owner, Scope::DiscoveryIndex::ENVELOPE_HOOK_INSTALLS_KIND) }
        end

        # Files every name on the class `self` is in a body (`qualified_prefix`) when the call `node` on it is a
        # definer whose name no literal spells or a string eval, and on `X` when it may define a hook on
        # `X.singleton_class`.
        def record_computed(node, qualified_prefix, tables)
          name, arguments, target = spelled(node)
          singleton_hook(node, name, arguments, target, qualified_prefix, tables)
          return if qualified_prefix.empty? || !self_target?(target) || !computed?(node, name, arguments)

          entry(tables, qualified_prefix.join("::"), Scope::DiscoveryIndex::ENVELOPE_LITERAL_DEFINES_KIND)
        end

        def computed?(node, name, arguments)
          return definer_names(name, arguments).nil? if DEFINERS.include?(name)

          STRING_EVALS.include?(name) && node.block.nil? && !arguments.empty?
        end

        def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

        # A hook defined on `X.singleton_class` (`Tpl.singleton_class.class_eval { def included(base) … }`, or a
        # definer there naming a hook or a computed name): every name on each module `X` (a constant, or `self`) may
        # be.
        def singleton_hook(node, name, arguments, target, qualified_prefix, tables)
          return unless target.is_a?(Prism::CallNode) && target.name == :singleton_class && target.arguments.nil?
          return unless DEFINERS.include?(name) ? defines_hook?(name, arguments) : defines_hook_in?(node.block)

          owner = target.receiver
          owners = if self_target?(owner) then [qualified_prefix.join("::")]
                   elsif constant?(owner) then ScopeIndexer.constant_receiver_candidates(owner, qualified_prefix)
                   else []
                   end
          owners.each do |each|
            entry(tables, each, Scope::DiscoveryIndex::ENVELOPE_HOOK_INSTALLS_KIND) unless each.empty?
          end
        end

        def defines_hook?(name, arguments)
          names = definer_names(name, arguments)
          names.nil? || names.any? { |each| Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(each.to_sym) }
        end

        def defines_hook_in?(block)
          return false unless block.is_a?(Prism::BlockNode)

          Source::NodeWalker.each(block) do |inner|
            return true if inner.is_a?(Prism::DefNode) && Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(inner.name)

            next unless inner.is_a?(Prism::CallNode)

            name, arguments, = spelled(inner)
            return true if name.nil? || (DEFINERS.include?(name) && defines_hook?(name, arguments))
          end
          false
        end

        # The literal names a definer call spells, or nil when one is computed.
        def definer_names(name, arguments)
          spelled = %i[alias_method define_method].include?(name) ? arguments.first(1) : arguments
          names = spelled.map { |argument| literal(argument) }
          names.empty? || names.any?(&:nil?) ? nil : names
        end

        # `[name, arguments, self]` of a call, through its reflective spelling ({Source::ReflectiveCall}): the name is
        # nil when no literal fixes it, and so is the argument list when a splat hides where it starts.
        def spelled(node)
          invocation = Source::ReflectiveCall.invocation(node)
          return [node.name, node.arguments&.arguments || [], node.receiver] unless invocation

          arguments = Source::ReflectiveCall.argument_nodes(invocation)
          [arguments && invocation.method_name, arguments || [], invocation.self_node]
        end

        def self_target?(target) = target.nil? || target.is_a?(Prism::SelfNode) || target == :implicit

        def literal(node)
          node.unescaped if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        def entry(tables, owner, kind)
          ScopeIndexer.record_envelope(tables.envelopes, owner, [kind, WILDCARD], Source::ParameterEnvelope::OPAQUE)
        end

        private_class_method :computed?, :constant?, :singleton_hook, :defines_hook?, :defines_hook_in?,
                             :definer_names, :spelled, :self_target?, :literal, :entry
      end
    end
  end
end
