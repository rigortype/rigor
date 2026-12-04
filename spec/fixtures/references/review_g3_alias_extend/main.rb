class Item
  def label = "item"
end

module Loud
  def label = "loud"
end

L = Loud
item = Item.new
item.extend(L)
puts item.label
