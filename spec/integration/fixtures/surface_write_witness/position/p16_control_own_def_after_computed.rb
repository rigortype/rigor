# cell: attributed/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:truthy
class Base
  def greet = :base
end
class Page < Base
  def run = greet
  [:other].each { |n| define_method(n) { :loud } }
  def greet = :loud
end
puts "fold" if Page.new.run == :loud
