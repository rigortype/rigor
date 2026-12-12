# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"
require "rigor/plugin"

# ADR-15 Phase 4b — Runner Ractor pool equivalence.
#
# The pool path (`workers: N > 0`) MUST produce the same diagnostic
# stream as the sequential path (`workers: 0` — the default).
# Specs here exercise:
#
# - Empty file lists short-circuit (no Ractor spawn).
# - Single-worker + multi-worker pools produce the same per-file
#   diagnostics as the sequential coordinator path.
# - Diagnostic order respects original path order even though
#   workers complete files out of order.
# - Plugin emission replays via blueprints (per-worker plugin
#   instances) and stamps diagnostics with `plugin.<id>` as the
#   sequential path does.
# - Plugin `#prepare` errors surface ONCE despite each worker
#   independently running `prepare` on its own plugin instance
#   (deterministic-per-plugin contract; coordinator keeps the
#   first worker's snapshot).
#
# ADR-15 Amendment (2026-05-20): the ACTIVE `workers > 0` backend
# is the fork pool; the Ractor pool survives behind
# `RIGOR_POOL_BACKEND=ractor`. The equivalence examples here
# exercise whichever backend the environment selects (fork on
# fork-capable platforms) — the contracts hold for both. Only the
# no-cache_store degradation example pins the Ractor backend,
# because that precondition is Ractor-specific (Phase 4b.x).
RSpec.describe "Rigor::Analysis::Runner with Ractor pool (Phase 4b)" do
  # Per-file diagnostic comparison key. Severity is stripped because the severity-profile re-stamping is identical on
  # both code paths (the profile sees the same authored severity → resolved severity table); the remaining fields are
  # the per-file invariant the equivalence contract binds.
  def diag_keys(diagnostics)
    diagnostics.map do |d|
      [d.path, d.line, d.column, d.rule, d.source_family, d.message]
    end.sort
  end

  describe "equivalence with the sequential path" do
    it "returns an empty diagnostic stream when no files are configured" do
      Dir.mktmpdir do |dir|
        configuration = Rigor::Configuration.new("paths" => [dir])
        result = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: Rigor::Cache::Store.new(root: File.join(dir,
                                                                                               ".rigor")), workers: 2
          )
          guarded_run(runner)
        end

        expect(result.diagnostics).to be_empty
      end
    end

    it "produces the same per-file diagnostics for a single file with workers: 1" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "code.rb")
        File.write(path, "x = 1\n")
        configuration = Rigor::Configuration.new("paths" => [path])

        sequential = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil
          )
          guarded_run(runner).diagnostics
        end
        pool = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: Rigor::Cache::Store.new(root: File.join(dir,
                                                                                               ".rigor")), workers: 1
          )
          guarded_run(runner).diagnostics
        end

        expect(diag_keys(pool)).to eq(diag_keys(sequential))
      end
    end

    it "produces the same per-file diagnostics for many files with workers: 4" do
      Dir.mktmpdir do |dir|
        paths = Array.new(6) do |i|
          path = File.join(dir, "file_#{i}.rb")
          File.write(path, "x_#{i} = #{i}\n")
          path
        end
        configuration = Rigor::Configuration.new("paths" => paths)

        sequential = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil
          )
          guarded_run(runner).diagnostics
        end
        pool = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: Rigor::Cache::Store.new(root: File.join(dir,
                                                                                               ".rigor")), workers: 4
          )
          guarded_run(runner).diagnostics
        end

        expect(diag_keys(pool)).to eq(diag_keys(sequential))
      end
    end

    it "handles non-trivial source that exercises the RBS dispatch chain (Phase 4b.x)" do
      # Without the Phase 4b.x cache pre-warm, the worker would call `RBS::EnvironmentLoader.new` on first class lookup
      # and trip `Ractor::IsolationError` reading `RBS::EnvironmentLoader::DEFAULT_CORE_ROOT` etc. The pre-warm ensures
      # every cached producer is warm on the main Ractor first, so the worker's `cached_env` Marshal-load path serves
      # every query without ever touching `EnvironmentLoader.new`.
      Dir.mktmpdir do |dir|
        path = File.join(dir, "code.rb")
        File.write(path, <<~RUBY)
          "hello".no_such_method
          [1, 2, 3].rotate(1, 2, 3)
        RUBY
        configuration = Rigor::Configuration.new("paths" => [path])

        sequential = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration,
            cache_store: Rigor::Cache::Store.new(root: File.join(dir, ".rigor-seq"))
          )
          guarded_run(runner).diagnostics
        end
        pool = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration,
            cache_store: Rigor::Cache::Store.new(root: File.join(dir, ".rigor-pool")), workers: 2
          )
          guarded_run(runner).diagnostics
        end

        # Both runs MUST flag the same `call.undefined-method` / `call.wrong-arity` diagnostics — proves the worker
        # dispatched through RBS without crashing.
        expect(diag_keys(pool).select { |k| %w[call.undefined-method call.wrong-arity].include?(k[3]) }).to eq(
          diag_keys(sequential).select { |k| %w[call.undefined-method call.wrong-arity].include?(k[3]) }
        )
      end
    end

    # ADR-15 Phase 4b.x — the no-cache_store degradation is a RACTOR-backend precondition: without the cache pre-warm a
    # worker's first reflection query would fall through to `RBS::EnvironmentLoader.new` and trip
    # `Ractor::IsolationError`. The fork backend copy-on-write inherits the parent's warm Environment and needs no
    # cache_store — its counterpart contract (no degradation) lives in `runner_fork_pool_spec.rb`. The guard fires
    # BEFORE any Ractor spawns, so pinning the backend here is deterministic and carries none of the pool's Bus-Error
    # exposure.
    it "degrades gracefully to sequential when the Ractor backend is configured without a cache_store" do
      original = ENV.fetch("RIGOR_POOL_BACKEND", nil)
      ENV["RIGOR_POOL_BACKEND"] = "ractor"
      Dir.mktmpdir do |dir|
        path = File.join(dir, "code.rb")
        File.write(path, "x = 1\n")
        # `effects: false`: a collecting run (the default since v0.5.0) is pinned to the fork pool and never
        # reaches the Ractor backend this example pins.
        configuration = Rigor::Configuration.new("paths" => [path], "effects" => false)
        result = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil, workers: 2
          )
          guarded_run(runner)
        end

        degraded = result.diagnostics.find { |d| d.rule == "pool-degraded" }
        expect(degraded).not_to be_nil
        expect(degraded.severity).to eq(:warning)
        expect(degraded.message).to include("requires a cache_store")
      end
    ensure
      original.nil? ? ENV.delete("RIGOR_POOL_BACKEND") : (ENV["RIGOR_POOL_BACKEND"] = original)
    end

    # Issue #1055 — a Ractor worker must survive its own CONSTRUCTOR. A class-level `@memo ||= …` is a
    # class-ivar WRITE, which a non-main Ractor may not perform; three of them
    # (`TemplateUnits.empty`, `Effects::Attribution.empty`, `FactStore::Target.local`) sat on the path
    # every worker takes for every project, so every worker died before analysing anything, the
    # coordinator degraded the whole file set to in-process re-analysis, and the backend was unusable
    # independently of Ruby Bug #22075. This builds ONE session in ONE Ractor — the failure was in
    # construction, not in concurrency, so the pin needs neither a pool nor a file loop, and carries none
    # of the concurrent-Ractor UAF exposure a real pooled run does. It lives in this file, rather than in
    # the main suite, because it spawns a Ractor at all.
    it "builds a WorkerSession inside a non-main Ractor without tripping Ractor::IsolationError (#1055)" do
      require "rigor/analysis/worker_session"
      Rigor::Environment::ClassRegistry.default
      configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)

      outcome = Ractor.new(configuration) do |shareable_configuration|
        Rigor::Analysis::WorkerSession.new(configuration: shareable_configuration, cache_store: nil)
        :built
      rescue Exception => e # rubocop:disable Lint/RescueException
        # Returned rather than raised so a failure reads as the class and message, not as a
        # `Ractor::RemoteError` wrapper.
        "#{e.class}: #{e.message}".freeze
      end.value

      expect(outcome).to eq(:built)
    end

    # Issue #1956 — the same construction, now with bundled plugins. A worker materialises each plugin and
    # reads its class-level declarations (`dynamic_returns`, `producers`, `node_rules`, the
    # node-file-context block, `narrowing_facts_rules`, the manifest, and rigor-ffi's binding-recognizer
    # table); each holds author Procs, so each read raised `Ractor::IsolationError` until the coordinator
    # shared them on the main Ractor first. One session in one Ractor, for the reason given above.
    it "materialises bundled plugins inside a non-main Ractor once their declarations are shared (#1956)" do # rubocop:disable RSpec/ExampleLength
      require "rigor/analysis/worker_session"
      %w[rigor-ffi rigor-dry-schema rigor-rbnacl].each do |gem_name|
        lib = File.expand_path("../../../plugins/#{gem_name}/lib", __dir__)
        $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
        require gem_name
      end
      # A manifest-borne callable is the author's to make shareable; a lambda is not, until shared.
      synthesizing = Class.new(Rigor::Plugin::Base) do
        manifest(id: "pool-synthesizer", version: "0.1.0", source_rbs_synthesizer: ->(*) {})
      end
      stub_const("RunnerPoolSynthesizerPlugin", synthesizing)
      classes = [Rigor::Plugin::FFI, Rigor::Plugin::DrySchema, Rigor::Plugin::RbNaCl, synthesizing]
      classes.each { |klass| klass.send(:share_declarations_for_ractors!) }
      Rigor::Environment::ClassRegistry.default
      configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      blueprints = classes.map { |klass| Rigor::Plugin::Blueprint.new(klass_name: klass) }.freeze

      outcome = Ractor.new(configuration, blueprints) do |shareable_configuration, shareable_blueprints|
        Rigor::Analysis::WorkerSession.new(
          configuration: shareable_configuration, cache_store: nil, plugin_blueprints: shareable_blueprints
        )
        shareable_blueprints.each do |blueprint|
          klass = Object.const_get(blueprint.klass_name)
          [klass.manifest, klass.producers, klass.node_rules, klass.node_file_context_block,
           klass.dynamic_returns, klass.narrowing_facts_rules]
        end
        Rigor::Plugin::FFI.binding_recognizers.map(&:name)
      rescue Exception => e # rubocop:disable Lint/RescueException
        "#{e.class}: #{e.message}".freeze
      end.value

      expect(outcome).to eq([:sodium_function])
    ensure
      Rigor::Plugin.unregister!
    end

    # Issue #1956 — a declaration Proc that touches an outer local cannot be isolated: one that reads an
    # unshareable local makes `Ractor.make_shareable` raise `Ractor::IsolationError`, one that assigns a local
    # makes it raise `ArgumentError`. The coordinator finds either on the main Ractor, before any worker spawns,
    # and declines the pool with a row naming the plugin; the run is analysed sequentially rather than crashing.
    {
      "reads an unshareable outer local" => :read,
      "assigns an outer local" => :write
    }.each do |shape, kind|
      it "declines the Ractor pool with a pool-degraded row when a plugin block #{shape} (#1956)" do # rubocop:disable RSpec/ExampleLength
        original = ENV.fetch("RIGOR_POOL_BACKEND", nil)
        ENV["RIGOR_POOL_BACKEND"] = "ractor"
        Rigor::Plugin.unregister!
        captured = +"unshareable"
        calls = 0
        plugin_class = Class.new(Rigor::Plugin::Base) do
          manifest(id: "pool-unshareable", version: "0.1.0")
          if kind == :read
            dynamic_return(methods: [:never_called]) { |_call_node, _scope| captured.then { nil } }
          else
            dynamic_return(methods: [:never_called]) { |_call_node, _scope| (calls += 1).then { nil } }
          end
        end
        stub_const("RunnerPoolUnshareablePlugin", plugin_class)

        Dir.mktmpdir do |dir|
          path = File.join(dir, "code.rb")
          File.write(path, "x = 1\n")
          configuration = Rigor::Configuration.new("paths" => [path], "plugins" => ["rigor-pool-unshareable"])
          requirer = lambda do |_name|
            Rigor::Plugin.register(plugin_class)
            true
          end
          result = Dir.chdir(dir) do
            runner = Rigor::Analysis::Runner.new(
              configuration: configuration,
              cache_store: Rigor::Cache::Store.new(root: File.join(dir, ".rigor")),
              plugin_requirer: requirer, workers: 2
            )
            guarded_run(runner)
          end

          degraded = result.diagnostics.select { |d| d.rule == "pool-degraded" }
          expect(degraded.size).to eq(1)
          expect(degraded.first.message).to include("RunnerPoolUnshareablePlugin", "cannot share")
        end
      ensure
        Rigor::Plugin.unregister!
        original.nil? ? ENV.delete("RIGOR_POOL_BACKEND") : (ENV["RIGOR_POOL_BACKEND"] = original)
      end
    end

    it "preserves original path order even when workers complete out of order" do
      Dir.mktmpdir do |dir|
        # Each file emits a parse-error diagnostic so the per-file output is deterministic; the resulting diagnostic
        # stream's `path` sequence MUST match the input path order.
        paths = Array.new(5) do |i|
          path = File.join(dir, "broken_#{i}.rb")
          File.write(path, "def broken_#{i}\n")
          path
        end
        configuration = Rigor::Configuration.new("paths" => paths)

        pool = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: Rigor::Cache::Store.new(root: File.join(dir,
                                                                                               ".rigor")), workers: 3
          )
          guarded_run(runner).diagnostics
        end

        observed_path_order = pool.map(&:path).uniq
        expect(observed_path_order).to eq(paths)
      end
    end
  end

  describe "plugin lifecycle replay across the pool" do
    let(:plugin_class) do
      Class.new(Rigor::Plugin::Base) do
        manifest(id: "pool-plugin", version: "0.1.0")

        def diagnostics_for_file(path:, scope:, root:) # rubocop:disable Lint/UnusedMethodArgument
          [
            Rigor::Analysis::Diagnostic.new(
              path: path, line: 1, column: 1,
              message: "pool plugin saw #{File.basename(path)}",
              severity: :info, rule: "pool-rule"
            )
          ]
        end
      end
    end

    before do
      Rigor::Plugin.unregister!
      stub_const("RunnerPoolStubPlugin", plugin_class)
    end

    after { Rigor::Plugin.unregister! }

    it "stamps plugin-emitted diagnostics from per-worker instances" do # rubocop:disable RSpec/ExampleLength
      Dir.mktmpdir do |dir|
        paths = Array.new(3) do |i|
          path = File.join(dir, "file_#{i}.rb")
          File.write(path, "x = #{i}\n")
          path
        end
        configuration = Rigor::Configuration.new(
          "paths" => paths,
          "plugins" => ["rigor-pool-plugin"]
        )
        requirer = lambda do |_name|
          Rigor::Plugin.register(plugin_class)
          true
        end

        result = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration,
            cache_store: Rigor::Cache::Store.new(root: File.join(dir, ".rigor")),
            plugin_requirer: requirer, workers: 2
          )
          guarded_run(runner)
        end

        plugin_diags = result.diagnostics.select { |d| d.rule == "pool-rule" }
        expect(plugin_diags.size).to eq(3)
        expect(plugin_diags.map(&:source_family).uniq).to eq(["plugin.pool-plugin"])
        expect(plugin_diags.map { |d| File.basename(d.path) }.sort).to eq(%w[file_0.rb file_1.rb file_2.rb])
      end
    end

    it "deduplicates per-worker plugin#prepare errors to a single diagnostic" do # rubocop:disable RSpec/ExampleLength
      raising_class = Class.new(Rigor::Plugin::Base) do
        manifest(id: "pool-prepare-raises", version: "0.1.0")

        def prepare(_services)
          raise StandardError, "prepare boom"
        end
      end
      stub_const("RunnerPoolPrepareRaises", raising_class)

      Dir.mktmpdir do |dir|
        path = File.join(dir, "code.rb")
        File.write(path, "x = 1\n")
        configuration = Rigor::Configuration.new(
          "paths" => [path],
          "plugins" => ["rigor-pool-prepare-raises"]
        )
        requirer = lambda do |_name|
          Rigor::Plugin.register(raising_class)
          true
        end

        result = Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration,
            cache_store: Rigor::Cache::Store.new(root: File.join(dir, ".rigor")),
            plugin_requirer: requirer, workers: 3
          )
          guarded_run(runner, allow_plugin_crash: true)
        end

        prepare_errors = result.diagnostics.select do |d|
          d.rule == "runtime-error" &&
            d.source_family == :plugin_loader &&
            d.message.include?("pool-prepare-raises")
        end
        # 3 workers, each runs `prepare` and raises; the coordinator keeps only the first worker's snapshot.
        expect(prepare_errors.size).to eq(1)
      end
    end
  end
end
