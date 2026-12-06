# ADR-141 WD3 guard 1: a rebinding block inside a singleton class keeps the singleton-class context.
class Keeper
  class << self
    instance_eval do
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
