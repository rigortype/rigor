module Titles
  def self.decorate(klass, part)
    klass.define_method("#{part}_name") { "Dr. #{super()}" }
  end
end
