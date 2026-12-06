# cell: none
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@15:falsey
# prelude: class Module; def attr_accessor_with_default(name, value) = define_method(name) { value }; end
# note: the macro is a gem's, with no signature
class Base
  def greet = :base
end
class Page < Base
  def run = greet
  attr_accessor_with_default :greet, :loud
end
puts "fold" if Page.new.run == :loud
