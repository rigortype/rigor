# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@13:falsey
module Loud
  def greet = :loud
end
class Page
  def greet = :page
  def run = greet
end
puts "fold" if Page.new.tap { |o| o.extend(Loud) }.run == :loud
