class C
  def greet = :c
end

class Holder
  def wrap(y)
    def y.greet = :own
    y
  end
end

p Holder.new.wrap(C.new).greet
