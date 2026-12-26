# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "operand_effects"
require_relative "unknown_length_slice"
require_relative "unmodelled_use"

module Rigor
  module Inference
    # Issue #3517 — whether a local write takes `Scope#with_popped_element_mark`: every `nil` its value can hold is
    # the empty-array answer of a no-argument, blockless, non-`&.` `pop` on a core `Array` (`v = xs.pop`). The value
    # keeps its `E | nil` type; the mark only withholds that `nil` as diagnostic fuel
    # ({Analysis::CheckRules::DeclarationSourcedGuard.marked?}). Through a ternary or `if` / `elsif` / `else` value and
    # single-statement parentheses, every arm that may be nil must be such a `pop` and every other arm nil-free:
    # `v = c ? xs.pop : nil` writes a `nil` of the program's own and stays unmarked. A value that is `nil` and nothing
    # else is not marked. A slice from 0 with a length of unknown type ({UnknownLengthSlice}, #4367) takes the mark
    # by the same arms. Normative statement: `docs/internal-spec/inference-engine.md` § "Declaration-sourced
    # provenance mark (ADR-58)", the `:popped_element` bullet.
    #
    # Arms and receivers are typed in `scope`, the scope before the write, which a predicate that writes no variable
    # only narrows, so a nil-free answer there holds in the arm.
    class PoppedElement
      # True when the write of `value`, typed `rhs_type`, in `scope` takes the mark.
      def self.stamps?(value, rhs_type, scope, tracer)
        return false unless rhs_type.is_a?(Type::Union) && pop_shaped?(value)

        new(scope, tracer).stamps?(value)
      end

      # The syntactic pre-check that keeps the typing below off every other write: `value` is a `pop` or a slice
      # call, or a parenthesis or `if` value with one somewhere in its arms.
      def self.pop_shaped?(value)
        case value
        when Prism::CallNode then value.name == :pop || UnknownLengthSlice.shaped?(value)
        when Prism::ParenthesesNode then pop_shaped_arm?(value.body)
        when Prism::IfNode then pop_shaped_arm?(value.statements) || pop_shaped_else?(value.subsequent)
        else false
        end
      end

      def self.pop_shaped_arm?(statements)
        statements.is_a?(Prism::StatementsNode) && statements.body.size == 1 && pop_shaped?(statements.body.first)
      end

      def self.pop_shaped_else?(subsequent)
        case subsequent
        when Prism::ElseNode then pop_shaped_arm?(subsequent.statements)
        when Prism::IfNode then pop_shaped?(subsequent)
        else false
        end
      end
      private_class_method :pop_shaped?, :pop_shaped_arm?, :pop_shaped_else?

      def initialize(scope, tracer)
        @scope = scope
        @tracer = tracer
      end

      def stamps?(value)
        # At the top level a call other than such a `pop` or slice can never answer `:popped`, so it is not typed
        # again.
        value.is_a?(Prism::CallNode) ? withheld_call?(value) : verdict(value) == :popped
      end

      private

      # `:popped` when `value`'s every possible `nil` comes from a withheld call, a core `Array#pop` or an
      # unknown-length slice (and at least one arm is such a call), `:nil_free` when `value` types without `nil`, and
      # nil otherwise.
      def verdict(value)
        case value
        when Prism::CallNode then withheld_call?(value) ? :popped : nil_free_verdict(value)
        when Prism::ParenthesesNode then arm_verdict(value.body)
        when Prism::IfNode then arms_verdict(value)
        else nil_free_verdict(value)
        end
      end

      def arms_verdict(if_node)
        return nil unless OperandEffects.written_variables(if_node.predicate).empty?

        verdicts = [arm_verdict(if_node.statements), else_arm_verdict(if_node.subsequent)]
        return nil if verdicts.include?(nil)

        verdicts.include?(:popped) ? :popped : :nil_free
      end

      def else_arm_verdict(subsequent)
        case subsequent
        when Prism::ElseNode then arm_verdict(subsequent.statements)
        when Prism::IfNode then arms_verdict(subsequent)
        end
      end

      # A single-statement arm's verdict; an empty or multi-statement arm answers nil.
      def arm_verdict(statements)
        return nil unless statements.is_a?(Prism::StatementsNode) && statements.body.size == 1

        verdict(statements.body.first)
      end

      def nil_free_verdict(value)
        type = @scope.type_of(value, tracer: @tracer)
        members = type.is_a?(Type::Union) ? type.members : [type]
        members.all? { |member| nil_free_member?(member) } ? :nil_free : nil
      end

      def nil_free_member?(member)
        case member
        when Type::Dynamic, Type::Top, Type::Bot then false
        when Type::Constant then !member.value.nil?
        when Type::Nominal then member.class_name != "NilClass"
        else true
        end
      end

      # The patch check walks ancestors when the project defines any `pop`, so it is asked last.
      def withheld_call?(call)
        (core_array_pop?(call) && !array_pop_patched?) || UnknownLengthSlice.answers?(call, @scope, @tracer)
      end

      def core_array_pop?(call)
        return false unless call.name == :pop && call.arguments.nil? && call.block.nil? && !call.safe_navigation?
        return false if call.receiver.nil?

        receiver = @scope.type_of(call.receiver, tracer: @tracer)
        case receiver
        when Type::Tuple then !receiver.elements.empty? && receiver.elements.all? { |element| element_nil_free?(element) }
        when Type::Nominal
          receiver.class_name == "Array" && receiver.type_args.all? { |element| element_nil_free?(element) }
        else false
        end
      end

      # True when an element of this type cannot be `nil`, so a `nil` the `pop` answers is the empty array's: an
      # element `nil` (`[1, nil, 3]`, `Array[String?]`) is a value of the program's own. An untyped element is
      # admitted: Rigor reports no `nil` it does not know of.
      def element_nil_free?(type)
        members = type.is_a?(Type::Union) ? type.members : [type]
        members.all? { |member| element_member_nil_free?(member) }
      end

      # An untyped member is admitted (`Dynamic`); the real top type may be `nil`.
      def element_member_nil_free?(member)
        case member
        when Type::Dynamic, Type::Top then member.is_a?(Type::Dynamic)
        when Type::Constant then !member.value.nil?
        when Type::Nominal then member.class_name != "NilClass"
        else true
        end
      end

      # A `pre_eval:` reopen of `Array#pop` (ADR-17), or a project source that defines it, may answer `nil` for its own
      # reasons, so no write from it is marked.
      def array_pop_patched?
        return true if UnmodelledUse.project_definer?(@scope, "Array", :pop)

        registry = @scope.environment&.project_patched_methods
        return false if registry.nil? || registry.empty?

        !registry.lookup(class_name: "Array", method_name: :pop, kind: :instance).nil?
      end
    end
  end
end
