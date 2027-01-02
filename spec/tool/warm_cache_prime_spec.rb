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

  it "writes rbs.environment and synthesizer slots that a subsequent rigor check serves from cache" do
    write_project(inline_rbs: true)
    prime = File.expand_path("../../tool/warm_cache_prime.rb", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, prime, "lib", chdir: root, stdin_data: "")
    expect(status.exitstatus).to eq(0), "#{out}\n#{err}"
    expect(out).to include("rbs.environment primed (0 hit(s), 1 miss(es), 1 write(s))")

    exe = File.expand_path("../../exe/rigor", __dir__)
    assertion = File.expand_path("../../tool/warm_cache_assertion.rb", __dir__)
    _, err, check_status = Open3.capture3(
      RbConfig.ruby, exe, "check", "--format", "json", "--cache-stats", "--fail-on=warning", "lib",
      chdir: root, stdin_data: ""
    )
    expect(check_status.exitstatus).to eq(0), err
    expect(err).to match(/plugin\.source_rbs_synthesizer:\s+1 hit, 0 misses, 0 writes/)
    expect(Dir.glob(File.join(root, ".rigor", "cache", "plugin.source_rbs_synthesizer", "**", "*.entry")).size).to eq(1)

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

  it "aborts when there are no Ruby files under the target path" do
    write_project
    FileUtils.mkdir_p(File.join(root, "empty"))

    expect { Dir.chdir(root) { WarmCachePrime.run(paths: ["empty"], out: StringIO.new) } }
      .to raise_error(SystemExit)
      .and output(/no Ruby files under empty/).to_stderr
  end

  it "aborts when a miss fails to write on disk even if a stale entry exists or @memo hits" do
    store = Rigor::Cache::Store.new(root: File.join(root, "cache"))
    allow(store).to receive(:try_write_entry).and_return(false)
    descriptor = Rigor::Cache::Descriptor.new(
      configs: [Rigor::Cache::Descriptor::ConfigEntry.new(key: "k", value_hash: "v")]
    )
    2.times do
      store.fetch_or_compute(producer_id: "rbs.environment", params: {}, descriptor: descriptor,
                             generation_cap: 2) { :env }
    end

    expect { WarmCachePrime.assert_primed!(store) }
      .to raise_error(SystemExit)
      .and output(/rbs\.environment was not primed on disk/).to_stderr
  end
end
