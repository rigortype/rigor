# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"

require_relative "../../tool/warm_cache_prime"

RSpec.describe "tool/warm_cache_prime.rb" do
  let(:root) { Dir.mktmpdir("warm-cache-prime-") }

  after { FileUtils.rm_rf(root) }

  def write_project(body: "class Foo\n  def bar\n    1\n  end\nend\n", inline_rbs: false)
    FileUtils.mkdir_p(File.join(root, "lib"))
    source = inline_rbs ? "#: () -> Integer\n#{body}" : body
    File.write(File.join(root, "lib", "foo.rb"), source)
    File.write(File.join(root, ".rigor.yml"), <<~YAML)
      target_ruby: "4.0"
      paths:
        - lib
      plugins: []
      cache:
        path: .rigor/cache
    YAML
  end

  it "writes an rbs.environment slot that a subsequent rigor check serves from cache" do
    write_project(inline_rbs: true)
    prime = File.expand_path("../../tool/warm_cache_prime.rb", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, prime, "lib", chdir: root, stdin_data: "")
    expect(status.exitstatus).to eq(0), "#{out}\n#{err}"
    expect(out).to include("rbs.environment primed over 1 files (0 hit(s), 1 miss(es), 1 write(s))")

    exe = File.expand_path("../../exe/rigor", __dir__)
    assertion = File.expand_path("../../tool/warm_cache_assertion.rb", __dir__)
    _, err, check_status = Open3.capture3(
      RbConfig.ruby, exe, "check", "--format", "json", "--cache-stats", "--fail-on=warning", "lib",
      chdir: root, stdin_data: ""
    )
    expect(check_status.exitstatus).to eq(0), err

    stats_file = File.join(root, "stderr.txt")
    File.write(stats_file, err)
    assert_out, assert_err, assert_status = Open3.capture3(RbConfig.ruby, assertion, stats_file, stdin_data: "")
    expect(assert_status.exitstatus).to eq(0), "#{assert_out}\n#{assert_err}"
    expect(assert_out).to include("1 hit(s), 0 misses")
  end

  it "reports a hit rather than rewriting when the exact slot is already cached" do
    write_project
    Dir.chdir(root) { WarmCachePrime.run(paths: ["lib"], out: StringIO.new) }

    out = StringIO.new
    status = Dir.chdir(root) { WarmCachePrime.run(paths: ["lib"], out: out) }
    expect(status).to eq(0)
    expect(out.string).to include("(1 hit(s), 0 miss(es), 0 write(s))")
  end

  it "aborts when the store never wrote or hit rbs.environment even if an older entry exists on disk" do
    write_project
    stale = File.join(root, ".rigor", "cache", "rbs.environment", "00")
    FileUtils.mkdir_p(stale)
    File.write(File.join(stale, "stale.entry"), "old")

    store = instance_double(Rigor::Cache::Store, stats: { hits: 0, misses: 0, writes: 0, by_producer: {} })
    allow(Rigor::Cache::Store).to receive(:new).and_return(store)
    runner = instance_double(Rigor::Analysis::Runner)
    coordinator = instance_double(Rigor::Analysis::Runner::PoolCoordinator, resolve_sequential_environment: nil)
    allow(Rigor::Analysis::Runner).to receive(:new).and_return(runner)
    allow(runner).to receive(:send).with(:expand_paths, ["lib"]).and_return(files: [File.join(root, "lib", "foo.rb")])
    allow(runner).to receive(:send).with(:run_project_pre_passes, expansion: anything)
    allow(runner).to receive(:instance_variable_get).with(:@pool_coordinator).and_return(coordinator)

    expect { Dir.chdir(root) { WarmCachePrime.run(paths: ["lib"], out: StringIO.new) } }
      .to raise_error(SystemExit)
      .and output(/rbs\.environment was neither hit nor written/).to_stderr
  end
end
