# cell: bounded/names/prepend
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
Page.then { |k| k.prepend(Loud) }
puts "fold" if Page.new.run == :loud
