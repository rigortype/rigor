# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: method redefined (cm)
# today: flow.always-truthy-condition@10:falsey
# note: the singleton side, which the consult's prototype did not model
class Page; def self.cm = :page; end
k = Page
def k.cm = :loud
puts "fold" if Page.cm == :loud
