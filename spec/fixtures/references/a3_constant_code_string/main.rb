class Invoice
  TOTAL_FORMULA = "subtotal + tax"

  def subtotal = 100
  def tax = 8
  def total = instance_eval(TOTAL_FORMULA)
end

puts Invoice.new.total
puts Invoice.new.subtotal
