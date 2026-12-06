# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
class Page
  def greet = :page
  def run = greet
end
puts "fold" if Class.new(Page) { def greet = :loud }.new.run == :loud
