# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@18:falsey
module Loud
  def greet = :loud
end
class Page
  def greet = :page
  def run = greet
end
def mk
  o = Page.new
  o.send(:extend, Loud)
  o
end
puts "fold" if mk.run == :loud
