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
    # - a global a statement of the body itself assigns (`$x = 5`) reads as the body left it;
    # - any other global the body may have changed reads `Dynamic[top]`: one written under a condition, in a loop, a
    #   block, a nested body or a compound write, one whose collection the body changes in place, and one a call in
    #   the body may reach a writer of ({GlobalWriterReach.reached});
    # - every other global keeps its binding, narrowing and marks.
    #
    # The globals of the frame (`$_`, `$~` and the match globals) are not the body's to change: it has its own.
    module ClassBodyGlobals
      FRAME_LOCAL = %i[$_ $~].freeze
      private_constant :FRAME_LOCAL

      module_function

      # `outer`, the scope before `body`, as the code after it finds it, where `inner` is the scope the body ended with.
      def past(body, outer, inner)
        return outer if body.nil?

        changed = changes(body)
        scope = changed ? leave(body, outer, inner, changed) : outer
        writable = GlobalWriterReach.candidates(outer)
        return scope if writable.empty?

        kept = writable.reject { |name| changed&.key?(name) }
        reached = kept.dup
        strike_reached(body, kept, reading_scope(body, outer, inner, changed))
        (reached - kept).reduce(scope) { |acc, name| acc.with_global(name, floor) }
      end

      # `inner` with each global `node` reads and `inner` does not bind: a receiver in the body reads what the body
      # starts with, or `Dynamic[top]` where the body assigns it.
      def reading_scope(node, outer, inner, changed)
        if node.instance_of?(Prism::GlobalVariableReadNode) && inner.global(node.name).nil?
          type = changed&.fetch(node.name, false) ? floor : outer.global(node.name)
          return type ? inner.with_global(node.name, type) : inner
        end
        node.rigor_each_child { |child| inner = reading_scope(child, outer, inner, changed) }
        inner
      end

      # The globals `node` may change where it is written, each with whether it assigns one or only changes its
      # collection, or nil for none: a `def` in it runs nothing there.
      def changes(node, names = nil)
        return names if unrun?(node)

        if CapturedLocals::NON_LOCAL_WRITE_NODES.include?(node.class)
          name = node.name
          (names ||= {})[name] = true if name.start_with?("$") && !FRAME_LOCAL.include?(name)
        elsif (name = mutated_name(node)) && !FRAME_LOCAL.include?(name)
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
        statements = body.instance_of?(Prism::StatementsNode) ? body.body : []
        assigned = statements.grep(Prism::GlobalVariableWriteNode).map(&:name)
        changed.each_key.reduce(outer) do |acc, name|
          next copy(name, inner, acc) if assigned.include?(name)

          acc.with_global(name, floor)
        end
      end

      # `to` with what `from` holds of the global `name`: its binding, its guard record and its marks, the one a loop
      # leaves included.
      def copy(name, from, to)
        type = from.global(name)
        record = from.guard_records[[:global, name]]
        bound = to.with_global(name, type)
        bound = bound.with_guarded_global(name, type, record) if record
        ReportDoubt.restore([:reentered, name], ReportDoubt.restore([:global, name], bound, from), from)
      end

      # Strikes from `names` each global a call the body runs, spelled in it or in a body it holds, may reach a writer
      # of. One walk answers for them all, and it ends when none is left.
      def strike_reached(node, names, scope)
        return if names.empty? || unrun?(node) || node.instance_of?(Prism::LambdaNode)

        if node.instance_of?(Prism::CallNode)
          reached = GlobalWriterReach.reached(node, names, scope)
          names.reject! { |name| reached.include?(name) } unless reached.empty?
        end
        scope = GuardRebinding::ScanScope.with_scanned_locals(node, scope) if node.instance_of?(Prism::StatementsNode)
        node.rigor_each_child do |child|
          entry = scope
          if child.instance_of?(Prism::BlockNode) && node.instance_of?(Prism::CallNode)
            entry = GuardRebinding::ScanScope.block_parameter_scope(node, child, scope)
          end
          strike_reached(child, names, entry)
        end
      end

      def unrun?(node) = node.instance_of?(Prism::DefNode) || node.instance_of?(Prism::DefinedNode)

      def floor = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      private_class_method :mutated_name, :element_read?, :leave, :copy, :reading_scope,
                           :strike_reached, :unrun?, :floor
    end
  end
end
