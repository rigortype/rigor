class Card
  def rank = "Ace"
  def suit = "spades"
  def render(**fields) = fields.select { |_key, on| on }.keys.map { |key| public_send(key) }.join(" of ")
end

puts Card.new.render(rank: true, suit: true)
puts Card.new.rank
