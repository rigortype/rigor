# cell: bounded/names/include
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
# note: include on an unknown receiver that is the subclass: the inherited def is displaced. Ruby: fold
module Loud; def greet = :loud; end
class Base; def greet = :base; end
class Page < Base; def run = greet; end
k = Page
k.include(Loud)
puts "fold" if Page.new.run == :loud
