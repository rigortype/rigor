# frozen_string_literal: true

require "prism"
require_relative "../source/node_children"
require_relative "control_flow_edges"
require_relative "stored_block_call"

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
    module RaiseSources
      # The node classes {ControlFlowEdges::NODE_EDGES} gives only a `frame` or only a `deferred` edge.
      BARRIER_CLASSES = ControlFlowEdges::NODE_EDGES.filter_map do |name, kinds|
        Prism.const_get(name) if [%i[frame], %i[deferred]].include?(kinds)
      end.to_set.freeze

      ABSENT = Object.new.freeze
      private_constant :ABSENT

      # The sources one evaluation of a `begin` body records, in order: `scopes` and `views` are parallel, seeded with
      # the body's entry under a nil view.
      Collector = Data.define(:frame, :entry, :scopes, :views) do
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
        def fact_identical?(key, object)
          index = 0
          while index < scopes.size
            scope = scopes[index]
            return false unless abstains?(scope, views[index], key) || yield(scope).equal?(object)

            index += 1
          end
          true
        end

        private

        def abstains?(scope, view, key)
          return false if view.nil?

          case key.receiver_kind
          when :local then view.include?(key.receiver_name)
          when :ivar then scope.opaque_block_self? || scope.self_type != entry.self_type
          else false
          end
        end
      end

      module_function

      # The frame of the body `statements`: a frozen identity Hash from each node in it to its view — nil in the
      # body's own frame, else the frozen Array of the names the enclosing blocks declare.
      def frame(statements)
        map = {}.compare_by_identity
        walk(statements, nil, map)
        map.freeze
      end

      def collector(statements, entry)
        Collector.new(frame: frame(statements), entry: entry, scopes: [entry], views: [nil])
      end

      def walk(node, view, map)
        return if BARRIER_CLASSES.include?(node.class)

        view = (view || []).union(node.locals).freeze if node.is_a?(Prism::BlockNode)
        map[node] = view
        stored = node.block if node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode) &&
                               StoredBlockCall.stores_block?(node)
        node.rigor_each_child { |child| walk(child, view, map) unless child.equal?(stored) }
      end
      private_class_method :walk
    end
  end
end
