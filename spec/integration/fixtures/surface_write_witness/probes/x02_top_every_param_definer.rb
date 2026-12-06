# cell: top/every/table
# assumption: D
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@12:falsey
class Page
  def greet = :page
  def run = greet
end
def install(target, name) = target.define_method(name) { :loud }
install(Page, :greet)
puts "fold" if Page.new.run == :loud
