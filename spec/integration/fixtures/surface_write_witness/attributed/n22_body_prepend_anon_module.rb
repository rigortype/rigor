# cell: attributed/names/prepend; attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
class Page
  def greet = :page
  def run = greet
  prepend(Module.new { def greet = :loud })
end
puts "fold" if Page.new.run == :loud
