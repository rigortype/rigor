# ADR-141 WD3 guard 5: `@rbs!` stands the whole file down.
class Catalogue
  # @rbs!
  #   type entry = [String, Integer]

  #: () -> Array[entry]
  def entries = []
end
