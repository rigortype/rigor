# cell: bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
class Base
  def greet = :base
end
class Page < Base
  def run = greet
end
k = Page
k.define_method(:greet) { :loud }
puts "fold" if Page.new.run == :loud
