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

        # #2115 — the result's class name when `**` / `pow` / `<<` / `>>` or an `Integer#[]` bit range would produce a
        # number past `INTEGER_FOLD_BIT_LIMIT`, or a rounding call is given a digit count past the limit (#4212), read
        # from the operands so the huge value is never computed; nil otherwise. `ConstantFolding.fold_result` applies
        # the same bound to every other result after the fact.
        def numeric_blow_up_class(receiver_value, method_name, arg_value)
          case method_name
          when :**, :pow then power_blow_up_class(receiver_value, arg_value)
          when :<<, :>> then "Integer" if shift_blow_up?(receiver_value, method_name, arg_value)
          when :[] then "Integer" if bit_range_blow_up?(receiver_value, arg_value)
          else digit_count_blow_up_class(receiver_value, method_name, arg_value)
          end
        end

        # The exponent Ruby multiplies out exactly: an Integer, an integral Rational (`3 ** 2r` is `(9/1)`), or a
        # Complex whose imaginary part is an exact zero. A Float or fractional exponent goes through Float arithmetic.
        def exact_exponent(value)
          case value
          when Integer then value
          when Rational then value.numerator if value.denominator == 1
          when Complex then exact_exponent(value.real) if exact_zero?(value.imaginary)
          end
        end

        # An imaginary part Ruby drops on conversion: `0` or `0r` (`3 + 0ri`), and not `0.0`, on which it raises.
        def exact_zero?(value) = !value.is_a?(Float) && value.zero?

        # An Integer base to a negative power is a Rational (`2 ** -3 == (1/8)`), and so is one to a Rational power; a
        # Complex on either side answers a Complex, and a Rational base keeps its class.
        def power_blow_up_class(base, exponent)
          exact = exact_exponent(exponent)
          return nil if exact.nil? || !power_blow_up?(base, exact)
          return "Complex" if base.is_a?(Complex) || exponent.is_a?(Complex)

          base.is_a?(Rational) || exponent.is_a?(Rational) || exact.negative? ? "Rational" : "Integer"
        end

        # A lower bound on the result's bit length is `floor(log2 |base|) * |exponent|`; past the limit the
        # result is declined anyway. A Float base (or Float part) stays in Float arithmetic and never grows.
        def power_blow_up?(base, exponent)
          bits = power_base_bits(base)
          !bits.nil? && bits * exponent.abs > ConstantFolding::INTEGER_FOLD_BIT_LIMIT
        end

        # `floor(log2 |base|)` for an Integer, the larger of its terms' for a Rational. A Complex part
        # counts one bit more: `(1+1i) ** n` grows although neither part is past 1.
        def power_base_bits(base)
          case base
          when Integer then base.abs.bit_length - 1
          when Rational then [base.numerator.abs.bit_length, base.denominator.bit_length].max - 1
          when Complex then complex_power_base_bits(base)
          end
        end

        def complex_power_base_bits(base)
          parts = [base.real, base.imaginary]
          return nil unless parts.all? { |part| part.is_a?(Integer) || part.is_a?(Rational) }

          parts.map { |part| power_base_bits(part) + 1 }.max
        end

        def shift_blow_up?(receiver_value, method_name, arg_value)
          return false unless receiver_value.is_a?(Integer) && !receiver_value.zero?

          count = ConstantFolding.integer_operand(arg_value)
          return false if count.nil?

          shift = method_name == :<< ? count : -count
          receiver_value.bit_length + shift > ConstantFolding::INTEGER_FOLD_BIT_LIMIT
        end

        # `n[offset, length]` builds a mask of `length` bits, and a negative offset shifts `n` left, so either can ask
        # the host for more memory than it has: `NoMemoryError`, which is no `StandardError`.
        def bit_slice_blow_up?(receiver_value, method_name, offset, length)
          return false unless method_name == :[] && receiver_value.is_a?(Integer)

          [offset, length].any? { |operand| bit_operand_blow_up?(operand) }
        end

        def bit_range_blow_up?(receiver_value, range)
          return false unless receiver_value.is_a?(Integer) && range.is_a?(Range)

          [range.begin, range.end].any? { |operand| bit_operand_blow_up?(operand) }
        end

        def bit_operand_blow_up?(operand)
          bits = ConstantFolding.integer_operand(operand)
          !bits.nil? && bits.abs > ConstantFolding::INTEGER_FOLD_BIT_LIMIT
        end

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
        # test. A year past `DATE_YEAR_BIT_LIMIT` could overflow a later `strftime` with no width in it.
        def uncarriable_date?(value)
          return false unless value.is_a?(Date)
          return true if value.year.bit_length > DATE_YEAR_BIT_LIMIT

          value.dup
          false
        rescue ArgumentError
          true
        end

        # #4195 — `Date#strftime` / `Time#strftime` with a field width past the limit (`"%32768Y"`), or a
        # fractional-second digit count past it (`iso8601(100_000)`, which raises rather than aborts). `date` can answer
        # an oversized format with an interpreter abort no `rescue` sees, so the call must not be made at all.
        def temporal_format_blow_up?(receiver_value, method_name, arg_value)
          return false unless receiver_value.is_a?(Date) || receiver_value.is_a?(Time)
          return strftime_blow_up?(arg_value) if method_name == :strftime
          return false unless FRACTION_DIGIT_METHODS.include?(method_name)

          digits = ConstantFolding.integer_operand(arg_value)
          !digits.nil? && digits > ConstantFolding::STRING_FOLD_BYTE_LIMIT
        end

        # A number that may be a field width: digits after a `%` with nothing but flags, colons, `E` / `O` and other
        # digits between. Deliberately not a tokenizer. `date` reads `%1%` as a padded percent and `%%` as an escape,
        # and a scan that pairs the percents differently from it misses the width behind them (`"%1%%32768Y"`). So
        # every `%` counts as a start, and `"%%32768"` declines too: a lost literal, never an aborted run.
        STRFTIME_WIDTH = /%[-_^#+:EO\d]*/n
        private_constant :STRFTIME_WIDTH

        def strftime_blow_up?(format)
          return false unless format.is_a?(String)

          format.b.scan(STRFTIME_WIDTH).any? do |run|
            run.scan(/\d+/n).any? { |digits| digits.to_i > ConstantFolding::STRING_FOLD_BYTE_LIMIT }
          end
        end
      end
    end
  end
end
