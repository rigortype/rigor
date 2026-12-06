# ADR-112 WD2: an `@extrbs` line not spelled with one space after `#` is reported and not read.
class Placed
  #  @extrbs return: positive-int
  #: () -> Integer
  def count = 1

  # The size.
  #   @extrbs return: positive-int
  # @rbs return: Integer
  def size = 1
end
