# cell: external/names/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@15:falsey
module Loud
  def greet = :loud
end
class Page
  def greet = :page
  def run = greet
  Me = self
end
Page::Me.prepend(Loud)
puts "fold" if Page.new.run == :loud
