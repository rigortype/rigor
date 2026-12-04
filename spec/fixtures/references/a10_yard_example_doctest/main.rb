require_relative "lib/money"
require_relative "vendor/doctest/doctest"

puts Doctest.run(File.join(__dir__, "lib/money.rb"))
puts Money.new(250).formatted
