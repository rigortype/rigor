# ADR-141 WD3 guard 1: a rebinding block inside a singleton class drops everything, as Ruby
# puts its `def` on the singleton's singleton.
class Keeper
  class << self
    instance_eval do
      #: () -> Integer
      def meta = 1

      attr_reader :meta_count #: Integer

      LIMIT = 1 #: Integer

      class Inner
        #: () -> Integer
        def deep = 1
      end
    end
  end

  class << Object.new
    class_methods do
      OTHER = 1 #: Integer
    end
  end

  #: () -> Integer
  def control = 1
end
