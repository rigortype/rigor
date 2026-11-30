# frozen_string_literal: true

require "spec_helper"
require "open3"
require "tmpdir"
require "fileutils"

# #3468 — `rigor check --incremental` after an installed `rbs collection` signature changes while
# `rbs_collection.lock.yaml` stays the same: the warm run must re-check the caller and answer as `--no-cache` does.
RSpec.describe "--incremental across an installed rbs collection edit (subprocess)" do
  let(:exe) { File.join(File.expand_path("../../..", __dir__), "exe", "rigor") }
  let(:gem_dir) { File.join(dir, ".gem_rbs_collection", "bargem", "1.0") }

  around do |example|
    Dir.mktmpdir("rigor-incremental-collection-spec-") do |dir|
      @dir = dir
      example.run
    end
  end

  attr_reader :dir

  before do
    FileUtils.mkdir_p([File.join(dir, "lib"), gem_dir])
    File.write(File.join(dir, "Gemfile.lock"),
               "GEM\n  remote: https://rubygems.org/\n  specs:\n    bargem (1.0)\n\n" \
               "PLATFORMS\n  ruby\n\nDEPENDENCIES\n  bargem\n")
    File.write(File.join(dir, "rbs_collection.lock.yaml"),
               "---\npath: .gem_rbs_collection\ngems:\n- name: bargem\n  version: '1.0'\n  source:\n    type: git\n")
    File.write(File.join(gem_dir, "x.rbs"), "class Bar\n  def a: () -> Integer\nend\n")
    File.write(File.join(dir, "lib", "a.rb"), "Bar.new.a.no_a\n")
    File.write(File.join(dir, ".rigor.yml"), "severity_profile: balanced\nlibraries: []\n")
  end

  # The output with the `--incremental` banner, which names the cold / warm path, kept apart.
  def check_run(*flags)
    out, err, = Open3.capture3("bundle", "exec", "ruby", exe, "check", "--no-ci-detect", "--no-stats",
                               "--no-baseline", *flags, "lib", chdir: dir, stdin_data: "")
    output = "#{out}#{err}"
    [output.gsub(/^rigor: --incremental[^\n]*\n/, ""), output[/^rigor: --incremental[^\n]*/]]
  end

  %w[1 2].each do |workers|
    it "re-checks the caller after an installed .rbs is edited under --workers #{workers}" do
      flags = ["--incremental", "--workers", workers]
      expect(check_run(*flags).first).to include("undefined method `no_a' for Integer")
      File.write(File.join(gem_dir, "x.rbs"), "class Bar\n  def a: () -> String\nend\n")

      warm, = check_run(*flags)
      expect(warm).to include("undefined method `no_a' for String")
      expect(warm).to eq(check_run("--no-cache").first)
    end
  end

  it "re-checks the caller after an .rbs is added to the installed directory" do
    File.write(File.join(gem_dir, "x.rbs"), "class Baz\nend\n")
    expect(check_run("--incremental").first).not_to include("for Integer")
    File.write(File.join(gem_dir, "y.rbs"), "class Bar\n  def a: () -> Integer\nend\n")

    warm, = check_run("--incremental")
    expect(warm).to include("undefined method `no_a' for Integer")
    expect(warm).to eq(check_run("--no-cache").first)
  end

  # Guard: an unchanged collection keeps the snapshot warm (no spurious invalidation).
  it "stays a full warm hit when nothing changes" do
    cold, = check_run("--incremental")
    warm, banner = check_run("--incremental")

    expect(banner).to include("re-analysed 0 of 1 file")
    expect(warm).to eq(cold)
  end

  it "stays warm while an installed .rbs is unreadable, and re-checks once it is readable" do
    skip "root reads a chmod 000 file" if Process.uid.zero?
    sig_file = File.join(gem_dir, "x.rbs")
    File.chmod(0o000, sig_file)
    cold, = check_run("--incremental")
    expect(cold).not_to match(/EACCES|Permission denied/)
    expect(check_run("--incremental").last).to include("re-analysed 0 of 1 file")

    File.chmod(0o644, sig_file)
    warm, = check_run("--incremental")
    expect(warm).to include("undefined method `no_a' for Integer")
    expect(warm).to eq(check_run("--no-cache").first)
  ensure
    File.chmod(0o644, sig_file) if sig_file && File.exist?(sig_file)
  end
end
