# A downstream application outside the gem's workspace: it overrides the gem's private hook.
require_relative "../../lib/formatter"

class ShoutFormatter < Formatter
  private

  def decorate(text) = text.upcase
end

puts ShoutFormatter.new.format("hi")
