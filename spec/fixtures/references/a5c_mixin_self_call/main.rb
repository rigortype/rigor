module Bracketed
  def bracketed = "<#{label}>"
end

class Item
  include Bracketed

  def label = "item"
end

class Tag
  extend Bracketed

  def self.label = "tag"
end

puts Item.new.bracketed
puts Tag.bracketed
