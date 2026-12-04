class Item
  def label = "item"
end

module Shouting
  def label = super.upcase
end

item = Item.new
item.extend(Shouting)
puts item.label
