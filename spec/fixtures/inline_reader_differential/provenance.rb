# ADR-141 WD4: defaulted versus written `untyped`.
class Provenance
  def bare(x) = x

  # @rbs num: Float
  def parameter_only(num) = num

  #: (untyped) -> untyped
  def written_untyped(x) = x

  # @rbs &block: () -> void
  def block_only(x, &block) = x

  attr_reader :plain
end
