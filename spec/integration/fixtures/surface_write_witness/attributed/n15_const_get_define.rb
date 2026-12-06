# cell: top/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@11:falsey
class Page
  def greet = :page
  def run = greet
end
Object.const_get(:Page).define_method(:greet) { :loud }
puts "fold" if Page.new.run == :loud
