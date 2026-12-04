module Loud
  def greet = :loud
end

class C
  def greet = :c
end

class Holder
  def wrap(x) = x.extend(Loud)
end

p Holder.new.wrap(C.new).greet
