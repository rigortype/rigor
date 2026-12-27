# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "timeout"
require "tmpdir"

# ADR-39 slice 5 — the selectable isolation strategy for target-library invocation (none / ruby_box / process). The
# strategy is read from `RIGOR_PLUGIN_ISOLATION`; examples set it per-case. `process` (fork) is exercised directly;
# `ruby_box` needs `RUBY_BOX=1` at process start, so those examples skip unless the feature is active.
RSpec.describe Rigor::Plugin::Isolation do
  let(:feature) { "active_support/inflector" }
  let(:inflector) { "ActiveSupport::Inflector" }

  around do |example|
    original = ENV.fetch("RIGOR_PLUGIN_ISOLATION", nil)
    original_bundle_root = described_class.target_bundle_root
    original_configured = described_class.configured_strategy
    described_class::Process.reset_worker
    example.run
  ensure
    original.nil? ? ENV.delete("RIGOR_PLUGIN_ISOLATION") : (ENV["RIGOR_PLUGIN_ISOLATION"] = original)
    described_class.target_bundle_root = original_bundle_root
    described_class.configured_strategy = original_configured
    described_class::Process.reset_worker
  end

  def with_strategy(name)
    ENV["RIGOR_PLUGIN_ISOLATION"] = name
    expect(described_class.strategy_name).to eq(name)
    yield
  end

  describe "strategy selection" do
    it "defaults to process for unset / unrecognised values" do
      ENV.delete("RIGOR_PLUGIN_ISOLATION")
      expect(described_class.strategy_name).to eq("process")
    end

    it "falls back to Direct when fork is unavailable", unless: Process.respond_to?(:fork) do
      ENV.delete("RIGOR_PLUGIN_ISOLATION")
      expect(described_class.backend).to eq(described_class::Direct)
    end

    it "uses the Process backend by default where fork is available", if: Process.respond_to?(:fork) do
      ENV.delete("RIGOR_PLUGIN_ISOLATION")
      expect(described_class.backend).to eq(described_class::Process)
    end
  end

  # ADR-39 slice 5 / #911 — the `.rigor.yml` `plugins_isolation:` key the documents described for two
  # years. The precedence is pinned here because it is the half a reader cannot derive: the environment
  # variable WINS, since it is the operator's one-invocation override and `exe/rigor` re-execs on it
  # alone.
  describe "configuration vs environment precedence" do
    it "uses the configured strategy when the environment names none" do
      ENV.delete("RIGOR_PLUGIN_ISOLATION")
      described_class.configured_strategy = "none"

      expect(described_class.strategy_name).to eq("none")
      expect(described_class.backend).to eq(described_class::Direct)
    end

    it "lets the environment variable override the configured strategy" do
      described_class.configured_strategy = "none"
      ENV["RIGOR_PLUGIN_ISOLATION"] = "process"

      expect(described_class.strategy_name).to eq("process")
    end

    # The must-still-fire counterpart of the example above: an env var that names nothing valid must not
    # swallow the project's choice.
    it "ignores an unrecognised environment value and keeps the configured strategy" do
      described_class.configured_strategy = "none"
      ENV["RIGOR_PLUGIN_ISOLATION"] = "sandbox"

      expect(described_class.strategy_name).to eq("none")
    end

    it "falls back to the default when neither names a strategy" do
      ENV.delete("RIGOR_PLUGIN_ISOLATION")
      described_class.configured_strategy = nil

      expect(described_class.strategy_name).to eq(described_class::DEFAULT)
    end
  end

  describe "none (explicit, direct)" do
    it "calls the real library directly in the main space" do
      with_strategy("none") do
        expect(described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["person"]))
          .to eq("people")
      end
    end
  end

  describe "direct (no isolation) — error path" do
    it "raises Unavailable when a resolved constant is not found" do
      expect do
        described_class::Direct.call(feature: feature, receiver: "NonExistentConst", method: :x, args: [])
      end.to raise_error(described_class::Unavailable)
    end
  end

  describe "process (fork)", if: Process.respond_to?(:fork) do
    it "calls the library in a forked worker and returns the result" do
      with_strategy("process") do
        expect(described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["analysis"]))
          .to eq("analyses")
        # A second call reuses the persistent worker.
        expect(described_class.call(feature: feature, receiver: inflector, method: :singularize, args: ["categories"]))
          .to eq("category")
      end
    end

    # The worker is forked ONCE and reused — never one fork per call.
    it "forks a single persistent worker across many calls" do
      with_strategy("process") do
        described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"])
        first_pid = described_class::Process.instance_variable_get(:@worker).fetch(:pid)

        10.times do |i|
          described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["word#{i}"])
        end

        later_pid = described_class::Process.instance_variable_get(:@worker).fetch(:pid)
        expect(later_pid).to eq(first_pid) # same worker — no per-call fork
      end
    end

    it "raises Unavailable when the worker call errors (no crash)" do
      with_strategy("process") do
        expect { described_class.call(feature: feature, receiver: "Nonexistent::Const", method: :x, args: []) }
          .to raise_error(described_class::Unavailable, /worker error/)
      end
    end

    # Regression (2026-07-16 standalone-install scenario): `Rigor::Plugin::LoadError` shadows the global
    # `LoadError` in the worker loop's lexical scope, so a bare `rescue StandardError, LoadError` let the
    # real `::LoadError` (a ScriptError) from a missing feature kill the child — the parent saw only an
    # opaque `worker failed (EOFError)` instead of the clean `[:error, …]` decline. The plugin machinery
    # (and with it `Rigor::Plugin::LoadError`) is always loaded in a real `rigor check`, so the shadowing
    # condition of the regression holds in this suite too.
    it "declines cleanly with the child's error when the feature cannot be required" do
      expect(defined?(Rigor::Plugin::LoadError)).to be_truthy # the shadowing precondition
      with_strategy("process") do
        expect do
          described_class.call(feature: "rigor_nonexistent_feature/nope", receiver: "X", method: :x, args: [])
        end.to raise_error(described_class::Unavailable, /worker error: LoadError/)
      end
    end

    # The whole point of process isolation: a worker crash is contained — the parent survives, declines, and recovers on
    # the next call.
    it "contains a worker crash and recovers" do
      with_strategy("process") do
        described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"])
        pid = described_class::Process.instance_variable_get(:@worker).fetch(:pid)
        Process.kill("KILL", pid)
        begin
          Process.wait(pid)
        rescue Errno::ECHILD
          nil
        end

        expect { described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"]) }
          .to raise_error(described_class::Unavailable)
        # The parent is alive and respawns a fresh worker on the next call.
        expect(described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"]))
          .to eq("posts")
      end
    end

    # #4387 — when the parent warmed the worker before forking pool children, every child inherited the
    # same pipe pair and raced on reads/writes, producing wrong answers or hanging forever. Each forked
    # child must close the inherited ends, spawn its own worker, and leave the parent's worker intact.
    describe "fork and thread safety (#4387)" do
      def ask_basename(token)
        described_class::Process.call(feature: "json", receiver: "File", method: :basename, args: [token])
      end

      def close_sibling_pipes(pipes, keep_idx)
        pipes.each_with_index do |(other_r, other_w), other_idx|
          other_r.close unless other_r.closed?
          other_w.close if other_idx != keep_idx && !other_w.closed?
        end
      end

      def run_forked_children(child_count:, calls_per_child:)
        pipes = Array.new(child_count) { IO.pipe }
        pids = pipes.each_with_index.map do |(_r, w), child_idx|
          fork do
            close_sibling_pipes(pipes, child_idx)
            inherited = described_class::Process.instance_variable_get(:@worker)
            wrong = calls_per_child.times.count { |i| ask_basename("c#{child_idx}-#{i}") != "c#{child_idx}-#{i}" }
            current = described_class::Process.instance_variable_get(:@worker)
            Marshal.dump(
              {
                child_pid: Process.pid, wrong: wrong,
                worker_pid: current.fetch(:pid), owner_pid: current.fetch(:owner_pid),
                inherited_req_closed: inherited.fetch(:req).closed?,
                inherited_res_closed: inherited.fetch(:res).closed?
              }, w
            )
            w.close
            exit!(0)
          end
        end
        wait_and_read_children(pids, pipes)
      end

      def wait_and_read_children(pids, pipes)
        pipes.each { |pair| pair[1].close }
        Timeout.timeout(15) do
          results = pipes.map { |pair| Marshal.load(pair[0]).tap { pair[0].close } } # rubocop:disable Security/MarshalLoad
          statuses = pids.map { |pid| Process.waitpid2(pid).last }
          [results, statuses]
        end
      rescue Timeout::Error
        pids.each { |pid| kill_and_reap(pid) }
        pipes.each { |pair| pair[0].close unless pair[0].closed? }
        raise
      end

      def kill_and_reap(pid)
        Process.kill("KILL", pid)
        Process.waitpid(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end

      it "gives each forked child its own worker with zero wrong answers and leaves the parent worker intact" do
        expect(ask_basename("warm")).to eq("warm")
        parent_worker = described_class::Process.instance_variable_get(:@worker)
        expect(parent_worker.fetch(:owner_pid)).to eq(Process.pid)

        results, statuses = run_forked_children(child_count: 3, calls_per_child: 300)

        expect(statuses).to all(be_success)
        expect(results.map { |r| r.fetch(:wrong) }).to eq([0, 0, 0])
        expect(results.map { |r| r.fetch(:inherited_req_closed) }).to eq([true, true, true])
        expect(results.map { |r| r.fetch(:inherited_res_closed) }).to eq([true, true, true])
        expect(results.all? { |r| r.fetch(:owner_pid) == r.fetch(:child_pid) }).to be(true)
        worker_pids = results.map { |r| r.fetch(:worker_pid) }
        expect(worker_pids.uniq.size).to eq(3)
        expect(worker_pids).not_to include(parent_worker.fetch(:pid))

        expect(ask_basename("parent-after-fork")).to eq("parent-after-fork")
        expect(described_class::Process.instance_variable_get(:@worker).fetch(:pid))
          .to eq(parent_worker.fetch(:pid))
      end

      def wait_until_reaped(pid, timeout: 2.0)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        loop do
          begin
            Process.kill(0, pid)
          rescue Errno::ESRCH
            return true
          end
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep 0.01
        end
      end

      it "closes pipes and reaps a dead worker on failure without leaking zombies or FDs" do
        expect(ask_basename("warm")).to eq("warm")
        worker = described_class::Process.instance_variable_get(:@worker)
        pid = worker.fetch(:pid)
        Process.kill("KILL", pid)
        worker.fetch(:res).wait_readable(2)

        expect { ask_basename("after-kill") }.to raise_error(described_class::Unavailable)
        expect(described_class::Process.instance_variable_get(:@worker)).to be_nil
        expect(worker.fetch(:req)).to be_closed
        expect(worker.fetch(:res)).to be_closed
        expect(wait_until_reaped(pid)).to be(true)

        expect(ask_basename("recovered")).to eq("recovered")
        expect(described_class::Process.instance_variable_get(:@worker).fetch(:pid)).not_to eq(pid)
      end

      it "reaps a still-running worker when reset_worker is called" do
        expect(ask_basename("warm")).to eq("warm")
        pid = described_class::Process.instance_variable_get(:@worker).fetch(:pid)

        described_class::Process.reset_worker

        expect(wait_until_reaped(pid)).to be(true)
      end

      it "returns a Mutex from lock when @lock_pid is stale" do
        described_class::Process.instance_variable_set(:@lock_pid, -1)
        expect(described_class::Process.synchronize { :ok }).to eq(:ok)
        expect(described_class::Process.instance_variable_get(:@lock_pid)).to eq(Process.pid)
      end

      it "hands concurrent post-fork threads the same Mutex instance" do
        expect(ask_basename("warm")).to eq("warm")
        r, w = IO.pipe
        child_pid = fork do
          r.close
          orig_new = Mutex.method(:new)
          Mutex.define_singleton_method(:new) do
            m = orig_new.call
            sleep 0.02
            m
          end
          t1 = Thread.new { described_class::Process.lock }
          t2 = Thread.new { described_class::Process.lock }
          Marshal.dump(t1.value.equal?(t2.value), w)
          w.close
          exit!(0)
        end
        w.close
        same = Marshal.load(r).tap { r.close } # rubocop:disable Security/MarshalLoad
        _, status = Process.waitpid2(child_pid)

        expect(status).to be_success
        expect(same).to be(true)
      end

      it "does not reap a worker owned by another pid when resetting it" do
        r1, w1 = IO.pipe
        r2, w2 = IO.pipe
        foreign = { pid: 999_999, owner_pid: Process.pid + 1, req: w1, res: r2 }
        described_class::Process.instance_variable_set(:@worker, foreign)
        allow(Process).to receive(:waitpid).and_call_original

        described_class::Process.reset_worker(foreign)

        expect(w1).to be_closed
        expect(r2).to be_closed
        expect(Process).not_to have_received(:waitpid)
      ensure
        r1&.close unless r1&.closed?
        w2&.close unless w2&.closed?
      end

      it "closes newly opened pipes when fork_worker raises during spawn" do
        opened = []
        allow(IO).to receive(:pipe).and_wrap_original do |orig|
          orig.call.tap { |pair| opened.concat(pair) }
        end
        allow(described_class::Process).to receive(:fork_worker).and_raise(Errno::EAGAIN)

        expect { ask_basename("spawn-fail") }.to raise_error(described_class::Unavailable, /EAGAIN/)
        expect(opened.size).to eq(4)
        expect(opened).to all(be_closed)
        expect(described_class::Process.instance_variable_get(:@worker)).to be_nil
      end

      it "serializes concurrent threads over the shared worker without interleaving replies" do
        expect(ask_basename("warm")).to eq("warm")
        worker_pid = described_class::Process.instance_variable_get(:@worker).fetch(:pid)

        threads = Array.new(4) do |tid|
          Thread.new do
            150.times.count { |i| ask_basename("t#{tid}-#{i}") != "t#{tid}-#{i}" }
          end
        end

        expect(threads.map(&:value)).to eq([0, 0, 0, 0])
        expect(described_class::Process.instance_variable_get(:@worker).fetch(:pid)).to eq(worker_pid)
      end

      it "re-creates the mutex after fork even when the parent held the lock across fork" do
        expect(ask_basename("warm")).to eq("warm")
        r, w = IO.pipe
        child_pid = described_class::Process.synchronize do
          fork do
            r.close
            reply = ask_basename("post-fork-lock")
            Marshal.dump([reply, described_class::Process.instance_variable_get(:@lock_pid)], w)
            w.close
            exit!(0)
          end
        end
        w.close
        reply, child_lock_pid = Marshal.load(r).tap { r.close } # rubocop:disable Security/MarshalLoad
        _, status = Process.waitpid2(child_pid)

        expect(status).to be_success
        expect(reply).to eq("post-fork-lock")
        expect(child_lock_pid).to eq(child_pid)
      end
    end
  end

  # ADR-90 — when a target library is absent from Rigor's own gem environment (the standalone
  # `gem install rigortype` case), the require falls back to the analyzed project's bundler install tree.
  # The fixture gem deliberately uses a nonstandard `require_paths` (`lib2/`) to pin the resolution onto
  # the gemspec's own `full_require_paths` — a guessed `<gem>/lib` would miss it (the concurrent-ruby
  # shape).
  describe "target-bundle fallback (ADR-90)" do
    def build_fixture_bundle(dir)
      gem_home = File.join(dir, "ruby", "9.9.9")
      lib = File.join(gem_home, "gems", "rigor_iso_fixture-1.0.0", "lib2")
      FileUtils.mkdir_p(lib)
      FileUtils.mkdir_p(File.join(gem_home, "specifications"))
      File.write(File.join(lib, "rigor_iso_fixture.rb"), <<~RUBY)
        module RigorIsoFixture
          def self.shout(word)
            word.to_s.upcase
          end
        end
      RUBY
      File.write(File.join(gem_home, "specifications", "rigor_iso_fixture-1.0.0.gemspec"), <<~RUBY)
        Gem::Specification.new do |s|
          s.name = "rigor_iso_fixture"
          s.version = "1.0.0"
          s.summary = "isolation-spec fixture"
          s.authors = ["rigor"]
          s.require_paths = ["lib2"]
        end
      RUBY
      gem_home
    end

    it "lists only RubyGems-shaped directories under a bundle root" do
      Dir.mktmpdir do |dir|
        expect(described_class.bundle_gem_dirs(nil)).to eq([])
        expect(described_class.bundle_gem_dirs(dir)).to eq([]) # no specifications/ anywhere yet
        gem_home = build_fixture_bundle(dir)
        expect(described_class.bundle_gem_dirs(dir)).to eq([gem_home])
        expect(described_class.bundle_gem_dirs(gem_home)).to eq([gem_home]) # BUNDLE_PATH at the gem home itself
      end
    end

    it "resolves the feature from the target bundle inside the forked worker, leaving the parent untouched",
       if: Process.respond_to?(:fork) do
      Dir.mktmpdir do |dir|
        build_fixture_bundle(dir)
        described_class.target_bundle_root = dir
        with_strategy("process") do
          expect(described_class.call(feature: "rigor_iso_fixture", receiver: "RigorIsoFixture",
                                      method: :shout, args: ["hello"])).to eq("HELLO")
        end
        # The mutation stayed in the forked child — the parent's load path and constant space are untouched.
        expect($LOAD_PATH.grep(/rigor_iso_fixture/)).to be_empty
        expect(defined?(RigorIsoFixture)).to be_nil
      end
    end

    # An empty bundle root (nothing RubyGems-shaped) keeps the main-space `Gem.paths` untouched here, so the
    # Direct decline path is exercised without polluting the spec process's gem environment.
    it "still declines cleanly when the feature is in neither the host env nor the bundle" do
      Dir.mktmpdir do |dir|
        described_class.target_bundle_root = dir
        with_strategy("none") do
          expect do
            described_class.call(feature: "rigor_absent_feature", receiver: "X", method: :x, args: [])
          end.to raise_error(described_class::Unavailable, /LoadError/)
        end
      end
    end
  end

  describe "ruby_box", if: Rigor::Plugin::Box.enabled? do
    # The no-leak property (boxing does not load the library into the main space) is a process-global negative that
    # other examples in the suite pollute, so it is asserted in box_spec (run standalone) rather than here; this checks
    # the strategy returns the correct result.
    it "answers correctly through the box" do
      with_strategy("ruby_box") do
        expect(described_class.call(feature: feature, receiver: inflector, method: :pluralize, args: ["person"]))
          .to eq("people")
        expect(described_class.call(feature: feature, receiver: inflector, method: :singularize, args: ["analyses"]))
          .to eq("analysis")
      end
    end
  end

  # Unit-exercise the RubyBox backend's branches with a stubbed Box, so the error gates and the inspect-rendered
  # expression are covered without the process-global `RUBY_BOX=1` the integration example above requires.
  describe "RubyBox (unit, stubbed Box)" do
    let(:box) { Rigor::Plugin::Box }

    it "raises Unavailable when the Ruby::Box is not active" do
      allow(box).to receive(:enabled?).and_return(false)
      expect do
        described_class::RubyBox.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"])
      end.to raise_error(described_class::Unavailable, /RUBY_BOX/)
    end

    it "raises Unavailable when the feature cannot be loaded into the box" do
      allow(box).to receive(:enabled?).and_return(true)
      allow(box).to receive(:require_feature).with(feature).and_return(false)
      expect do
        described_class::RubyBox.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"])
      end.to raise_error(described_class::Unavailable, /could not be loaded/)
    end

    it "evals the inspect-rendered call expression and returns the box result" do
      allow(box).to receive_messages(enabled?: true, require_feature: true)
      allow(box).to receive(:eval).with('ActiveSupport::Inflector.pluralize("post")').and_return("posts")
      result = described_class::RubyBox.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"])
      expect(result).to eq("posts")
    end

    it "joins multiple inspect-rendered args with ', ' in the expression" do
      allow(box).to receive_messages(enabled?: true, require_feature: true)
      # Two args so the join separator is observable (a single arg renders the same under any separator, masking a
      # dropped/altered one).
      allow(box).to receive(:eval).with('ActiveSupport::Inflector.camelize("a", "b")').and_return("ok")
      result = described_class::RubyBox.call(feature: feature, receiver: inflector, method: :camelize, args: %w[a b])
      expect(result).to eq("ok")
    end
  end

  describe "Process backend (fork unavailable)" do
    it "raises Unavailable when fork is not supported on the platform" do
      allow(described_class::Process).to receive(:available?).and_return(false)
      expect do
        described_class::Process.call(feature: feature, receiver: inflector, method: :pluralize, args: ["post"])
      end.to raise_error(described_class::Unavailable, /fork is not supported/)
    end
  end
end
