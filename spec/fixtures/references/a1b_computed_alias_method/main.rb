require_relative "lib/report"
require_relative "lib/legacy"

Legacy.keep_old_name(Report, :price_total, "total", "price")
puts Report.new.total_price
puts Report.new.price_total
