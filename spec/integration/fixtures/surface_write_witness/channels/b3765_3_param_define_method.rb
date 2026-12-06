# cell: top/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@12:falsey
class Page
  def greet = :page
  def run = greet
end
def install(t) = t.define_method(:greet) { :loud }
install(Page)
puts "fold" if Page.new.run == :loud
