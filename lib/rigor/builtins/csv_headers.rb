# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../inference/dynamic_origin"

module Rigor
  module Builtins
    # Issue #4307 — reads whether a `CSV.read` / `readlines` / `parse` / `parse_line` call leaves headers off, for the
    # bundled CSV return override ({HktBuiltins::METHOD_RETURN_OVERRIDES}). The rule is "Bundled CSV returns" in
    # `docs/type-specification/rbs-extended.md`.
    #
    # A call not read as off answers `Dynamic[top]`, not `CSV::Table` / `CSV::Row`: rbs types a row's fields as
    # `String` and a method on a `Dynamic[CSV::Table]` still reads them, so a concrete shape reports on programs Ruby
    # runs (#4341).
    module CsvHeaders
      module_function

      # @param off_type — what the override answers for a call without headers.
      # @return `off_type`, or `Dynamic[top]` where the call may turn headers on.
      def answer(off_type, args:, call_node:)
        return off_type if off?(args: args, call_node: call_node)

        Rigor::Inference::DynamicOrigin.untyped(Rigor::Inference::DynamicOrigin::INFERRED_RETURN_UNTYPED)
      end

      # A forwarded or splatted argument list reaches the tier as fewer arguments than the call passes.
      def off?(args:, call_node:)
        written = call_node.is_a?(Prism::CallNode) ? Array(call_node.arguments&.arguments) : []
        return false if written.any? { |arg| forwards_positionals?(arg) }
        return true if args.size == 1

        options = args.size == 2 ? args.last : nil
        symbol_keyed_closed_shape?(options) && headers_off?(options)
      end

      def forwards_positionals?(node)
        node.is_a?(Prism::SplatNode) || node.is_a?(Prism::ForwardingArgumentsNode)
      end

      def symbol_keyed_closed_shape?(type)
        type.is_a?(Rigor::Type::HashShape) && type.closed? && type.optional_keys.empty? &&
          type.pairs.each_key.all?(Symbol)
      end

      def headers_off?(options)
        value = options.pairs[:headers]
        value.nil? || (value.is_a?(Rigor::Type::Constant) && [nil, false].include?(value.value))
      end
    end
  end
end
