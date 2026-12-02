# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "rigor/plugin/base"

# Issue #3513 — the run-scoped registrations (`disclose_once`, #1051, and the positioned `emit_once` batch,
# #1060) are first-wins by `[plugin id, key]`. When the fork pool's slices are balanced by size, a slice is not
# a contiguous run of the file list, so the kept record has to be the one the earliest registering FILE made,
# as under `--workers 0`, not the one the first child in slice order made.
RSpec.describe "Run-scoped registrations under size-balanced fork slices (#3513)" do
  unless defined?(Rigor::Plugin::PooledRegistrationProbe)
    Rigor::Plugin.const_set(
      :PooledRegistrationProbe,
      Class.new(Rigor::Plugin::Base) do
        manifest(id: "pooled-registration-probe", version: "0.1.0")

        class << self
          attr_accessor :settings
        end

        # a.rb and c.rb each register both channels with text naming themselves. `crash_on` kills a fork
        # child (never the parent, which re-analyses the dead child's files) when it reaches one of them.
        def diagnostics_for_file(path:, scope:, root:) # rubocop:disable Lint/UnusedMethodArgument
          name = File.basename(path)
          settings = self.class.settings
          exit!(1) if settings[:crash_on].include?(name) && Process.pid != settings[:parent_pid]
          return [] unless %w[a.rb c.rb].include?(name)

          disclose_once(:seen, message: "first registered by #{name}")
          emit_once(:batch, [Rigor::Analysis::Diagnostic.new(path: path, line: 1, column: 1, severity: :info,
                                                             rule: "batch", message: "batch from #{name}")])
          []
        end
      end
    )
  end

  before do
    Rigor::Plugin.unregister!
    probe.settings = { crash_on: [], parent_pid: Process.pid }
    skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)
  end

  after { Rigor::Plugin.unregister! }

  def probe = Rigor::Plugin::PooledRegistrationProbe

  # c.rb is padded past the other two, so the size-balanced cut gives it a slice of its own ahead of a.rb's.
  def project(dir)
    File.write(File.join(dir, "a.rb"), "a = 1\n")
    File.write(File.join(dir, "b.rb"), "b = 1\n")
    File.write(File.join(dir, "c.rb"), "c = 1\n#{"# padding\n" * 50}")
    %w[a b c].map { |name| File.join(dir, "#{name}.rb") }
  end

  def run(dir, workers)
    configuration = Rigor::Configuration.new("paths" => [dir], "plugins" => ["rigor-pooled-registration-probe"])
    requirer = lambda do |_name|
      Rigor::Plugin.register(probe)
      true
    end
    runner = Rigor::Analysis::Runner.new(
      configuration: configuration, cache_store: nil, plugin_requirer: requirer, workers: workers
    )
    guarded_run(runner, allow_plugin_crash: true).diagnostics
  end

  def registration_rows(diagnostics)
    diagnostics.select { |d| d.message.match?(/first registered by|batch from/) }.map(&:to_h)
  end

  it "puts c.rb in the first slice, ahead of a.rb" do
    Dir.mktmpdir do |dir|
      slices = Rigor::Analysis::Runner::ForkSlices.partition(project(dir), 2)

      expect(slices.map { |slice| slice.map { |path| File.basename(path) } }).to eq([%w[c.rb], %w[a.rb b.rb]])
    end
  end

  it "keeps a.rb's disclosure and batch under every worker count, as --workers 0 does" do
    Dir.mktmpdir do |dir|
      project(dir)
      sequential = registration_rows(run(dir, 0))

      expect(sequential.map { |row| row["message"] }).to contain_exactly(
        a_string_including("first registered by a.rb"), "batch from a.rb"
      )
      expect(registration_rows(run(dir, 2))).to eq(sequential)
      expect(registration_rows(run(dir, 4))).to eq(sequential)
    end
  end

  # Both children die, on c.rb and on a.rb; the parent re-analyses all three files in file order, so a.rb
  # registers first there too.
  it "keeps a.rb's registrations when the dead children's files are re-analysed in process" do
    probe.settings[:crash_on] = %w[a.rb c.rb]
    Dir.mktmpdir do |dir|
      project(dir)
      sequential = registration_rows(run(dir, 0))
      pooled = run(dir, 2)

      expect(pooled.map(&:rule)).to include("pool-degraded")
      expect(registration_rows(pooled)).to eq(sequential)
    end
  end
end
