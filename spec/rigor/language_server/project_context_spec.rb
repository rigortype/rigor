# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "digest"

require "rigor/language_server"
require "rigor/configuration"
require "rigor/analysis/project_scan"
require "rigor/analysis/dependency_source_inference"
require "rigor/inference/synthetic_method_index"
require "rigor/analysis/buffer_binding"
require "rigor/reflection/definition_sites"

RSpec.describe Rigor::LanguageServer::ProjectContext do
  let(:configuration) { Rigor::Configuration.new("paths" => []) }
  let(:context) { described_class.new(configuration: configuration) }

  describe "#environment" do
    it "lazy-builds the Environment and memoises it across calls" do
      env_a = context.environment
      env_b = context.environment

      expect(env_b).to equal(env_a)
    end
  end

  describe "#cache_store" do
    it "returns a read-only Cache::Store rooted at configuration.cache_path" do
      store = context.cache_store

      expect(store).to be_a(Rigor::Cache::Store)
      expect(store.read_only?).to be(true)
      expect(store.root).to eq(configuration.cache_path)
    end

    it "memoises across calls" do
      expect(context.cache_store).to equal(context.cache_store)
    end
  end

  describe "#project_scan" do
    it "lazy-builds the Analysis::ProjectScan and memoises it across calls" do
      scan_a = context.project_scan
      scan_b = context.project_scan

      expect(scan_a).to be_a(Rigor::Analysis::ProjectScan)
      expect(scan_b).to equal(scan_a)
    end

    it "exposes the empty pre-pass state for a project with no plugins / deps / pre_eval" do
      scan = context.project_scan

      expect(scan.plugin_registry).to be_empty
      expect(scan.dependency_source_index).to eq(Rigor::Analysis::DependencySourceInference::Index::EMPTY)
      expect(scan.synthetic_method_index).to eq(Rigor::Inference::SyntheticMethodIndex::EMPTY)
      expect(scan.plugin_prepare_diagnostics).to eq([])
      expect(scan.pre_eval_diagnostics).to eq([])
    end
  end

  # Issue #1700 — the vendored `prime` signatures are gated on a `require "prime"`; an open buffer that gains
  # or drops one rebuilds the environment, since neither `didSave` nor a `.rb` edit reaches
  # `workspace/didChangeWatchedFiles`.
  describe "#note_buffers" do
    around do |example|
      Dir.mktmpdir("rigor-lsp-features-") { |dir| Dir.chdir(dir) { example.run } }
    end

    let(:configuration) { Rigor::Configuration.new("paths" => %w[lib]) }
    let(:path) { File.expand_path("lib/a.rb") }

    before do
      FileUtils.mkdir_p("lib")
      File.write("lib/a.rb", "p 12\n")
    end

    def prime_loaded?(environment)
      !environment.singleton_for_name("Prime").nil?
    end

    it "rebuilds the environment only when a buffer changes the required-feature set" do
      expect(prime_loaded?(context.environment)).to be(false)

      expect { context.note_buffers(path => "p 13\n") }.not_to change(context, :generation)
      expect { context.note_buffers(path => "require 'prime'\np 12\n") }.to change(context, :generation).by(1)
      expect(prime_loaded?(context.environment)).to be(true)

      expect { context.note_buffers(path => "p 12\n") }.to change(context, :generation).by(1)
      expect(prime_loaded?(context.environment)).to be(false)
    end

    # Issue #2174 — a shipped feature counts only when it can open a class the project declares.
    it "keeps the environment when a buffer requires a library no project class is named for" do
      context.environment
      expect { context.note_buffers(path => "require 'json'\np 12\n") }.not_to change(context, :generation)
    end

    it "rebuilds it when the required library declares a class the project reopens" do
      File.write("lib/m.rb", "class Matrix\nend\n")
      context.environment
      expect { context.note_buffers(path => "require 'matrix'\np 12\n") }.to change(context, :generation).by(1)
    end

    it "rebuilds it when the required library declares a class only the project's signatures reopen" do
      FileUtils.mkdir_p("sig")
      File.write("sig/ripper.rbs", "class Ripper\nend\n")
      context.environment
      expect { context.note_buffers(path => "require 'ripper'\np 12\n") }.to change(context, :generation).by(1)
    end

    # Issue #3731 — the environment and its features are read together: a reset inside the feature scan leaves the
    # features the environment was built with to compare against, so it is no feature change.
    it "reads the environment and its features together, so a reset inside the scan changes no feature" do
      context.environment
      reset = false
      allow(Rigor::LanguageServer::WorldWatch).to receive(:required_features).and_wrap_original do |original, *args|
        context.send(:reset_world) unless reset
        reset = true
        original.call(*args)
      end

      expect { context.note_buffers({}) }.not_to change(context, :generation)
    end

    it "reads a buffer in place of its file on disk" do
      File.write("lib/a.rb", "require 'prime'\n")
      context.note_buffers(path => "p 12\n")

      expect(context.required_features).to be_empty
    end
  end

  describe "#invalidate!" do
    it "bumps the generation counter" do
      expect { context.invalidate! }.to change(context, :generation).by(1)
    end

    it "drops the cached Environment so the next read rebuilds" do
      env_before = context.environment
      context.invalidate!
      env_after = context.environment

      expect(env_after).not_to equal(env_before)
    end

    it "drops the cached ProjectScan so the next read rebuilds" do
      scan_before = context.project_scan
      context.invalidate!
      scan_after = context.project_scan

      expect(scan_after).not_to equal(scan_before)
    end

    it "keeps the cache_store across invalidations (content-addressed)" do
      store_before = context.cache_store
      context.invalidate!

      expect(context.cache_store).to equal(store_before)
    end
  end

  # #246 — the save round's state. The session lives as long as the context, is seeded from an on-disk
  # snapshot when a terminal `rigor check --incremental` left one, and is NEVER written back: writing shared
  # state would race the way the read-only cache_store above already declines to.
  describe "#project_diagnostics" do
    # `project_dir` is set by the around hook; a `let` cannot own it because the directory must exist for the
    # duration of the example and be removed after.
    attr_reader :project_dir

    around do |example|
      Dir.mktmpdir("rigor-lsp-context-") do |dir|
        @project_dir = dir
        File.write(File.join(dir, "widget.rb"), "class Widget\n  def name\n    1\n  end\nend\n")
        File.write(File.join(dir, "other.rb"), "class Other\n  def go\n    Widget.new.name.upcase\n  end\nend\n")
        Dir.chdir(dir) { example.run }
      end
    end

    let(:configuration) { Rigor::Configuration.new("paths" => [project_dir]) }

    it "reports the whole project, including a file the caller never named" do
      messages = context.project_diagnostics.map(&:message)

      expect(messages).to include(a_string_matching(/undefined method `upcase'/))
    end

    it "primes once and rechecks after — the second call reuses the session" do
      context.project_diagnostics
      session = context.send(:instance_variable_get, :@incremental_session)
      allow(session).to receive(:recheck).and_call_original

      context.project_diagnostics

      expect(session).to have_received(:recheck).once
      expect(context.send(:instance_variable_get, :@incremental_session)).to equal(session)
    end

    it "picks up an edit made between rounds" do
      expect(context.project_diagnostics.map(&:message)).to include(a_string_matching(/upcase/))
      File.write(File.join(project_dir, "widget.rb"), "class Widget\n  def name\n    \"w\"\n  end\nend\n")

      expect(context.project_diagnostics.map(&:message)).not_to include(a_string_matching(/upcase/))
    end

    it "never writes the incremental snapshot" do
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: configuration.cache_path)
      context.project_diagnostics
      context.project_diagnostics

      expect(File.exist?(snapshot.path)).to be(false)
    end

    it "drops the session on invalidate! — its cache outlived the environment it was computed against" do
      context.project_diagnostics
      session = context.send(:instance_variable_get, :@incremental_session)
      context.invalidate!

      expect(context.send(:instance_variable_get, :@incremental_session)).to be_nil
      context.project_diagnostics
      expect(context.send(:instance_variable_get, :@incremental_session)).not_to equal(session)
    end
  end

  # #1613 — a long-lived session must notice a change to the incremental snapshot's inputs without an explicit
  # invalidate!: the editor may send only didSave / didChange, and the server registers no file watchers.
  describe "#project_diagnostics after a fingerprint-input change" do
    let(:project_dir) { File.realpath(Dir.mktmpdir("rigor-lsp-fingerprint-")) }
    let(:config_path) { File.join(project_dir, ".rigor.yml") }
    let(:loader) { -> { Rigor::Configuration.load(config_path) } }
    let(:context) { described_class.new(configuration: loader.call, configuration_loader: loader) }

    around do |example|
      FileUtils.mkdir_p(File.join(project_dir, "sig"))
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  def bar: (Integer) -> Integer\nend\n")
      File.write(File.join(project_dir, "a.rb"), "class Foo\n  def bar(x) = x\nend\nFoo.new.bar(\"s\")\n")
      Dir.chdir(project_dir) { example.run }
    ensure
      FileUtils.remove_entry(project_dir)
    end

    def messages(ctx = context) = ctx.project_diagnostics.map { |d| [d.path, d.message] }

    def cold
      messages(described_class.new(configuration: loader.call))
    end

    def write_config(extra = "")
      File.write(config_path, "paths:\n  - #{project_dir}\n#{extra}")
    end

    before { write_config }

    def rebaselines?
      session = context.instance_variable_get(:@incremental_session)
      yield
      context.project_diagnostics
      !context.instance_variable_get(:@incremental_session).equal?(session)
    end

    it "reports the sig mismatch, then drops it when sig/foo.rbs is edited" do
      expect(messages.map(&:last)).to include(a_string_matching(/argument type mismatch/))
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  def bar: (String) -> String\nend\n")

      expect(messages).to eq([])
      expect(messages).to eq(cold)
    end

    it "matches a cold run after a pre_eval: file changes" do
      File.write(File.join(project_dir, "pre.rb"), "class Foo\n  def bar(x) = x\nend\n")
      write_config("pre_eval:\n  - pre.rb\n")
      messages
      File.write(File.join(project_dir, "pre.rb"), "class Foo\n  def bar(x) = x.to_s\n  def baz = 1\nend\n")

      expect(rebaselines? { nil }).to be(true)
      expect(messages).to eq(cold)
    end

    it "matches a cold run and re-baselines after the configured lockfile changes" do
      lock = File.join(project_dir, "my.lock")
      File.write(lock, "one\n")
      write_config("bundler:\n  lockfile: #{lock}\n")
      messages
      expect(rebaselines? { File.write(lock, "two\n") }).to be(true)
      expect(messages).to eq(cold)
    end

    it "matches a cold run and re-baselines after .rigor.yml changes" do
      messages
      expect(rebaselines? { write_config("disable:\n  - call.argument-type-mismatch\n") }).to be(true)
      expect(messages).to eq([])
      expect(messages).to eq(cold)
    end

    it "re-baselines when sig/foo.rbs changes" do
      messages
      sig = File.join(project_dir, "sig", "foo.rbs")

      expect(rebaselines? { File.write(sig, "class Foo\n  def bar: (String) -> String\nend\n") }).to be(true)
    end

    # #3658 — a position request builds the environment before the first round. The round compares its key with the
    # one that environment was built under, so an input edited in between is not recorded as the environment's own.
    it "re-baselines at the first round when sig/foo.rbs changed after the environment was built" do
      environment = context.environment
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  def bar: (String) -> String\nend\n")

      expect(messages).to eq([])
      expect(context.environment.equal?(environment)).to be(false)
      expect(messages).to eq(cold)
    end

    # The round's key is the world key of the world it rebuilds, so the environment the round builds does not take
    # another.
    it "takes the key once in a round that re-baselines" do
      messages
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  def bar: (String) -> String\nend\n")
      allow(Rigor::Cache::IncrementalSnapshot).to receive(:fingerprint).and_call_original

      expect(rebaselines? { nil }).to be(true)
      expect(Rigor::Cache::IncrementalSnapshot).to have_received(:fingerprint).once
    end

    it "keeps the environment a position request built when the first round finds its inputs unchanged" do
      environment = context.environment

      expect(messages.map(&:last)).to include(a_string_matching(/argument type mismatch/))
      expect(context.environment.equal?(environment)).to be(true)
    end

    # #2517 — a selected core is an input the session reads like `sig/`, so regenerating it in place reaches the
    # next save round.
    it "matches a cold run after a file of the selected core_root: changes" do
      core = File.join(project_dir, "core")
      FileUtils.cp_r(RBS::EnvironmentLoader::DEFAULT_CORE_ROOT.to_s, core)
      string = File.join(core, "string.rbs")
      upstream = File.read(string)
      File.write(string, upstream.sub("  def strip: (*selector) -> String", "  def strip: () -> String"))
      File.write(File.join(project_dir, "b.rb"), "\" text \".strip(\" \")\n")
      write_config("core_root: core\n")
      expect(messages.map(&:last)).to include(a_string_matching(/wrong number of arguments to `strip'/))

      expect(rebaselines? { File.write(string, upstream) }).to be(true)
      expect(messages.map(&:last)).not_to include(a_string_matching(/`strip'/))
      expect(messages).to eq(cold)
    end

    it "keeps the recheck path when nothing changed" do
      messages
      session = context.instance_variable_get(:@incremental_session)
      allow(session).to receive(:recheck).and_call_original

      context.project_diagnostics

      expect(session).to have_received(:recheck).once
      expect(context.instance_variable_get(:@incremental_session)).to equal(session)
    end

    it "re-baselines when the fingerprint cannot be computed" do
      messages
      session = context.instance_variable_get(:@incremental_session)
      allow(Rigor::Cache::IncrementalSnapshot).to receive(:fingerprint).and_return(nil)

      context.project_diagnostics

      expect(context.instance_variable_get(:@incremental_session)).not_to equal(session)
    end

    it "does not bump the generation when it re-baselines" do
      messages
      generation = context.generation
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  def bar: (String) -> String\nend\n")
      context.project_diagnostics

      expect(context.generation).to eq(generation)
    end

    # #3665 — the editor collects effects only under `effects.lsp: true`, so both blocks carry it.
    it "re-baselines when only the effects: block of .rigor.yml changes" do
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  %a{pure} def bar: () -> nil\nend\n")
      File.write(File.join(project_dir, "a.rb"), "class Foo\n  def bar\n    puts 1\n  end\nend\n")
      write_config("effects:\n  lsp: true\n")
      messages
      session = context.instance_variable_get(:@incremental_session)
      write_config("effects:\n  lsp: true\n  snapshot:\n    reach: [rails-controllers]\n")
      rebaselined = messages

      expect(context.instance_variable_get(:@incremental_session)).not_to equal(session)
      expect(rebaselined).to eq(cold)
    end

    # #3665 — `effects.lsp` alone switches editor collection, and the `effects:` identity digest leaves `lsp` out;
    # `""` (no key, on by default since v0.5.0) and `effects: {}` digest alike too. Each pair, in both directions,
    # re-baselines to what a cold round answers.
    {
      "effects.lsp" => ["effects: {}\n", "effects:\n  lsp: true\n"],
      "effects.lsp against an absent effects: key" => ["", "effects:\n  lsp: true\n"]
    }.each do |what, (one, other)|
      it "re-baselines when only #{what} changes, in both directions" do
        File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  %a{pure} def bar: () -> nil\nend\n")
        File.write(File.join(project_dir, "a.rb"), "class Foo\n  def bar\n    puts 1\n  end\nend\n")
        answers = [one, other, one].map do |config|
          write_config(config)
          warm = messages
          expect(warm).to eq(cold), "warm round under #{config.inspect} differs from a cold one"
          warm
        end

        expect(answers[0]).not_to eq(answers[1])
      end
    end

    # #3665 — with collection on and `effects.lsp` off, the editor prints no `effect.*` row: the envelope pass does
    # not run, because the editor does not collect.
    it "prints no effect.* diagnostic under a written effects: block with effects.lsp off" do
      File.write(File.join(project_dir, "sig", "foo.rbs"), "class Foo\n  %a{pure} def bar: () -> nil\nend\n")
      File.write(File.join(project_dir, "a.rb"), "class Foo\n  def bar\n    puts 1\n  end\nend\n")
      write_config("effects: {}\n")

      expect(context.project_diagnostics.map(&:rule).grep(/\Aeffect\./)).to eq([])
    end

    it "keeps rechecking when the fingerprint was already uncomputable at priming" do
      allow(Rigor::Cache::IncrementalSnapshot).to receive(:fingerprint).and_return(nil)
      messages
      session = context.instance_variable_get(:@incremental_session)

      context.project_diagnostics

      expect(context.instance_variable_get(:@incremental_session)).to equal(session)
    end

    it "re-baselines when an uncomputable fingerprint becomes computable" do
      allow(Rigor::Cache::IncrementalSnapshot).to receive(:fingerprint).and_return(nil)
      messages
      session = context.instance_variable_get(:@incremental_session)
      allow(Rigor::Cache::IncrementalSnapshot).to receive(:fingerprint).and_call_original

      context.project_diagnostics

      expect(context.instance_variable_get(:@incremental_session)).not_to equal(session)
    end

    it "keeps the old configuration and session when the loader raises" do
      messages
      session = context.instance_variable_get(:@incremental_session)
      configuration = context.configuration
      raising = described_class.new(configuration: configuration, configuration_loader: -> { raise "bad yaml" })
      raising.project_diagnostics
      raising_session = raising.instance_variable_get(:@incremental_session)
      raising.project_diagnostics

      expect(raising.configuration).to equal(configuration)
      expect(raising.instance_variable_get(:@incremental_session)).to equal(raising_session)
      expect(context.instance_variable_get(:@incremental_session)).to equal(session)
    end

    it "drops the cache store on a re-baseline so a cache path change takes effect" do
      messages
      store = context.cache_store
      write_config("cache:\n  path: #{File.join(project_dir, 'other-cache')}\n")
      context.project_diagnostics

      expect(context.cache_store).not_to equal(store)
      expect(context.cache_store.root).to eq(File.join(project_dir, "other-cache"))
    end
  end

  # Issue #3731 (#3730) — a request thread, a publish and the save round each read the world, so a reset can land while
  # a build runs, and two readers can ask for a field nobody built yet. Each interleaving is driven by queues: the held
  # call pushes to `entered` and blocks on `release` until the example lets it go. Every thread is joined with a bound,
  # so an interleaving that deadlocks fails instead of hanging the suite.
  describe "world builds racing a reset" do
    around do |example|
      Dir.mktmpdir("rigor-lsp-race-") do |dir|
        Dir.chdir(dir) do
          FileUtils.mkdir_p("lib")
          example.run
        end
      end
    end

    let(:threads) { [] }

    after { threads.each(&:kill) }

    def spawn(&)
      Thread.new(&).tap do |thread|
        thread.report_on_exception = false
        threads << thread
      end
    end

    def joined(thread)
      raise "the thread did not finish: it waits on a build that never ends" unless thread.join(120)

      thread.value
    end

    # Holds the first call of `receiver.name` until released, and keeps what each call answered, the first call's
    # under `:first`.
    def hold_first(receiver, name)
      held = { entered: Queue.new, release: Queue.new, calls: 0 }
      lock = Mutex.new
      allow(receiver).to receive(name).and_wrap_original do |original, *args, **kwargs, &block|
        first = lock.synchronize { (held[:calls] += 1) == 1 }
        if first
          held[:entered] << true
          held[:release].pop
        end
        original.call(*args, **kwargs, &block).tap { |answer| held[:first] = answer if first }
      end
      held
    end

    # Runs `request` on its own thread right after the first reset's advance, while the reset's caller waits for it.
    def after_advance(context, &request)
      fired = false
      allow(context.instance_variable_get(:@world)).to receive(:advance).and_wrap_original do |original, &block|
        original.call(&block).tap do
          joined(spawn { request.call }) unless fired
          fired = true
        end
      end
    end

    def loaded_context(yaml)
      File.write(".rigor.yml", yaml)
      loader = -> { Rigor::Configuration.load(".rigor.yml") }
      described_class.new(configuration: loader.call, configuration_loader: loader)
    end

    def hover_type(context)
      table = Rigor::LanguageServer::BufferTable.new
      uri = "file://#{File.expand_path('lib/a.rb')}"
      table.open(uri: uri, bytes: File.read("lib/a.rb"), version: 1)
      hover = Rigor::LanguageServer::HoverProvider.new(buffer_table: table, project_context: context)
      hover.provide(uri: uri, line: 1, character: 0).dig(:contents, :value)[/^# Type\n(.*)$/, 1]
    end

    # The #3728 review's repro: a position request's cold build blocks while `.rigor.yml` changes and a save round runs.
    {
      "added" => ["paths: [lib]\n", "paths: [lib]\nlibraries: [prime]\n", "Array[Integer]"],
      "removed" => ["paths: [lib]\nlibraries: [prime]\n", "paths: [lib]\n", "Dynamic[top]"]
    }.each do |what, (before, after, type)|
      it "answers a hover from the new .rigor.yml when libraries: [prime] is #{what} under a cold build" do
        File.write("lib/a.rb", "x = Prime.first(3)\nx\n")
        context = loaded_context(before)
        build = hold_first(Rigor::ProjectEnvironment, :for_scan)
        request = spawn { context.environment }
        build[:entered].pop
        File.write(".rigor.yml", after)
        joined(spawn { context.project_diagnostics })
        build[:release] << true

        expect(joined(request)).to equal(context.environment)
        expect(hover_type(context)).to eq(type)
        context.project_diagnostics
        expect(hover_type(context)).to eq(type)
      end
    end

    {
      environment: [Rigor::ProjectEnvironment, :for_scan],
      project_scan: [Rigor::Analysis::ProjectScan, :new]
    }.each do |field, (receiver, name)|
      it "builds the #{field} once for two readers of a cold context, the second waiting on the first" do
        context = described_class.new(configuration: Rigor::Configuration.new("paths" => []))
        build = hold_first(receiver, name)
        first = spawn { context.public_send(field) }
        build[:entered].pop
        second = spawn { context.public_send(field) }
        Thread.pass until second.stop?
        # Still waiting with the build held well past a short timeout: the wait is not a bounded one that then builds.
        expect(second.join(0.5)).to be_nil
        build[:release] << true

        expect(joined(second)).to equal(joined(first))
        expect(build[:calls]).to eq(1)
      end
    end

    it "discards a project scan a reset overtook, and answers the one built after it" do
      context = described_class.new(configuration: Rigor::Configuration.new("paths" => %w[lib]))
      build = hold_first(Rigor::Analysis::ProjectScan, :new)
      request = spawn { context.project_scan }
      build[:entered].pop
      context.invalidate!
      build[:release] << true
      scan = joined(request)

      expect(scan).not_to equal(build[:first])
      expect(context.project_scan).to equal(scan)
    end

    it "discards a cache store built from the old .rigor.yml after a save round moved the cache path" do
      context = loaded_context("paths: [lib]\ncache:\n  path: old-cache\n")
      build = hold_first(Rigor::Cache::Store, :new)
      request = spawn { context.cache_store }
      build[:entered].pop
      File.write(".rigor.yml", "paths: [lib]\ncache:\n  path: new-cache\n")
      joined(spawn { context.project_diagnostics })
      build[:release] << true
      store = joined(request)

      expect(build[:first].root).to end_with("old-cache")
      expect(store.root).to end_with("new-cache")
      expect(context.cache_store).to equal(store)
    end

    it "discards an incremental session a reset overtook, and primes the one built after it" do
      File.write("lib/a.rb", "p 12\n")
      context = described_class.new(configuration: Rigor::Configuration.new("paths" => %w[lib]))
      build = hold_first(Rigor::Analysis::IncrementalSession, :new)
      round = spawn { context.project_diagnostics }
      build[:entered].pop
      context.invalidate!
      build[:release] << true
      joined(round)

      session = context.instance_variable_get(:@incremental_session)
      expect(session).not_to equal(build[:first])
      expect(session.instance_variable_get(:@environment)).to equal(context.environment)
    end

    # A request right after a save round's reset builds the new world from the configuration the round reloaded, and on
    # the store that configuration names: the reload is published before the reset, and the reset drops the store.
    it "builds the store a request reads right after a save round's reset from the reloaded .rigor.yml" do
      context = loaded_context("paths: [lib]\ncache:\n  path: old-cache\n")
      context.cache_store
      File.write(".rigor.yml", "paths: [lib]\ncache:\n  path: new-cache\n")
      after_advance(context) { context.cache_store }
      context.project_diagnostics

      expect(context.cache_store.root).to end_with("new-cache")
    end

    it "builds the environment a request reads right after a save round's reset on the reloaded store" do
      context = loaded_context("paths: [lib]\ncache:\n  path: old-cache\n")
      context.cache_store
      File.write(".rigor.yml", "paths: [lib]\ncache:\n  path: new-cache\n")
      after_advance(context) { context.environment }
      context.project_diagnostics

      expect(context.environment.rbs_loader.cache_store.root).to end_with("new-cache")
    end

    # A reset clears the world under the lock its epoch moves under: a build that installs just before the reset is
    # cleared by it, not left behind for the world after it.
    it "clears inside the reset's advance a field a build installed just before it" do
      context = described_class.new(configuration: Rigor::Configuration.new("paths" => []))
      build = hold_first(Rigor::ProjectEnvironment, :for_scan)
      request = spawn { context.environment }
      build[:entered].pop
      stale = nil
      allow(context.instance_variable_get(:@world)).to receive(:advance).and_wrap_original do |original, &block|
        build[:release] << true
        stale = joined(request)
        original.call(&block)
      end
      context.invalidate!

      expect(stale).to be_a(Rigor::Environment)
      expect(context.environment).not_to equal(stale)
    end

    # A reset can land between `note_buffers`' read of the environment and its feature scan, and leave a world nothing
    # else has built yet. The scan takes the world key first there too, so an edit after it moves the key the next
    # round compares, and the round rebuilds the environment.
    it "takes the world key before a feature scan note_buffers starts in a world nothing else built" do
      File.write("lib/a.rb", "p 12\n")
      context = described_class.new(configuration: Rigor::Configuration.new("paths" => %w[lib]))
      context.environment
      reset = false
      allow(context.instance_variable_get(:@world)).to receive(:synchronize).and_wrap_original do |original, &block|
        original.call(&block).tap do
          context.send(:reset_world) unless reset
          reset = true
        end
      end
      context.note_buffers({})
      File.write("lib/a.rb", "require 'prime'\np 12\n")
      2.times { context.project_diagnostics }

      expect(context.environment.singleton_for_name("Prime")).not_to be_nil
    end

    # The world key is taken before the environment reads anything, so a file that gains `require "prime"` while the
    # environment is built moves the key the next round compares, and the round rebuilds the environment.
    it "rebuilds at the next round an environment whose required-feature scan an edit overtook" do
      File.write("lib/a.rb", "p 12\n")
      context = described_class.new(configuration: Rigor::Configuration.new("paths" => %w[lib]))
      allow(Rigor::Environment::RequiredFeatures).to receive(:feature_files).and_wrap_original do |original, *args|
        original.call(*args).tap { File.write("lib/a.rb", "require 'prime'\np 12\n") }
      end
      expect(context.environment.singleton_for_name("Prime")).to be_nil

      context.project_diagnostics
      expect(context.environment.singleton_for_name("Prime")).not_to be_nil
    end
  end

  # Issue #2147 — the per-buffer publish's cross-file seed: the project's files walked once per generation, the
  # buffer's own file re-walked from its bytes.
  # Issue #2728 — the signature action hands these to `rigor sig-gen`'s generator in place of its own project walk.
  describe "#project_tables_for" do
    # Each walk parses its own trees, so a node compares by its class and place. A def served from a seed bundle is a
    # `DefHandle` the resolver parses on first use (ADR-85), and has no `discovered_def_nestings` row:
    # `DiscoveryIndex` rehydrates the nesting from the node.
    def comparable(value)
      case value
      when Prism::DefNode, Rigor::Inference::DefHandle then [:def, value.name.to_s]
      when Prism::Node then [value.class, value.location.start_offset]
      when Hash then value.except(:discovered_def_nestings).to_h { |key, item| [comparable(key), comparable(item)] }
      when Set, Array then value.map { |item| comparable(item) }
      else value.inspect
      end
    end

    it "is the tables sig-gen builds for a configured file, and nil for a file outside the configured paths" do
      Dir.mktmpdir("rigor-lsp-tables-") do |dir|
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        File.write(File.join(lib, "a.rb"), "class A\n  def x = B.new\nend\n")
        File.write(File.join(lib, "b.rb"), "class B\n  X = 1\nend\n")
        File.write(File.join(dir, "other.rb"), "class Other\nend\n")
        context = described_class.new(configuration: Rigor::Configuration.new("paths" => [lib]))

        expected = Rigor::Inference::ProjectSeedTables.for_paths(Rigor::Analysis::PathExpansion.configured_files(
                                                                   context.configuration
                                                                 ))
        expect(comparable(context.project_tables_for(File.join(lib, "a.rb")))).to eq(comparable(expected))
        expect(context.project_tables_for(File.join(dir, "other.rb"))).to be_nil
      end
    end
  end

  # #143 S2 — the fold view: the bundles of the fold a buffer's scope was seeded from. Bundles and folds are compared
  # by their small members only; a matcher's failure message would print the whole value.
  describe "#fold_view_for" do
    def lib_project(dir, files)
      lib = File.join(dir, "lib")
      FileUtils.mkdir_p(lib)
      files.each { |name, source| File.write(File.join(lib, name), source) }
      [lib, described_class.new(configuration: Rigor::Configuration.new("paths" => [lib]))]
    end

    it "hands back the bundles the scope was seeded from, the buffer's file under the buffer's bytes" do
      Dir.mktmpdir("rigor-lsp-fold-view-") do |dir|
        lib, context = lib_project(dir, "a.rb" => "class OnDisk\nend\n", "b.rb" => "class Base\nend\n")
        path = File.join(lib, "a.rb")
        bytes = "class InBuffer\n  def greet = 1\nend\n"

        view = context.fold_view_for(path: path, bytes: bytes)
        expect(view.scope.discovery.discovered_classes.keys).to include("Base", "InBuffer")
        expect(view.fold.bundles.keys).to contain_exactly(path, File.join(lib, "b.rb"))
        expect(view.fold.bundles.fetch(path).fetch(:digest)).to eq(Digest::SHA256.hexdigest(bytes))
        expect(view.fold.bundles.fetch(path).fetch(:classes).keys).to eq(["InBuffer"])
        expect(view.fold.renames).to eq({})
      end
    end

    it "folds once for the scope and the bundles" do
      Dir.mktmpdir("rigor-lsp-fold-view-") do |dir|
        lib, context = lib_project(dir, "a.rb" => "class A\nend\n")
        allow(Rigor::Protection::DiscoverySeed).to receive(:fold_for_buffer).and_call_original
        context.fold_view_for(path: File.join(lib, "a.rb"), bytes: "class A\nend\n")
        expect(Rigor::Protection::DiscoverySeed).to have_received(:fold_for_buffer).once
      end
    end

    it "is the fold #seeded_scope_for and #discovery_seed_for answer from" do
      Dir.mktmpdir("rigor-lsp-fold-view-") do |dir|
        lib, context = lib_project(dir, "a.rb" => "class A\nend\n", "b.rb" => "class Base\nend\n")
        path = File.join(lib, "a.rb")
        bytes = "class Edited\nend\n"
        physical = File.join(dir, "buffer.rb")
        File.write(physical, bytes)
        binding = Rigor::Analysis::BufferBinding.new(logical_path: path, physical_path: physical)

        classes = ->(tables) { tables.fetch(:discovered_classes).keys.sort }
        expect(classes.call(context.discovery_fold_for(binding).tables)).to eq(%w[Base Edited])
        expect(classes.call(context.discovery_seed_for(binding))).to eq(%w[Base Edited])
        expect(context.seeded_scope_for(path: path, bytes: bytes).discovery.discovered_classes.keys.sort)
          .to eq(%w[Base Edited])
      end
    end

    it "serves a site reader that reads the buffer's own `def` from the buffer's bytes" do
      Dir.mktmpdir("rigor-lsp-fold-view-") do |dir|
        lib, context = lib_project(dir, "a.rb" => "class C\nend\n", "b.rb" => "class C\n  def greet = :disk\nend\n")
        path = File.join(lib, "a.rb")
        bytes = "class C\n  def greet = :buffer\nend\n"
        view = context.fold_view_for(path: path, bytes: bytes)
        sites = Rigor::Reflection::DefinitionSites.for_fold(
          view.fold, source: ->(asked) { asked == path ? bytes : File.read(asked) }
        )
        found = sites.method_sites("C", :greet, :instance)
        expect([found.status, found.sites.map { |site| File.basename(site.path) }]).to eq([:whole, %w[a.rb b.rb]])
        expect(found.sites.first.digest).to eq(Digest::SHA256.hexdigest(bytes))
        # The file on disk is not what the fold read for the buffer's path.
        expect(Rigor::Reflection::DefinitionSites.for_fold(view.fold).method_sites("C", :greet, :instance).status)
          .to eq(:moved)
      end
    end

    it "keeps the bundle of the buffer's file on disk in the context, not the buffer's" do
      Dir.mktmpdir("rigor-lsp-fold-view-") do |dir|
        lib, context = lib_project(dir, "a.rb" => "class OnDisk\nend\n")
        path = File.join(lib, "a.rb")
        context.fold_view_for(path: path, bytes: "class InBuffer\nend\n")
        expect(context.send(:discovery_bundles).fetch(path).fetch(:classes).keys).to eq(["OnDisk"])
      end
    end
  end

  describe "#discovery_seed_for" do
    def buffer_for(path, bytes, dir)
      physical = File.join(dir, "buffer.rb")
      File.write(physical, bytes)
      Rigor::Analysis::BufferBinding.new(logical_path: path, physical_path: physical)
    end

    it "seeds the classes other files declare, and the buffer's declarations over its file on disk" do
      Dir.mktmpdir("rigor-lsp-seed-") do |dir|
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        File.write(File.join(lib, "b.rb"), "class Base\nend\n")
        File.write(File.join(lib, "a.rb"), "class OnDisk\nend\n")
        context = described_class.new(configuration: Rigor::Configuration.new("paths" => [lib]))

        seed = context.discovery_seed_for(buffer_for(File.join(lib, "a.rb"), "class InBuffer\nend\n", dir))
        expect(seed[:discovered_classes].keys).to include("Base", "InBuffer")
        expect(seed[:discovered_classes].keys).not_to include("OnDisk")
      end
    end

    it "walks the project once per generation, however many publishes fold it" do
      Dir.mktmpdir("rigor-lsp-seed-") do |dir|
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        File.write(File.join(lib, "a.rb"), "class A\nend\n")
        context = described_class.new(configuration: Rigor::Configuration.new("paths" => [lib]))
        binding = buffer_for(File.join(lib, "a.rb"), "class A\nend\n", dir)
        allow(Rigor::Protection::DiscoverySeed).to receive(:bundles).and_call_original

        context.prepare_discovery_seed
        2.times { context.discovery_seed_for(binding) }
        expect(Rigor::Protection::DiscoverySeed).to have_received(:bundles).once
      end
    end

    # Issue #3731 — a fold that a reset overtook keeps its refreshed bundles to itself: they are keyed by the files the
    # old world listed, and the world that replaced it lists one more.
    it "keeps no bundles from a fold a reset overtook" do
      Dir.mktmpdir("rigor-lsp-seed-") do |dir|
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        File.write(File.join(lib, "a.rb"), "class A\nend\n")
        context = described_class.new(configuration: Rigor::Configuration.new("paths" => [lib]))
        added = File.join(lib, "c.rb")
        seed = Rigor::Protection::DiscoverySeed
        allow(seed).to receive(:respell_for_buffer).and_wrap_original do |original, *args, **kwargs|
          File.write(added, "class Added\nend\n")
          context.invalidate!
          original.call(*args, **kwargs)
        end

        context.discovery_seed_for(buffer_for(File.join(lib, "a.rb"), "class A\nend\n", dir))
        expect(context.send(:discovery_bundles).keys).to include(added)
      end
    end

    it "sees a file added on disk only after #invalidate!" do
      Dir.mktmpdir("rigor-lsp-seed-") do |dir|
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        File.write(File.join(lib, "a.rb"), "class A\nend\n")
        context = described_class.new(configuration: Rigor::Configuration.new("paths" => [lib]))
        binding = buffer_for(File.join(lib, "a.rb"), "class A\nend\n", dir)
        context.discovery_seed_for(binding)

        File.write(File.join(lib, "c.rb"), "class Added\nend\n")
        expect(context.discovery_seed_for(binding)[:discovered_classes].keys).not_to include("Added")
        context.invalidate!
        expect(context.discovery_seed_for(binding)[:discovered_classes].keys).to include("Added")
      end
    end
  end
end
