# frozen_string_literal: true

require_relative "discount"

module Demo
  class PriceTag
    def text
      Discount.new(5).label
    end
  end
end
