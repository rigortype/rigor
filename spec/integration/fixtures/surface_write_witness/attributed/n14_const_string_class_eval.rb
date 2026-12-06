# cell: attributed/every/streval
# assumption: NR
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@11:falsey
class Page
  def greet = :page
  def run = greet
end
Page.class_eval 'def greet = :loud'
puts "fold" if Page.new.run == :loud
