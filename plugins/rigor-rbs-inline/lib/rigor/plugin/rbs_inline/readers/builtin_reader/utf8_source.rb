# frozen_string_literal: true

require "prism"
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
            # What Ruby reads as the file's encoding, in a comment on line 1 or 2. Another comment that matches first
            # leaves the file as it is, since the converted text then does not parse as UTF-8.
            ENCODING_NAME = /coding\s*[:=]\s*"?([\w.-]+)/i
            # An escape that can give an ASCII source a name that is not ASCII.
            ESCAPE = /\\[uxM0-7]/
            PLAIN_NAME = /\A[[:alnum:]_]+[?!=]?\z/
            private_constant :ENCODING_NAME, :ESCAPE, :PLAIN_NAME

            module_function

            # `[source, prism_result, encoding]`, `encoding` being the file's own when it was converted and nil when the
            # file is returned as it is: one that is UTF-8 or all ASCII, and one the conversion cannot represent.
            def read(source, prism)
              encoding = prism.encoding
              as_is = [source, prism, nil]
              return as_is if encoding == Encoding::UTF_8 || (source.ascii_only? && !ESCAPE.match?(source.b))

              match = nil
              comment = prism.comments.find { |candidate| match = ENCODING_NAME.match(candidate.location.slice.b) }
              return as_is if comment.nil? || match.nil?

              bytes = source.b
              bytes[comment.location.start_offset + match.begin(1), match[1].to_s.length] = "utf-8"
              converted, parsed = spell_out(bytes.force_encoding(encoding).encode(Encoding::UTF_8), encoding)
              parsed.encoding == Encoding::UTF_8 ? [converted, parsed, encoding] : as_is
            rescue ::EncodingError
              as_is
            end

            # `[text, prism_result]` with each Symbol whose `\xNN` escapes are bytes of the file's encoding (`:"caf\xE9"`)
            # written as its text: they are no UTF-8 name, and upstream raises on one in an `attr_*`. One that is no
            # plain name stays as it is.
            def spell_out(text, encoding)
              parsed = ::Rigor::Source::ProjectParse.parse(text)
              bytes = text.b
              broken_symbols(parsed.value).sort_by { |node| -node.location.start_offset }.each do |node|
                name = plain_name(node, encoding)
                location = node.value_loc
                next if name.nil? || location.nil?

                # A line continuation for each line the literal spans keeps the later line numbers.
                lines = "\\\n" * (location.end_line - location.start_line)
                bytes[location.start_offset, location.length] = (name + lines).b
              end
              return [text, parsed] if bytes == text.b

              text = bytes.force_encoding(Encoding::UTF_8)
              [text, ::Rigor::Source::ProjectParse.parse(text)]
            end

            def plain_name(node, encoding)
              name = node.unescaped.dup.force_encoding(encoding).encode(Encoding::UTF_8)
              name if PLAIN_NAME.match?(name)
            rescue ::EncodingError
              nil
            end

            def broken_symbols(root)
              return [root] if root.is_a?(::Prism::SymbolNode) && !root.unescaped.valid_encoding?

              root.compact_child_nodes.flat_map { |node| broken_symbols(node) }
            end
            private_class_method :spell_out, :plain_name, :broken_symbols
          end
        end
      end
    end
  end
end
