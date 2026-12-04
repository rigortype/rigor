class Lamp
  ROUTES = { "on" => "switch_on" }.freeze

  def switch_on = "light"
  def press(command) = public_send(ROUTES.fetch(command))
end

puts Lamp.new.press("on")
puts Lamp.new.switch_on
