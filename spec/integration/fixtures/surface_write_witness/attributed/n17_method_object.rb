# cell: none
# assumption: NV
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
module Loud
  def greet = :loud
end
class Page
  def greet = :page
  def run = greet
end
Page.method(:prepend).call(Loud)
puts "fold" if Page.new.run == :loud
