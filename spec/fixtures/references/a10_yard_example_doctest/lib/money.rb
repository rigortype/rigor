class Money
  def initialize(cents) = @cents = cents

  # Formats the amount.
  #
  # @example
  #   Money.new(150).formatted #=> "$1.50"
  def formatted = format("$%.2f", @cents / 100.0)
end
