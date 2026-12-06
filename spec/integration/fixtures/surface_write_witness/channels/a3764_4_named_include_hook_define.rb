# cell: attributed/every/include; bounded/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@16:falsey
class Page
  def greet = :page
  def run = greet
end
module Tpl
  def self.included(base) = base.define_method(:greet) { :loud }
end
class Page
  include Tpl
end
puts "fold" if Page.new.run == :loud
