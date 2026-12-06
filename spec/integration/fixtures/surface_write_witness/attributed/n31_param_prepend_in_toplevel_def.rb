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
def boot(k) = k.prepend(Loud)
boot(Page)
puts "fold" if Page.new.run == :loud
