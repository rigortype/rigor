# cell: attributed/names/extend; attributed/names/prepend; bounded/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@18:falsey
module Macros
  def make(n) = define_method(n) { :loud }
end
module Tpl
  extend Macros
  make :greet
end
class Page
  def greet = :page
  def run = greet
  prepend Tpl
end
puts "fold" if Page.new.run == :loud
