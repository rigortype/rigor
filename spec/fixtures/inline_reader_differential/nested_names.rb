# Relative type names inside nested modules render the same text on both readers.
module Outer
  module Inner
    class Thing
    end

    class User
      #: (Thing) -> Thing
      def pass(thing) = thing

      # @rbs other: Inner::Thing
      # @rbs return: Outer::Inner::Thing
      def qualified(other) = other
    end
  end
end
