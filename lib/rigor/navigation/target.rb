# frozen_string_literal: true

module Rigor
  module Navigation
    # What a navigation command is asked about: a place in a file (`FILE:LINE:COL`, 1-based, the column a byte
    # column as `rigor type-of` counts it) or a name (`Foo`, `Foo#bar`, `Foo.baz`; ADR-113 WD3).
    module Target
      # A place: `file` as written, `line` and `column` 1-based.
      Position = Data.define(:file, :line, :column)
      # A name: `class_name` without a leading `::`, `rooted` for one written with it, and `method_name` with its
      # `side` (`:instance` for `#`, `:singleton` for `.`), both nil for a class, module or constant.
      Named = Data.define(:class_name, :rooted, :method_name, :side)

      # An argument that is neither.
      class Error < StandardError; end

      POSITION = /\A(?<file>.+):(?<line>\d+):(?<column>\d+)\z/m
      TRAILING_DIGITS = /:\d+\z/
      CONSTANT = /(?:::)?[[:upper:]][[:word:]]*(?:::[[:upper:]][[:word:]]*)*/
      OPERATOR = %r{\[\]=?|===|==|=~|!=|!~|<=>|<=|<<|>=|>>|\*\*|\+@|-@|[-+*/%<>!~&|^`]}
      METHOD = /(?:[[:alpha:]_][[:word:]]*[?!=]?|#{OPERATOR.source})/
      NAMED = /\A(?<class_name>#{CONSTANT.source})(?:(?<separator>[#.])(?<method_name>#{METHOD.source}))?\z/
      COLON_METHOD = /\A(?<class_name>#{CONSTANT.source})::(?<method_name>[[:lower:]_][[:word:]]*[?!=]?)\z/
      private_constant :POSITION, :TRAILING_DIGITS, :CONSTANT, :OPERATOR, :METHOD, :NAMED, :COLON_METHOD

      module_function

      # @return a {Position} or a {Named}.
      # @raise Error — with the message a user reads.
      def parse(argument)
        raise Error, "#{argument.inspect} is not a symbol or a position" unless argument.valid_encoding?
        return position(argument) if TRAILING_DIGITS.match?(argument)

        named(argument)
      end

      def position(argument)
        found = POSITION.match(argument)
        raise Error, "expected FILE:LINE:COL, got #{argument.inspect}" if found.nil?

        Position.new(file: found[:file], line: Integer(found[:line], 10), column: Integer(found[:column], 10))
      end

      def named(argument)
        colon = COLON_METHOD.match(argument)
        if colon
          raise Error, "#{argument.inspect} is not a constant: write #{colon[:class_name]}.#{colon[:method_name]} " \
                       "for a singleton method"
        end

        found = NAMED.match(argument)
        raise Error, "expected Foo, Foo#bar, Foo.baz or FILE:LINE:COL, got #{argument.inspect}" if found.nil?

        written = found[:class_name]
        side = { "#" => :instance, "." => :singleton }[found[:separator]]
        Named.new(class_name: written.delete_prefix("::"), rooted: written.start_with?("::"),
                  method_name: found[:method_name], side: side)
      end

      private_class_method :position, :named
    end
  end
end
