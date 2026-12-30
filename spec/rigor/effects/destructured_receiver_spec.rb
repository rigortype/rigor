# frozen_string_literal: true

require "rigor"
require "rigor/analysis/runner"
require "tmpdir"

# The collector keeps the first record of a call site, and the class-ivar pre-pass runs before the main typing pass
# with no local bound. When that pass typed the right-hand side of every multiple assignment, a call on a local there
# was recorded on an unknown receiver, and the main pass's record was dropped.
RSpec.describe "an effect summary over a destructured call" do
  def entry(source, key)
    data = { "paths" => ["lib"], "parallel" => { "workers" => 0 }, "effects" => {} }
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge(data))
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("lib")
        File.write("lib/loader.rb", source)
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        guarded_run(runner, ["lib"])
        runner.effect_table[key]
      end
    end
  end

  it "reads the class of a local receiver, as a single assignment does" do
    methods = { "destructured" => "a, b = io.read, 1\n[a, b]", "single" => "a = io.read\n[a, 1]" }
    summaries = methods.map do |name, body|
      found = entry("class Loader\ndef #{name}(path)\nio = File.new(path)\n#{body}\nend\nend\n", "Loader##{name}")
      [found.proven.to_a, found.exhaustive?]
    end

    expect(summaries).to eq([[%w[io.files io.files.read], true]] * 2)
  end
end
