# cell: none
# assumption: none
# ruby: fold
# ruby -w: none
# today: def.method-visibility-mismatch@13; flow.always-truthy-condition@13:truthy
# note: a visibility verb is a table write that bears on visibility; the error is #3785
class Page
  def run = 1
  private def greet = :page
end
k = Page
k.send(:public, :greet)
puts "fold" if Page.new.greet == :page
