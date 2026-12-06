# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
# note: singleton side through a local. Ruby: fold
class Page; def self.cm = :page; end
module CM; def cm = :loud; end
k = Page
k.singleton_class.prepend(CM)
puts "fold" if Page.cm == :loud
