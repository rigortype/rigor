# frozen_string_literal: true

# #409 — the object `Const.new` allocates is the caller's own, so `#initialize`'s ivar writes reach the caller
# as `mutate.local`, while anything else it does (here, mutating the argument it was handed) travels as is.
module FreshSelf
  class Point
    def initialize(x, y)
      @x = x
      @y = y
    end
  end

  class Bag
    def initialize(list)
      list << :seen
      @list = list
    end
  end

  # Reaches `Point#initialize` twice: through `super`, on its own `self`, and through `Point.new`. The `super`
  # edge decides, so the self write stays `mutate.self`.
  class Twin < Point
    def initialize
      super(1, 2)
      Point.new(0, 0)
    end
  end

  class Shape
    def origin
      Point.new(0, 0)
    end

    def bag(list)
      Bag.new(list)
    end
  end
end
