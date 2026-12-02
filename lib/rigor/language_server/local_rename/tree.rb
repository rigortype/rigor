# frozen_string_literal: true

require "prism"

require_relative "../../reflection/local_binding"

module Rigor
  module LanguageServer
    class LocalRename
      # What local rename reads from one Prism tree besides {Reflection::LocalBinding}: which scope encloses which,
      # where a shorthand `x:` ends, which targets a regexp assigns, where a method name is spelled, and the calls in
      # one local scope. It names no class and derives no declaration context.
      class Tree
        # Every Prism node with a `locals` table, mapped to the children it evaluates in the *enclosing* local scope.
        # `spec/rigor/language_server/local_rename_spec.rb` fails when Prism grows a `locals` node this table lacks.
        SCOPE_OUTER_FIELDS = Ractor.make_shareable(
          {
            Prism::ProgramNode => [],
            Prism::BlockNode => [],
            Prism::LambdaNode => [],
            Prism::DefNode => %i[receiver],
            Prism::ClassNode => %i[constant_path superclass],
            Prism::ModuleNode => %i[constant_path],
            Prism::SingletonClassNode => %i[expression]
          }
        )

        # Nodes with a `locals` field that is not a scope's table: `|a; b|` lists its block-locals as nodes.
        NOT_A_SCOPE = [Prism::BlockParametersNode].freeze

        # A block or a lambda sees the locals around it; every other scope sees none.
        SOFT_SCOPES = [Prism::BlockNode, Prism::LambdaNode].freeze

        # Every Prism node that resolves a local through `depth`. The same spec pins this list.
        DEPTH_NODES = [
          Prism::LocalVariableReadNode, Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode,
          Prism::LocalVariableAndWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableTargetNode
        ].freeze

        # The occurrence nodes that declare a local in the scope they stand in, without a `depth`.
        DECLARING_NODES = [*Reflection::LocalBinding::PARAMETER_KINDS.keys, Prism::BlockLocalVariableNode].freeze

        # A constant through which any code can reach the main script's top-level locals.
        TOPLEVEL_BINDING = :TOPLEVEL_BINDING

        REFLECTIVE_NAMES = Reflection::LocalBinding::REFLECTIVE_CALLS
        CODE_EVALUATORS = Reflection::LocalBinding::CODE_EVALUATORS
        private_constant :REFLECTIVE_NAMES, :CODE_EVALUATORS

        def initialize(root)
          @root = root
          @parents = {}.compare_by_identity
          @named_captures = {}.compare_by_identity
          @shorthand_key_ends = {}.compare_by_identity
          @method_names = []
          @toplevel_binding_sites = []
          index(root, nil)
        end

        # True when code in scope `from` can read a local of scope `owner`: `owner` is `from` or encloses it with
        # only blocks and lambdas between.
        def sees?(from, owner)
          scope = from
          until scope.nil?
            return true if scope.equal?(owner)
            return false unless SOFT_SCOPES.include?(scope.class)

            scope = @parents[scope]
          end
          false
        end

        # The byte range of the method name (a call's message or a `def`'s name) under `offset`, or nil.
        def method_name_at(offset)
          @method_names.find { |start, finish| start <= offset && offset < finish } ||
            @method_names.find { |_start, finish| finish == offset }
        end

        def named_capture?(node) = @named_captures.key?(node)

        # The end of the `x:` key when `node` is the implicit value of a shorthand pair, else nil.
        def shorthand_key_end(node) = @shorthand_key_ends[node]

        # Where the local scope `scope_node`, or a block inside it, spells what {Reflection::LocalBinding#reflective?}
        # reports: a call of a reflective name, a string evaluator called with an argument, a literal symbol or string
        # naming either, and for the program scope `TOPLEVEL_BINDING` anywhere in the file. These are the sites a
        # refusal shows; whether to refuse is `reflective?`'s answer, not this list's.
        def reflective_sites(scope_node)
          sites = scope_node.is_a?(Prism::ProgramNode) ? @toplevel_binding_sites.dup : []
          each_in_scope(scope_node) do |node|
            site = reflective_site(node)
            sites << site if site
          end
          sites.sort
        end

        # The receiverless calls of `name` in the local scope `scope_node` or a block inside it.
        def bare_calls(scope_node, name)
          sites = []
          each_in_scope(scope_node) do |node|
            next unless node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == name

            sites << range(node.message_loc || node.location)
          end
          sites
        end

        # The spellings on which Prism's own `depth` and the binding walk disagree: a node Prism resolves to the
        # binding's scope that is not one of its occurrences, an occurrence Prism resolves elsewhere, an occurrence
        # of a node kind this class does not know, and a shorthand the two do not both see. Empty when the walk is
        # closed over the binding.
        def unclassified_sites(binding)
          occurrences = {}.compare_by_identity
          binding.occurrences.each { |occ| occurrences[occ.node] = occ }
          resolved = {}.compare_by_identity
          sites = []
          each_resolved(@root, [], binding.name) do |node, scope|
            next unless scope.equal?(binding.scope_node)

            resolved[node] = true
            sites << range(node.location) unless occurrences.key?(node)
          end
          occurrences.each do |node, occ|
            classified = resolved.key?(node) || DECLARING_NODES.include?(node.class)
            next if classified && occ.shorthand == @shorthand_key_ends.key?(node)

            sites << [occ.start_offset, occ.end_offset]
          end
          sites
        end

        private

        def index(node, scope)
          record(node)
          return node.compact_child_nodes.each { |child| index(child, scope) } unless scope?(node)

          @parents[node] = scope
          outer = outer_children(node)
          node.compact_child_nodes.each { |child| index(child, outer.include?(child) ? scope : node) }
        end

        def record(node)
          case node
          when Prism::MatchWriteNode then node.targets.each { |target| @named_captures[target] = true }
          when Prism::AssocNode then shorthand(node)
          when Prism::CallNode then @method_names << range(node.message_loc) if node.message_loc
          when Prism::DefNode then @method_names << range(node.name_loc)
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            @toplevel_binding_sites << range(node.location) if node.name == TOPLEVEL_BINDING
          end
        end

        def shorthand(node)
          value = node.value
          @shorthand_key_ends[value.value] = node.key.location.end_offset if value.is_a?(Prism::ImplicitNode)
        end

        def scope?(node) = SCOPE_OUTER_FIELDS.key?(node.class)

        def outer_children(node)
          SCOPE_OUTER_FIELDS.fetch(node.class).filter_map { |field| node.public_send(field) }
        end

        # Every node evaluated in the local scope `scope_node` or in a block or lambda inside it. A nested `def`,
        # `class` or `module` body is another scope; its receiver, superclass or `class << x` expression is not.
        def each_in_scope(scope_node, &)
          outer = outer_children(scope_node)
          scope_node.compact_child_nodes.each { |child| each_visible(child, &) unless outer.include?(child) }
        end

        def each_visible(node, &)
          yield node
          children = scope?(node) && !SOFT_SCOPES.include?(node.class) ? outer_children(node) : node.compact_child_nodes
          children.each { |child| each_visible(child, &) }
        end

        def reflective_site(node)
          case node
          when Prism::CallNode
            reflective = REFLECTIVE_NAMES.include?(node.name) ||
                         (CODE_EVALUATORS.include?(node.name) && !node.arguments.nil?)
            range(node.message_loc || node.location) if reflective
          when Prism::SymbolNode, Prism::StringNode
            name = node.unescaped.to_sym
            range(node.location) if REFLECTIVE_NAMES.include?(name) || CODE_EVALUATORS.include?(name)
          end
        end

        # Yields each `depth` node spelling `name` with the scope node Prism's `depth` resolves it to.
        def each_resolved(node, stack, name, &)
          yield node, stack[-1 - node.depth] if DEPTH_NODES.include?(node.class) && node.name == name
          return node.compact_child_nodes.each { |child| each_resolved(child, stack, name, &) } unless scope?(node)

          outer = outer_children(node)
          inner = stack + [node]
          node.compact_child_nodes.each do |child|
            each_resolved(child, outer.include?(child) ? stack : inner, name, &)
          end
        end

        def range(location) = [location.start_offset, location.end_offset]
      end
    end
  end
end
