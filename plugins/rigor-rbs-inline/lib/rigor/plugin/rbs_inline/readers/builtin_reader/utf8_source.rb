# frozen_string_literal: true

require "prism"
require "rigor/source/project_parse"
require "rigor/source/symbol_name"

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # A file that is not UTF-8, converted to it for the reader (#4245). RBS is UTF-8, and upstream's comment reader
          # raises on a comment in another encoding, prose included, which lost every annotation of the file.
          #
          # The converted text is the reader's alone. A name that is not ASCII is another name in the file than its UTF-8
          # one, so {Converter} lets none of them reach what it declares with an annotation ({Converter#foreign?}).
          module Utf8Source
            # An escape that can give an ASCII source a name that is not ASCII.
            ESCAPE = /\\[uxM0-7]/
            # Where a byte with no character of its own in the file's encoding goes, one private-use character per byte,
            # so that two names stay two names.
            UNREADABLE_BYTES = 0xF700
            private_constant :ESCAPE, :UNREADABLE_BYTES

            module_function

            # `[source, prism_result, encoding]`, `encoding` being the file's own when it was converted and nil when the
            # file is returned as it is: one that is UTF-8, one that is all ASCII, and one Ruby has no converter for.
            def read(source, prism)
              encoding = prism.encoding
              as_is = [source, prism, nil]
              return as_is if encoding == Encoding::UTF_8 || (source.ascii_only? && !ESCAPE.match?(source.b))

              text = utf8(source.dup.force_encoding(encoding))
              converted = parse(text)
              spelled = respell(text, symbols(prism.value), symbols(converted.value))
              [spelled, spelled.equal?(text) ? converted : parse(spelled), encoding]
            rescue ::Encoding::ConverterNotFoundError
              as_is
            end

            # `text` with the bytes {.utf8} mapped shown as the bytes they are, for a notice.
            def printable(text)
              text.gsub(/[\u{F780}-\u{F7FF}]/) { |character| format("\\x%02X", character.ord - UNREADABLE_BYTES) }
            end

            # The encoding comment still names the file's own encoding, so Prism is told to read none.
            def parse(text)
              ::Rigor::Source::ProjectParse.parse(text, encoding: false)
            end

            def utf8(text)
              text.encode(Encoding::UTF_8)
            rescue ::Encoding::UndefinedConversionError, ::Encoding::InvalidByteSequenceError
              text.each_char.map { |character| utf8_character(character) }.join
            end

            def utf8_character(character)
              character.encode(Encoding::UTF_8)
            rescue ::Encoding::UndefinedConversionError, ::Encoding::InvalidByteSequenceError
              character.bytes.map { |byte| byte < 0x80 ? byte.chr : [UNREADABLE_BYTES + byte].pack("U") }.join
            end

            # `text` with each Symbol literal that names something else after the conversion written as the name the file
            # gives it: a byte escape (`:"caf\xE9"`) is a byte of the file's encoding, and in UTF-8 it is no character,
            # on which `to_sym` raises, or another one. `before` and `after` are the literals of the file and of `text`.
            def respell(text, before, after)
              return text if before.size != after.size

              bytes = text.b
              before.zip(after).sort_by { |_, node| -node.location.start_offset }.each do |original, node|
                name = utf8(::Rigor::Source::SymbolName.text(original))
                location = node.value_loc
                next if location.nil? || name == node.unescaped

                # Every escape a literal can hold `\u` too, and a line continuation for each line it spans keeps the
                # line numbers below it.
                spelled = name.gsub(/\W/) { |character| format("\\u{%X}", character.ord) }
                bytes[location.start_offset, location.length] = spelled + ("\\\n" * (location.end_line - location.start_line))
              end
              bytes == text.b ? text : bytes.force_encoding(Encoding::UTF_8)
            end

            def symbols(node)
              return [node] if node.is_a?(::Prism::SymbolNode)

              node.compact_child_nodes.flat_map { |child| symbols(child) }
            end
            private_class_method :parse, :utf8, :utf8_character, :respell, :symbols
          end
        end
      end
    end
  end
end
