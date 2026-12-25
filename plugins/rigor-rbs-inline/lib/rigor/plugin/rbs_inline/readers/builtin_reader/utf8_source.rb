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
            # Where the bytes of a character UTF-8 has no counterpart for go, one private-use character per byte, so that
            # two names stay two names. Every byte of it: the second byte of a Shift_JIS character can be a backslash.
            UNREADABLE_BYTES = 0xF700
            private_constant :ESCAPE, :UNREADABLE_BYTES

            module_function

            # `[source, prism_result, encoding]`, `encoding` being the file's own when it was converted and nil when the
            # file is returned as it is: one that is UTF-8, one that is all ASCII, one Ruby has no converter for, and one
            # that is another program in UTF-8. (`Ⅰ` starts a local variable in Windows-31J and a constant in UTF-8, so
            # `Ⅰ /2` opens a regexp.)
            def read(source, prism)
              encoding = prism.encoding
              as_is = [source, prism, nil]
              return as_is if encoding == Encoding::UTF_8 || (source.ascii_only? && !ESCAPE.match?(source.b))

              text = utf8(source.dup.force_encoding(encoding))
              converted = parse(text)
              before = nodes(prism.value)
              literals = [before, nodes(converted.value)].map { |nodes| nodes.grep(::Prism::SymbolNode) }
              return as_is if literals.map(&:size).uniq.size > 1

              spelled = respell(text, *literals)
              converted = parse(spelled) unless spelled.equal?(text)
              # Compared last, so that nothing done to the text above can hand the reader another program.
              return as_is if shape(before, prism.comments) != shape(nodes(converted.value), converted.comments)

              [spelled, converted, encoding]
            rescue ::Encoding::ConverterNotFoundError
              as_is
            end

            # `text` with each byte {.utf8} mapped shown as the byte it is, for a notice.
            def printable(text)
              text.gsub(/[\u{F700}-\u{F7FF}]/) { |character| format("\\x%02X", character.ord - UNREADABLE_BYTES) }
            end

            # The encoding comment still names the file's own encoding, so Prism is told to read none.
            def parse(text)
              ::Rigor::Source::ProjectParse.parse(text, encoding: false)
            end

            # Character by character, so that a name reads the same alone and in its file: Ruby's UTF8-MAC converter
            # composes `e` and a combining accent when it is given both.
            def utf8(text)
              text.each_char.map { |character| utf8_character(character) }.join
            end

            def utf8_character(character)
              character.encode(Encoding::UTF_8)
            rescue ::Encoding::UndefinedConversionError, ::Encoding::InvalidByteSequenceError
              character.bytes.map { |byte| UNREADABLE_BYTES + byte }.pack("U*")
            end

            # `text` with each Symbol literal that names something else after the conversion written as the name the file
            # gives it: a byte escape (`:"caf\xE9"`) is a byte of the file's encoding, and in UTF-8 it is no character,
            # on which `to_sym` raises, or another one. `before` and `after` are the literals of the file and of `text`.
            def respell(text, before, after)
              bytes = text.b
              after.each_with_index.sort_by { |node, _| -node.location.start_offset }.each do |node, index|
                name = utf8(::Rigor::Source::SymbolName.text(before.fetch(index)))
                location = node.value_loc
                next if location.nil? || name == node.unescaped

                # Every escape a literal can hold `\u` too, and a line continuation for each line it spans keeps the
                # line numbers below it.
                spelled = name.gsub(/\W/) { |character| format("\\u{%X}", character.ord) }
                bytes[location.start_offset, location.length] = spelled + ("\\\n" * (location.end_line - location.start_line))
              end
              bytes == text.b ? text : bytes.force_encoding(Encoding::UTF_8)
            end

            # The nodes of `root`, level by level.
            def nodes(root)
              found = []
              level = [root]
              until level.empty?
                found.concat(level)
                level = level.flat_map(&:compact_child_nodes)
              end
              found
            end

            # What two readings of one program have in common: every node's kind, lines and number of children, and the
            # line of every comment.
            def shape(nodes, comments)
              nodes.map do |node|
                [node.class, node.location.start_line, node.location.end_line, node.compact_child_nodes.size]
              end + comments.map { |comment| [comment.class, comment.location.start_line] }
            end
            private_class_method :parse, :utf8, :utf8_character, :respell, :nodes, :shape
          end
        end
      end
    end
  end
end
