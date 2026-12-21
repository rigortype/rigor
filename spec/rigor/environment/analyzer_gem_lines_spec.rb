# frozen_string_literal: true

require "rigor/analysis/runner"

# Issue #4110 — a project whose lockfile locks `prism` (or `rbs`) on another major than the copy Rigor runs on is not
# judged against Rigor's own copy of that gem's RBS.
RSpec.describe Rigor::Environment::AnalyzerGemLines do
  def locked(name, version)
    { name => Rigor::Environment::LockfileResolver::LockedGem.new(name: name, version: version, platform: "ruby") }
  end

  describe ".mismatched" do
    let(:running) { { "prism" => "1.9.0", "rbs" => "4.3.0" } }

    it "drops prism, and rbs whose signatures name prism's types, when the project locks prism on a later major" do
      expect(described_class.mismatched(locked("prism", "2.0.0"), running: running)).to eq(%w[prism rbs])
    end

    it "drops them when the project locks prism on an earlier major than the running one" do
      expect(described_class.mismatched(locked("prism", "1.9.0"), running: running.merge("prism" => "2.3.0")))
        .to eq(%w[prism rbs])
    end

    it "drops rbs alone when only rbs is on another major" do
      expect(described_class.mismatched(locked("rbs", "3.9.5"), running: running)).to eq(%w[rbs])
    end

    it "keeps a gem the project locks on the same major, and one it does not lock" do
      lock = locked("prism", "1.4.0").merge(locked("json", "2.7.0"))

      expect(described_class.mismatched(lock, running: running)).to eq([])
    end
  end

  describe "a run over a project locking prism on another major" do
    let(:source) do
      <<~RUBY
        require "prism"
        result = Prism.parse("x = 1")
        result.continuable?
        result.attach_comments!
        result.value.location.leading_comments
      RUBY
    end

    def lockfile(prism_version)
      <<~LOCK
        GEM
          remote: https://rubygems.org/
          specs:
            prism (#{prism_version})

        PLATFORMS
          ruby

        DEPENDENCIES
          prism

        BUNDLED WITH
           2.5.3
      LOCK
    end

    def undefined_methods(prism_version)
      Dir.mktmpdir("rigor-4110-") do |dir|
        File.write(File.join(dir, "Gemfile.lock"), lockfile(prism_version))
        File.write(File.join(dir, "a.rb"), source)
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => ["a.rb"], "bundler" => { "lockfile" => "Gemfile.lock", "auto_detect" => true }
          )
          result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil))
          result.diagnostics.select { |d| d.rule == "call.undefined-method" }.map(&:message)
        end
      end
    end

    it "reports no prism 2.x method as undefined while Rigor runs on prism 1.x" do
      allow(described_class).to receive(:running_versions).and_return("prism" => "1.9.0", "rbs" => "4.3.0")

      expect(undefined_methods("2.0.0")).to eq([])
    end

    it "reports no prism 1.x method as undefined while Rigor runs on prism 2.x" do
      allow(described_class).to receive(:running_versions).and_return("prism" => "2.3.0", "rbs" => "4.3.0")

      expect(undefined_methods("1.9.0")).to eq([])
    end

    # Guard: on one release line Rigor's own prism RBS still judges the calls, so the examples above pass because
    # of the mismatch and not because prism receivers are never checked.
    it "still reports a method the running prism lacks when the project is on the same major" do
      allow(described_class).to receive(:running_versions).and_return("prism" => "1.9.0", "rbs" => "4.3.0")

      expect(undefined_methods("1.9.0")).to eq(["undefined method `continuable?' for Prism::ParseResult"])
    end
  end
end
