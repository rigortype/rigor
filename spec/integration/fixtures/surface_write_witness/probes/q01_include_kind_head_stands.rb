# cell: bounded/names/include
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
# note: kind matters: an include on an unknown receiver cannot displace the head's own def. Ruby: fold (greet == :page)
module Loud; def greet = :loud; end
class Page; def greet = :page; def run = greet; end
class Other; def greet = :other; end
k = Other
k.include(Loud)
puts "fold" if Page.new.run == :page
