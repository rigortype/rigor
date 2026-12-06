# cell: bounded/every/objsingleton; bounded/names/prepend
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
module T
  def self.extended(base) = base.prepend(Loud)
end
k = Page
k.extend(T)
puts "fold" if Page.new.run == :loud
