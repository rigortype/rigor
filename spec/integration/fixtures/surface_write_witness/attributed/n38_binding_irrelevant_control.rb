# cell: none
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@10:truthy
class Page
  def greet = :page
  def run = greet
end
puts "fold" if Page.new.run == :page
