# ADR-141 WD3 guard 2: a constant with no annotation is never declared `untyped`.
class Shapes
  Point = Data.define(:x, :y)
  COMPUTED = [1, 2].sum
  LIMIT = 10
  NAME = "shapes" #: String

  #: () -> Integer
  def count = LIMIT
end
