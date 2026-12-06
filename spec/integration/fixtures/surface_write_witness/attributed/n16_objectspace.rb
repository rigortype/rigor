# cell: top/names/prepend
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
ObjectSpace.each_object(Class) { |c| c.prepend(Loud) if c.name == 'Page' }
puts "fold" if Page.new.run == :loud
