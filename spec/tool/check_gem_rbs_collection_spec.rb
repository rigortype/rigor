# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../../tool/check_gem_rbs_collection"

RSpec.describe CheckGemRbsCollection do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-gem-rbs-collection-")) }

  after { FileUtils.rm_rf(dir) }

  def write_gem_file(gem_name, version, relative_path, content)
    path = File.join(dir, "gems", gem_name, version, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  it "passes when all RBS files parse, translate, and build cleanly" do
    write_gem_file("example", "1.0", "example.rbs", <<~RBS)
      class Example < ::Ripper
        attr_reader name: String
        def greet: (String target) -> Integer
        def self.`❨╯°□°❩╯︵┻━┻`: () -> nil
      end
    RBS
    write_gem_file("example", "1.0", "manifest.yaml", "dependencies:\n  - name: ripper\n")

    out = StringIO.new
    result = described_class.run(dir, workers: 1, out: out)

    expect(result).to be_ok
    expect(result.file_count).to eq(1)
    expect(result.gem_dir_count).to eq(1)
    expect(result.type_count).to be >= 3
    expect(out.string).to include("parse_failures=0 translation_failures=0 env_failures=0")
  end

  it "reports syntax errors with file and parser message" do
    write_gem_file("broken", "1.0", "broken.rbs", "class Broken\n  def oops: (\nend\n")

    out = StringIO.new
    result = described_class.run(dir, workers: 1, out: out)

    expect(result).not_to be_ok
    expect(result.parse_failures.size).to eq(1)
    expect(result.parse_failures.first.first).to eq("broken/1.0/broken.rbs")
    expect(out.string).to include("[PARSE] broken/1.0/broken.rbs:")
  end

  it "reports invalid UTF-8 files without crashing" do
    write_gem_file("badenc", "1.0", "badenc.rbs", (+"# \xFF\xFE\nclass BadEnc\nend\n").force_encoding("ASCII-8BIT"))

    out = StringIO.new
    result = described_class.run(dir, workers: 1, out: out)

    expect(result).not_to be_ok
    expect(result.parse_failures.first).to eq(["badenc/1.0/badenc.rbs", "invalid UTF-8 encoding"])
  end

  it "reports type translation failures" do
    write_gem_file("trans", "1.0", "trans.rbs", "class Trans\n  def foo: () -> String\nend\n")
    allow(Rigor::Inference::RbsTypeTranslator).to receive(:translate).and_raise(RuntimeError, "boom")

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).not_to be_ok
    expect(result.translation_failures.size).to eq(1)
    expect(result.translation_failures.first).to include("trans/1.0/trans.rbs", "foo", "RuntimeError: boom")
  end

  it "reports definition build failures when demanding gem classes" do
    write_gem_file("gen", "1.0", "gen.rbs", "class MyGen[A]\nend\nclass MyGen[A, B]\nend\n")

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).not_to be_ok
    expect(result.env_failures.size).to eq(1)
    expect(result.env_failures.first).to include("gen/1.0", "definition_build_failures")
    expect(result.env_failures.first.last).to include("RBS::GenericParameterMismatchError")
  end

  it "reports definition build failures on nested classes" do
    write_gem_file("nested", "1.0", "nested.rbs", <<~RBS)
      module Outer
        class Inner
          def dup_m: () -> void
          def dup_m: () -> Integer
        end
      end
    RBS

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).not_to be_ok
    expect(result.env_failures.first[0..1]).to eq(["nested/1.0", "definition_build_failures"])
    expect(result.env_failures.first.last).to include("Outer::Inner (RBS::DuplicatedMethodDefinitionError)")
  end

  it "reports intra-gem missing superclasses while allowing cross-gem references" do
    write_gem_file("broken_super", "1.0", "a.rbs", "class BrokenSuper < MissingLocalClass\nend\n")
    write_gem_file("provider", "1.0", "p.rbs", "module Provider\n  module Mixin\n  end\nend\n")
    write_gem_file("consumer", "1.0", "c.rbs", "class Consumer\n  include Provider::Mixin\nend\n")

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).not_to be_ok
    expect(result.env_failures.map(&:first)).to eq(["broken_super/1.0"])
    expect(result.env_failures.first.last).to include("RBS::NoSuperclassFoundError")
  end

  it "skips gems already bundled by Rigor" do
    write_gem_file("cgi", "0.5", "core.rbs", "RUBY_VERSION: Integer\n")

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).to be_ok
  end

  it "reports quarantined signatures on colliding constants" do
    write_gem_file("col", "1.0", "col.rbs", "RUBY_VERSION: Integer\n")

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).not_to be_ok
    expect(result.env_failures.size).to eq(1)
    expect(result.env_failures.first).to include("col/1.0", "quarantined_signatures")
  end

  it "reports env_build_failure when RbsLoader#env fails" do
    write_gem_file("efail", "1.0", "efail.rbs", "class EFail\nend\n")
    allow(Rigor::Environment::RbsLoader).to receive(:build_env_for).and_raise(RBS::BaseError, "sim fail")

    result = described_class.run(dir, workers: 1, out: StringIO.new)

    expect(result).not_to be_ok
    expect(result.env_failures.first[0..1]).to eq(["efail/1.0", "env_build_failure"])
    expect(result.env_failures.first.last).to include("sim fail")
  end

  it "runs across multiple forked workers and reports worker crashes" do
    write_gem_file("g1", "1.0", "g1.rbs", "class G1\nend\n")
    write_gem_file("g2", "1.0", "g2.rbs", "class G2\nend\n")

    ok_result = described_class.run(dir, workers: 2, out: StringIO.new)
    expect(ok_result).to be_ok

    allow(described_class::EnvCheck).to receive(:check_slice) do
      $stderr.reopen(File::NULL)
      raise SystemStackError, "boom"
    end
    crash_result = described_class.run(dir, workers: 2, out: StringIO.new)
    expect(crash_result).not_to be_ok
    expect(crash_result.env_failures.map { |f| f[1] }).to include("WorkerError")
  end

  it "formats markdown summaries with backtick escaping and overflow count" do
    items = (1..52).map { |i| ["g/1.0/f#{i}.rbs", "`", "String", "err"] }
    result = described_class::Result.new(
      file_count: 52, gem_dir_count: 1, type_count: 0,
      parse_failures: [], translation_failures: items, env_failures: [], duration_seconds: 0.1
    )

    summary = described_class.format_markdown_summary(result)
    expect(summary).to include("## gem_rbs_collection RBS check (FAIL)")
    expect(summary).to include("(`` ` `` / `String`): err")
    expect(summary).to include("- … and 2 more")
  end

  it "appends markdown summary and returns exit status from the CLI" do
    write_gem_file("cli_ok", "1.0", "cli_ok.rbs", "class CliOk\nend\n")
    summary_path = File.join(dir, "summary.md")
    File.write(summary_path, "existing\n")

    script = File.expand_path("../../tool/check_gem_rbs_collection.rb", __dir__)
    stdout, _stderr, status = Open3.capture3(
      RbConfig.ruby, script, "--workers", "1", "--markdown-summary", summary_path, dir
    )

    expect(status).to be_success
    expect(stdout).to include("gem_rbs_collection check: 1 files, 1 gem dirs")
    written = File.read(summary_path)
    expect(written).to start_with("existing\n## gem_rbs_collection RBS check (PASS)")
  end
end
