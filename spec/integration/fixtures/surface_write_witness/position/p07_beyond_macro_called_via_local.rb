# cell: bounded/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@15:falsey
class Base
  def self.loud!(n) = define_method(n) { :loud }
  def greet = :base
end
class Page < Base
  def run = greet
end
k = Page
k.loud!(:greet)
puts "fold" if Page.new.run == :loud
