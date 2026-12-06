# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@12:falsey
class Page
  def greet = :page
  def run = greet
  def other = :loud
end
Page.alias_method :greet, :other
puts "fold" if Page.new.run == :loud
