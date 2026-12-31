# frozen_string_literal: true

require "prism"

require_relative "../error_info"
require_relative "../external_ancestor_resolution"
require_relative "../../environment/core_overlay_tables"
require_relative "../../reflection"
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
      #   RBS-known non-module classes using `Module#===` that do not include `miss`'s class). The match edge drops
      #   the mark and the non-match edge keeps it.
      # - `:unknown`: the condition cannot be decided statically (variables, calls, lambdas, splats, value constants
      #   such as `Set` or `Proc` constants, Ruby-only classes without RBS, modules that could be mixed into
      #   `NilClass`/`TrueClass`/`FalseClass`, or any class/module with a custom `self.===` in source or RBS). Both
      #   edges drop the mark (matching pre-S5 behaviour) so a custom or dynamic `===` that admits `nil` does not
      #   report false `possible-nil-receiver` diagnostics.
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
        RBS_ROOT_ANCESTORS = Set["Class", "Module", "Kernel", "Object", "BasicObject", "PP::ObjectMixin"].freeze
        private_constant :SINGLETON_LITERALS, :REFUSING_LITERALS, :REFUSING_RANGE_BOUNDS,
                         :CONSTANT_NODES, :DEFAULT_CASE_EQ_OWNERS, :RBS_ROOT_ANCESTORS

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

        # Issue #4255 — whether the constant `node` names a class or module of core, stdlib or gem RBS that answers
        # `===` as core does, and that the project neither declares, reopens nor assigns. A project's own classes get a
        # `===` in too many ways to look for.
        def core_case_equality?(node, scope)
          class_name = known_class_name(node, scope)
          !class_name.nil? && !assigned_constant?(node.name.to_s, scope) && library_class?(class_name, scope) &&
            !custom_case_equality?(class_name, scope)
        end

        # Whether the project assigns the name as written: `Number = Integer` resolves to the library's class.
        def assigned_constant?(name, scope)
          scope.in_source_constants.key?(name) || !scope.bound_constant_names(name).empty?
        end

        # Whether `class_name` is known from core, stdlib or gem RBS and the project declares nothing under it.
        def library_class?(class_name, scope)
          Reflection.rbs_class_known?(class_name, scope: scope) && !scope.declared_class?(class_name) &&
            !Reflection.project_declared_class?(class_name, scope: scope)
        end

        # The class or module the constant `node` names, or nil for a value constant or one nothing declares.
        def known_class_name(node, scope)
          node_type = scope.type_of(node)
          return nil if node_type && !node_type.is_a?(Type::Singleton)

          class_name =
            node_type.is_a?(Type::Singleton) ? node_type.class_name : Narrowing.lexical_class_name(node, scope)
          return nil if class_name.nil?

          class_name if scope.environment.class_known?(class_name) || scope.declared_class?(class_name)
        end

        def class_verdict(node, miss, scope)
          class_name = known_class_name(node, scope)
          return :unknown if class_name.nil? || custom_case_equality?(class_name, scope)

          certainty = Narrowing.class_pattern_certainty(Type::Combinator.constant_of(miss), class_name,
                                                        environment: scope.environment, scope: scope)
          case certainty
          when :yes then :matches
          when :no then scope.environment.rbs_module?(class_name) ? :unknown : :no_match
          else :unknown
          end
        end

        def custom_case_equality?(class_name, scope)
          return true if ruby_singleton_case_equality?(class_name, scope)

          rbs_ancestors_case_equality_overridden?(class_name, scope)
        end

        def ruby_singleton_case_equality?(class_name, scope)
          return true if ErrorInfo.own_case_equality?(class_name, scope)
          return true if scope.discovered_method_through_ancestors?(class_name, :===, :singleton)

          chain_case_equality_overridden?(class_name, :singleton, scope)
        end

        def ruby_instance_case_equality?(class_name, scope)
          return true if scope.discovered_method_through_ancestors?(class_name, :===, :instance)
          return true unless scope.user_def_through_ancestors(class_name, :===).first.nil?

          chain_case_equality_overridden?(class_name, :instance, scope)
        end

        # Walks RBS-declared singleton ancestors (superclasses and transitively `extend`ed/`include`d modules) so
        # Ruby-defined `===` on an RBS-declared ancestor is seen even when the Ruby source does not repeat the edge.
        def rbs_ancestors_case_equality_overridden?(class_name, scope)
          defn = Reflection.singleton_definition(class_name, environment: scope.environment)
          return false unless defn&.ancestors

          defn.ancestors.ancestors.any? { |ancestor| rbs_ancestor_overrides_eq?(ancestor, class_name.to_s, scope) }
        rescue StandardError
          false
        end

        def rbs_ancestor_overrides_eq?(ancestor, self_name, scope)
          return false unless ancestor.respond_to?(:name)

          anc_name = ancestor.name.to_s.delete_prefix("::")
          return false if anc_name == self_name || Environment::CoreOverlayTables.overlay_module?(anc_name)

          side = ancestor.is_a?(::RBS::Definition::Ancestor::Singleton) ? :singleton : :instance
          if RBS_ROOT_ANCESTORS.include?(anc_name)
            return scope.discovered_method_through_ancestors?(anc_name, :===, side)
          end

          if side == :singleton
            ruby_singleton_case_equality?(anc_name, scope)
          else
            ruby_instance_case_equality?(anc_name, scope)
          end
        end

        # Walks the Ruby resolution chain (`:singleton` or `:instance`) for singleton/instance `===` envelopes
        # (`def C.===`, `singleton_class.alias_method(:===, ...)`, `C.singleton_class.define_method(:===)`), open names,
        # unnamed mixins, or RBS `===` overrides.
        def chain_case_equality_overridden?(class_name, kind, scope)
          chain = Scope::ResolutionChain.for(scope, class_name.to_s, kind, :methods)
          return true if chain.unnamed_mixin?

          !chain.search(scope) do |entry|
            names = entry.external? ? entry.candidates : [entry.name]
            next true if names.any? { |n| envelope_defines_eq?(scope, n, entry.side) }

            names.any? { |n| rbs_case_equality_on?(n, entry.side, scope) }
          end.nil?
        end

        def envelope_defines_eq?(scope, name, side)
          bucket = scope.parameter_envelopes_of(name)
          if side == :singleton
            bucket.key?(%i[singleton ===]) ||
              bucket.key?([Scope::DiscoveryIndex::ENVELOPE_OBJECT_SINGLETON_KIND, :===]) ||
              bucket.key?(Scope::DiscoveryIndex::ENVELOPE_OPEN_SINGLETON_NAMES_MARK)
          else
            bucket.key?(%i[instance ===]) || bucket.key?(Scope::DiscoveryIndex::ENVELOPE_OPEN_NAMES_MARK)
          end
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

        private_class_method :read_slot, :unwrap_parens, :refusing_literal?, :class_verdict, :known_class_name,
                             :assigned_constant?, :library_class?,
                             :custom_case_equality?, :ruby_singleton_case_equality?, :ruby_instance_case_equality?,
                             :rbs_ancestors_case_equality_overridden?, :rbs_ancestor_overrides_eq?,
                             :chain_case_equality_overridden?, :envelope_defines_eq?, :rbs_case_equality_on?,
                             :refuse_slot
      end
    end
  end
end
