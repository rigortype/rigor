# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "global_writer_reach"
require_relative "guard_rebinding"
require_relative "report_doubt"

module Rigor
  module Inference
    # Issue #4508 — a `class`, `module` or `class <<` body runs where it is written and reads and writes the one table
    # of globals, though its locals and its `self` are its own. So the scope after the body binds each global as the
    # body left it, and a write in the body that may not have run joins the value from before the body.
    #
    # The body's scope starts with no variable ({StatementEvaluator#eval_class_body}). {.enter} binds in it the globals
    # of the outer scope that the body may change: those it writes itself ({.written}), and those a project method
    # writes ({GlobalWriterReach.candidates}), which a call in the body may run. Every other global stays unbound there,
    # as it was before this module, and {.leave} keeps the outer binding for it.
    #
    # A global {.enter} binds takes a `:class_entry` {ReportDoubt} mark, so nothing is reported in the body over a value
    # from outside it, and a block that runs later reads it as `Dynamic[top]` ({.block_entry}): `$x = nil; class Foo;
    # define_method(:go) { $x + 1 }; end; $x = 5; Foo.new.go` is a correct program. The mark ends with the body.
    #
    # The frame-local globals (`$~`, `$1`, `$_`, …) cross neither way: Ruby gives a class body a frame of its own.
    module ClassBodyGlobals
      REASON = :class_entry
      # The frame-local globals Ruby lets a program write.
      FRAME_LOCAL_WRITES = Set[:$_, :$~].freeze
      EMPTY = Set.new.freeze
      private_constant :FRAME_LOCAL_WRITES, :EMPTY

      module_function

      # Runs the block, which evaluates `body` from the scope it is given, for a body written in `outer` that starts
      # with `fresh`. Answers the body's type, `outer` past the body, and `outer` as a raise in the body may leave it,
      # or nil where that is no different.
      def through(body, outer, fresh)
        names = written(body)
        type, inner = yield enter(outer, fresh, names)
        [type, leave(outer, inner, names), (raised(outer, names) unless names.empty?)]
      end

      # The globals a class-like body writes where it runs, in any form, nested class bodies and blocks included. A
      # `def` in it runs later.
      def written(body)
        names = Set.new
        collect_written(body, names)
        names.empty? ? EMPTY : names
      end

      # Whether {.written} would answer any.
      def written?(node)
        return false if unrun?(node)
        return true if global_write?(node)

        found = false
        node.rigor_each_child { |child| found ||= written?(child) }
        found
      end

      # `fresh`, the scope the body starts with, with the globals of `outer` the body may change.
      def enter(outer, fresh, written)
        names = written | GlobalWriterReach.candidates(outer)
        names.reduce(fresh) do |acc, name|
          next acc if outer.global(name).nil? || frame_local?(name, outer)

          copy(name, outer, acc).with_report_doubt([:global, name], REASON)
        end
      end

      # `outer` past a body that ended with `inner`.
      def leave(outer, inner, written)
        entered = ReportDoubt.names_with(REASON, :global, outer)
        inner.globals.reduce(outer) do |acc, (name, type)|
          next acc if frame_local?(name, outer)
          next acc unless written.include?(name) || !type.equal?(outer.global(name))

          past = copy(name, inner, acc)
          entered.include?(name) ? past : ReportDoubt.without_reason([:global, name], REASON, past)
        end
      end

      # `outer` as code after a raise in the body may find it: any write in the body may have run or not.
      def raised(outer, written)
        written.reduce(outer) { |acc, name| acc.with_global(name, floor) }
      end

      # The scope a block or lambda body enters with, where the body may run after code that rebinds a global.
      def block_entry(scope, block_node, call_node)
        marked = ReportDoubt.names_with(REASON, :global, scope)
        return scope if marked.empty? || !GuardRebinding.runs_past_rebind?(scope, block_node, call_node)

        marked.reduce(scope) { |acc, name| acc.with_global(name, floor) }
      end

      # `to` with what `from` holds of the global `name`: its binding, and every mark on it.
      def copy(name, from, to)
        type = from.global(name)
        record = from.guard_records[[:global, name]]
        bound = to.with_global(name, type)
        bound = bound.with_guarded_global(name, type, record) if record
        bound = bound.seed_declaration_sourced_global(name, type) if from.declaration_sourced?(:global, name)
        classes = from.bot_guard_classes_for(:global, name)
        bound = bound.with_bot_guard_classes(:global, name, classes) if classes
        %i[global reentered].reduce(bound) { |acc, kind| ReportDoubt.restore([kind, name], acc, from) }
      end

      def floor = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      def frame_local?(name, scope) = FRAME_LOCAL_WRITES.include?(name) || scope.match_data_global?(name)

      def collect_written(node, names)
        return if unrun?(node)

        names << node.name if global_write?(node)
        node.rigor_each_child { |child| collect_written(child, names) }
      end

      def global_write?(node)
        CapturedLocals::NON_LOCAL_WRITE_NODES.include?(node.class) &&
          CapturedLocals.variable_kind(node.name) == :global && !FRAME_LOCAL_WRITES.include?(node.name)
      end

      def unrun?(node) = node.instance_of?(Prism::DefNode) || node.instance_of?(Prism::DefinedNode)

      private_class_method :enter, :leave, :raised, :copy, :floor, :frame_local?, :collect_written, :global_write?,
                           :unrun?
    end
  end
end
