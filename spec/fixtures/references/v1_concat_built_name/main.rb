class Greeter
  def hello_world = "hi"
  def call(part) = public_send("hello_" + part)
end

puts Greeter.new.call("world")
puts Greeter.new.hello_world
