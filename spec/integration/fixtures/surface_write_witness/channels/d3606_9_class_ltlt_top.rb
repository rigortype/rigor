# cell: external/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@13:falsey
# note: an object bound to a constant; open after the consult's prototype
class Page
  def greet = :page
  def run = greet
end
X = Page.new
class << X; def greet = :loud; end
puts "fold" if X.run == :loud
