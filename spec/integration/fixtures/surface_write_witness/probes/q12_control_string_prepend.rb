# cell: top/every/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@11:truthy
# note: control: String#prepend with a non-constant argument is no mixin; the fold must stand. Ruby: fold (== :page)
class Page; def greet = :page; def run = greet; end
s = +"b"
t = "a"
s.prepend(t)
puts "fold" if Page.new.run == :page
