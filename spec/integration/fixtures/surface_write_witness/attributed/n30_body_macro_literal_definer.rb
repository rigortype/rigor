# cell: bounded/every/table
# assumption: NR
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@12:falsey
class Page
  def self.loud!(n) = define_method(n) { :loud }
  def greet = :page
  def run = greet
  loud! :greet
end
puts "fold" if Page.new.run == :loud
