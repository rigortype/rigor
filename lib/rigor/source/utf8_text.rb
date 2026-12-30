# frozen_string_literal: true

module Rigor
  module Source
    # The UTF-8 spelling of text read from a source file, for text that is printed or written to a file.
    #
    # A name keeps the encoding of its file, and a String literal may carry any bytes. Such text raises when it is
    # matched (`ArgumentError`), joined with non-ASCII UTF-8 text (`Encoding::CompatibilityError`) or written as JSON
    # (`JSON::GeneratorError`) (#4221, #4222).
    #
    # Text with a character set is transcoded. A byte no character can be read from is spelled `\xNN`. The result is for
    # reading only: a name is compared in the encoding of its file ({Literals}, {SymbolName}).
    module Utf8Text
      module_function

      # @return `text` itself when it already is valid UTF-8, else a UTF-8 copy.
      def of(text)
        return text if text.encoding == Encoding::UTF_8 && text.valid_encoding?

        transcoded(text) || text.dup.force_encoding(Encoding::UTF_8).scrub { |bytes| escape(bytes) }
      end

      # A name that is about to be joined with other text: `text` itself when it is all ASCII or already UTF-8, so a
      # UTF-8 project pays nothing for it, else its {.of} copy.
      #
      # @param name — a String or a Symbol.
      def joinable(name)
        text = name.to_s
        text.ascii_only? ? text : of(text)
      end

      # Whether `text` can stand in UTF-8 text as it is, with no change of its bytes.
      def utf8?(text)
        text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?)
      end

      # Nil when the bytes have no characters to transcode, or Ruby has no converter for their encoding.
      def transcoded(text)
        return nil if !text.valid_encoding? || text.encoding == Encoding::BINARY

        text.encode(Encoding::UTF_8, fallback: ->(character) { escape(character) })
      rescue Encoding::ConverterNotFoundError
        nil
      end
      private_class_method :transcoded

      def escape(bytes) = bytes.b.each_byte.map { |byte| format("\\x%02X", byte) }.join
      private_class_method :escape
    end
  end
end
