# frozen_string_literal: true

require "prism"

require_relative "mixin_accumulator"
require_relative "../../scope/discovery_index"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3567 (ADR-136 WD3) — an `include`, `prepend` or `extend` outside a method body on a receiver that is no
      # constant and no lexical `self` (`item.extend(M)`, `[Item].each { |k| k.prepend(M) }`,
      # `obj.singleton_class.include(M)`) mixes `M` into an object or a class no table names, as a method body's
      # `extend` does (`ScopeIndexer.record_def_body_evidence`): `M` takes
      # {Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK}. An argument that may be any module (a local, a call, a
      # splat) marks {MixinAccumulator::UNNAMED}, which no module declares, so the reader opens every name
      # (`DefinerCandidates.object_extended`); `self` marks the enclosing module, and a literal that cannot be a module
      # (a symbol, a string, a number, a hash) marks nothing.
      #
      # Two functions, both called from `ScopeIndexer.record_surface_evidence`: {.receiver?} picks the call, {.record}
      # marks its arguments. They call back five functions left in `scope_indexer.rb`, recognisers and the recorder the
      # other walkers use too: `ScopeIndexer.lexical_self_receiver?`, `singleton_class_of_receiver?`,
      # `mixin_call_view`, `constant_receiver_candidates` and `record_surface_mark`. `scope_indexer.rb` requires this
      # file, and this file does not require it back.
      module ObjectExtensionMarks
        module_function

        # Mixin arguments Ruby raises on, which therefore mix nothing in.
        NOT_MODULE_ARGUMENTS = [
          Prism::SymbolNode, Prism::InterpolatedSymbolNode, Prism::StringNode, Prism::InterpolatedStringNode,
          Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::ArrayNode,
          Prism::HashNode, Prism::KeywordHashNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode,
          Prism::RegularExpressionNode, Prism::RangeNode, Prism::LambdaNode, Prism::BlockArgumentNode
        ].freeze
        private_constant :NOT_MODULE_ARGUMENTS

        # A receiver an object or a class no table names stands behind: neither a constant nor lexical `self`, nor the
        # `singleton_class` of one (a class's own singleton, which the extends walk records).
        def receiver?(receiver)
          return false if ScopeIndexer.lexical_self_receiver?(receiver)
          return false if constant?(receiver)
          return true unless ScopeIndexer.singleton_class_of_receiver?(receiver)

          object = receiver.receiver
          !(ScopeIndexer.lexical_self_receiver?(object) || constant?(object))
        end

        # Marks each module the mixin call `node` may add.
        def record(node, qualified_prefix, tables)
          _kind, arguments, = ScopeIndexer.mixin_call_view(node)
          return if arguments.nil?

          arguments.each do |argument|
            next if NOT_MODULE_ARGUMENTS.any? { |kind| argument.is_a?(kind) }

            names = ScopeIndexer.constant_receiver_candidates(argument, qualified_prefix)
            if names.empty?
              names = argument.is_a?(Prism::SelfNode) && !qualified_prefix.empty? ? [qualified_prefix.join("::")] : nil
            end
            (names || [MixinAccumulator::UNNAMED]).each do |name|
              ScopeIndexer.record_surface_mark(tables, name, Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK)
            end
          end
        end

        def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
        private_class_method :constant?
      end
    end
  end
end
