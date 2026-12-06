# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@14:falsey
class Page
  def greet = :page
  def run = greet
end
class Patcher
  def self.go = Page.define_method(:greet) { :loud }
end
Patcher.go
puts "fold" if Page.new.run == :loud
