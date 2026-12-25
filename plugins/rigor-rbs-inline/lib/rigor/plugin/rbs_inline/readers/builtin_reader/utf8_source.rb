# frozen_string_literal: true

require "rigor/source/project_parse"

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # A file that is not UTF-8, converted to it for the reader (#4245). RBS is UTF-8, and upstream's comment reader
          # raises on a comment in another encoding, prose included, which lost every annotation of the file.
          #
          # The converted text is the reader's alone. A name that is not ASCII is another name in the file than its UTF-8
          # one, so {Converter} drops the annotations that involve one ({Converter#foreign?}).
          module Utf8Source
            # What Ruby reads as the file's encoding, in a comment on line 1 or 2.
            ENCODING_NAME = /coding[:=]\s*([\w.-]+)/i
            private_constant :ENCODING_NAME

            module_function

            # `[source, prism_result, encoding]`, `encoding` being the file's own when it was converted and nil when the
            # file is returned as it is: a UTF-8 or ASCII one, and one whose bytes its encoding cannot read.
            def read(source, prism)
              encoding = prism.encoding
              as_is = [source, prism, nil]
              return as_is if encoding == Encoding::UTF_8 || source.ascii_only?

              match = nil
              comment = prism.comments.find do |candidate|
                location = candidate.location
                match = ENCODING_NAME.match(location.slice.b) if location.start_line <= 2
              end
              return as_is if comment.nil? || match.nil?

              bytes = source.b
              bytes[comment.location.start_offset + match.begin(1), match[1].to_s.length] = "utf-8"
              converted = bytes.force_encoding(encoding).encode(Encoding::UTF_8)
              parsed = ::Rigor::Source::ProjectParse.parse(converted)
              parsed.encoding == Encoding::UTF_8 ? [converted, parsed, encoding] : as_is
            rescue ::EncodingError
              as_is
            end
          end
        end
      end
    end
  end
end
