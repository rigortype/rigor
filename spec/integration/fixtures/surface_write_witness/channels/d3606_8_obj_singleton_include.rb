# cell: bounded/names/objsingleton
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
def mk
  o = Page.new
  o.singleton_class.include(Loud)
  o
end
puts "fold" if mk.run == :loud
