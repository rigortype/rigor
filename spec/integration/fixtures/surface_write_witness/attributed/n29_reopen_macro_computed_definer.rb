# cell: bounded/every/table
# assumption: NR
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@14:falsey
class Page
  def greet = :page
  def run = greet
end
class Page
  def self.wrap(n) = define_method(n) { :loud }
  wrap :greet
end
puts "fold" if Page.new.run == :loud
