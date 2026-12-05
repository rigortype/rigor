# frozen_string_literal: true

# #409 — the object `Const.new` allocates is the caller's own, so `#initialize`'s ivar writes reach the caller
# as `mutate.local`, while anything else it does (here, mutating the argument it was handed) travels as is.
module FreshSelf
  class Point
    def initialize(x, y)
      @x = x
      @y = y
    end

    # A receiver-less `new` in a singleton body: an implicit-self call that allocates.
    def self.at(x) = new(x, 0)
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

    def via_factory
      Point.at(1)
    end

    def bag(list)
      Bag.new(list)
    end
  end
end

# #409 — a constructor that mutates an object it was handed, or a shared one, through a call on that object.
# The callee's `mutate.self` is that other object's, so it must not reach the caller as `mutate.local`.
module SharedReceiver
  class Hub
    def initialize
      @items = []
    end

    def add(obj)
      @items << obj
      nil
    end
  end

  HUB = Hub.new

  class Node
    def initialize(parent)
      parent.add(self)
    end
  end

  class Leaf
    def initialize
      HUB.add(self)
    end
  end

  # The constructor reaches the shared object through an implicit-self helper: still another receiver's change.
  class Kid
    def initialize(parent)
      attach(parent)
    end

    private

    def attach(parent) = parent.add(self)
  end

  # The constructor writes its own ivar through an implicit-self helper: still its own receiver.
  class Box
    def initialize(value)
      store(value)
    end

    private

    def store(value)
      @value = value
    end
  end

  class Maker
    def kid(hub) = Kid.new(hub)
    def box = Box.new(1)
    def node(hub) = Node.new(hub)
    def leaf = Leaf.new
    def direct(hub) = hub.add(1)
  end
end

# #409 — a constructor's receiver mutation through an ivar is localized never, whatever the ivar holds: the ivar may
# alias an object the caller or the process already shares.
module IvarAlias
  ITEMS = []

  class Client
    def initialize(options)
      @options = options
      @options[:timeout] ||= 30
    end
  end

  class AliasConst
    def initialize
      @items = ITEMS
      @items << self
    end
  end

  class AliasArg
    def initialize(list)
      @list = list
      @list << self
    end
  end

  class Parts
    def initialize
      @list = []
    end

    def add(value)
      @list << value
      nil
    end
  end

  # Mutates a part it just built: still reported, the conservative answer ADR-135 S7 owns.
  class Composite
    def initialize
      @parts = Parts.new
      @parts.add(1)
    end
  end

  class Maker
    def client(opts) = Client.new(opts)
    def alias_const = AliasConst.new
    def alias_arg(list) = AliasArg.new(list)
    def composite = Composite.new

    def control(opts)
      opts[:timeout] ||= 30
      opts
    end
  end
end
