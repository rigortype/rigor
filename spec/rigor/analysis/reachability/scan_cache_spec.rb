# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "rigor/analysis/reachability/scan_cache"

RSpec.describe Rigor::Analysis::Reachability::ScanCache do
  # Issue #4123 — a scan is a function of the Prism that parsed the file, whose lines read some syntax differently.
  it "serves a saved scan under the Prism that made it, and scans again under another" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "class A\nend\n")
      # Older than the window in which a stat signature is not trusted.
      File.utime(Time.now - 60, Time.now - 60, path)
      scans = 0
      run = lambda do
        cache = described_class.open(File.join(dir, "cache"), target_ruby: "4.0")
        cache.serve(:scan, path) { scans += 1 }
        cache.save
        scans
      end

      expect([run.call, run.call]).to eq([1, 1])
      stub_const("Prism::VERSION", "0.0.1")
      expect(run.call).to eq(2)
    end
  end
end
