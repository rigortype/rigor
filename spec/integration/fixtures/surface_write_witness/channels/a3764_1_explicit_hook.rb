# cell: bounded/names/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@17:falsey
module Loud
  def greet = :loud
end
class Page
  def greet = :page
  def run = greet
end
module Hooked
  def self.included(base) = base.prepend(Loud)
end
Hooked.included(Page)
puts "fold" if Page.new.run == :loud
