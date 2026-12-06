# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: none
class Page
  def greet = :page
  def run = greet
end
class Page
  define_method("greet") { :loud }
end
puts "fold" if Page.new.run == :loud
