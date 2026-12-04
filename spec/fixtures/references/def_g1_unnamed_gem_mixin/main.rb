require_relative "vendor/gem_loud/gem_loud"

MODS = [GemLoud].freeze

class Base
  def greet = :base
end

class C < Base
  include(*MODS)
end

p C.new.greet
