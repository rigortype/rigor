# cell: none
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:truthy
class Page
  def greet = :page
  def run = greet
end
class Sub < Page
  def greet = :loud
end
k = [Sub].first
puts "fold" if k.new.run == :loud
