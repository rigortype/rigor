# cell: attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@16:truthy
class Page
  def greet = :page
  def run = greet
end
module R
  refine Page do
    def greet = :loud
  end
end
using R
puts "fold" if Page.new.greet == :loud
