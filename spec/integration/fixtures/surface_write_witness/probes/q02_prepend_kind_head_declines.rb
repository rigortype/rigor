# cell: bounded/names/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
# note: same program, prepend: the head's own def is displaced. Ruby: fold (greet == :loud)
module Loud; def greet = :loud; end
class Page; def greet = :page; def run = greet; end
k = Page
k.prepend(Loud)
puts "fold" if Page.new.run == :loud
