# frozen_string_literal: true

require "prism"

require_relative "../../source/constant_path"

module Rigor
  module Inference
    module ScopeIndexer
      # Issues #3582 and #3583 — the modules a mixin argument names through a constant its own declaration body binds
      # to them: `HELPER = Polite; include HELPER` mixes in `Polite`, and `MODS = [Loud].freeze; include(*MODS)` mixes
      # in `Loud`, exactly as `include Polite` and `include Loud` written at the include would. {.expand} rewrites the
      # argument list into those constant references, and the include walk records them as it records a written name.
      #
      # The rewrite is the source's own meaning only where the binding is a fact at the include, so each condition
      # below is what makes it one, and any other shape keeps the argument, which the walk reads as a mixin it cannot
      # name, as it did before:
      #
      # - the write is a plain `NAME = …` that is a statement of the same body as the include, ahead of it, and the
      #   include is a statement of that body too (the caller passes the body only for a direct statement): a bare
      #   `NAME` read there finds the body's own constant first, and nothing conditional stands between;
      # - the rvalue is a constant reference for a plain argument, and a frozen array literal of one or more constant
      #   references (`[A, B].freeze`) for a splat (`*NAME`), whose `include(*NAME)` is `include A, B`;
      # - the file writes no other constant of that last segment in any form (a second `NAME =`, `NAME ||=`, a
      #   multiple-assignment target, `self::NAME =`) and passes the name to no `const_set` or `remove_const`, so
      #   the constant is assigned once;
      # - no statement between the write and the include declares or writes the rvalue's first segment, which would
      #   make the reference at the include name another constant than the write read.
      #
      # It reads the file through {#initialize}'s program body once, on the first question.
      class MixinConstantArguments
        WRITE_NODES = [
          Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
          Prism::ConstantOperatorWriteNode, Prism::ConstantTargetNode, Prism::ConstantPathWriteNode,
          Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode,
          Prism::ConstantPathTargetNode
        ].freeze
        DECLARATIONS = [Prism::ClassNode, Prism::ModuleNode].freeze
        BINDERS = (WRITE_NODES + DECLARATIONS).freeze
        CONSTANT_EDITS = %i[const_set remove_const].freeze
        SEND_NAMES = %i[send public_send __send__].freeze
        private_constant :WRITE_NODES, :DECLARATIONS, :BINDERS, :CONSTANT_EDITS, :SEND_NAMES

        def initialize(program)
          @program = program
          @census = nil
        end

        # `arguments` with each argument bound by an earlier statement of `body` replaced by the constant references
        # it stands for; the same Array when none is.
        def expand(call, arguments, body)
          return arguments if body.nil?

          earlier = body.body.first(body.body.index { |statement| statement.equal?(call) })
          expanded = arguments.map { |argument| references(argument, earlier) }
          # No argument bound: the caller's own Array, not a copy of it.
          return arguments if expanded.none?

          expanded.zip(arguments).flat_map { |references, argument| references || [argument] }
        end

        private

        # The constant references `argument` stands for, or nil.
        def references(argument, earlier)
          case argument
          when Prism::ConstantReadNode
            bound(argument.name, earlier) { |rvalue| constant_reference?(rvalue) ? [rvalue] : nil }
          when Prism::SplatNode
            name = argument.expression
            return unless name.is_a?(Prism::ConstantReadNode)

            bound(name.name, earlier) { |rvalue| frozen_references(rvalue) }
          end
        end

        # Yields the rvalue of the one write of `name` among `earlier`, and answers the block's answer when the file
        # writes `name` nowhere else and nothing between the write and the include rebinds what the answer names.
        def bound(name, earlier)
          position = earlier.rindex { |statement| statement.is_a?(Prism::ConstantWriteNode) && statement.name == name }
          # The file census is read only for a name the body writes: most mixin arguments name a module.
          return if position.nil? || census[:writes][name] != 1
          return if census[:edited].include?(name) || census[:edited].include?(ANY)

          answer = yield earlier[position].value
          return if answer.nil?

          between = earlier.drop(position + 1)
          roots = answer.map { |reference| root_segment(reference) }
          answer unless between.any? { |statement| rebinds?(statement, roots) }
        end

        def constant_reference?(node)
          (node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)) &&
            !Source::ConstantPath.qualified_name(node).nil?
        end

        # The elements of `[A, B].freeze`, when every one is a constant reference. An empty one answers no argument,
        # which the walk reads as the call it is, one that names nothing.
        def frozen_references(rvalue)
          return unless rvalue.is_a?(Prism::CallNode) && rvalue.name == :freeze

          array = rvalue.receiver
          return unless array.is_a?(Prism::ArrayNode)
          return unless array.elements.all? { |element| constant_reference?(element) }

          array.elements
        end

        # The first segment a reference is looked up by, or nil for a `::`-rooted one, which no body rebinds.
        def root_segment(reference)
          node = reference
          node = node.parent while node.is_a?(Prism::ConstantPathNode) && node.parent
          node.is_a?(Prism::ConstantReadNode) ? node.name : nil
        end

        def rebinds?(node, roots)
          return false unless node.is_a?(Prism::Node)
          return true if binder?(node) && roots.include?(declared_segment(node))

          node.compact_child_nodes.any? { |child| rebinds?(child, roots) }
        end

        def binder?(node) = BINDERS.any? { |kind| node.is_a?(kind) }

        # The last segment a write or a declaration binds.
        def declared_segment(node)
          node = node.constant_path if DECLARATIONS.any? { |kind| node.is_a?(kind) }
          node = node.target if node.respond_to?(:target) && node.target.is_a?(Prism::ConstantPathNode)
          node.name
        end

        # `{writes: {last segment => count}, edited: Set[names a const_set / remove_const call passes]}` for the file.
        def census
          @census ||= begin
            writes = Hash.new(0)
            edited = Set.new
            scan(@program, writes, edited)
            { writes: writes, edited: edited }
          end
        end

        def scan(node, writes, edited)
          return unless node.is_a?(Prism::Node)

          writes[declared_segment(node)] += 1 if WRITE_NODES.any? { |kind| node.is_a?(kind) }
          edited.merge(edited_names(node)) if node.is_a?(Prism::CallNode)
          node.compact_child_nodes.each { |child| scan(child, writes, edited) }
        end

        # The names a `const_set(:X, …)` / `remove_const(:X)` call, or its `send` spelling, passes, and every name
        # when the name is not a literal.
        def edited_names(call)
          arguments = edit_arguments(call)
          return [] if arguments.nil?

          literal = name_literal(arguments.first)
          literal ? [literal.to_sym] : [ANY]
        end

        # The arguments after the name of a `const_set` / `remove_const` call, its own or a `send`'s; nil for any
        # other call.
        def edit_arguments(call)
          arguments = call.arguments&.arguments || []
          return arguments if CONSTANT_EDITS.include?(call.name)

          arguments.drop(1) if SEND_NAMES.include?(call.name) && edit_literal?(arguments.first)
        end

        def name_literal(node)
          node.unescaped if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        def edit_literal?(node)
          literal = name_literal(node)
          !literal.nil? && CONSTANT_EDITS.any? { |name| name.name == literal }
        end

        ANY = :*
        private_constant :ANY
      end
    end
  end
end
