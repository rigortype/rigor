# frozen_string_literal: true

require "rigor/source/project_parse"

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        # A comment is not validated by Ruby, so a byte that is invalid in UTF-8 can sit in an ordinary one
        # (`# caf\xFF`), and both readers' annotation grammars raise on it — which the readers' rescue would report as a
        # `source-rbs-synthesis-failed` notice about "the inline-RBS comment grammar" for a file that has none. Such a
        # comment is repaired in place (each bad byte becomes one `?`, so every offset stays identical) and the file
        # re-parsed. A comment either reader would read as an annotation — exactly `#:`, `#[` and `#\s*@rbs` (rbs-inline
        # `annotation_parser.rb`; rbs's `comment_block.rb` reads the same three) — is left alone, so a genuinely corrupt
        # annotation still reaches the WD6 fail-soft path. An RDoc directive (`#:nodoc:`) is not an annotation, so it is
        # repaired like any other comment.
        #
        # ADR-141 WD2: shared by {GemReader} and {BuiltinReader} once the second reader needed it.
        module StrayCommentBytes
          module_function

          ANNOTATION = /\A#(?::|\[|\s*@rbs\b)/

          # `[source, prism_result]`, repaired when only non-annotation comments carry an invalid byte.
          def scrub(source, prism_result)
            return [source, prism_result] if source.valid_encoding?

            broken = prism_result.comments.reject { |comment| comment.location.slice.valid_encoding? }
            annotation_like = broken.any? do |comment|
              text = comment.location.slice.scrub
              ANNOTATION.match?(text) && !GemReader::RDOC_DIRECTIVE_COMMENT.match?(text)
            end
            return [source, prism_result] if broken.empty? || annotation_like

            bytes = source.b
            broken.sort_by { |comment| -comment.location.start_offset }.each do |comment|
              location = comment.location
              bytes[location.start_offset, location.length] = location.slice.scrub { |run| "?" * run.bytesize }.b
            end
            repaired = bytes.force_encoding(source.encoding)
            [repaired, ::Rigor::Source::ProjectParse.parse(repaired)]
          end
        end
      end
    end
  end
end
