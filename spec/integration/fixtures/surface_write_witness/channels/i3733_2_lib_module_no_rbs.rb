# cell: bounded/ext-mod/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
# prelude: module SomeGem; module Loud; def greet = :loud; end; end
# note: the module is a gem's, with no signature
class Page
  def greet = :page
  def run = greet
end
k = Page
k.prepend(SomeGem::Loud)
puts "fold" if Page.new.run == :loud
