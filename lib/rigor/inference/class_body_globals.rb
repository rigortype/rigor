# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "element_read_widening"
require_relative "global_writer_reach"
require_relative "guard_rebinding"
require_relative "report_doubt"

module Rigor
  module Inference
    # Issue #4508 — a `class`, `module` or `class <<` body runs where it is written, on the one table of globals. The
    # body's own scope starts with no global bound, so a read in it is `Dynamic[top]`; this module answers only what the
    # code after the body reads:
    #
    # - a global a statement of the body itself assigns (`$x = 5`, in a nested body too) reads as the body left it;
    # - any other global the body may have changed reads `Dynamic[top]`: one written under a condition, in a loop, a
    #   block or a compound write, one whose collection the body changes in place, and one a call in the body may reach
    #   a writer of ({GlobalWriterReach.may_write?});
    # - every other global keeps its binding, narrowing and marks.
    #
    # The globals of the frame (`$_`, `$~` and the match globals) are not the body's to change: it has its own.
    module ClassBodyGlobals
      BODY_NODES = [Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      FRAME_LOCAL = %i[$_ $~].freeze
      private_constant :BODY_NODES, :FRAME_LOCAL

      module_function

      # `outer`, the scope before `body`, as the code after it finds it, where `inner` is the scope the body ended with.
      def past(body, outer, inner)
        changed = changes(body)
        scope = changed ? leave(body, outer, inner, changed) : outer
        writable = GlobalWriterReach.candidates(outer)
        return scope if writable.empty?

        # The receivers in the body read the globals it starts with, which its own scope does not bind.
        reading = outer.globals.reduce(inner) do |acc, (name, type)|
          next acc if acc.global(name)

          acc.with_global(name, changed&.fetch(name, false) ? floor : type)
        end
        reading = GuardRebinding::ScanScope.with_scanned_locals(body, reading)
        writable.reduce(scope) do |acc, name|
          next acc if changed&.key?(name) || !reaches_writer?(body, name, reading)

          acc.with_global(name, floor)
        end
      end

      # The globals `node` may change where it is written, each with whether it assigns one or only changes its
      # collection, or nil for none: a `def` in it runs nothing there.
      def changes(node, names = nil)
        return names if unrun?(node)

        if CapturedLocals::NON_LOCAL_WRITE_NODES.include?(node.class)
          name = node.name
          (names ||= {})[name] = true if name.start_with?("$") && !FRAME_LOCAL.include?(name)
        elsif (name = mutated_name(node))
          (names ||= {})[name] ||= false
        end
        node.rigor_each_child { |child| names = changes(child, names) }
        names
      end

      def mutated_name(node)
        receiver = CapturedLocals.mutated_receiver(node)
        return if receiver.nil?

        receiver = receiver.receiver while element_read?(receiver)
        receiver.name if receiver.instance_of?(Prism::GlobalVariableReadNode)
      end

      def element_read?(node)
        node.instance_of?(Prism::CallNode) && ElementReadWidening::ELEMENT_READERS.include?(node.name)
      end

      def leave(body, outer, inner, changed)
        assigned = assigned(body, [])
        changed.each_key.reduce(outer) do |acc, name|
          next copy(name, inner, acc) if assigned.include?(name) && inner.global(name)

          acc.with_global(name, floor)
        end
      end

      # The globals a statement of `body`, or of a body that is its statement, assigns.
      def assigned(body, names)
        return names unless body.instance_of?(Prism::StatementsNode)

        body.body.each do |statement|
          if statement.instance_of?(Prism::GlobalVariableWriteNode) then names << statement.name
          elsif BODY_NODES.include?(statement.class) then assigned(statement.body, names)
          end
        end
        names
      end

      # `to` with what `from` holds of the global `name`: its binding, its guard record and its marks.
      def copy(name, from, to)
        type = from.global(name)
        record = from.guard_records[[:global, name]]
        bound = to.with_global(name, type)
        bound = bound.with_guarded_global(name, type, record) if record
        ReportDoubt.restore([:global, name], bound, from)
      end

      # Whether a call the body runs, spelled in it or in a body it holds, may reach a method that writes `name`.
      def reaches_writer?(node, name, scope)
        return false if unrun?(node) || node.instance_of?(Prism::LambdaNode)
        return true if node.instance_of?(Prism::CallNode) && GlobalWriterReach.may_write?(node, name, scope)

        found = false
        node.rigor_each_child { |child| found ||= reaches_writer?(child, name, entry_scope(child, node, scope)) }
        found
      end

      # The scope `child` of `node` is read in: a block's parameters and the locals of a nested body are its own.
      def entry_scope(child, node, scope)
        if child.instance_of?(Prism::BlockNode) && node.instance_of?(Prism::CallNode)
          GuardRebinding::ScanScope.block_scope(node, child, scope)
        elsif BODY_NODES.include?(node.class)
          GuardRebinding::ScanScope.with_scanned_locals(child, scope)
        else
          scope
        end
      end

      def unrun?(node) = node.instance_of?(Prism::DefNode) || node.instance_of?(Prism::DefinedNode)

      def floor = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      private_class_method :mutated_name, :element_read?, :leave, :assigned, :copy, :reaches_writer?,
                           :entry_scope, :unrun?, :floor
    end
  end
end
