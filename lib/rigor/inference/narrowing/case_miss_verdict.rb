# frozen_string_literal: true

require "prism"

require_relative "../error_info"
require_relative "../external_ancestor_resolution"
require_relative "../../type"

module Rigor
  module Inference
    module Narrowing
      # Issue #3773 S5 — three-valued static verdict of `condition === miss` (`:matches`, `:no_match`, or `:unknown`)
      # for a recorded miss answer (`nil`, `true`, or `false`).
      #
      # Used by {Narrowing.case_when_scopes} and the miss probe of `===` predicates in {Narrowing.predicate_scopes}
      # so that a narrowing does not conflate "this condition refuses `nil`" with "this condition is unread":
      #
      # - `:matches`: core `===` is known to match `miss` (e.g. `nil`, `NilClass`, `Object`, `Kernel`, `BasicObject`).
      #   The match edge keeps the mark and the non-match edge drops it (even when combined with another condition, as
      #   in `when nil, ""`).
      # - `:no_match`: core `===` is known to refuse `miss` (non-singleton core literals, core literal ranges, and
      #   known non-module classes using `Module#===` that do not include `miss`'s class). The match edge drops the mark
      #   and the non-match edge keeps it.
      # - `:unknown`: the condition cannot be decided statically (variables, calls, lambdas, splats, value constants
      #   such as `Set` or `Proc` constants, modules that could be mixed into `NilClass`/`TrueClass`/`FalseClass`, or
      #   any class/module with a custom `self.===`). Both edges drop the mark (matching pre-S5 behaviour) so a custom
      #   or dynamic `===` that admits `nil` does not report false `possible-nil-receiver` diagnostics.
      module CaseMissVerdict
        SINGLETON_LITERALS = {
          Prism::NilNode => nil,
          Prism::TrueNode => true,
          Prism::FalseNode => false
        }.freeze
        REFUSING_LITERALS = Set[
          Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode,
          Prism::SymbolNode, Prism::InterpolatedSymbolNode,
          Prism::StringNode, Prism::InterpolatedStringNode,
          Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode,
          Prism::ArrayNode, Prism::HashNode
        ].freeze
        REFUSING_RANGE_BOUNDS = Set[
          Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode,
          Prism::StringNode, Prism::InterpolatedStringNode,
          Prism::SymbolNode, Prism::InterpolatedSymbolNode
        ].freeze
        CONSTANT_NODES = Set[Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        DEFAULT_CASE_EQ_OWNERS = Set["Module", "Kernel", "Object", "BasicObject"].freeze
        private_constant :SINGLETON_LITERALS, :REFUSING_LITERALS, :REFUSING_RANGE_BOUNDS,
                         :CONSTANT_NODES, :DEFAULT_CASE_EQ_OWNERS

        module_function

        # Probe edges for a `when` clause over `(kind, name)` bound to its miss answer in `probe`.
        def clause_probe(conditions, probe, kind, name)
          miss_type = read_slot(probe, kind, name)
          return nil unless miss_type.is_a?(Type::Constant)

          edges_for_verdict(clause(conditions, miss_type.value, probe), probe, kind, name)
        end

        # Probe edges for a `recv === arg` call when `arg` targets `miss_target` (`[kind, name]`).
        def predicate_probe(node, scope, miss_target)
          kind, name = miss_target
          current = read_slot(scope, kind, name)
          return [scope, scope] if current.is_a?(Type::Bot)
          return nil unless current.is_a?(Type::Constant)

          verdict = node.safe_navigation? ? :unknown : condition(node.receiver, current.value, scope)
          edges_for_verdict(verdict, scope, kind, name)
        end

        # Combined three-valued verdict of `when c1, c2, ...` (`c1 === miss || c2 === miss || ...`).
        def clause(conditions, miss, scope)
          verdicts = conditions.map { |cond| condition(cond, miss, scope) }
          return :matches if verdicts.include?(:matches)

          verdicts.all?(:no_match) ? :no_match : :unknown
        end

        # Three-valued verdict of `cond === miss` under core `===` semantics.
        def condition(cond, miss, scope)
          node = unwrap_parens(cond)
          if SINGLETON_LITERALS.key?(node.class)
            return SINGLETON_LITERALS[node.class].equal?(miss) ? :matches : :no_match
          end
          return :no_match if refusing_literal?(node)
          return class_verdict(node, miss, scope) if CONSTANT_NODES.include?(node.class)

          :unknown
        end

        # Whether `arg` reads or writes the `[kind, name]` slot currently being probed.
        def targets_slot?(arg, miss_target)
          kind, name = miss_target
          node = unwrap_parens(arg)
          case kind
          when :local
            (node.is_a?(Prism::LocalVariableReadNode) || node.is_a?(Prism::LocalVariableWriteNode)) && node.name == name
          when :ivar
            (node.is_a?(Prism::InstanceVariableReadNode) || node.is_a?(Prism::InstanceVariableWriteNode)) &&
              node.name == name
          else false
          end
        end

        # Maps a three-valued verdict onto the `[match_edge, non_match_edge]` probe scopes for `(kind, name)`.
        # `Bot` on an edge tells {OptimisticOrigin.keep_narrowed_marks} to leave the mark dropped there.
        def edges_for_verdict(verdict, probe, kind, name)
          refused = refuse_slot(probe, kind, name)
          case verdict
          when :matches then [probe, refused]
          when :no_match then [refused, probe]
          else [refused, refused]
          end
        end

        def read_slot(scope, kind, name)
          kind == :local ? scope.local(name) : scope.ivar(name)
        end

        def unwrap_parens(node)
          while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) &&
                node.body.body.size == 1
            node = node.body.body.first
          end
          node
        end

        def refusing_literal?(node)
          return true if REFUSING_LITERALS.include?(node.class)
          return false unless node.is_a?(Prism::RangeNode)

          [node.left, node.right].any? do |bound|
            !bound.nil? && REFUSING_RANGE_BOUNDS.include?(unwrap_parens(bound).class)
          end
        end

        def class_verdict(node, miss, scope)
          node_type = scope.type_of(node)
          return :unknown if node_type && !node_type.is_a?(Type::Singleton)

          class_name =
            node_type.is_a?(Type::Singleton) ? node_type.class_name : Narrowing.lexical_class_name(node, scope)
          return :unknown if class_name.nil?
          return :unknown unless scope.environment.class_known?(class_name) || scope.declared_class?(class_name)
          return :unknown if custom_case_equality?(class_name, scope)

          certainty = Narrowing.class_pattern_certainty(Type::Combinator.constant_of(miss), class_name,
                                                        environment: scope.environment, scope: scope)
          case certainty
          when :yes then :matches
          when :no then scope.environment.rbs_module?(class_name) ? :unknown : :no_match
          else :unknown
          end
        end

        def custom_case_equality?(class_name, scope)
          return true if ErrorInfo.own_case_equality?(class_name, scope)
          return true if scope.discovered_method_through_ancestors?(class_name, :===, :singleton)

          chain_case_equality_overridden?(class_name, scope)
        end

        # Walks the singleton resolution chain (class, superclasses, extended modules, external ancestors) for
        # foreign singleton definers (`def C.===`), open singleton names, unnamed mixins, or RBS `===` overrides.
        def chain_case_equality_overridden?(class_name, scope)
          chain = Scope::ResolutionChain.for(scope, class_name.to_s, :singleton, :methods)
          return true if chain.unnamed_mixin?

          key = [Scope::DiscoveryIndex::ENVELOPE_OBJECT_SINGLETON_KIND, :===]
          open_mark = Scope::DiscoveryIndex::ENVELOPE_OPEN_SINGLETON_NAMES_MARK
          !chain.search(scope) do |entry|
            names = entry.external? ? entry.candidates : [entry.name]
            next true if entry.side == :singleton && names.any? { |n| envelope_defines_eq?(scope, n, key, open_mark) }

            names.any? { |n| rbs_case_equality_on?(n, entry.side, scope) }
          end.nil?
        end

        def envelope_defines_eq?(scope, name, key, open_mark)
          bucket = scope.parameter_envelopes_of(name)
          bucket.key?(key) || bucket.key?(open_mark)
        rescue StandardError
          false
        end

        def rbs_case_equality_on?(class_name, kind, scope)
          definition = ExternalAncestorResolution.method_definition(class_name, :===, kind, scope: scope)
          return false if definition.nil? || !definition.respond_to?(:defined_in)

          owner = definition.defined_in
          !owner.nil? && !DEFAULT_CASE_EQ_OWNERS.include?(owner.to_s.delete_prefix("::"))
        end

        def refuse_slot(probe, kind, name)
          bot = Type::Combinator.bot
          kind == :local ? probe.with_local(name, bot) : probe.with_ivar(name, bot)
        end

        private_class_method :read_slot, :unwrap_parens, :refusing_literal?, :class_verdict,
                             :custom_case_equality?, :chain_case_equality_overridden?, :envelope_defines_eq?,
                             :rbs_case_equality_on?, :refuse_slot
      end
    end
  end
end
