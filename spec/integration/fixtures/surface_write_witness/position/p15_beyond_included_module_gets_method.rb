# cell: attributed/every/table; attributed/names/include
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
module Help
  def greet = :help
end
class Page
  include Help
  def run = greet
  [:greet].each { |n| define_method(n) { :loud } }
end
puts "fold" if Page.new.run == :loud
