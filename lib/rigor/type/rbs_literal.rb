# frozen_string_literal: true

module Rigor
  module Type
    # The spelling of a String or Symbol literal that an `.rbs` file reads back as the same value.
    #
    # `#inspect` is not that spelling (#4246): what it escapes depends on `Encoding.default_external`, and it writes a
    # character above U+FFFF it cannot print as `\u{…}`, which RBS does not read. Here printable text stands as it is
    # and an escape is one RBS reads (`\n`, `\uXXXX`, `\xNN`), whatever the locale.
    module RbsLiteral
      ESCAPES = {
        "\"" => "\\\"", "\\" => "\\\\", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t",
        "\e" => "\\e", "\a" => "\\a", "\b" => "\\b", "\f" => "\\f", "\v" => "\\v"
      }.freeze
      private_constant :ESCAPES

      module_function

      # Whether an `.rbs` file, which is UTF-8, can hold `value` (#4232). A UTF-8 String with invalid bytes can be held:
      # each is written `\xNN`.
      def spellable?(value) = value.encoding == Encoding::UTF_8 || value.to_s.ascii_only?

      def string(value)
        text = value.encoding == Encoding::UTF_8 ? value : value.encode(Encoding::UTF_8)
        "\"#{text.each_char.map { |character| escape(character) }.join}\""
      end

      def symbol(value)
        bare_symbol?(value) ? ":#{value.name}" : ":#{string(value.name)}"
      end

      # Ruby reads every non-ASCII character of a name as a letter, so the ASCII name beside it answers in any locale.
      def bare_symbol?(value)
        name = value.name
        return false unless name.match?(/\A[[:print:]]+\z/)

        !name.gsub(/[^\x00-\x7F]/, "a").to_sym.inspect.start_with?(":\"")
      end

      def escape(character)
        return character.b.each_byte.map { |byte| format("\\x%02X", byte) }.join unless character.valid_encoding?

        ESCAPES.fetch(character) do
          # Above U+FFFF there is no escape RBS reads, and the raw character needs none.
          character.match?(/[[:print:]]/) || character.ord > 0xFFFF ? character : format("\\u%04X", character.ord)
        end
      end
      private_class_method :bare_symbol?, :escape
    end
  end
end
