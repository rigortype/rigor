# cell: attributed/every/include; bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@16:falsey
class Base
  def greet = :base
end
module Tpl
  def self.included(base) = base.define_method(:greet) { :loud }
end
class Page < Base
  include Tpl
  def run = greet
end
puts "fold" if Page.new.run == :loud
