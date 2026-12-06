# cell: bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@18:falsey
class Base
  def self.inherited(sub)
    super
    sub.define_method(:greet) { :loud }
  end
end
class Page < Base
  def run = greet
end
class Base
  def greet = :page
end
puts "fold" if Page.new.run == :loud
