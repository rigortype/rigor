# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@12:falsey
class Page
  def greet = :page
  def run = greet
end
x = Page.new
def x.greet = :loud
puts "fold" if x.run == :loud
