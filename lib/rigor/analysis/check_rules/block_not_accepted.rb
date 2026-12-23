# frozen_string_literal: true

require "prism"

require_relative "../diagnostic"
require_relative "../../source/parameter_envelope"
require_relative "rule_ids"
require_relative "receiver_predicates"
require_relative "wrong_arity"

module Rigor
  module Analysis
    module CheckRules
      # Issue #4193 — `call.block-not-accepted`: an explicit-receiver call that passes a block to a project `def`
      # whose parameter list ends in `&nil`. Ruby 4.1 raises `ArgumentError` ("no block accepted") on every such
      # call, so the declaration is the evidence and the body is not read.
      #
      # The `def` is the one `call.wrong-arity`'s source lane reaches ({WrongArity.source_definition}, issue #992),
      # under every decline that lane has: a method a real signature declares is left to that signature, and a
      # name with several definitions, an opaque contribution, a `method_missing` hook, an unknown mixin, a
      # project subclass that redefines it without `&nil`, or a refinement in effect is silent.
      #
      # The entry point is {.diagnostic}, called by `CheckRules.call_node_diagnostics`.
      module BlockNotAccepted
        module_function

        def diagnostic(path, call_node, facts, lexical_sites = nil)
          return nil if call_node.receiver.nil?
          return nil unless certain_block?(call_node.block)

          scope = facts.scope
          return nil if scope.nil?
          return nil if ReceiverPredicates.inferred_param_receiver?(call_node, scope)

          receiver_type = facts.receiver_type
          class_name = ReceiverPredicates.concrete_class_name(receiver_type)
          return nil if class_name.nil?
          return nil if ReceiverPredicates.unenumerable_receiver_shape?(receiver_type, class_name, scope)

          kind = receiver_type.is_a?(Type::Singleton) ? :singleton : :instance
          return nil unless declared_no_block?(facts, class_name, kind, lexical_sites)

          build_diagnostic(path, call_node, class_name)
        end

        # A block the call certainly passes: a literal block, or a block-pass of a symbol or lambda literal. Any
        # other block-pass (`&blk`, `&nil`, `&method(:name)`) may evaluate to nil, which passes no block.
        def certain_block?(block)
          case block
          when Prism::BlockNode then true
          when Prism::BlockArgumentNode
            block.expression.is_a?(Prism::SymbolNode) || block.expression.is_a?(Prism::LambdaNode)
          else false
          end
        end

        # Whether the `def` the call reaches declares `&nil`, and nothing the project can see could make another
        # definition the one that runs. Settles the walk's ADR-46 reads the way `call.wrong-arity` does: a silent
        # verdict by the definitions alone, a firing or an ambiguous level by the whole walk.
        def declared_no_block?(facts, class_name, kind, lexical_sites)
          envelope, source_arity = WrongArity.source_definition(facts, class_name, kind)
          return false if source_arity.nil?

          unless Source::ParameterEnvelope.no_block?(envelope)
            envelope.nil? && source_arity.ambiguous? ? source_arity.settle_by_walk : source_arity.settle_by_definitions
            return false
          end

          source_arity.settle_by_walk
          return false unless source_arity.authoritative?(class_name)

          !ReceiverPredicates.refined_redefinition_in_effect?(class_name, facts.call_node, facts.scope, kind,
                                                              lexical_sites)
        end

        def build_diagnostic(path, call_node, class_name)
          Diagnostic.from_message_loc(
            call_node,
            rule: RULE_BLOCK_NOT_ACCEPTED,
            path: path,
            message: "block passed to `#{call_node.name}' on #{class_name}, which accepts no block (`&nil`)",
            severity: :error,
            receiver_type: class_name,
            method_name: call_node.name.to_s
          )
        end

        private_class_method :certain_block?, :declared_no_block?, :build_diagnostic
      end
    end
  end
end
