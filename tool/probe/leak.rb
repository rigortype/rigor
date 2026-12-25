require_relative "../../spec/spec_helper"
require "rigor/analysis/runner"
RSpec.describe "leak probe" do
  it "counts" do
    Dir.mktmpdir do |d|
      path = File.join(d, "a.rb"); File.write(path, "x = [1,2].inject(0) { |a, b| a + b }\nwhile x > 0\n x -= 1\nend\n")
      conf = Rigor::Configuration.new("paths" => [path])
      count = -> { 4.times { GC.start(full_mark: true, immediate_sweep: true) }; ObjectSpace.each_object(Rigor::Environment).count }
      out = [count.call]
      6.times { guarded_run(Rigor::Analysis::Runner.new(configuration: conf, cache_store: nil), [path]); out << count.call }
      out << Thread.new { count.call }.value << Fiber.new { count.call }.resume
      puts "ENVIRONMENTS #{out.inspect}"
    end
  end
end
