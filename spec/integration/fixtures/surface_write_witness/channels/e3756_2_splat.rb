# cell: bounded/every/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@16:falsey
class Page
  def greet = :page
  def run = greet
end
module Tpl
  def greet = :loud
end
MODS = [Tpl]
k = Page
k.prepend(*MODS)
puts "fold" if Page.new.run == :loud
