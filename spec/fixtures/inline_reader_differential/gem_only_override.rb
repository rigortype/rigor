# `@rbs override` is read only by the gem.
class Overrider
  # @rbs override
  def to_s = "overrider"

  #: () -> Integer
  def count = 1
end
