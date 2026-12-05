class Item
  def label = "item"
end

module Loud
  def label = "loud"
end

L = Loud
[Item].each { |k| k.prepend(L) }
puts Item.new.label
