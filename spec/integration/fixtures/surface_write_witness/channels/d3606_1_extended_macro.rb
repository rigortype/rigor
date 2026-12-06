# cell: attributed/names/extend; bounded/names/prepend
# assumption: none
# ruby: loud
# ruby -w: none
# today: flow.always-truthy-condition@14:falsey
module Mac; def wire = prepend(Loud); end
module Loud; def greet = :loud; end
class C3
  extend Mac
  def greet = :c
  def run = greet
  wire
end
puts "loud" if C3.new.run == :loud
