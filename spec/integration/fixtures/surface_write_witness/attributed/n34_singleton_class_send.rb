# cell: bounded/names/objsingleton
# assumption: none
# ruby: fold
# ruby -w: method redefined (cm)
# today: none
class Page
  def self.cm = :page
end
Page.singleton_class.send(:define_method, :cm) { :loud }
puts "fold" if Page.cm == :loud
