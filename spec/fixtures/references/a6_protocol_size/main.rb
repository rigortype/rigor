class Shelf
  include Enumerable

  def each(&) = [1, 2, 3, 4, 5].each(&)
  def size = 5
end

p Shelf.new.each_slice(2).size
p Shelf.new.size
