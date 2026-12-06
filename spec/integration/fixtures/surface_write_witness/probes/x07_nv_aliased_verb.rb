# cell: attributed/names/table
# assumption: NV
# ruby: fold
# ruby -w: method redefined (greet)
# today: flow.always-truthy-condition@15:falsey
# note: the verb is reached under another name
class Page
  class << self
    alias_method :dm, :define_method
  end
  def greet = :page
  def run = greet
  dm(:greet) { :loud }
end
puts "fold" if Page.new.run == :loud
