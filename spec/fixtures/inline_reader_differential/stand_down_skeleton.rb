# ADR-141 WD3 guard 5: a stood-down file still declares its classes and modules, without the members its annotations
# write.
module Herbish
  # @rbs inherits Array[String]
  class Names < Array
    class OrderError < ArgumentError; end

    Entry = Data.define(:value)

    #: () -> Integer
    def total = size
  end

  # @rbs inherits Hash[String, Integer]
  class Counts < Array
    class Inside; end
  end

  Listing = Names #: class-alias

  # @rbs module-self: Comparable
  module Ranked
    LIMIT = 3 #: Integer
  end
end
