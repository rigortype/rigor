class Factory
  def self.build_widget = "widget"
  def self.make(kind) = singleton_method("build_#{kind}").call
end

puts Factory.make("widget")
puts Factory.build_widget
