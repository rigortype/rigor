# ADR-141 WD3 guard 5: `@rbs generic` stands the whole file down.
# @rbs generic T
class Box
  #: (T) -> void
  def initialize(value)
    @value = value
  end

  #: () -> T
  def value = @value
end
