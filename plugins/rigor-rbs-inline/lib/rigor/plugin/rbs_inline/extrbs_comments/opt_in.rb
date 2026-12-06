# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # Whether one `@extrbs` line opts its file in to synthesis: it stands in a comment block directly above a
        # `def` and reads as a form the tag takes, and a `name: T` line names a parameter of that `def`. Read from
        # the Prism tree alone, before the gem declares anything, so a file of prose comments costs one walk.
        class OptIn
          def initialize(prism_result)
            @lines = prism_result.source.source.lines
            @comments = prism_result.comments.to_h { |comment| [comment.location.start_line, comment] }
            @defs = {}
            collect_defs(prism_result.value)
          end

          def opts_in?(comment, annotation)
            definition = @defs[block_end(comment.location.start_line) + 1]
            return false if definition.nil?

            case annotation
            when ::RBS::Inline::AST::Annotations::VarType
              annotation.source.string.match?(/:\s*\S/) && parameter_names(definition).include?(annotation.name)
            when ::RBS::Inline::AST::Annotations::ReturnType
              annotation.source.string.match?(/:\s*\S/)
            when ::RBS::Inline::AST::Annotations::Method, ::RBS::Inline::AST::Annotations::RBSAnnotation
              true
            else
              false
            end
          end

          private

          # The last line of the run of whole-line comments `line` is in.
          def block_end(line)
            line += 1 while whole_line_comment?(line + 1)
            line
          end

          def whole_line_comment?(line)
            comment = @comments[line]
            text = @lines[line - 1]
            !comment.nil? && !text.nil? && text.lstrip.start_with?("#")
          end

          def collect_defs(node)
            return if node.nil?

            @defs[node.location.start_line] ||= node if node.is_a?(::Prism::DefNode)
            node.compact_child_nodes.each { |child| collect_defs(child) }
          end

          def parameter_names(definition)
            parameters = definition.parameters
            return [] if parameters.nil?

            all = parameters.requireds + parameters.optionals + parameters.posts + parameters.keywords +
                  [parameters.rest, parameters.keyword_rest, parameters.block]
            all.compact.filter_map { |param| param.name if param.respond_to?(:name) }
          end
        end
      end
    end
  end
end
