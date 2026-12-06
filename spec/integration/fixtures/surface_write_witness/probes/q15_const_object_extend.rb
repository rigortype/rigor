# cell: external/names/extend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@11:falsey
# note: a constant bound to an object, extended. Ruby: fold
module Loud; def greet = :loud; end
class Page; def greet = :page; def run = greet; end
X = Page.new
X.extend(Loud)
puts "fold" if X.run == :loud
