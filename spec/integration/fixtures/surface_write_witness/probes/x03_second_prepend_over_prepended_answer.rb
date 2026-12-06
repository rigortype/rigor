# cell: attributed/names/prepend; bounded/names/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
# note: the recorded answer sits in the class's own prepend block (P1), and a second prepend lands at the head of that block
module P1
  def greet = :p1
end
module P2
  def greet = :loud
end
class Page
  prepend P1
  def greet = :page
  def run = greet
end
k = Page
k.prepend(P2)
puts "fold" if Page.new.run == :loud
