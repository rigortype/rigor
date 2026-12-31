# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "report_doubt"

module Rigor
  module Inference
    # Issue #3109 — `h[:k] ||= [1]; h[:k] << "s"` leaves the slot's narrowing reading `Array[1]`, with a mark on it
    # ({SlotNarrowingEscape::DoubtTrigger}). The object keeps its class, so a report on `h[:k]` itself stands; what is
    # read out of it (`h[:k].last`) may have another class than the type says, and no report is made on that.
    #
    # A marked slot holds such an object whatever its reasons are. {ReportDoubt.bind} gives the variable or slot written
    # from one the reason `:contents` where it holds the object, and `:element` where it holds something read out of it.
    module SlotContentsDoubt
      REASONS = Set[:contents, :element].freeze

      module_function

      # Whether `rule` says nothing over `node`, a value read out of such an object.
      def declines?(node, scope, rule)
        ReportDoubt::DECLINING_RULES.fetch(:element).include?(rule) && read_of(node, scope) == :element
      end

      # `reasons`, those of a write of `value` in `scope`, with the one of this rule. `part` is a write that may put a
      # part of `value` in its target (`a, b = h[:k]`).
      def with(reasons, value, scope, part: false)
        read = read_of(value, scope)
        return reasons if read.nil?

        reasons | [part ? :element : read]
      end

      # `:contents` where `node` reads the object, `:element` where its value is computed from one, or nil.
      def read_of(node, scope)
        return nil if node.nil? || node.instance_of?(Prism::DefNode)

        own = own_read(node, scope)
        return own if own

        node.rigor_each_child { |child| return :element if read_of(child, scope) }
        nil
      end

      def own_read(node, scope)
        reasons = ReportDoubt.mark_of(node, scope)
        return reasons if reasons.nil?
        return :element if reasons.include?(:element)

        slot = ReportDoubt.slot_ref(ReportDoubt.unwrapped(node))
        return (:contents if reasons.include?(:contents)) if slot.nil?

        :contents unless contentless?(scope.indexed_narrowing(*slot))
      end

      # Whether `type` says nothing of what the object holds, so no mutation in place makes a part of it stale: a class
      # with no type argument or untyped ones (`String`, `Array[Dynamic[top]]`), or a value no code can change.
      def contentless?(type)
        case type
        when Type::Union then type.members.all? { |member| contentless?(member) }
        when Type::Nominal then type.type_args.all?(Type::Dynamic)
        when Type::Constant then !type.value.is_a?(String)
        else type.is_a?(Type::Dynamic) || type.is_a?(Type::IntegerRange)
        end
      end
      private_class_method :own_read, :contentless?
    end
  end
end
