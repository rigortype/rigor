# frozen_string_literal: true

require "prism"

require_relative "../../source/constant_path"
require_relative "../../source/reflective_call"
require_relative "../../source/symbol_name"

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
      #   make the reference at the include name another constant than the write read;
      # - the reference is not `::`-rooted, and no declaration enclosing the include (its own class or module and each
      #   one around it) declares or writes the reference's first segment anywhere in its body in this file. The
      #   rewritten name is resolved as a written mixin name is, which drops a leading `::` (#2483) and does not search
      #   the include's own class (#3177), so a reference one of those would read differently is declined (#3698's
      #   review).
      #
      # A rewrite answers the first segment of each reference it wrote ({#expand}), which the include walk lists on the
      # owner's `:bound` side: `ScopeIndexer#guard_bound_mixins!` declines the edge when another file declares that
      # segment in one of the include's lexical scopes.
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
        private_constant :WRITE_NODES, :DECLARATIONS, :BINDERS, :CONSTANT_EDITS

        # #3698's review — marks the instance side of each owner whose `:bound` side ({MixinAccumulator#bind}) lists a
        # first segment the project declares anywhere below the top level: a class, a module or a written constant
        # named `…::<segment>`. Ruby's lookup of the reference searches the include's lexical scopes and then the
        # ancestors of its class (a superclass's module, a module an included module holds) before the top level, and
        # a written mixin name's resolution searches neither the class itself (#3177) nor its ancestors (#3705). Any
        # such declaration may therefore be what Ruby reads, so the side lists the unnamed marker, as it did before the
        # rewrite. `declared_tables` answers the tables whose keys are every qualified name the project declares or
        # writes; it is called only when some owner lists a segment. Called once per project, after the fold
        # (`ScopeIndexer#finalize_def_index`).
        def self.guard(unpositioned, declared_tables)
          nested = nil
          unpositioned.each_value do |sides|
            roots = sides[MixinAccumulator::BOUND]
            next if roots.nil? || roots.empty?

            nested ||= nested_segments(declared_tables.call)
            next unless roots.any? { |root| nested.include?(root) }

            sides[:include] = (sides[:include] || []) | [MixinAccumulator::WILDCARD, MixinAccumulator::UNNAMED]
          end
        end

        # The last segments of the qualified names below the top level, over the keys of each table.
        def self.nested_segments(tables)
          segments = Set.new
          tables.each do |table|
            table.each_key do |name|
              separator = name.rindex("::")
              segments << name[(separator + 2)..] if separator
            end
          end
          segments
        end
        private_class_method :nested_segments

        def initialize(program)
          @program = program
          @census = nil
          @enclosing = nil
        end

        # `[arguments, roots]`: `arguments` with each argument bound by an earlier statement of `body` replaced by the
        # constant references it stands for (the same Array when none is), and the first segment of each reference
        # written (empty when none is).
        def expand(call, arguments, body)
          return [arguments, NO_ROOTS] if body.nil?

          earlier = body.body.first(body.body.index { |statement| statement.equal?(call) })
          expanded = arguments.map { |argument| references(argument, earlier, body) }
          # No argument bound: the caller's own Array, not a copy of it.
          return [arguments, NO_ROOTS] if expanded.none?

          written = expanded.zip(arguments).flat_map { |references, argument| references || [argument] }
          [written, expanded.compact.flatten(1).map { |reference| root_segment(reference).to_s }.uniq]
        end

        private

        # The constant references `argument` stands for, or nil.
        def references(argument, earlier, body)
          case argument
          when Prism::ConstantReadNode
            bound(argument.name, earlier, body) { |rvalue| constant_reference?(rvalue) ? [rvalue] : nil }
          when Prism::SplatNode
            name = argument.expression
            return unless name.is_a?(Prism::ConstantReadNode)

            bound(name.name, earlier, body) { |rvalue| frozen_references(rvalue) }
          end
        end

        # Yields the rvalue of the one write of `name` among `earlier`, and answers the block's answer when the file
        # writes `name` nowhere else and nothing between the write and the include rebinds what the answer names.
        def bound(name, earlier, body)
          position = earlier.rindex { |statement| statement.is_a?(Prism::ConstantWriteNode) && statement.name == name }
          # The file census is read only for a name the body writes: most mixin arguments name a module.
          return if position.nil? || census[:writes][name] != 1
          return if census[:edited].include?(name) || census[:edited].include?(ANY)

          answer = yield earlier[position].value
          return if answer.nil?

          roots = answer.map { |reference| root_segment(reference) }
          answer unless roots.include?(nil) || redirected?(roots, body, earlier.drop(position + 1))
        end

        # Whether a declaration enclosing the include binds one of `roots` anywhere in its body, or, for an include of
        # the file's top level, which no declaration encloses, a statement `between` the write and the include does.
        def redirected?(roots, body, between)
          declarations = enclosing(body)
          return between.any? { |statement| rebinds?(statement, roots) } if declarations.empty?

          declarations.any? { |declaration| rebinds?(declaration.body, roots) }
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

        # The first segment a reference is looked up by, or nil for a `::`-rooted one, which the caller declines.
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

        # The class and module declarations whose body holds `body`, innermost last: the lexical scopes of a statement
        # of `body`. Built over the file once, on the first question.
        def enclosing(body)
          @enclosing ||= {}.compare_by_identity.tap { |table| index_declarations(@program, [], table) }
          @enclosing[body] || NO_DECLARATIONS
        end

        def index_declarations(node, stack, table)
          return unless node.is_a?(Prism::Node)

          case node
          when Prism::ClassNode, Prism::ModuleNode
            stack += [node]
            table[node.body] = stack if node.body
          end
          node.compact_child_nodes.each { |child| index_declarations(child, stack, table) }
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
          [literal || ANY]
        end

        # The arguments a `const_set` / `remove_const` call passes, its own or those of a reflective spelling that names
        # it by a literal (`send(:remove_const, :X)`, read through {Source::ReflectiveCall}); an empty list when a splat
        # hides them, which reads as every name; nil for any other call.
        def edit_arguments(call)
          return call.arguments&.arguments || NO_ARGUMENTS if CONSTANT_EDITS.include?(call.name)

          invocation = Source::ReflectiveCall.invocation(call)
          return if invocation.nil? || !CONSTANT_EDITS.include?(invocation.method_name)

          Source::ReflectiveCall.argument_nodes(invocation) || NO_ARGUMENTS
        end

        def name_literal(node)
          Source::SymbolName.of(node.unescaped) if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        ANY = :*
        NO_ROOTS = [].freeze
        NO_DECLARATIONS = [].freeze
        NO_ARGUMENTS = [].freeze
        private_constant :ANY, :NO_ROOTS, :NO_DECLARATIONS, :NO_ARGUMENTS
      end
    end
  end
end
