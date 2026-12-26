# frozen_string_literal: true

require "prism"
require_relative "../source/node_children"
require_relative "clause_content_floor"
require_relative "control_flow_edges"
require_relative "stored_block_call"
require_relative "indexed_narrowing"
require_relative "mutation_widening"
require_relative "narrowing"
require_relative "unshown_writes"

module Rigor
  module Inference
    # ADR-139 slice E1 (#3789): the raise sources of a `begin` body — the scopes a rescue clause can be entered from.
    #
    # A source is the body's entry, the scope each node of the body's frame is entered with, each statement's
    # post-scope, or the body's exit. No may-raise predicate exists yet (ADR-138's run-point predicate), so every
    # evaluated node is treated as one; extra sources only floor. The statement post-scope is ADR-139 WD3's interim
    # source: it covers a write and a raise inside one step that no node entry sees.
    #
    # The body's frame is its own statements and the bodies of the blocks its calls hold. A `def`, class or module
    # body, a `->` literal, `BEGIN`/`END` and a stored block (`lambda { }`, `define_method`, `Thread.new`, …;
    # {StoredBlockCall}) run nothing at their literal, so no node under them is a source.
    #
    # A source inside a block carries a view: the local names the enclosing blocks declare. Such a source abstains on
    # a fact keyed on one of those names (the outer variable of that name cannot be written while it is shadowed),
    # and on an instance-variable fact when the block runs on another `self` (`Class.new do … end`), whose entry
    # empties the instance-variable state without any code touching it, or may (a block entered with an opaque
    # `self`: `instance_exec`, `instance_eval`, or one handed to a method not proven to keep `self`).
    #
    # A source inside a block also abstains on an indexed or method-chain fact unless the outermost enclosing block
    # writes that fact's chain syntactically ({View#writes}): an attribute or index write on its root, a reassignment
    # of the root, or a shape mutator on it. A block that only reads the chain still loses the fact inside its own
    # body (any call on the root invalidates it, #3807), and dropping it at the rescue entry would report on a
    # correct program; abstaining keeps the answer the clause had before ADR-139 E1.
    module RaiseSources
      # The node classes {ControlFlowEdges::NODE_EDGES} gives only a `frame` or only a `deferred` edge.
      BARRIER_CLASSES = ControlFlowEdges::NODE_EDGES.filter_map do |name, kinds|
        Prism.const_get(name) if [%i[frame], %i[deferred]].include?(kinds)
      end.to_set.freeze

      ABSENT = Object.new.freeze
      NONE = [].freeze
      BINDING_KINDS = { locals: :local, ivars: :ivar, cvars: :cvar, globals: :global }.freeze
      private_constant :ABSENT, :NONE

      # The view of a node inside a block: `locals`, the names the enclosing blocks declare, and `writes`, the chains
      # the outermost enclosing block writes — `[:attr, kind, name, method]`, `[:index, kind, name]` and
      # `[:root, kind, name]` for a root `kind` of `:local` or `:ivar`. An or-write (`o.r ||= v`, `h[k] ||= v`) is
      # `:attr_or` / `:index_or`: it writes only when the slot reads `nil` or `false`.
      View = Data.define(:locals, :writes)

      ROOT_WRITE_NODES = {
        Prism::LocalVariableWriteNode => :local, Prism::LocalVariableOperatorWriteNode => :local,
        Prism::LocalVariableOrWriteNode => :local, Prism::LocalVariableAndWriteNode => :local,
        Prism::LocalVariableTargetNode => :local,
        Prism::InstanceVariableWriteNode => :ivar, Prism::InstanceVariableOperatorWriteNode => :ivar,
        Prism::InstanceVariableOrWriteNode => :ivar, Prism::InstanceVariableAndWriteNode => :ivar,
        Prism::InstanceVariableTargetNode => :ivar
      }.freeze
      ATTR_COMPOUND_NODES = [Prism::CallOperatorWriteNode, Prism::CallAndWriteNode].freeze
      INDEX_WRITE_NODES = [Prism::IndexOperatorWriteNode, Prism::IndexAndWriteNode, Prism::IndexTargetNode].freeze
      # An attribute writer's name: an identifier and `=`, which leaves out `==`, `<=`, `!=` and `[]=`.
      ATTR_WRITER_NAME = /\A[A-Za-z_][A-Za-z0-9_]*=\z/
      private_constant :ROOT_WRITE_NODES, :ATTR_COMPOUND_NODES, :INDEX_WRITE_NODES, :ATTR_WRITER_NAME

      # The sources one evaluation of a `begin` body records, in order: `scopes` and `views` are parallel, seeded with
      # the body's entry under a nil view. `parts` are the nodes the clause runs after, whose writes no source may show
      # ({#written}).
      Collector = Data.define(:parts, :frame, :entry, :scopes, :views) do
        # The {UnshownWrites::Writes} of the parts. One walk per call: an edge asks once and hands the answer on.
        def written = UnshownWrites.of(parts)

        # Records `scope` as the source entered at `node` when `node` is in the frame and the last source is not the
        # identical scope under the identical view. Returns whether it recorded.
        def record(node, scope) # rubocop:disable Naming/PredicateMethod -- it records; the answer says whether it did
          view = frame.fetch(node, ABSENT)
          return false if view.equal?(ABSENT)
          return false if scopes.last.equal?(scope) && views.last.equal?(view)

          scopes << scope
          views << view
          true
        end

        # Records the body's exit, `scope`, under a nil view.
        def push(scope)
          return if scopes.last.equal?(scope) && views.last.nil?

          scopes << scope
          views << nil
        end

        # Whether every source that does not abstain on `key` yields the identical `object` from the block, which
        # reads the fact table of the source it is given.
        # `table` is `:indexed` or `:chain`, the fact table `key` belongs to.
        def fact_identical?(key, object, table)
          index = 0
          while index < scopes.size
            scope = scopes[index]
            return false unless abstains?(scope, views[index], key, table, object) || yield(scope).equal?(object)

            index += 1
          end
          true
        end

        # Whether the block holds for every source's scope and view.
        def every?
          index = 0
          while index < scopes.size
            return false unless yield(scopes[index], views[index])

            index += 1
          end
          true
        end

        # `acc` folded over each source's scope and view, in order.
        def fold(acc)
          scopes.each_with_index { |scope, index| acc = yield(acc, scope, views[index]) }
          acc
        end

        # The names of the binding table `field` (`:locals`, `:ivars`, `:cvars` or `:globals`) that some source binds to
        # another object than the body's entry does, or that only one of the two binds.
        def moved_names(field)
          table = RaiseSources.binding_table(entry, field)
          moved = nil
          seen = table
          scopes.each_with_index do |scope, index|
            bound = RaiseSources.binding_table(scope, field)
            next if bound.equal?(seen) || bound.equal?(table)

            seen = bound if views[index].nil?
            moved = collect_moved(field, table, bound, index, moved)
          end
          moved || NONE
        end

        # Whether the source `scope` under `view` says nothing of the variable: a local the enclosing blocks declare,
        # or an instance variable of a block that runs, or may run, on another `self`.
        def silent?(kind, name, scope, view)
          return false if view.nil?

          case kind
          when :local then view.locals.include?(name)
          when :ivar then scope.opaque_block_self? || scope.self_type != entry.self_type
          else false
          end
        end

        private

        def collect_moved(field, table, bound, index, moved)
          kind = BINDING_KINDS.fetch(field)
          add = lambda do |name|
            (moved ||= Set.new) << name if !moved&.include?(name) && reached?(kind, name, index)
          end
          bound.each { |name, type| add.call(name) unless type.equal?(table[name]) }
          table.each_key { |name| add.call(name) unless bound.key?(name) }
          moved
        end

        def reached?(kind, name, index)
          !silent?(kind, name, scopes[index], views[index])
        end

        def abstains?(scope, view, key, table, type)
          return false if view.nil?

          kind = key.receiver_kind
          name = key.receiver_name
          return true if silent?(kind, name, scope, view)

          writes = view.writes
          return false if writes.include?([:root, kind, name])

          chain = table == :chain
          return false if writes.include?(chain ? [:attr, kind, name, key.method_name] : [:index, kind, name])

          # An or-write cannot fire while the fact's type holds no `nil` or `false`.
          !(writes.include?(chain ? [:attr_or, kind, name, key.method_name] : [:index_or, kind, name]) &&
            !Narrowing.narrow_falsey(type).is_a?(Type::Bot))
        end
      end

      module_function

      # The frame of the body `statements`: a frozen identity Hash from each node in it to its view — nil in the
      # body's own frame, else a {View}.
      def frame(statements)
        map = {}.compare_by_identity
        walk(statements, nil, map)
        map.freeze
      end

      def binding_table(scope, field)
        case field
        when :locals then scope.locals
        when :ivars then scope.ivars
        when :cvars then scope.cvars
        when :globals then scope.globals
        else raise ArgumentError, "no binding table #{field.inspect}"
        end
      end

      def collector(statements, entry)
        Collector.new(parts: [statements].freeze, frame: frame(statements), entry: entry, scopes: [entry], views: [nil])
      end

      # ADR-139 slice E3 (#3106): the collector of the sources the `ensure` clause of `node`, a `begin` entered with
      # `entry`, is entered from. Its parts are the body, the rescue chain (each clause is the previous one's child) and
      # the `else`: the clause runs after any prefix of each of them. The clause's own statements are not in its frame,
      # so what the clause writes is not a source of its own entry.
      def ensure_collector(node, entry)
        parts = [node.statements, node.rescue_clause, node.else_clause].compact.freeze
        map = {}.compare_by_identity
        parts.each { |part| walk(part, nil, map) }
        Collector.new(parts: parts, frame: map.freeze, entry: entry, scopes: [entry], views: [nil])
      end

      # The scope the `ensure` clause is entered with on the raise and jump paths: `exit_scope`, the scope
      # the `begin` finished with, taken as the last source of `sources` ({.ensure_collector}) and folded over them
      # by ADR-139 R2 ({Scope#at_raise_edge}), past what an operand call may have done to the object a local holds
      # ({ClauseContentFloor}). Nil where that is `exit_scope`'s own answer. A `begin` a `retry` re-enters gets no
      # exemption: the retry widening's union holds members no raise carries into this clause. A local the parts only
      # mutate keeps `exit_scope`'s answer where that says nothing a raise makes stale ({Scope#at_raise_edge}).
      def ensure_entry(exit_scope, sources)
        sources.push(exit_scope)
        floored = sources.parts.reduce(exit_scope) { |acc, part| ClauseContentFloor.enter(acc, part) }
        entry = floored.at_raise_edge(sources, keep_mutated: true)
        entry == exit_scope ? nil : entry
      end

      # The part of a barrier node that runs where it is written: a `class`'s superclass, a `class <<`'s object, a
      # `def`'s receiver. Nil for any other node.
      def header(node)
        case node
        when Prism::ClassNode then node.superclass
        when Prism::SingletonClassNode then node.expression
        when Prism::DefNode then node.receiver
        end
      end

      def walk(node, view, map)
        if BARRIER_CLASSES.include?(node.class)
          run_here = header(node)
          return run_here && walk(run_here, view, map)
        end

        if node.is_a?(Prism::BlockNode)
          writes = view ? view.writes : block_writes(node, Set.new).freeze
          view = View.new(locals: (view ? view.locals : []).union(node.locals).freeze, writes: writes)
        end
        map[node] = view
        stored = node.block if node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode) &&
                               StoredBlockCall.stores_block?(node)
        node.rigor_each_child { |child| walk(child, view, map) unless child.equal?(stored) }
      end
      private_class_method :walk

      # The chains `node` writes, at any depth short of a barrier or a stored block, into `writes`.
      def block_writes(node, writes)
        return writes if BARRIER_CLASSES.include?(node.class)

        write = chain_write(node)
        writes << write if write
        stored = node.block if node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode) &&
                               StoredBlockCall.stores_block?(node)
        node.rigor_each_child { |child| block_writes(child, writes) unless child.equal?(stored) }
        writes
      end
      private_class_method :block_writes

      def chain_write(node)
        kind = ROOT_WRITE_NODES[node.class]
        return [:root, kind, node.name] if kind

        root = IndexedNarrowing.stable_receiver(node.receiver) if node.respond_to?(:receiver)
        return nil unless root

        if node.is_a?(Prism::CallOrWriteNode) then [:attr_or, *root, node.read_name]
        elsif node.is_a?(Prism::IndexOrWriteNode) then [:index_or, *root]
        elsif ATTR_COMPOUND_NODES.include?(node.class) then [:attr, *root, node.read_name]
        elsif INDEX_WRITE_NODES.include?(node.class) then [:index, *root]
        elsif node.is_a?(Prism::CallTargetNode) then [:attr, *root, node.name.to_s.chomp("=").to_sym]
        elsif node.is_a?(Prism::CallNode) then call_write(node, root)
        end
      end
      private_class_method :chain_write

      def call_write(node, root)
        name = node.name
        return [:index, *root] if name == :[]= || MutationWidening::SHAPE_MUTATORS.include?(name)
        return nil unless ATTR_WRITER_NAME.match?(name)

        [:attr, *root, name.to_s.chomp("=").to_sym]
      end
      private_class_method :call_write
    end
  end
end
