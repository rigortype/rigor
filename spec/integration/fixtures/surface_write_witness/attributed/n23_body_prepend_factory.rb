# cell: attributed/every/prepend; attributed/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
module Fac
  def self.build = Module.new { def greet = :loud }
end
class Page
  def greet = :page
  def run = greet
  prepend Fac.build
end
puts "fold" if Page.new.run == :loud
