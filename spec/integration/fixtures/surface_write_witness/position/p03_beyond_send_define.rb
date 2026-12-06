# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
class Base
  def greet = :base
end
class Page < Base
  def run = greet
  send(:define_method, :greet) { :loud }
end
puts "fold" if Page.new.run == :loud
