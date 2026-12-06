# cell: bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@11:falsey
# note: a removal on a local: the superclass's def answers. Ruby: fold
class Base; def greet = :base; end
class Page < Base; def greet = :page; def run = greet; end
k = Page
k.send(:remove_method, :greet)
puts "fold" if Page.new.run == :base
