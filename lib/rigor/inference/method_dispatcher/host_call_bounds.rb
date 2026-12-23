# frozen_string_literal: true

require "date"

module Rigor
  module Inference
    module MethodDispatcher
      # The calls `ConstantFolding` must not make on the host Ruby, read from their operands, and the `Date` results
      # it must not hold. The analyzed program chooses the arguments of a folded call, and a few of them abort the
      # process or run for minutes inside one C function, where neither a `rescue` nor a signal helps.
      module HostCallBounds
        module_function

        # #4195 — the longest year, in bits, a folded `Date` carries (about 900 digits). The host's `date` formats
        # into a buffer it grows to about 1024 bytes per format byte and then raises `Errno::ERANGE`, or aborts the
        # process when `errno` happens to be 0. A year this short, with field widths {temporal_format_blow_up?} bounds,
        # always fits, and so does the ISO 8601 form `Constant#describe` renders.
        DATE_YEAR_BIT_LIMIT = 3_000
        private_constant :DATE_YEAR_BIT_LIMIT

        # The methods whose Integer argument is a count of decimal digits (#4212): the host raises ten to that
        # power, so a huge count runs for minutes inside one C call no signal interrupts.
        DIGIT_COUNT_METHODS = Set[:floor, :ceil, :round, :truncate].freeze

        # The `Date` / `Time` formatters whose Integer argument is a count of fractional-second digits.
        FRACTION_DIGIT_METHODS = Set[:iso8601, :xmlschema, :rfc3339, :jisx0301].freeze
        private_constant :DIGIT_COUNT_METHODS, :FRACTION_DIGIT_METHODS

        # The class a rounding call with a huge digit count answers, or nil when the call is safe to make.
        # A negative count answers an Integer whatever the receiver. A positive one leaves an Integer or a Float as it
        # is, at no cost, and only a Rational (or a Time, by its fractional seconds) scales by the power of ten.
        def digit_count_blow_up_class(receiver_value, method_name, arg_value)
          return nil unless DIGIT_COUNT_METHODS.include?(method_name)

          digits = ConstantFolding.integer_operand(arg_value)
          return nil if digits.nil? || digits.abs <= ConstantFolding::STRING_FOLD_BYTE_LIMIT

          case receiver_value
          when Integer, Float then "Integer" if digits.negative?
          when Rational then digits.negative? ? "Integer" : "Rational"
          when Time then "Time"
          end
        end

        # #4208 — a `Date` `Type::Constant` cannot hold. The constant stores a `dup`, and `date` 3.5.1 raises on the
        # `dup` of a plain `Date` with a fractional day (`Date.new(2004, 9, 19) + 1r / 2`), so the copy itself is the
        # test. A year past `DATE_YEAR_BIT_LIMIT` cannot be rendered.
        def uncarriable_date?(value)
          return false unless value.is_a?(Date)
          return true if value.year.bit_length > DATE_YEAR_BIT_LIMIT

          value.dup
          false
        rescue ArgumentError
          true
        end

        # #4195 — `Date#strftime` / `Time#strftime` with a field width past the limit (`"%32768Y"`), or a
        # fractional-second digit count past it (`iso8601(100_000)`). `date` can answer an oversized format with an
        # interpreter abort no `rescue` sees, so the call must not be made at all.
        def temporal_format_blow_up?(receiver_value, method_name, arg_value)
          return false unless receiver_value.is_a?(Date) || receiver_value.is_a?(Time)
          return strftime_blow_up?(arg_value) if method_name == :strftime
          return false unless FRACTION_DIGIT_METHODS.include?(method_name)

          digits = ConstantFolding.integer_operand(arg_value)
          !digits.nil? && digits > ConstantFolding::STRING_FOLD_BYTE_LIMIT
        end

        # Everything between a `%` and its conversion letter, `E` / `O` modifiers included; `%%` matches as a whole.
        # Read as bytes, so a format invalid in its encoding still reaches Ruby's own answer.
        STRFTIME_DIRECTIVE = /%%|%[^a-zA-Z%]*(?:[EO][^a-zA-Z%]*)?/n
        private_constant :STRFTIME_DIRECTIVE

        def strftime_blow_up?(format)
          return false unless format.is_a?(String)

          format.b.scan(STRFTIME_DIRECTIVE).any? do |directive|
            directive.scan(/\d+/n).any? { |digits| digits.to_i > ConstantFolding::STRING_FOLD_BYTE_LIMIT }
          end
        end
      end
    end
  end
end
