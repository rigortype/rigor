# cell: bounded/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@10:falsey
# note: the macro is never called in a class body the tables can name: the row belongs at the macro's define_method.
class Base; def self.make(n) = define_method(n) { :loud }; def greet = :base; end
class Page < Base; def run = greet; end
[Page].each { |k| k.make(:greet) }
puts "fold" if Page.new.run == :loud
