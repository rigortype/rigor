# ADR-112 WD2: beside an `@rbs` / `#:` line for the same slot, a plain `@extrbs` is not read (the neighbour binds),
# and a refinement narrows it without declaring its erasure over it.
class Counter
  # @extrbs n: Numeric
  # @rbs n: Integer
  def half(n) = n

  # @extrbs return: Symbol
  #: () -> Integer
  def count = 1

  # @extrbs return: non-empty-string
  # @rbs return: String
  def label = "x"

  # @extrbs s: non-empty-string
  #: (String s) -> Integer
  def size(s) = s.size
end
