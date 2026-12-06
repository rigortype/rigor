# cell: bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@16:falsey
class Base
  def greet = :base
  def self.inherited(sub)
    super
    sub.define_method(:greet) { :loud }
  end
end
class Page < Base
  def run = greet
end
puts "fold" if Page.new.run == :loud
