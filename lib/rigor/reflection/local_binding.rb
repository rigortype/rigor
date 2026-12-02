# frozen_string_literal: true

require "prism"

module Rigor
  module Reflection
    # Issue #3561 (#143 S1) — one local variable, parameter or block parameter of a parsed file, as Prism scopes it:
    # the scope that owns it, its declaration, and every occurrence of it in source order. It reads the Prism tree
    # alone: no discovery fold, no typing.
    #
    # A binding is a name in one local scope: a program, a `def`, a `class` / `module` / `class << x` body, a block or
    # a lambda. Prism resolves each read and write to its scope by `depth` (how many block or lambda scopes up), so
    # a block parameter shadows an outer local, a write in a block to an outer local is an occurrence of the outer
    # binding, and a `def` or `class` body sees nothing outside it. The declaration is the binding's declaring
    # occurrence (a parameter, a block-local `|;x|`, a write, an operator write, an assignment target) with the
    # smallest offset: the one Ruby's parser met first.
    #
    # The implicit block parameters are not bindings: the implicit `it` (an `ItLocalVariableReadNode`, by node type,
    # never by name) and the numbered parameters `_1`..`_9` answer `:implicit_local` from {.at}. An `it` that reads
    # an ordinary local named `it` is an ordinary read.
    #
    # `...` and an anonymous `*`, `**` or `&` parameter are bindings with the names `:"..."`, `:*`, `:**` and `:&`;
    # an occurrence of `...` as an argument is an occurrence of the `...` parameter. An anonymous `*`, `**` or `&`
    # argument is not resolved (it shares its node with patterns and multiple assignment), so it is no occurrence.
    #
    # Shared with local rename (#2730 R1, ADR-136): {.index} answers every binding of a tree, {#occurrences} every
    # spelling of one, with its role and how many block scopes below the owning scope it stands, and
    # {#reflective?} whether the owning scope's text may read or write locals by name.
    class LocalBinding
      # One spelling of a binding. `start_offset` / `end_offset` are the byte range of the name alone; `node` is the
      # Prism node it was read from, whose location is the whole construct (`x = 1`, `o: 1`). `role` is one of
      # `:parameter`, `:block_local`, `:write`, `:operator_write`, `:target`, `:read`, `:forwarding`. `depth` is the
      # number of block or lambda scopes between the occurrence and the owning scope: 0 in the scope itself.
      Occurrence = Data.define(:node, :role, :start_offset, :end_offset, :depth) do
        def declaring? = DECLARING_ROLES.include?(role)
      end

      # The roles that can introduce a binding. A read never does.
      DECLARING_ROLES = %i[parameter block_local write operator_write target].freeze

      # The parameter node types, mapped to the kind {#kind} reports for a binding they declare.
      PARAMETER_KINDS = {
        Prism::RequiredParameterNode => :required,
        Prism::OptionalParameterNode => :optional,
        Prism::RestParameterNode => :rest,
        Prism::RequiredKeywordParameterNode => :keyword_required,
        Prism::OptionalKeywordParameterNode => :keyword_optional,
        Prism::KeywordRestParameterNode => :keyword_rest,
        Prism::BlockParameterNode => :block,
        Prism::ForwardingParameterNode => :forwarding
      }.freeze

      # Calls that may read or write a local by name, or run code that does. Matched by method name whatever the
      # receiver, so a `Proc#binding` call refuses too.
      REFLECTIVE_CALLS = %i[
        binding local_variables local_variable_get local_variable_set local_variable_defined?
        eval instance_eval class_eval module_eval
      ].freeze

      # The scopes a local cannot be seen across. A block or lambda scope can see its enclosing scope's locals.
      HARD_SCOPES = [Prism::ProgramNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode,
                     Prism::SingletonClassNode].freeze
      private_constant :HARD_SCOPES

      NUMBERED_PARAMETER = /\A_[1-9]\z/
      private_constant :NUMBERED_PARAMETER

      attr_reader :name, :scope_node

      # Every binding of the tree under `root`, in the order their first occurrence was met.
      def self.index(root) = Walker.new.walk(root)

      # What the name under byte `offset` of the tree under `root` refers to: a {LocalBinding}, `:implicit_local` for
      # the implicit `it` or a numbered parameter, or nil when no local, parameter or block parameter is under it.
      # An offset at the end of a name addresses that name, as a cursor right after a word does.
      def self.at(root, offset)
        walker = Walker.new
        bindings = walker.walk(root)
        name_at(bindings, walker.implicit) { |start, finish| start <= offset && offset < finish } ||
          name_at(bindings, walker.implicit) { |_start, finish| finish == offset }
      end

      def self.name_at(bindings, implicit)
        return :implicit_local if implicit.any? { |range| yield(range.begin, range.end) }

        bindings.find do |binding|
          binding.occurrences.any? { |occ| yield(occ.start_offset, occ.end_offset) }
        end
      end
      private_class_method :name_at

      def initialize(name:, scope_node:)
        @name = name
        @scope_node = scope_node
        @occurrences = []
        @reflective = false
      end

      # Every occurrence, in source order.
      def occurrences = @occurrences.sort_by(&:start_offset)

      # The occurrence that declares the binding, or nil when none does (no occurrence declares; Ruby has no such
      # binding).
      def declaration = occurrences.find(&:declaring?)

      # The parameter kind (see {PARAMETER_KINDS}) when the declaration is a parameter, `:block_local` for `|;x|`,
      # else `:local`.
      def kind
        declared = declaration
        return :local if declared.nil?
        return :block_local if declared.role == :block_local

        PARAMETER_KINDS.fetch(declared.node.class, :local)
      end

      # True when the owning scope, or a block or lambda inside it, calls a {REFLECTIVE_CALLS} name: the scope's
      # locals may then be read or written by a name no occurrence spells.
      def reflective? = @reflective

      # @api private — the walker's writers.
      def add(occurrence) = @occurrences << occurrence

      # @api private
      def mark_reflective! = (@reflective = true)

      # One pass over a tree: each scope's bindings, the implicit parameter ranges, and the scopes that call a
      # reflective method.
      class Walker
        # The byte ranges of the implicit `it` and the numbered parameters.
        attr_reader :implicit

        Frame = Struct.new(:node, :bindings, :reflective, :hard)
        private_constant :Frame

        def initialize
          @bindings = []
          @frames = []
          @implicit = []
        end

        def walk(root)
          visit(root)
          @bindings
        end

        private

        def visit(node)
          return if node.nil?

          case node
          when Prism::ProgramNode, Prism::BlockNode, Prism::LambdaNode
            scoped(node) { visit_all(node.compact_child_nodes) }
          when Prism::DefNode
            visit(node.receiver)
            scoped(node) { visit_all([node.parameters, node.body]) }
          when Prism::ClassNode
            visit_all([node.constant_path, node.superclass])
            scoped(node) { visit(node.body) }
          when Prism::ModuleNode
            visit(node.constant_path)
            scoped(node) { visit(node.body) }
          when Prism::SingletonClassNode
            visit(node.expression)
            scoped(node) { visit(node.body) }
          else
            record(node)
            visit_all(node.compact_child_nodes)
          end
        end

        def visit_all(nodes) = nodes.each { |child| visit(child) }

        def scoped(node)
          @frames << Frame.new(node, {}, false, HARD_SCOPES.include?(node.class))
          yield
          frame = @frames.pop
          frame.bindings.each_value(&:mark_reflective!) if frame.reflective
        end

        def record(node)
          case node
          when Prism::LocalVariableReadNode then read(node)
          when Prism::ItLocalVariableReadNode then @implicit << span(node.location.start_offset, 2)
          when Prism::LocalVariableWriteNode then by_depth(node, :write, node.name_loc.start_offset)
          when Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
               Prism::LocalVariableOperatorWriteNode
            by_depth(node, :operator_write, node.name_loc.start_offset)
          when Prism::LocalVariableTargetNode then by_depth(node, :target, node.location.start_offset)
          when Prism::BlockLocalVariableNode then declare(node, node.name, :block_local, node.location.start_offset)
          when *PARAMETER_KINDS.keys then parameter(node)
          when Prism::ForwardingArgumentsNode then forwarding(node)
          when Prism::CallNode then reflective_call if REFLECTIVE_CALLS.include?(node.name)
          end
        end

        def read(node)
          if NUMBERED_PARAMETER.match?(node.name)
            @implicit << span(node.location.start_offset, node.name.to_s.bytesize)
          else
            by_depth(node, :read, node.location.start_offset)
          end
        end

        # A parameter: named, or one of the anonymous `*`, `**`, `&` and `...`, whose occurrence is the whole node.
        def parameter(node)
          name = node.respond_to?(:name) ? node.name : nil
          if name.nil?
            location = node.location
            add(current, anonymous_name(node), node, :parameter, location.start_offset, location.end_offset, 0)
          else
            start = node.respond_to?(:name_loc) ? node.name_loc.start_offset : node.location.start_offset
            declare(node, name, :parameter, start)
          end
        end

        def anonymous_name(node)
          case node
          when Prism::ForwardingParameterNode then :"..."
          when Prism::RestParameterNode then :*
          when Prism::KeywordRestParameterNode then :**
          else :&
          end
        end

        # A `...` argument belongs to the nearest scope that declares `...`.
        def forwarding(node)
          depth = @frames.reverse_each.find_index { |frame| frame.bindings.key?(:"...") }
          return if depth.nil?

          location = node.location
          add(@frames[-1 - depth], :"...", node, :forwarding, location.start_offset, location.end_offset, depth)
        end

        def declare(node, name, role, start)
          add(current, name, node, role, start, start + name.to_s.bytesize, 0)
        end

        def by_depth(node, role, start)
          frame = @frames[-1 - node.depth]
          return if frame.nil?

          add(frame, node.name, node, role, start, start + node.name.to_s.bytesize, node.depth)
        end

        def add(frame, name, node, role, start, finish, depth)
          binding = frame.bindings[name] ||= LocalBinding.new(name: name, scope_node: frame.node).tap do |created|
            @bindings << created
          end
          binding.add(Occurrence.new(node: node, role: role, start_offset: start, end_offset: finish, depth: depth))
        end

        # A reflective call marks every scope from the current one out to the nearest hard scope: a block's
        # `binding` sees the locals of the scopes around it.
        def reflective_call
          @frames.reverse_each do |frame|
            frame.reflective = true
            break if frame.hard
          end
        end

        def current = @frames.last

        def span(start, length) = (start...(start + length))
      end
    end
  end
end
