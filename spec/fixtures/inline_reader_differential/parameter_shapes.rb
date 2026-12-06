# Parameter shapes both readers read from a doc-style annotation.
class Shapes
  # @rbs x: Integer
  def post_required(x, y = 1, z) = [x, y, z]

  # @rbs *rest: String
  def splat_then_required(*rest, last) = [rest, last]

  # @rbs key: Symbol
  # @rbs opt: Integer
  # @rbs **others: String
  def keywords(key:, opt: 1, **others) = [key, opt, others]

  # @rbs &block: (Integer) -> void
  # @rbs return: void
  def block(&block) = block&.call(1)
end
