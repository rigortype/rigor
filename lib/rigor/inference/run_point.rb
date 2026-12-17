# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "control_flow_edges"

module Rigor
  module Inference
    # ADR-138 WD1 (#3779, slice R3) — whether project code may run where a node runs. {.level} answers one of
    # {LEVELS}:
    #
    # - `:none` — the walk reads no method as running: a literal, a read, a local write of such a value, a definition.
    #   Until slice R4 this also covers the classes {ControlFlowEdges::RUN_POINTS} names as running a method their
    #   kind does not read (an xstring, a global's operator write, a multiple assignment's attribute target, …);
    # - `:core` — only Ruby core or standard-library code runs;
    # - `:foreign` — project, gem or unresolved code may run.
    #
    # The predicate is the one {GuardRebinding} has always asked, extracted: a call is foreign when
    # {GuardRebinding.call_runs_foreign_code?} says so, a compound write or a `for` loop when
    # {GuardRebinding.implicit_call_may_rebind?} does, and a `yield` or `super` always is. Every other node is decided
    # by the run-point column of ADR-139's node table ({ControlFlowEdges::RUN_POINTS}), which is total over Prism's node
    # classes (G1): an inert leaf and a definition are `:none`, a composite is the most its children run. A node class
    # the table does not hold answers `:foreign`.
    #
    # Slice R3 moves no answer. {GuardRebinding.may_rebind?} is {.scan} with {GuardRebinding.rebinds?} as its
    # subscriber, so it answers true where this walk reaches `:foreign` and also where it meets a write the subscriber
    # counts, a write to a narrowed global at level `:none` (`$g = 1`) included; the restore runs at both. Implicit
    # calls WD1 item 2 names are not read yet, and no operand is read for closure (WD1 item 3); both are slice R4's,
    # which reads {CORE_VALUE_CLASSES}.
    #
    # The walk calls back into {GuardRebinding} for the call-level verdicts and {GuardRebinding::ScanScope}, but does
    # not require it: `guard_rebinding.rb` requires this file, and requiring it back would be a cycle. Load
    # `guard_rebinding.rb` (or `rigor`) to use this module.
    module RunPoint
      LEVELS = %i[none core foreign].freeze
      RANK = { none: 0, core: 1, foreign: 2 }.freeze

      # WD1's core value classes: the classes whose values core code may receive as operands without calling back into
      # the project, unless the project subclasses or redefines them. The containers are closed only over closed
      # elements. A class whose instances hold code is never closed ({GuardRebinding}'s code-object classes).
      CORE_SCALAR_CLASSES = %w[
        Integer Float Rational Complex String Symbol Regexp NilClass TrueClass FalseClass
      ].freeze
      CORE_CONTAINER_CLASSES = %w[Array Hash Set Range].freeze
      CORE_VALUE_CLASSES = (CORE_SCALAR_CLASSES + CORE_CONTAINER_CLASSES).to_set.freeze

      # Node class => its run-point kind, from {ControlFlowEdges::RUN_POINTS}.
      KIND_OF = ControlFlowEdges::RUN_POINTS.each_with_object({}) do |(kind, names), kinds|
        names.each { |name| kinds[Prism.const_get(name)] = kind }
      end.freeze
      private_constant :RANK, :KIND_OF

      module_function

      # The run-point level of running `node` from `scope` ({LEVELS}). A local the node itself writes is read as the
      # node writes it ({GuardRebinding::ScanScope.with_scanned_locals}). Anything but a Prism node runs nothing.
      def level(node, scope)
        return :none unless node.is_a?(Prism::Node)

        scan(node, GuardRebinding::ScanScope.with_scanned_locals(node, scope), nil)
      end

      # The run-point kind {ControlFlowEdges::RUN_POINTS} gives `node_class`; `:foreign` for a class it does not hold.
      def kind(node_class)
        KIND_OF.fetch(node_class, :foreign)
      end

      # The level of `node` in `scope`, the locals it writes already bound. `subscriber`, when given, answers
      # `rebinds?(node, scope)` for each node the scan reaches, before the node's own kind is read: a node it counts
      # (a write to a narrowed global, say) ends the scan as `:foreign` does. Each node is visited once, and the scan
      # stops at the first `:foreign`.
      def scan(node, scope, subscriber)
        return :none unless node.is_a?(Prism::Node)
        return :foreign if subscriber&.rebinds?(node, scope)

        case kind(node.class)
        when :inert, :definition then :none
        when :composite then scan_children(node, scope, subscriber, :none)
        when :call then scan_call(node, scope, subscriber)
        when :implicit_call
          return :foreign if GuardRebinding.implicit_call_may_rebind?(node, scope)

          scan_children(node, scope, subscriber, :core)
        else :foreign
        end
      end

      def scan_children(node, scope, subscriber, floor)
        found = floor
        node.rigor_each_child do |child|
          next if found == :foreign

          found = higher(found, scan(child, scope, subscriber))
        end
        found
      end

      # A call's method first, then its receiver chain and arguments, then its block: a literal block's body is read
      # with its parameters bound ({GuardRebinding::ScanScope.block_scope}).
      def scan_call(node, scope, subscriber)
        return :foreign if GuardRebinding.call_runs_foreign_code?(node, scope)

        found = higher(:core, scan(node.receiver, scope, subscriber))
        found = higher(found, scan(node.arguments, scope, subscriber)) unless found == :foreign
        return found if found == :foreign

        block = node.block
        return higher(found, scan(block, scope, subscriber)) unless block.is_a?(Prism::BlockNode)

        higher(found, scan(block, GuardRebinding::ScanScope.block_scope(node, block, scope), subscriber))
      end

      def higher(left, right)
        RANK.fetch(right) > RANK.fetch(left) ? right : left
      end
      private_class_method :scan_children, :scan_call, :higher
    end
  end
end
