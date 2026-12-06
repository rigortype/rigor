# cell: bounded/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
class Base
  def greet = :base
end
class Page < Base
  def self.loud!(n) = define_method(n) { :loud }
  def run = greet
  loud! :greet
end
puts "fold" if Page.new.run == :loud
