require "stringio"

class Source
  def to_open = StringIO.new("payload")
end

puts open(Source.new, &:read)
puts Source.new.to_open.read
