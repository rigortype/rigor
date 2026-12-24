# frozen_string_literal: true

module Demo
  class Discount
    attr_accessor :rate

    def initialize(rate)
      @rate = rate
    end

    def label
      "discount"
    end
  end
end
