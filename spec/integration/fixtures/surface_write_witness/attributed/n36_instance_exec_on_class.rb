# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: none
class Page
  def greet = :page
  def run = greet
end
Page.instance_exec { define_method(:greet) { :loud } }
puts "fold" if Page.new.run == :loud
