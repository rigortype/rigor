# ADR-112 WD2: an `@extrbs` slot beside `@rbs` lines for the member's other slots keeps every one of them.
class Mixed
  # @extrbs x: Integer
  # @rbs *rest: String
  # @rbs **kw: Symbol
  # @rbs &block: () -> void
  def each(x, *rest, **kw, &block) = x

  # @extrbs return: Integer
  # @rbs x: String
  # @rbs y: Integer
  def pair(x, y) = 1

  # @extrbs y: non-empty-string
  # @rbs x: String
  # @rbs return: Integer
  def refined(x, y = "a") = 1
end
