# cell: attributed/names/include; top/names/objsingleton; top/names/table
# assumption: none
# ruby: fold
# ruby -w: none
# today: none
module Tpl; end
Object.const_get(:Tpl).define_singleton_method(:included) { |base| base.define_method(:greet) { :loud } }
class Page
  include Tpl
  def run = greet
end
puts "fold" if Page.new.run == :loud
