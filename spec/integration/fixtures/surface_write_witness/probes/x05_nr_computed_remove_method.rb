# cell: attributed/every/table
# assumption: NR
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@15:falsey
# note: a removal is not a redefinition, so Ruby reports none; a computed undef_method behaves the same
class Base
  def greet = :loud
end
class Page < Base
  def greet = :page
  def run = greet
  [:greet].each { |n| remove_method(n) }
end
puts "fold" if Page.new.run == :loud
