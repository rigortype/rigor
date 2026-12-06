# cell: bounded/names/objsingleton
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
o = Page.new
o.extend(Loud)
puts "fold" if o.run == :loud
