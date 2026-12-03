# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# ADR-134 invariant I3 (slice S2) — the examples `Rigor::Scope::DiscoveryIndex::WorldRegistry` names for the inputs of
# its `carried` and `external` parts that no earlier spec edits. Each primes an incremental snapshot, edits ONE input
# the part's builder reads, runs again in a fresh session (a new process, as far as the session can tell), and
# compares with a cold, cache-less run of the same tree. `spec/rigor/scope/discovery_index/world_registry_spec.rb`
# requires every listed input to name an example that exists.
#
# The driver is `pre_eval_publication_incremental_spec.rb`'s: a fresh `IncrementalSession` per run over one
# snapshot root.
RSpec.describe "world part inputs — warm incremental equals cold (ADR-134 I3)" do
  def rows(list)
    list.map { |d| [File.basename(d.path), d.line, d.rule, d.message] }.sort
  end

  def cold_run(config)
    rows(guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics)
  end

  # One `rigor check --incremental` process. Returns `[rows, warm, re-analysed basenames or nil when not warm]`.
  def process_run(config)
    roots = config.paths
    session = Rigor::Analysis::IncrementalSession.new(configuration: config, paths: roots, workers: 0)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: roots)
    diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
    [rows(diagnostics), warm, session.last_recheck&.affected&.map { |path| File.basename(path) }&.sort]
  end

  def write(relative, body)
    path = File.join(tmp, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    path
  end

  def config_for(extra = {})
    Rigor::Configuration.new({ "paths" => [File.join(tmp, "lib")] }.merge(extra))
  end

  def dumped(result)
    result.select { |row| row[2] == "dump.type" }.map { |row| [row[0], row[3].delete_prefix("dump_type: ")] }
  end

  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-world-part-")) }
  let(:snapshot) { Rigor::Cache::IncrementalSnapshot.new(root: File.join(tmp, ".cache")) }
  let(:reader) { "class User\n  def go\n    Rigor::Testing.dump_type(LIMIT)\n  end\nend\n" }

  # The run reads `Gemfile.lock` and `sig/` off the working directory; the fixture has neither.
  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  describe "the pre_eval: publication (carried)" do
    # Two validators see this edit, and either alone keeps the answer: the fingerprint digests the listed file's
    # bytes (a cold rebuild), and the publication's diff re-checks the readers of a moved name.
    it "re-types the publication when a listed pre_eval: file is edited" do
      write("lib/user.rb", reader)
      config = config_for("pre_eval" => [write("config/pre.rb", "LIMIT = 10\n")])
      first, = process_run(config)
      expect(dumped(first)).to eq([%w[user.rb Integer]])

      write("config/pre.rb", "LIMIT = \"ten\"\n")
      second, = process_run(config)
      expect(second).to eq(cold_run(config))
      expect(dumped(second)).to eq([%w[user.rb String]])
    end

    it "retracts a pre_eval: constant when an unlisted file starts to assign it" do
      write("lib/user.rb", reader)
      config = config_for("pre_eval" => [write("config/pre.rb", "LIMIT = 10\n")])
      first, = process_run(config)
      expect(dumped(first)).to eq([%w[user.rb Integer]])

      write("lib/other.rb", "LIMIT = \"ten\"\n")
      second, warm, = process_run(config)
      expect(second).to eq(cold_run(config))
      expect(dumped(second)).not_to eq(dumped(first))
      expect(warm).to be(true)
    end

    # A guard, not a fix's pin: the pre-pass types `Builder.limit` by the call, and a call's return is inferred from
    # its own arguments, so no shape was found in which the inferred-parameter table reaches the published type (the
    # constant is `Dynamic[top]` cold and warm here, and under a defaulted parameter). The pre-pass scope is seeded
    # with the table all the same, so the input stays listed and this keeps the two runs compared.
    it "agrees with a cold run on a pre_eval: constant whose method stores an inferred parameter" do
      write("lib/user.rb", reader)
      write("lib/builder.rb", <<~RUBY)
        class Builder
          def self.remember(x)
            @last = x
          end

          def self.limit
            @last
          end
        end
      RUBY
      write("lib/caller.rb", "Builder.remember(1)\n")
      config = config_for("pre_eval" => [write("config/pre.rb", "LIMIT = Builder.limit\n")],
                          "parameter_inference" => true)
      first, = process_run(config)
      expect(first).to eq(cold_run(config))

      write("lib/caller.rb", "Builder.remember(\"s\")\n")
      second, warm, = process_run(config)
      expect(second).to eq(cold_run(config))
      expect(warm).to be(true)
    end
  end

  describe "the parameter-inference table (carried)" do
    let(:callee) { "class Sink\n  def take(x)\n    Rigor::Testing.dump_type(x)\n  end\nend\n" }

    it "re-checks a def whose inferred parameter moves with another file's call" do
      write("lib/sink.rb", callee)
      write("lib/caller.rb", "Sink.new.take(1)\n")
      config = config_for("parameter_inference" => true)
      first, = process_run(config)
      expect(dumped(first)).to eq([%w[sink.rb Integer]])

      write("lib/caller.rb", "Sink.new.take(\"s\")\n")
      second, warm, analysed = process_run(config)
      expect(second).to eq(cold_run(config))
      expect(dumped(second)).to eq([%w[sink.rb String]])
      expect(warm).to be(true)
      expect(analysed).to include("sink.rb")
    end

    it "re-collects the table when the def's own file is edited" do
      write("lib/sink.rb", callee)
      write("lib/caller.rb", "Sink.new.take(1)\n")
      config = config_for("parameter_inference" => true)
      process_run(config)

      # The table is keyed by parameter name, so the stored one says nothing about `value`.
      write("lib/sink.rb", callee.gsub("x", "value"))
      second, warm, = process_run(config)
      expect(second).to eq(cold_run(config))
      expect(dumped(second)).to eq([%w[sink.rb Integer]])
      expect(warm).to be(true)
    end
  end

  describe "the dependency-source index (external)" do
    let(:resolver) { Rigor::Analysis::DependencySourceInference::GemResolver }
    let(:user) { "using Module.new { }\n\"hi\".shout\n\"hi\".quiet\n" }

    # Makes `shouty` resolve to `vendor/shouty` at `version`, as a `path:` gem of the bundle would.
    def stub_gem(version)
      allow(resolver).to receive(:locate_gem_spec).and_call_original
      spec = instance_double(Gem::Specification, version: Gem::Version.new(version),
                                                 full_gem_path: File.join(tmp, "vendor", "shouty"))
      allow(resolver).to receive(:locate_gem_spec).with("shouty").and_return(spec)
    end

    def gem_source(method)
      "module Shouty\n  refine String do\n    def #{method} = upcase\n  end\nend\n"
    end

    def gem_config
      config_for("dependencies" => { "source_inference" => [{ "gem" => "shouty", "mode" => "when_missing" }] })
    end

    it "drops the snapshot when a walked gem's version moves" do
      write("lib/user.rb", user)
      write("vendor/shouty/lib/shouty.rb", gem_source("shout"))
      stub_gem("1.0.0")
      first, = process_run(gem_config)
      expect(first).to eq(cold_run(gem_config))

      write("vendor/shouty/lib/shouty.rb", gem_source("quiet"))
      stub_gem("1.1.0")
      second, warm, = process_run(gem_config)
      expect(second).to eq(cold_run(gem_config))
      expect(second).not_to eq(first)
      expect(warm).to be(false)
    end

    # Issue #3579 (measurement O16), reproduced here: the fingerprint names a walked gem by name, version and mode,
    # so an edit in place to a `path:` gem's file moves nothing and the warm run replays the old gem's refinements.
    # Flip this when #3579 is fixed: the second run must then equal the cold one.
    it "keeps a stale answer for a path: gem edited in place" do
      write("lib/user.rb", user)
      write("vendor/shouty/lib/shouty.rb", gem_source("shout"))
      stub_gem("1.0.0")
      first, = process_run(gem_config)
      expect(first.map { |row| row[3] }).to eq(["undefined method `quiet' for \"hi\""])

      write("vendor/shouty/lib/shouty.rb", gem_source("quiet"))
      second, warm, analysed = process_run(gem_config)
      expect(cold_run(gem_config).map { |row| row[3] }).to eq(["undefined method `shout' for \"hi\""])
      expect([second, warm, analysed]).to eq([first, true, []])
    end
  end
end
