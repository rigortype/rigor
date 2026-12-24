# frozen_string_literal: true

module Demo
  class Invoice
    SORT_KEYS = %i[number total].freeze

    attr_reader :number

    def initialize(number, lines)
      @number = number
      @lines = lines
    end

    # The total of all lines, before tax.
    def total
      @lines.sum
    end

    def total_label
      "total: #{total}"
    end

    def reference_code
      "INV-#{@number}"
    end
  end
end
