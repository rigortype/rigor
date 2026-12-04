require "delegate"

class Item
  def label = "item"
end

class LoudItem < SimpleDelegator
  def label = super.upcase
end

puts LoudItem.new(Item.new).label
