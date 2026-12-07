# ADR-141 WD3 guard 5: a stood-down file still declares the classes and modules it can state exactly, without the
# members its annotations write.
module Herbish
  # @rbs inherits Array[String]
  #
  # A doc line between the tag and the class.
  class Names < Array
    class OrderError < ArgumentError; end

    class Plain
    end

    Entry = Data.define(:value)
    Spread = Data.define(*%i[a b])

    #: () -> Integer
    def total = size
  end

  # @rbs inherits Hash[String, Integer]
  class Counts < Array
    class Inside; end
  end

  # @rbs generic T
  class Box
    class Lid; end
  end

  # @rbs generic K
  module Keyed
    class Key; end
  end

  Listing = Names #: class-alias

  # @rbs module-self: Comparable
  module Ranked
    LIMIT = 3 #: Integer
  end
end
