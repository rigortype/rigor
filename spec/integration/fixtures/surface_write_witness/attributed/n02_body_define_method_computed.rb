# cell: attributed/every/table
# assumption: NR
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@11:falsey
class Page
  def greet = :page
  def run = greet
  [:greet].each { |n| define_method(n) { :loud } }
end
puts "fold" if Page.new.run == :loud
