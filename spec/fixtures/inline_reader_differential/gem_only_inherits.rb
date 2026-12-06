# `@rbs inherits` is read only by the gem.
# @rbs inherits Array[String]
class Names < Array
  #: () -> Integer
  def total = size
end
