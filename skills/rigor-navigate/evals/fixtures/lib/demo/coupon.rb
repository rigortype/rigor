# frozen_string_literal: true

require_relative "discount"

module Demo
  class Coupon < Discount
    def label
      "coupon"
    end

    def apply(order)
      self.rate = 10
      order.rate = rate
      label
    end
  end
end
