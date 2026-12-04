class Vec
  attr_reader :x

  def initialize(x) = @x = x
  def combine(other) = Vec.new(x + other.x)
end

puts [Vec.new(1), Vec.new(2), Vec.new(3)].inject("combine").x
puts Vec.new(1).combine(Vec.new(2)).x
