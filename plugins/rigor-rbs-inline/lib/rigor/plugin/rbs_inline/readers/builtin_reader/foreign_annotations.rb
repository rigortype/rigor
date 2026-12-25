# frozen_string_literal: true

require "rigor/source/project_parse"

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # The annotations of a file that is not UTF-8 whose own text is not ASCII (#4245). The RBS they would become is
          # UTF-8, so a name in one is another name than the file's, and upstream's comment reader raises on the bytes,
          # which lost every annotation of the file. Each is blanked in place, so every offset stays, and reported.
          module ForeignAnnotations
            # A line that carries the annotation above it on.
            CONTINUATION = /\A#(?:\s{2,}\S|\s*\z)/
            private_constant :CONTINUATION

            module_function

            # `[source, prism_result, [[line, notice], ...]]`, unchanged with no notice for a file with none. A tag that
            # governs the whole file ({STAND_DOWN_GRAMMAR}, an import included) is not dropped alone: the file then
            # fails as a whole, as before.
            def blank(source, prism)
              return [source, prism, []] if prism.encoding == Encoding::UTF_8 || source.ascii_only?

              groups = annotations(prism.comments).reject { |group| group.all? { |comment| slice(comment).ascii_only? } }
              return [source, prism, []] if groups.empty?
              if groups.any? { |group| STAND_DOWN_GRAMMAR.match?(slice(group.first).scrub("?")) }
                return [source, prism, []]
              end

              bytes = source.b
              groups.flatten.each do |comment|
                location = comment.location
                bytes[location.start_offset, location.length] = "##{' ' * (location.length - 1)}"
              end
              blanked = bytes.force_encoding(source.encoding)
              [blanked, ::Rigor::Source::ProjectParse.parse(blanked), groups.map { |group| report(group, prism) }]
            end

            # Each annotation comment with the lines that carry it on.
            def annotations(comments)
              groups = []
              previous = nil
              comments.each do |comment|
                text = slice(comment)
                if StrayCommentBytes::ANNOTATION.match?(text) && !GemReader::RDOC_DIRECTIVE_COMMENT.match?(text)
                  groups << [comment]
                  previous = comment
                elsif previous && comment.location.start_line == previous.location.start_line + 1 &&
                      CONTINUATION.match?(text)
                  groups.last << comment
                  previous = comment
                else
                  previous = nil
                end
              end
              groups
            end

            # Read as bytes, for the patterns, which are ASCII.
            def slice(comment) = comment.location.slice.b

            def report(group, prism)
              location = group.first.location
              text = Rigor::Source::Utf8Text.of(location.slice.dup.force_encoding(prism.encoding)).strip
              [location.start_line,
               "the inline-RBS annotation on line #{location.start_line} (`#{text}`) holds a name that is not ASCII, " \
               "and the file is #{prism.encoding}, not UTF-8 as RBS is, so the annotation was DROPPED. Save the file " \
               "as UTF-8 to have it read."]
            end
            private_class_method :annotations, :slice, :report
          end
        end
      end
    end
  end
end
