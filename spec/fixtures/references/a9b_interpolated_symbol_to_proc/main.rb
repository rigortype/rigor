class Cart
  def total_items = 3
  def summary(part) = :"total_#{part}".to_proc.call(self)
end

puts Cart.new.summary("items")
puts Cart.new.total_items
