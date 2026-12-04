class Item
  def label = "item"
end

module Shouting
  def label = super.upcase
end

[Item].each { |k| k.prepend(Shouting) }
puts Item.new.label
