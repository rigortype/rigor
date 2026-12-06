# cell: attributed/every/include; bounded/names/prepend
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@11:falsey
# note: a hook forwarded by hand through a second hook. Ruby: fold
module Loud; def greet = :loud; end
module Inner; def self.included(base) = base.prepend(Loud); end
module Outer; def self.included(base) = Inner.included(base); end
class Page; def greet = :page; def run = greet; include Outer; end
puts "fold" if Page.new.run == :loud
