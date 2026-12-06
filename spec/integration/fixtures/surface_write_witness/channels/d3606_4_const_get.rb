# cell: top/names/include
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
module Loud
  def greet = :loud
end
class Page
  def greet = :page
  def run = greet
end
Object.const_get(:Page).include(Loud)
class Sub < Page; end
puts "fold" if Page.new.run == :page
