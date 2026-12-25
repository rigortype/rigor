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
          # Only a file whose code is all ASCII is converted. A name in another encoding is another name than its UTF-8
          # one, and the engine reads the file itself, so a class would be declared without a method the file defines.
          module Utf8Source
            # An escape that can give a literal of ASCII source a text that is not ASCII. Looked for in the comments too,
            # and in the converted text, because the second byte of a Shift_JIS character can be a backslash.
            ESCAPE = /\\[uxM0-7]/
            # Where the bytes of a character UTF-8 has no counterpart for go, one private-use character per byte, so that
            # two names stay two names.
            UNREADABLE_BYTES = 0xF700
            # An alias of a class whose name is not ASCII. With no target to declare, the class would answer nothing for
            # its subclasses, and a class whose annotation names an undeclared alias does not build.
            FOREIGN_ALIAS = /\A#:\s*(?:class|module)-alias\b.*[\x80-\xFF]/n
            private_constant :ESCAPE, :UNREADABLE_BYTES, :FOREIGN_ALIAS

            module_function

            # `[source, prism_result, encoding]`, `encoding` being the file's own when it was converted and nil when the
            # file is returned as it is: one that is UTF-8, one that is all ASCII, one whose code is not, one with
            # an alias of a class whose name is not, and one Ruby has no converter for.
            def read(source, prism)
              encoding = prism.encoding
              as_is = [source, prism, nil]
              if encoding == Encoding::UTF_8 || source.ascii_only? || !ascii_code?(source.b, prism.comments)
                return as_is
              end

              text = utf8(source.dup.force_encoding(encoding))
              return as_is if ESCAPE.match?(text)

              # The encoding comment still names the file's own encoding, so Prism is told to read none.
              [text, ::Rigor::Source::ProjectParse.parse(text, encoding: false), encoding]
            rescue ::Encoding::ConverterNotFoundError
              as_is
            end

            # `text` with each byte {.utf8} mapped shown as the byte it is, for a notice.
            def printable(text)
              text.gsub(/[\u{F700}-\u{F7FF}]/) { |character| format("\\x%02X", character.ord - UNREADABLE_BYTES) }
            end

            # True when every byte of `bytes` that is not ASCII is in a comment, and no alias there writes one.
            def ascii_code?(bytes, comments)
              texts = comments.map { |comment| comment.location.slice.b }
              texts.sum { |text| foreign_bytes(text) } == foreign_bytes(bytes) && texts.none?(FOREIGN_ALIAS)
            end

            def foreign_bytes(bytes)
              bytes.count("\x80-\xFF".b)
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
