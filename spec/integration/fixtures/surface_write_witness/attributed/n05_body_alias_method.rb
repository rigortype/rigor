# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@12:truthy
class Page
  def greet = :page
  def run = greet
  def other = :loud
  alias_method :greet, :other
end
puts "fold" if Page.new.run == :loud
