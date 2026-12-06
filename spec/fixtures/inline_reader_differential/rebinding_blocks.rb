# ADR-141 WD3 guard 1: a block that runs with another `self` or default definee.
class Rebound
  instance_eval do
    #: () -> Integer
    def evaluated = 1
  end

  String.class_eval do
    #: () -> Integer
    def reopened = 1
  end

  class_eval do
    #: () -> Integer
    def own_class_eval = 1
  end

  class_methods do
    #: () -> Integer
    def concern_class_method = 1

    attr_reader :setting #: Integer
  end

  refine String do
    #: () -> String
    def shout = upcase
  end

  Class.new do
    #: () -> Integer
    def anonymous = 1
  end

  [1].each do
    #: () -> Integer
    def ordinary_block = 1
  end

  instance_eval do
    class Nested
      #: () -> Integer
      def lexical = 1
    end
  end

  instance_exec do
    #: () -> Integer
    def executed = 1
  end

  #: () -> Integer
  def control = 1
end
