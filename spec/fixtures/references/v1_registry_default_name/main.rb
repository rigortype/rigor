class Engine
  HANDLERS = Hash.new(:unknown_command).merge("start" => :start_engine).freeze

  def start_engine = "started"
  def unknown_command = "unknown"
  def handle(command) = public_send(HANDLERS[command])
end

puts Engine.new.handle("start")
puts Engine.new.handle("fly")
puts Engine.new.unknown_command
