# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # The notices for `@extrbs` lines no declaration's comment block holds, each saying why: the block carries
        # `@rbs skip`, it sits above a top-level `def` (rbs-inline declares neither), or above nothing at all.
        class Unattached
          SKIP_REASON = "is in a comment block with `@rbs skip`, so the method is not declared and nothing reads it"
          TOP_LEVEL_REASON = "is above a top-level `def`, which rbs-inline declares nothing for, so nothing reads it; " \
                             "define the method in a `class` or `module`"
          STRAY_REASON = "is not in the comment block of a method definition, so nothing reads it"

          def initialize(prism_result, read)
            @prism_result = prism_result
            @read = read
          end

          def notices
            stray = @prism_result.comments.select do |comment|
              TAG.match?(comment.location.slice) && !@read[comment.location.start_offset]
            end
            return [] if stray.empty?

            blocks = ::RBS::Inline::AnnotationParser.parse(@prism_result.comments)
            stray.map { |comment| ExtrbsComments.notice(comment, reason(block_of(blocks, comment))) }
          end

          private

          def block_of(blocks, comment)
            blocks.find { |block| block.comments.any? { |line| line.equal?(comment) } }
          end

          def reason(block)
            if block&.each_annotation&.any?(::RBS::Inline::AST::Annotations::Skip)
              SKIP_REASON
            elsif block && top_level_def_lines.include?(block.line_range.last + 1)
              TOP_LEVEL_REASON
            else
              STRAY_REASON
            end
          end

          def top_level_def_lines
            @top_level_def_lines ||= top_level_statements.grep(::Prism::DefNode).to_set { |node| node.location.start_line }
          end

          def top_level_statements
            program = @prism_result.value
            program.respond_to?(:statements) && program.statements ? program.statements.body : []
          end
        end
      end
    end
  end
end
