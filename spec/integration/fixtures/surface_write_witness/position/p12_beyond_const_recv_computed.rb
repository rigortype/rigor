# cell: attributed/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@13:falsey
class Base
  def greet = :base
end
class Page < Base
  def run = greet
end
[:greet].each { |n| Page.define_method(n) { :loud } }
puts "fold" if Page.new.run == :loud
