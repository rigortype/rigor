# cell: attributed/every/streval
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@13:falsey
class Base
  def greet = :base
end
class Page < Base
  def run = greet
  class_eval 'def greet = :loud'
end
puts "fold" if Page.new.run == :loud
