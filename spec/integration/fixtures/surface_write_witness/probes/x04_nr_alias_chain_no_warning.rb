# cell: attributed/every/table
# assumption: NR
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@13:falsey
# note: Ruby reports no redefinition once the overwritten method has been aliased
class Page
  def greet = :page
  alias old_greet greet
  def run = greet
  [:greet].each { |n| define_method(n) { :loud } }
end
puts "fold" if Page.new.run == :loud
