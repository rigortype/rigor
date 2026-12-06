# cell: attributed/every/extend; bounded/names/prepend; bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@20:falsey
class Page
  def greet = :page
  def run = greet
end
module A
  def self.extended(base)
    base.define_method(:greet) { :loud }
  end
end
module Tpl
  extend A
end
k = Page
k.prepend(Tpl)
puts "fold" if Page.new.run == :loud
