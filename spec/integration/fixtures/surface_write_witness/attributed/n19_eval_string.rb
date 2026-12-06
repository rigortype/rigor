# cell: none
# assumption: NE
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@11:falsey
class Page
  def greet = :page
  def run = greet
end
eval('class Page; def greet = :loud; end')
puts "fold" if Page.new.run == :loud
