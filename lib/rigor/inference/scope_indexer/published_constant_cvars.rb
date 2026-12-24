# frozen_string_literal: true

require "prism"

require_relative "../../analysis/check_rules/published_constant_guard"
require_relative "../../source/node_children"
require_relative "../../source/symbol_name"
require_relative "../../type"
require_relative "../declaration_walk/rules"
require_relative "../declaration_walk/traversal"
require_relative "census_scope"
require_relative "cvar_hierarchy"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3443 — the class-variable twin of {PublishedConstantIvars}: `{class name => Set[cvar name]}` for a
      # cvar whose class-cvar seed may be a copy of a foreign published constant (`@@mode = AppConfig::MODE` in
      # `def self.setup`, read as `@@mode == :production` in a sibling). {.seed_published_constant_cvars} is the
      # entry `ScopeIndexer.index` calls once the file's constant tables are seeded; {Collector} is the walk it runs.
      #
      # The census keys each write exactly as the class-cvar census ({ClassCvarsCollector}) does, by the lexical
      # cref of a `def` or a class body, and joins it along the same in-file superclass tree ({CvarHierarchy}), so a
      # mark follows the class-cvar seed it rides on: a subclass whose entry the tree join unioned with a
      # superclass's `@@mode = MODE` is marked too. It over-approximates in the withholding direction: every write
      # form counts (`@@x ||= MODE`, `@@x += …`, a class-body write, `class_variable_set`), and an open tree marks
      # each of its members. The mark can only withhold a finding, so neither can manufacture one.
      module PublishedConstantCvars
        module_function

        # Runs only when the project published something and the file's class-cvar census seeds at least one
        # `Type::Constant`: a seed that is not a constant never folds a predicate, so there is nothing to withhold.
        def seed_published_constant_cvars(seeded_scope, root)
          return seeded_scope if seeded_scope.published_constant_names.empty?

          cvars = seeded_scope.discovery.class_cvars
          return seeded_scope unless cvars.any? { |_, entries| entries.any? { |_, type| type.is_a?(Type::Constant) } }

          collector = Collector.new
          DeclarationWalk.run(root, [collector],
                              DeclarationWalk::Context.root(scope: seeded_scope, nesting: EMPTY_NESTING))
          table = marked_cvars(collector.joined_table(seeded_scope), cvars)
          return seeded_scope if table.empty?

          seeded_scope.with_discovery(seeded_scope.discovery.with(published_constant_cvars: table))
        end

        # The census as the discovery index holds it: a class's cvar is marked when some write of it in the class's
        # tree is rooted (the joined row is not {NOT_ROOTED}) and the class-cvar census seeds it with a constant.
        def marked_cvars(joined, cvars)
          joined.filter_map do |class_name, entries|
            seeds = cvars[class_name] || {}
            names = entries.filter_map do |name, rooted|
              name if rooted != NOT_ROOTED && seeds[name].is_a?(Type::Constant)
            end
            [class_name, names.to_set.freeze] unless names.empty?
          end.to_h.freeze
        end

        # A write's row is a type so {CvarHierarchy.join} can union it across a tree as it unions the class-cvar
        # census's: `Constant[true]` for a rooted write, {NOT_ROOTED} for any other. A joined row equal to
        # {NOT_ROOTED} saw no rooted write; a union with `Constant[true]`, or the `Dynamic` an open tree adds, did.
        ROOTED = Type::Combinator.constant_of(true)
        NOT_ROOTED = Type::Combinator.constant_of(false)

        # The census walk: a `def` body's cvar writes and a `class` / `module` body's own, each under the lexical
        # cref {ClassCvarsCollector} keys the same write by, with the headers {CvarHierarchy} joins along.
        class Collector
          include DeclarationWalk::Collector

          def initialize
            @table = {}
            @headers = CvarHierarchy.headers
          end

          def on_declaration(node, context, body)
            PublishedConstantCvars.gather_body(node.body, body.prefix, body.scope, @table)
            CvarHierarchy.record(@headers, node, context, body)
            DeclarationWalk::DESCEND
          end

          def on_def(node, context)
            PublishedConstantCvars.gather_def(node, context.prefix, context.scope, @table)
            DeclarationWalk::DECLINE
          end

          # The rows joined along each class's in-file superclass tree.
          def joined_table(scope) = CvarHierarchy.join(@table, @headers, scope)
        end

        def gather_def(def_node, qualified_prefix, scope, table)
          return if def_node.body.nil? || qualified_prefix.empty?

          class_name = qualified_prefix.join("::")
          body_scope = CensusScope.census_body_scope(scope, qualified_prefix, Type::Combinator.nominal_of(class_name))
          gather(def_node.body, body_scope, class_name, table)
        end

        def gather_body(body, qualified_prefix, scope, table)
          return if body.nil? || qualified_prefix.empty?

          class_name = qualified_prefix.join("::")
          body_scope = CensusScope.census_body_scope(scope, qualified_prefix, Type::Combinator.singleton_of(class_name))
          gather(body, body_scope, class_name, table)
        end

        # Every cvar write below `node` up to the next `def`, `class` or `module`, which their own events enter.
        def gather(node, scope, class_name, table)
          return unless node.is_a?(Prism::Node)

          case node
          when Prism::ClassVariableWriteNode, Prism::ClassVariableOrWriteNode,
               Prism::ClassVariableAndWriteNode, Prism::ClassVariableOperatorWriteNode
            record(table, class_name, node.name, node.value, scope)
          when Prism::ClassVariableTargetNode
            record(table, class_name, node.name, nil, scope)
          when Prism::CallNode
            gather_reflective(node, scope, class_name, table)
          end
          return if ClassIvarIndex::IVAR_BARRIER_NODES.any? { |klass| node.is_a?(klass) }

          node.rigor_each_child { |child| gather(child, scope, class_name, table) }
        end

        # `class_variable_set(:@@x, v)` on an implicit or `self` receiver, as the class-cvar census reads it.
        def gather_reflective(node, scope, class_name, table)
          return unless node.name == :class_variable_set && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))

          args = node.arguments&.arguments
          return unless args&.size == 2

          name_node, value = args
          literal = name_node.is_a?(Prism::SymbolNode) || name_node.is_a?(Prism::StringNode)
          name = Source::SymbolName.of(name_node.unescaped) if literal
          record(table, class_name, name, value, scope) if name
        end

        def record(table, class_name, name, value, scope)
          rooted = !value.nil? && Analysis::CheckRules::PublishedConstantGuard.rooted?(value, scope)
          entries = (table[class_name] ||= {})
          entries[name] = rooted || entries[name] == ROOTED ? ROOTED : NOT_ROOTED
        end

        private_class_method :marked_cvars, :gather, :gather_reflective, :record
      end
    end
  end
end
