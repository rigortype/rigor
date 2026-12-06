# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
class Base
  def greet = :loud
end
class Page < Base
  def greet = :page
  def run = greet
end
Page.remove_method(:greet)
puts "fold" if Page.new.run == :loud
