# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@11:falsey
class Page
  def greet = :page
  def run = greet
  send(:define_method, :greet) { :loud }
end
puts "fold" if Page.new.run == :loud
