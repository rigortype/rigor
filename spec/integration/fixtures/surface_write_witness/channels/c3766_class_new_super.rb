# cell: attributed/names/prepend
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
end
k = Class.new(Page)
k.prepend(Loud)
puts "fold" if k.new.run == :loud
