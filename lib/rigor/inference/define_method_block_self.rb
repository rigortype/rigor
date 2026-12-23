# frozen_string_literal: true

require_relative "../type"

module Rigor
  module Inference
    # Issue #963 — the lexical `self` of a `define_method(:name) { ... }` block.
    #
    # A block has no `self` of its own, so every block body enters with `Scope#entering_opaque_block`
    # and the enclosing class body's `self_type` (`Singleton[C]`) rides along unchanged. For
    # `define_method` that carrier is the wrong side of the class: `Module#define_method` turns the
    # block into an INSTANCE method of the receiver, and Ruby runs its body with `self` bound to the
    # receiving instance. A bare `text` inside the block therefore reaches `C`'s member / attr reader,
    # while `Singleton[C]` answers only `C`'s class methods.
    #
    # The consequence #963 records is #618's veto going the wrong way: `CallLadder::TopLevelDef.self_type_answers?`
    # asked the singleton side, found nothing, and let a same-named top-level `def text` bind ahead of the
    # reader — typing `text.upcase` inside `class Line < Struct.new(:text); define_method(:shout) { text.upcase }`
    # as the top-level def's `nil`. Narrowing the block body's `self_type` to `Nominal[C]` makes the
    # existing veto ask the instance side, which is the side Ruby dispatches on; nothing in the veto
    # itself changes.
    #
    # The match is deliberately narrow — the receiver must be the class body's own `self`, and that `self`
    # must be a known `Singleton[C]` on the instance side of the class. `Foo.define_method(...)` on some other
    # receiver keeps the unmodelled-self answer, and so does a `class << ...` BODY, where `self` is the
    # singleton class and the call defines a CLASS method: an instance reader is not in that MRO, MRI reaches
    # the top-level `def` there, and Rigor must answer the same. The body is the exclusion, not the lexical
    # singleton frame — a `def` reached from that body has the class object as its `self`, so the call defines
    # an instance method and the narrowing applies. `Scope#singleton_class_body?` is what draws that line, and
    # carrying it on the scope is what lets both block-entry paths apply it identically.
    # A `module_function` module is the one shape where both answers are right at once: MRI makes the block
    # BOTH an instance method, where the reader resolves, and a module function on the module object, where it
    # does not. Narrowing silences the module-function half, which is the false-positive-averse direction
    # AGENTS.md § Implementation Guidelines asks for.
    module DefineMethodBlockSelf
      module_function

      # @return the block body's narrowed `self_type`, or `nil` when the call shape does not match.
      def narrow_self_type_for(scope:, call_node:)
        return nil if scope&.singleton_class_body?
        return nil unless define_method_on_lexical_self?(call_node)

        self_type = scope&.self_type
        return nil unless self_type.is_a?(Type::Singleton)

        class_name = self_type.class_name
        return nil if class_name.nil?

        instance_type_for(class_name, scope.environment)
      end

      def define_method_on_lexical_self?(call_node)
        return false unless call_node.is_a?(Prism::CallNode)
        return false unless call_node.name == :define_method

        call_node.receiver.nil? || call_node.receiver.is_a?(Prism::SelfNode)
      end

      def instance_type_for(class_name, environment)
        environment&.nominal_for_name(class_name) || Type::Nominal.new(class_name)
      end

      # Issue #2169 — the body of a literal callable argument of a lexical-self `define_method`, which
      # installs the same instance method a literal block does: a `-> { }` or `&-> { }` lambda, or a
      # `lambda { }` / `proc { }` call with a block. The census and the block-self narrowing count
      # exactly these, through this matcher and {#callable_body_container}. A non-literal callable
      # (`handler`, `instance_method(:x)`, a bare `proc` with no block, `&blk`) is not readable, and
      # neither is a literal on any other receiver. Where both a block and a callable are given the
      # block wins, as the evaluator enters it.
      def callable_body(call_node)
        return nil unless define_method_on_lexical_self?(call_node)

        callable_body_in(call_node)
      end

      # The body of a literal callable argument with no receiver check: the lexical-self entry point
      # ({#callable_body}) applies the receiver match first, while the explicit-receiver walk
      # ({ReceiverWriterCall.define_method_body}, #4174) resolves the receiver itself.
      def callable_body_in(call_node)
        return nil if call_node.block.is_a?(Prism::BlockNode)

        argument = callable_body_argument(call_node)
        return nil if argument.nil?

        case argument
        when Prism::LambdaNode then argument.body
        when Prism::BlockArgumentNode then argument.expression.body
        else argument.block.body
        end
      end

      # The node entry builders shaped like {#build_block_entry_scope} read for the body {#callable_body}
      # returns: the lambda itself, or the `lambda { }` / `proc { }` call carrying the block. Paired with
      # {#callable_body}, so it keeps the same lexical-receiver match; the explicit-receiver walk uses
      # {#callable_body_in} instead and never asks for a container.
      def callable_body_container(call_node)
        return nil unless define_method_on_lexical_self?(call_node)

        argument = callable_body_argument(call_node)
        return nil if argument.nil?

        argument.is_a?(Prism::BlockArgumentNode) ? argument.expression : argument
      end

      # True for an argument node holding a readable method body: a lambda literal (bare or block-passed),
      # or a `lambda { }` / `proc { }` call with a block on the implicit or `self` receiver.
      def callable_body_argument?(node)
        case node
        when Prism::LambdaNode then !node.body.nil?
        when Prism::BlockArgumentNode
          expression = node.expression
          expression.is_a?(Prism::LambdaNode) && !expression.body.nil?
        when Prism::CallNode
          %i[lambda proc].include?(node.name) &&
            callable_lambda_receiver?(node.receiver) &&
            node.block.is_a?(Prism::BlockNode) && !node.block.body.nil?
        else false
        end
      end

      class << self
        private

        # A `lambda` / `proc` call reads with the callable's own meaning on an implicit, `self` or `Kernel`
        # receiver (`Kernel.lambda { }` is valid Ruby); any other receiver names someone else's method.
        def callable_lambda_receiver?(receiver)
          return true if receiver.nil? || receiver.is_a?(Prism::SelfNode)
          return true if receiver.is_a?(Prism::ConstantReadNode) && receiver.name == :Kernel

          receiver.is_a?(Prism::ConstantPathNode) && receiver.parent.nil? && receiver.name == :Kernel
        end

        # The readable callable argument of a `define_method` call with no literal block, or nil. Shared by
        # {#callable_body}, {#callable_body_container} and {#callable_body_in} so the three cannot drift.
        def callable_body_argument(call_node)
          return nil if call_node.block.is_a?(Prism::BlockNode)

          block_pass = call_node.block
          return block_pass if block_pass.is_a?(Prism::BlockArgumentNode) && callable_body_argument?(block_pass)

          arguments = call_node.arguments&.arguments
          return nil if arguments.nil?

          arguments.find { |argument| callable_body_argument?(argument) }
        end
      end
    end
  end
end
