class Event
  def started = "#{__method__} at noon"
end

puts Event.new.started
