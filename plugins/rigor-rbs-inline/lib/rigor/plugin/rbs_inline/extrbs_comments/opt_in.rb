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

          # `annotation` is the gem's reading of the line as `@rbs`.
          def opts_in?(comment, annotation)
            typed = annotation.respond_to?(:source) && annotation.source.string.match?(/:\s*\S/)
            case annotation
            when ::RBS::Inline::AST::Annotations::VarType then opts_in_as?(comment, :var, typed, name: annotation.name)
            when ::RBS::Inline::AST::Annotations::ReturnType then opts_in_as?(comment, :return, typed)
            when ::RBS::Inline::AST::Annotations::Method then opts_in_as?(comment, :method, true)
            when ::RBS::Inline::AST::Annotations::RBSAnnotation then opts_in_as?(comment, :annotation, true)
            else false
            end
          end

          # The ruling itself, for a line read as `kind` (`:var`, `:return`, `:method`, `:annotation`, or `nil` for no
          # form). `typed` — the line's first line gives a type after the colon.
          def opts_in_as?(comment, kind, typed, name: nil)
            definition = definition_after(comment)
            return false if definition.nil?

            case kind
            when :var then typed && parameter_names(definition).include?(name)
            when :return then typed
            when :method, :annotation then true
            else false
            end
          end

          # The `Prism::DefNode` that starts on the line after the run of whole-line comments `comment` is in, or nil.
          def definition_after(comment)
            @defs[line_after_block(comment)]
          end

          # The line after the run of whole-line comments `comment` is in.
          def line_after_block(comment)
            block_end(comment.location.start_line) + 1
          end

          # The texts of the run of whole-line comments `comment` is in.
          def block_texts(comment)
            first = comment.location.start_line
            first -= 1 while whole_line_comment?(first - 1)
            (first..block_end(comment.location.start_line)).map { |line| @comments[line].location.slice }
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
