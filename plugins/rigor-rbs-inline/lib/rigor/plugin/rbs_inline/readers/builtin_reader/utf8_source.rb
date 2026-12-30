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
          # A name in another encoding is another name than its UTF-8 one, and the engine reads the file itself. So only a
          # file whose code is all ASCII is converted, and the reading counts only when it is all ASCII too ({.sound?}).
          # It is then the reading of the same file saved as UTF-8. Dropping just the annotation that writes such a name
          # is no way out: the class declared without it misses a method or an ancestor, or disagrees with a `sig/`.
          module Utf8Source
            # An escape that can give a literal of ASCII source a text that is not ASCII. Looked for in the comments too,
            # and in the converted text, because the second byte of a Shift_JIS character can be a backslash.
            ESCAPE = /\\[uxM0-7]/
            # Where the bytes of a character UTF-8 has no counterpart for go, one private-use character per byte.
            UNREADABLE_BYTES = 0xF700
            private_constant :ESCAPE, :UNREADABLE_BYTES

            module_function

            # `[text, prism_result]`, or nil for a file to read as it is: one that is UTF-8, one that is all ASCII, one
            # whose code is not, one that holds an {ESCAPE}, and one Ruby has no converter for.
            def convert(source, prism)
              if prism.encoding == Encoding::UTF_8 || source.ascii_only? || !ascii_code?(source, prism.comments)
                return nil
              end

              text = utf8(source.dup.force_encoding(prism.encoding))
              # The encoding comment still names the file's own encoding, so Prism is told to read none.
              [text, ::Rigor::Source::ProjectParse.parse(text, encoding: false)] unless ESCAPE.match?(text)
            rescue ::Encoding::ConverterNotFoundError
              nil
            end

            # True when the RBS of `result`, what {BuiltinReader#read} answers, holds no text that is not ASCII. A literal
            # type prints by `#inspect`, as a `\u` escape where the locale is not UTF-8. A file the reader stands down for
            # does not count: it reads no annotation, and a class it declares by name only hides what the file defines.
            def sound?(result)
              _, text, notices = result.is_a?(Array) ? result : [:ok, result.to_s, []]
              text.ascii_only? && !text.include?("\\u") && notices.to_a.none?(STAND_DOWN_NOTICE)
            end

            # `result` with each byte {.utf8} mapped shown in a notice as the byte it is.
            def printable(result)
              return result unless result.is_a?(Array)

              status, text, notices = result
              [status, text, notices.map do |notice|
                notice.gsub(/[\u{F700}-\u{F7FF}]/) { |character| format("\\x%02X", character.ord - UNREADABLE_BYTES) }
              end]
            end

            # True when every byte that is not ASCII is in a comment.
            def ascii_code?(source, comments)
              comments.sum { |comment| foreign_bytes(comment.location.slice) } == foreign_bytes(source)
            end

            def foreign_bytes(text)
              text.b.count("\x80-\xFF".b)
            end

            # Character by character, because `encode` stops at the first one UTF-8 has no counterpart for.
            def utf8(text)
              text.each_char.map { |character| utf8_character(character) }.join
            end

            def utf8_character(character)
              character.encode(Encoding::UTF_8)
            rescue ::Encoding::UndefinedConversionError, ::Encoding::InvalidByteSequenceError
              character.bytes.map { |byte| UNREADABLE_BYTES + byte }.pack("U*")
            end
            private_class_method :ascii_code?, :foreign_bytes, :utf8, :utf8_character
          end
        end
      end
    end
  end
end
