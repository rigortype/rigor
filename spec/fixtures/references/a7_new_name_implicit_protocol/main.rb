class Pair
  def initialize(a, b)
    @a = a
    @b = b
  end

  def parts = [@a, @b]
  def to_s = "pair"
end

pair = Pair.new(1, 2)
puts pair
first, = pair
p first.class
p Pair.new(3, 4).parts
