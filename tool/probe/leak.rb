require_relative "../../spec/spec_helper"
require "rigor/analysis/runner"
require "objspace"
def env_path
  target = ObjectSpace.each_object(Rigor::Environment).first
  return puts("no environment") unless target
  seen = {}.compare_by_identity; queue = []
  ObjectSpace.reachable_objects_from_root.each do |root, objs|
    puts "ROOT #{root}: #{objs.size}"
    objs.each { |o| next if seen.key?(o) || o.equal?(queue) || o.equal?(seen); seen[o] = root; queue << o }
  end
  roots = queue.dup
  until queue.empty?
    o = queue.shift
    if o.equal?(target)
      chain = []
      cur = o
      while cur && !cur.is_a?(String) || chain.empty?
        chain << (cur.class.name || cur.class.to_s rescue "?")
        nxt = seen[cur]
        break chain << "ROOT:#{nxt}" if nxt.is_a?(String) && roots.any? { |r| r.equal?(cur) }
        cur = nxt
      end
      return puts("PATH #{chain.join(' <- ')}")
    end
    (ObjectSpace.reachable_objects_from(o) || []).each do |c|
      next if c.is_a?(ObjectSpace::InternalObjectWrapper) && seen.key?(c)
      next if seen.key?(c) || c.equal?(seen) || c.equal?(queue) || c.equal?(roots)
      seen[c] = o; queue << c
    end
  end
  puts "PATH none"
end
RSpec.describe "leak probe" do
  it "counts" do
    Dir.mktmpdir do |d|
      path = File.join(d, "a.rb"); File.write(path, "x = [1,2].inject(0) { |a, b| a + b }\nwhile x > 0\n x -= 1\nend\n")
      conf = Rigor::Configuration.new("paths" => [path])
      gc = -> { 4.times { GC.start(full_mark: true, immediate_sweep: true) }; ObjectSpace.each_object(Rigor::Environment).count }
      direct = 3.times.map { guarded_run(Rigor::Analysis::Runner.new(configuration: conf, cache_store: nil), [path]); gc.call }
      puts "DIRECT #{direct.inspect}"
      env_path
      deep = 5.times.map { Thread.new { guarded_run(Rigor::Analysis::Runner.new(configuration: conf, cache_store: nil), [path]); nil }.join; gc.call }
      puts "ON A THREAD #{deep.inspect}"
    end
  end
end
