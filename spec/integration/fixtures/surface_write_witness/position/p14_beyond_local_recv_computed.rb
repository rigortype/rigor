# cell: bounded/every/table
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
[:greet].each { |n| k.define_method(n) { :loud } }
puts "fold" if Page.new.run == :loud
