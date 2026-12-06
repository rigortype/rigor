# cell: attributed/every/include; bounded/every/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: flow.always-truthy-condition@18:falsey
class Base
  def greet = :base
end
module Tpl
  def self.included(base)
    [:greet].each { |n| base.define_method(n) { :loud } }
  end
end
class Page < Base
  include Tpl
  def run = greet
end
puts "fold" if Page.new.run == :loud
