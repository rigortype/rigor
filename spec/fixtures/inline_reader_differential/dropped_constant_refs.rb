# ADR-141 WD3 guard 2: `Data.define` / `Struct.new` constants are declared as the gem synthesizes them, so an
# annotation that names one resolves.
class Catalog
  Item = Data.define(:name)
  Row = Struct.new(:id, :title)
  Options = Struct.new(:verbose, keyword_init: true)
  Point = Data.define(
    :x, #: Integer
    :y  #: Integer
  )
  Pair = Struct.new(
    :left, #: Integer
    :right #: String
  )

  #: () -> Array[Item]
  def items = []

  #: (Row, Integer) -> Hash[Item, Integer]
  def index(row, count) = {}

  #: (Options, Point) -> Pair
  def pair(options, point) = Pair.new(1, "a")

  #: () -> Integer
  def size = 0
end

class Catalog::Shelf
  Slot = Data.define(:position)

  #: () -> Slot
  def first = Slot.new(position: 0)
end
