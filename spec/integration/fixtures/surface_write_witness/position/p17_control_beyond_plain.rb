# cell: none
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@12:truthy
class Base
  def greet = :base
end
class Page < Base
  def run = greet
end
puts "fold" if Page.new.run == :base
