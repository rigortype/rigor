class Pipeline
  def step_load = "load"
  def run = step_load

  private(*instance_methods(false).grep(/\Astep_/))
end

puts Pipeline.new.run
p Pipeline.private_instance_methods(false).sort
