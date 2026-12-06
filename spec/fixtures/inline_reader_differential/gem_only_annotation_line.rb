# An own-line `# @rbs %a{…}` is read only by the gem.
class Annotated
  # @rbs %a{pure}
  #: () -> Integer
  def count = 1
end
