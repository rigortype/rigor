class Base
  def greet = :base
end

class C < Base
  def greet = :c
  remove_method :greet
end

p C.new.greet
