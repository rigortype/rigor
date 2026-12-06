# cell: attributed/names/prepend; attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
class Page
  def greet = :page
  def run = greet
end
Page.prepend(Module.new { def greet = :loud })
puts "fold" if Page.new.run == :loud
