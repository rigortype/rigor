module Over6
  def greet = :over
end

module Concern6
  define_singleton_method(:included) { |base| base.prepend(Over6) }
end

class C
  def greet = :c
  include Concern6
end

p C.new.greet
