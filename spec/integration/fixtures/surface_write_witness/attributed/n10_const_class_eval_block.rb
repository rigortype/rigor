# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: none
class Page
  def greet = :page
  def run = greet
end
Page.class_eval { def greet = :loud }
puts "fold" if Page.new.run == :loud
