# cell: bounded/every/objsingleton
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
def mk(m)
  o = Page.new
  o.extend(m)
  o
end
puts "fold" if mk(Loud).run == :loud
