class Version
  include Comparable

  attr_reader :n

  def initialize(n) = @n = n
  def succ = Version.new(n + 1)
  def <=>(other) = n <=> other.n
  def to_s = "v#{n}"
end

puts (Version.new(1)..Version.new(3)).map(&:to_s).join(",")
puts Version.new(1).succ
