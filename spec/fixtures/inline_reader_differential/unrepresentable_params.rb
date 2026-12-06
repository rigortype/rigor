# ADR-141 WD3 guard 3: a doc-style parameter list upstream cannot represent.
class Forwarder
  # @rbs x: Integer
  def destructure((a, b), x) = [a, b, x]

  # @rbs return: String
  def forward(...) = "forwarded"

  #: (Array[Integer], Integer) -> Integer
  def written((a, b), x) = a + b + x
end
