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

  class Coupon < Discount
    def label
      "coupon"
    end

    def apply(order)
      self.rate = 10
      order.rate = rate
      [label, Discount.new(5).label]
    end
  end
end
