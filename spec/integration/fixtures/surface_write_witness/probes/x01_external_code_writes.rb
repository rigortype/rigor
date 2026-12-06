# cell: none
# assumption: NX
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@12:falsey
# prelude: module SomeGem; def self.decorate(klass) = klass.prepend(Module.new { def greet = :loud }); end
class Page
  def greet = :page
  def run = greet
end
SomeGem.decorate(Page)
puts "fold" if Page.new.run == :loud
