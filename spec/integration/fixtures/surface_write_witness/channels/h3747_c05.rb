# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@15:falsey
# note: the singleton side, which the consult's prototype did not model
class Page
  def self.cm = :page
end
module CM
  def cm = :loud
end
K = Page
K.singleton_class.prepend(CM)
puts "fold" if Page.cm == :loud
