# An `# @rbs @ivar: T` attached to a member is read only by the gem.
class Holder
  # @rbs @value: Integer
  #: () -> void
  def initialize
    @value = 1
  end

  #: () -> Integer
  def value = @value
end
