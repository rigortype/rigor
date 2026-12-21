# frozen_string_literal: true

require "prism"

module Rigor
  module Analysis
    # Drops the Prism errors the configured `target_ruby` does not raise, so a file the supported runtime runs is
    # analysed rather than reported as a syntax error (ADR-5). The runner and the worker consult it before turning
    # parse errors into diagnostics, beside {ErbTemplateDetector}.
    #
    # Issue #4113 — prism 2.x reports a constant compound-write in a method body (`def m; X ||= 1; end`,
    # `X &&= 1`, `X += 1`) as "dynamic constant assignment" for every `version:` (ruby/prism#4143, parse.y
    # parity). CRuby 4.0, whose parser is prism 1.x, compiles and runs it, so for a `target_ruby` of 4.0 or older
    # that one error is dropped. The plain `X = 1` in a method body is an error on every Ruby and stays one.
    #
    # An error is dropped only when the tree holds a constant `||=` / `&&=` / operator-write node spanning
    # exactly the error's location: Prism builds the write node and then attaches the error to it, so the AST is
    # the one Prism 1.x returns. Prism 1.x never reports the error for these nodes, so there the filter is a
    # no-op.
    module ParseErrorFilter
      COMPOUND_CONST_WRITE_NODES = [
        Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode, Prism::ConstantOperatorWriteNode
      ].freeze
      private_constant :COMPOUND_CONST_WRITE_NODES

      module_function

      # @return [Array<Prism::ParseError>] the parse result's errors that `target_ruby` raises.
      def errors(parse_result, target_ruby)
        errors = parse_result.errors
        return errors if errors.empty? || !accepts_compound_const_write?(target_ruby)

        return errors if errors.none? { |error| error.type == :write_target_in_method }

        spans = compound_const_write_spans(parse_result.value)
        errors.reject do |error|
          error.type == :write_target_in_method &&
            spans.include?([error.location.start_offset, error.location.end_offset])
        end
      end

      def accepts_compound_const_write?(target_ruby)
        return false unless target_ruby.is_a?(String) && target_ruby.match?(/\A\d+(\.\d+)*\z/)

        # Ruby 4.1 is the first whose parser (prism 2.x) rejects it.
        (Gem::Version.new(target_ruby).segments.first(2) <=> [4, 1]).negative?
      end

      def compound_const_write_spans(root)
        spans = []
        stack = [root]
        until stack.empty?
          node = stack.pop
          next unless node.is_a?(Prism::Node)

          if COMPOUND_CONST_WRITE_NODES.any? { |klass| node.is_a?(klass) }
            spans << [node.location.start_offset, node.location.end_offset]
          end
          stack.concat(node.compact_child_nodes)
        end
        spans
      end
    end
  end
end
