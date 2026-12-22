# frozen_string_literal: true

require "prism"
require_relative "../source/project_parse"

module Rigor
  module Analysis
    # Drops the Prism errors the target Ruby does not raise, so a file the supported runtime runs is analysed rather
    # than reported or skipped as a syntax error (ADR-5). Every reader that asks whether a project or dependency
    # source parsed goes through {.errors} or {.clean?}: the runner and the worker before turning parse errors into
    # diagnostics (beside {ErbTemplateDetector}), the pre-passes, the CLI surfaces and the language server.
    #
    # Issue #4113 — prism 2.x reports "dynamic constant assignment" (`:write_target_in_method`) for every `version:`
    # (ruby/prism#4143, parse.y parity) on two shapes CRuby 4.0, whose parser is prism 1.x, compiles and runs:
    #
    # - a constant `||=`, `&&=` or operator-write in a method body (`def m; X ||= 1; end`, `X += 1`);
    # - a constant `rescue => X` reference (`X`, `A::X`, `self::X`, `::X`) of a def's own rescue clause
    #   (`def m; foo; rescue => X; end`).
    #
    # For a target older than 4.1 that error is dropped on those shapes. A plain `X = 1` in a method body, and a
    # `rescue => X` of a `begin` or a block inside one, are errors on every Ruby and stay errors.
    #
    # An error is dropped only when the tree holds one of those nodes spanning exactly the error's location: Prism
    # builds the node and then attaches the error to it, so the AST is the one Prism 1.x returns. Prism 1.x never
    # reports the error for these nodes, so there the filter is a no-op.
    module ParseErrorFilter
      COMPOUND_CONST_WRITE_NODES = [
        Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode, Prism::ConstantOperatorWriteNode
      ].freeze
      private_constant :COMPOUND_CONST_WRITE_NODES

      CONST_TARGET_NODES = [Prism::ConstantTargetNode, Prism::ConstantPathTargetNode].freeze
      private_constant :CONST_TARGET_NODES

      FILTERED_TYPE = :write_target_in_method
      private_constant :FILTERED_TYPE

      module_function

      # The parse result's errors that the target Ruby raises. `target_ruby` is the `version:` the source was
      # parsed with. nil reads as the version {Source::ProjectParse} gave the parse, and outside an analysis as the
      # running Ruby, which is the syntax prism 2.x parses by default (`version: "nearest"`).
      def errors(parse_result, target_ruby = nil)
        errors = parse_result.errors
        return errors if errors.empty?

        target_ruby ||= Source::ProjectParse.target_ruby || RUBY_VERSION
        return errors unless accepts_runtime_const_writes?(target_ruby)
        return errors if errors.none? { |error| error.type == FILTERED_TYPE }

        root = parse_result.value
        root = root.first if root.is_a?(Array) # a `Prism.parse_lex` result: `[ast, tokens]`
        spans = accepted_const_write_spans(root)
        errors.reject do |error|
          error.type == FILTERED_TYPE &&
            spans.include?([error.location.start_offset, error.location.end_offset])
        end
      end

      # Whether the parse result has no error the target Ruby raises (see {.errors}).
      def clean?(parse_result, target_ruby = nil)
        errors(parse_result, target_ruby).empty?
      end

      def accepts_runtime_const_writes?(target_ruby)
        return false unless target_ruby.is_a?(String) && target_ruby.match?(/\A\d+(\.\d+)*\z/)

        # Ruby 4.1 is the first whose parser (prism 2.x) rejects them.
        (Gem::Version.new(target_ruby).segments.first(2) <=> [4, 1]).negative?
      end

      def accepted_const_write_spans(root)
        spans = []
        stack = [[root, false]]
        until stack.empty?
          node, in_def = stack.pop
          next unless node.is_a?(Prism::Node)

          spans << span(node) if COMPOUND_CONST_WRITE_NODES.any? { |klass| node.is_a?(klass) }
          is_def = node.is_a?(Prism::DefNode)
          # CRuby rejects the rescue reference of a def nested in another def.
          def_rescue_const_targets(node).each { |target| spans << span(target) } if is_def && !in_def
          # A `class << self` body opens a scope with no enclosing def.
          child_in_def = !node.is_a?(Prism::SingletonClassNode) && (in_def || is_def)
          node.compact_child_nodes.each { |child| stack << [child, child_in_def] }
        end
        spans
      end

      # The constant `rescue => X` references of a def's own rescue clauses, which make its body a `BeginNode`. An
      # explicit `begin`, the endless `def m = begin … end` among them, is a statement of the body, not the body.
      def def_rescue_const_targets(def_node)
        body = def_node.body
        return [] unless body.is_a?(Prism::BeginNode)

        targets = []
        clause = body.rescue_clause
        while clause
          reference = clause.reference
          targets << reference if CONST_TARGET_NODES.any? { |klass| reference.is_a?(klass) }
          clause = clause.respond_to?(:subsequent) ? clause.subsequent : clause.consequent
        end
        targets
      end

      def span(node)
        [node.location.start_offset, node.location.end_offset]
      end
    end
  end
end
