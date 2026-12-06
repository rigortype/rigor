# cell: attributed/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: method redefined (cm)
# today: flow.always-truthy-condition@12:truthy
class Page
  def self.cm = :page
end
class << Page
  def cm = :loud
end
puts "fold" if Page.cm == :loud
