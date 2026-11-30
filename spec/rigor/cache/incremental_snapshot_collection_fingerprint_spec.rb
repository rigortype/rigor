# frozen_string_literal: true

# Issue #3468 — the incremental snapshot's fingerprint covers the installed `rbs collection` directories, not only the
# lockfile: an edit, addition or removal under an unchanged `rbs_collection.lock.yaml` must drop the snapshot, and an
# unchanged or absent collection must not.

require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/configuration"
require "rigor/cache/incremental_snapshot"

RSpec.describe Rigor::Cache::IncrementalSnapshot, ".fingerprint over the installed rbs collection" do
  around do |example|
    Dir.mktmpdir("rigor-collection-fingerprint-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:configuration) { Rigor::Configuration.new("paths" => %w[lib]) }
  let(:gem_dir) { ".gem_rbs_collection/bargem/1.0" }

  def fingerprint = described_class.fingerprint(configuration: configuration, roots: %w[lib])

  def write_lockfile(path: ".gem_rbs_collection")
    File.write("rbs_collection.lock.yaml",
               "---\npath: #{path}\ngems:\n- name: bargem\n  version: '1.0'\n  source:\n    type: git\n")
  end

  before do
    FileUtils.mkdir_p("lib")
    File.write("lib/a.rb", "Bar.new.a\n")
  end

  context "with an installed collection" do
    before do
      write_lockfile
      FileUtils.mkdir_p(gem_dir)
      File.write("#{gem_dir}/x.rbs", "class Bar\n  def a: () -> Integer\nend\n")
    end

    # Guard: the new part must not move the fingerprint by itself (no spurious invalidation).
    it "is stable when nothing changes" do
      expect(fingerprint).to be_a(String).and eq(fingerprint)
    end

    it "moves when an installed .rbs is edited under an unchanged lockfile" do
      before = fingerprint
      File.write("#{gem_dir}/x.rbs", "class Bar\n  def a: () -> String\nend\n")

      expect(fingerprint).not_to eq(before)
    end

    it "moves when an .rbs is added to the installed directory" do
      before = fingerprint
      File.write("#{gem_dir}/y.rbs", "class Baz\nend\n")

      expect(fingerprint).not_to eq(before)
    end

    it "moves when an .rbs is removed from the installed directory" do
      File.write("#{gem_dir}/y.rbs", "class Baz\nend\n")
      before = fingerprint
      File.delete("#{gem_dir}/y.rbs")

      expect(fingerprint).not_to eq(before)
    end

    it "folds an unreadable .rbs in as a stable marker, and moves once it is readable" do
      skip "root reads a chmod 000 file" if Process.uid.zero?
      File.chmod(0o000, "#{gem_dir}/x.rbs")
      unreadable = fingerprint

      expect(unreadable).to be_a(String).and eq(fingerprint)
      File.chmod(0o644, "#{gem_dir}/x.rbs")
      expect(fingerprint).not_to eq(unreadable)
    ensure
      File.chmod(0o644, "#{gem_dir}/x.rbs") if File.exist?("#{gem_dir}/x.rbs")
    end
  end

  it "reads the directory a non-default lockfile path: names" do
    write_lockfile(path: "vendor/rbs")
    FileUtils.mkdir_p("vendor/rbs/bargem/1.0")
    File.write("vendor/rbs/bargem/1.0/x.rbs", "class Bar\n  def a: () -> Integer\nend\n")
    before = fingerprint
    File.write("vendor/rbs/bargem/1.0/x.rbs", "class Bar\n  def a: () -> String\nend\n")

    expect(fingerprint).not_to eq(before)
  end

  # Guard: no collection, or none installed, adds no part and does not raise.
  it "is stable without a collection lockfile" do
    expect(fingerprint).to be_a(String).and eq(fingerprint)
  end

  it "is stable for a lockfile whose collection directory is not installed" do
    write_lockfile

    expect(fingerprint).to be_a(String).and eq(fingerprint)
  end
end
