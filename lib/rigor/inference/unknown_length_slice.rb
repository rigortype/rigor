# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "unmodelled_use"

module Rigor
  module Inference
    # Issue #4367 — the second answer whose `nil` {PoppedElement} withholds: `recv[0, n]` / `recv.slice(0, n)` on a
    # core `Array`, a Tuple or a String, where `n` has an unknown type. A slice from 0 is `nil` only for a negative
    # length, and an unknown type is no evidence of one. The value keeps its `nil`, so every guard on it reads as
    # before; only `call.possible-nil-receiver` declines on the local. Normative statement:
    # `docs/internal-spec/inference-engine.md` § "Declaration-sourced provenance mark (ADR-58)", the
    # `:popped_element` bullet.
    module UnknownLengthSlice
      module_function

      # The syntactic pre-check, asked of every local write: `[]` or `slice` with a written `0` and a second argument
      # that is not an Integer literal.
      def shaped?(call)
        # The two names of one read, compared rather than listed: a literal list here counts in the object-effects
        # source ratchet (ADR-135 I3), and this asks nothing about effects.
        return false unless call.name == :[] || call.name == :slice # rubocop:disable Style/MultipleComparison

        arguments = call.arguments&.arguments
        return false if arguments.nil? || arguments.size != 2 || call.block || call.safe_navigation?

        start, length = arguments
        start.is_a?(Prism::IntegerNode) && start.value.zero? && !length.is_a?(Prism::IntegerNode)
      end

      # True when `call` is such a slice in `scope`. The patch check walks ancestors, so it is asked last.
      def answers?(call, scope, tracer)
        return false unless shaped?(call) && call.receiver

        class_name = core_class(scope.type_of(call.receiver, tracer: tracer))
        return false if class_name.nil?
        return false unless unknown_length?(scope.type_of(call.arguments.arguments.last, tracer: tracer))

        !patched?(scope, class_name, call.name)
      end

      # `"Array"` or `"String"` for a receiver every member of which is that core class (a subclass is not), else nil.
      def core_class(type)
        case type
        when Type::Tuple then "Array"
        when Type::Nominal then type.class_name if %w[Array String].include?(type.class_name)
        when Type::Constant then "String" if type.value.is_a?(String)
        when Type::Refined, Type::Difference then core_class(type.base)
        when Type::Union
          classes = type.members.map { |member| core_class(member) }.uniq
          classes.first if classes.size == 1
        end
      end

      # `Dynamic`, or a union of `Dynamic` with non-negative Integers only (`[rows.size, 3].min`). A member that may
      # be negative, or is not an Integer at all, is evidence the declared `nil` can happen.
      def unknown_length?(type)
        case type
        when Type::Dynamic then true
        when Type::Union
          type.members.any?(Type::Dynamic) &&
            type.members.all? { |member| member.is_a?(Type::Dynamic) || non_negative_integer?(member) }
        else false
        end
      end

      def non_negative_integer?(type)
        case type
        when Type::Constant then type.value.is_a?(Integer) && !type.value.negative?
        when Type::IntegerRange then type.min.is_a?(Integer) && !type.min.negative?
        else false
        end
      end

      # A `pre_eval:` reopen of the read (ADR-17), or a project source that defines it, may answer `nil` for its own
      # reasons.
      def patched?(scope, class_name, method_name)
        return true if UnmodelledUse.project_definer?(scope, class_name, method_name)

        registry = scope.environment&.project_patched_methods
        return false if registry.nil? || registry.empty?

        !registry.lookup(class_name: class_name, method_name: method_name, kind: :instance).nil?
      end
    end
  end
end
