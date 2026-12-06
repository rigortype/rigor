# ADR-141 WD3 guard 1: the body of `class << self`.
class Registry
  class << self
    #: (String) -> Integer
    def lookup(name) = name.size

    attr_reader :count #: Integer

    #: () -> void
    def self.meta; end

    include Comparable #[Integer]

    LIMIT = 3 #: Integer

    class Entry
      #: () -> String
      def label = "entry"
    end
  end

  class << Object.new
    #: () -> Integer
    def stray = 1
  end

  #: () -> Integer
  def size = 0
end
