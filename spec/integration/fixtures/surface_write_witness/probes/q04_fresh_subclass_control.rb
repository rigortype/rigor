# cell: attributed/names/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@11:truthy
# note: Class.new(Page) + prepend must not be read as a prepend into Page for Page's own instances. Ruby: fold (== :page)
module Loud; def greet = :loud; end
class Page; def greet = :page; def run = greet; end
k = Class.new(Page)
k.prepend(Loud)
puts "fold" if Page.new.run == :page
