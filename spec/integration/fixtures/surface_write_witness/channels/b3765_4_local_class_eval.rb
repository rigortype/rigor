# cell: bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@11:falsey
class Page
  def greet = :page
  def run = greet
end
k = Page; k.class_eval { def greet = :loud }
puts "fold" if Page.new.run == :loud
