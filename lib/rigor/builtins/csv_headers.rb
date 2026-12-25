# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../inference/dynamic_origin"

module Rigor
  module Builtins
    # Issue #4307 — reads the `headers:` option of `CSV.read` / `readlines` / `parse` / `parse_line` for the bundled
    # CSV return override ({HktBuiltins::METHOD_RETURN_OVERRIDES}). The rule, its three readings and its answers are
    # "Bundled CSV returns" in `docs/type-specification/rbs-extended.md`; `off` below is the override's own answer.
    module CsvHeaders
      # The written forms of a `headers:` value that turn headers on. Ruby turns them on for every value but `nil` and
      # `false`, but only the written form is read: a typed `true` can reach a call through a hash another method
      # mutates.
      ON_LITERALS = Ractor.make_shareable([
        Prism::TrueNode, Prism::SymbolNode, Prism::StringNode, Prism::ArrayNode
      ].freeze)
      private_constant :ON_LITERALS

      module_function

      # @param off_type — what the override answers for a call without headers.
      # @return the type of the call: `off_type`, the headers shape, or a `Dynamic` over both.
      def answer(off_type, args:, call_node:, block_type:, method_name:, environment:)
        reading = read(args: args, call_node: call_node, block_type: block_type, method_name: method_name)
        return off_type if reading == :off

        cause = Rigor::Inference::DynamicOrigin::INFERRED_RETURN_UNTYPED
        with_headers = headers_type(method_name, environment)
        return Rigor::Inference::DynamicOrigin.untyped(cause) if with_headers.nil?
        return with_headers if reading == :on

        Rigor::Inference::DynamicOrigin.dynamic(Rigor::Type::Combinator.union(off_type, with_headers), cause)
      end

      # @return `:off`, `:on` or `:unknown`.
      def read(args:, call_node:, block_type:, method_name:)
        written = call_node.is_a?(Prism::CallNode) ? Array(call_node.arguments&.arguments) : []
        return :unknown if written.any? { |arg| forwards_positionals?(arg) }
        return :off if args.size == 1

        options = args.size == 2 ? args.last : nil
        return :unknown unless symbol_keyed_closed_shape?(options)
        return :off if headers_off?(options)

        literal = written_on?(call_node, method_name, written)
        literal && !block_taken?(method_name, call_node, block_type) ? :on : :unknown
      end

      # `parse` given a block answers nil, not a table.
      def block_taken?(method_name, call_node, block_type)
        method_name == :parse && !!(block_type || call_node&.block)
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

      # The call is written under the method's own name, with two arguments, the second a keyword list of plain
      # `key: value` pairs holding one `headers:` whose value is a literal.
      def written_on?(call_node, method_name, written)
        return false unless call_node.is_a?(Prism::CallNode) && call_node.name == method_name && written.size == 2

        keywords = written.last
        return false unless keywords.is_a?(Prism::KeywordHashNode) && keywords.elements.all?(Prism::AssocNode)

        headers = keywords.elements.select do |pair|
          pair.key.is_a?(Prism::SymbolNode) && pair.key.unescaped == "headers"
        end
        headers.size == 1 && ON_LITERALS.any? { |form| headers.first.value.is_a?(form) }
      end

      # @return the type a headers call answers, or nil where the environment cannot name it.
      def headers_type(method_name, environment)
        return nil unless environment.class_known?("CSV::Table") && environment.class_known?("CSV::Row")

        row = Rigor::Type::Combinator.nominal_of("CSV::Row")
        return row if method_name == :parse_line

        case environment.rbs_loader&.class_type_param_names("CSV::Table")&.size
        when 0 then Rigor::Type::Combinator.nominal_of("CSV::Table")
        when 1 then Rigor::Type::Combinator.nominal_of("CSV::Table", type_args: [row])
        end
      end
    end
  end
end
