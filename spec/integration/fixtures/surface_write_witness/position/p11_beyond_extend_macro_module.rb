# cell: attributed/names/extend; bounded/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@17:falsey
class Base
  def greet = :base
end
module Macros
  def make(n) = define_method(n) { :loud }
end
class Page < Base
  extend Macros
  def run = greet
  make :greet
end
puts "fold" if Page.new.run == :loud
