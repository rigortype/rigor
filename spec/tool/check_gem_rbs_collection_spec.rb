# frozen_string_literal: true

require "spec_helper"
require "fileutils"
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
      class Example
        attr_reader name: String
        def greet: (String target) -> Integer
      end
    RBS
    write_gem_file("example", "1.0", "manifest.yaml", "dependencies:\n  - name: logger\n")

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
    expect(result.parse_failures.size).to eq(1)
    expect(result.parse_failures.first).to eq(["badenc/1.0/badenc.rbs", "invalid UTF-8 encoding"])
  end

  it "formats a markdown summary for GitHub step summaries" do
    result = described_class::Result.new(
      file_count: 10,
      gem_dir_count: 3,
      type_count: 42,
      parse_failures: [["foo/1.0/foo.rbs", "syntax error"]],
      translation_failures: [],
      env_failures: [],
      duration_seconds: 1.23
    )

    summary = described_class.format_markdown_summary(result)
    expect(summary).to include("gem_rbs_collection RBS parse check (FAIL)")
    expect(summary).to include("| RBS files checked | 10 |")
    expect(summary).to include("- `foo/1.0/foo.rbs`: syntax error")
  end
end
