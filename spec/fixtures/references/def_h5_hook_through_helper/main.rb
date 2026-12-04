module Installer
  module Overrides
    def greet = :over
  end

  def self.install(base) = base.prepend(Overrides)
end

module Concern5
  def self.included(base) = Installer.install(base)
end

class C
  def greet = :c
  include Concern5
end

p C.new.greet
