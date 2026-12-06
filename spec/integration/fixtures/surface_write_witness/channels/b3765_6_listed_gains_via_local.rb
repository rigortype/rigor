# cell: bounded/names/prepend; bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@16:falsey
class Page
  def greet = :page
  def run = greet
end
module Tpl
end
t = Tpl
t.define_method(:greet) { :loud }
k = Page
k.prepend(Tpl)
puts "fold" if Page.new.run == :loud
