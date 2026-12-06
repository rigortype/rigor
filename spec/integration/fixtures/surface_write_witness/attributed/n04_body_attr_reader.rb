# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: none
class Page
  def greet = :page
  def run = greet
  attr_reader :greet
  def initialize = @greet = :loud
end
puts "fold" if Page.new.run == :loud
