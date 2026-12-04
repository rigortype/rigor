require_relative "lib/shell"
require_relative "lib/thumb"

puts Thumb.convert("a b")
puts Preview.new.command
puts Shell.shell_quote("x")
