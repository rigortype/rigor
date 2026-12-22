# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"
require "rigor/analysis/edit_replay"
require "rigor/analysis/reachability/plugin_roots"
require "rigor/effects/definition_lines"
require "rigor/language_server"
require "rigor/lens/run"

FACTORYBOT_TARGET_LIB = File.expand_path("../../plugins/rigor-factorybot/lib", __dir__)
$LOAD_PATH.unshift(FACTORYBOT_TARGET_LIB) unless $LOAD_PATH.include?(FACTORYBOT_TARGET_LIB)

# Issue #4123 — every parse of project source reads the configured `target_ruby`. A file valid only under it lost its
# discovery facts to a parse for another Ruby, and other files got false `call.undefined-method` errors while the
# file's own parse was clean.
RSpec.describe "parses for the configured target_ruby" do
  # In Ruby 3.3 `it` in a block calls the method; for every Prism's default version it is the block's parameter, so
  # `code` answered Integer and a caller's `upcase` was reported.
  let(:shop) { "class Shop\n  def it = \"s\"\n  def code = 1.then { it }\nend\n" }
  # Valid up to Ruby 3.3, and a syntax error for every Prism's default version.
  let(:old_syntax) { "def fill(list, &blk) = list[0, &blk] = 1" }
  # The one true positive: `missing` is reported in every run below, so an empty answer is not a skipped analysis.
  let(:only_missing) { [a_string_including("missing")] }

  around { |example| Dir.mktmpdir("rigor-target-ruby-") { |dir| Dir.chdir(dir) { example.run } } }

  def write(files)
    files.each do |name, source|
      FileUtils.mkdir_p(File.dirname(name))
      File.write(name, source)
    end
  end

  def configuration(target, **extra)
    Rigor::Configuration.new({ "paths" => %w[lib], "target_ruby" => target, "cache" => { "path" => ".cache" } }
      .merge(extra.transform_keys(&:to_s)))
  end

  def undefined(diagnostics) = diagnostics.select { it.rule == "call.undefined-method" }.map(&:message)

  def project
    write("lib/shop.rb" => shop, "lib/use.rb" => "Shop.new.code.upcase\nShop.new.code.missing\n")
  end

  [0, 2].each do |workers|
    it "discovers across files under #{workers} workers" do
      project
      runner = Rigor::Analysis::Runner.new(configuration: configuration("3.3"), workers: workers, cache_store: nil)
      result = guarded_run(runner)
      expect(undefined(result.diagnostics)).to match(only_missing)
    end
  end

  it "discovers a file written with Ruby 4.1's `&nil`" do
    skip "prism 1.x does not parse `&nil` in a definition" if Prism::VERSION.start_with?("1.")

    write("lib/shop.rb" => "class Shop\n  def pick(x, &nil) = x\n  def close = 1\nend\n",
          "lib/use.rb" => "Shop.new.close\nShop.new.missing\n", "sig/shop.rbs" => "class Shop\nend\n")
    settings = configuration("4.1", signature_paths: %w[sig])
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: settings, cache_store: nil))
    expect(undefined(result.diagnostics)).to match(only_missing)
  end

  it "keeps the target through an incremental session's own scans" do
    project
    session = Rigor::Analysis::IncrementalSession.new(configuration: configuration("3.3"), cache_store: nil)
    expect(undefined(guarded_baseline(session))).to match(only_missing)
    seen = []
    allow(Rigor::Inference::ScopeIndexer).to receive(:scan_summary_for_paths).and_wrap_original do |scan, *args, **kw|
      seen << Rigor::Source::ProjectParse.target_ruby
      scan.call(*args, **kw)
    end
    File.write("lib/shop.rb", "#{shop}# edited\n")
    File.write("lib/use.rb", "Shop.new.code.upcase\nShop.new.code.downcase\nShop.new.code.missing\n")
    expect(undefined(guarded_recheck(session).diagnostics)).to match(only_missing)
    expect(seen).to all(eq("3.3")).and(be_any)
  end

  # A publish builds these on a thread of its own, outside the server's dispatch.
  it "builds the language server's project tables under the target" do
    project
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration("3.3"))
    seen = Hash.new { |hash, key| hash[key] = [] }
    [[Rigor::Protection::DiscoverySeed, :bundles], [Rigor::Protection::DiscoverySeed, :fold_contained],
     [Rigor::Protection::DiscoverySeed, :tables_contained], [Rigor::ProjectEnvironment, :for_scan]].each do |on, name|
      allow(on).to receive(name).and_wrap_original do |original, *args, **kw|
        seen[name] << Rigor::Source::ProjectParse.target_ruby
        original.call(*args, **kw)
      end
    end
    path = File.expand_path("lib/use.rb")
    context.fold_view_for(path: path, bytes: File.read(path))
    context.project_tables_for(path)
    expect(seen.transform_values(&:uniq))
      .to eq(%i[for_scan bundles fold_contained tables_contained].to_h { |name| [name, ["3.3"]] })
  end

  it "handles every language server message under the target" do
    project
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration("3.3"))
    server = Rigor::LanguageServer::Server.new(project_context: context)
    server.dispatch("initialize", {})
    seen = []
    allow(server).to receive(:route) { seen << Rigor::Source::ProjectParse.target_ruby }
    server.dispatch("textDocument/completion", {})
    server.dispatch("workspace/didChangeConfiguration", {})
    expect(seen).to eq(%w[3.3 3.3])
  end

  it "installs the target in the commands that read sources outside the runner" do
    project
    write(".rigor.yml" => "target_ruby: '3.3'\npaths: [lib]\ncache: { path: .cache }\n")
    seen = Hash.new { |hash, key| hash[key] = [] }
    command = nil
    allow(Rigor::ProjectEnvironment).to receive(:build).and_wrap_original do |build, **kw|
      seen[command] << Rigor::Source::ProjectParse.target_ruby
      build.call(**kw)
    end
    { "annotate" => %w[lib/use.rb], "trace" => %w[lib/use.rb], "type-of" => %w[lib/use.rb:1:1],
      "type-scan" => %w[lib/use.rb], "sig-gen" => %w[--print lib/shop.rb] }.each do |name, args|
      command = name
      Rigor::CLI.start([name, *args], out: StringIO.new, err: StringIO.new)
    end
    expect(seen.transform_values(&:uniq))
      .to eq(%w[annotate trace type-of type-scan sig-gen].to_h { |name| [name, ["3.3"]] })
  end

  it "seeds `coverage --protection` from every file" do
    project
    write(".rigor.yml" => "target_ruby: '3.3'\npaths: [lib]\ncache: { path: .cache }\n")
    seen = []
    allow(Rigor::Inference::ScopeIndexer).to receive(:discovered_project_index_for_paths)
      .and_wrap_original do |index, *args, **kw|
      seen << Rigor::Source::ProjectParse.target_ruby
      index.call(*args, **kw)
    end
    Rigor::CLI.start(%w[coverage --protection lib], out: StringIO.new, err: StringIO.new)
    expect(seen).to all(eq("3.3")).and(be_any)
  end

  # A plugin parses project source from `#init` or `#prepare` without a version, so each path that loads or prepares
  # plugins installs the target itself.
  describe "a plugin loaded outside a run" do
    let(:seen) { [] }
    let(:plugin) do
      log = seen
      Class.new(Rigor::Plugin::Base) do
        manifest(id: "target-probe", version: "0.1.0", template_globs: ["views/*.erb"])
        define_method(:init) { |_services| log << [:init, Rigor::Source::ProjectParse.target_ruby] }
        define_method(:prepare) { |_services| log << [:prepare, Rigor::Source::ProjectParse.target_ruby] }
        define_method(:template_units_for_file) do |**|
          log << [:template, Rigor::Source::ProjectParse.target_ruby]
          []
        end
      end
    end
    let(:requirer) { ->(_name) { Rigor::Plugin.register(plugin) } }
    let(:settings) { configuration("3.3", plugins: ["target-probe"]) }
    let(:both) { [[:init, "3.3"], [:prepare, "3.3"]] }

    before do
      stub_const("TargetProbe", plugin)
      Rigor::Plugin.unregister!
      project
    end

    after { Rigor::Plugin.unregister! }

    def runner = Rigor::Analysis::Runner.new(configuration: settings, cache_store: nil, plugin_requirer: requirer)

    it "reads the target in a project scan, its template units included" do
      write("views/card.erb" => "<%= 1 %>")
      runner.prepare_project_scan
      expect(seen).to eq([*both, [:template, "3.3"]])
    end

    it "reads the target in a return probe" do
      runner.evaluate_return_types(%w[lib], [{ class_name: "Shop", method_name: :code, singleton: false, keys: [] }])
      expect(seen).to eq(both)
    end

    it "reads the target in the plugin fact fingerprint" do
      Rigor::Analysis::PluginFactFingerprint.prepared_registry(configuration: settings, cache_store: nil,
                                                               plugin_requirer: requirer)
      expect(seen).to eq(both)
    end

    it "reads the target in `rigor unused`'s plugin roots" do
      Rigor::Analysis::Reachability::PluginRoots.collect(configuration: settings, plugin_requirer: requirer)
      expect(seen).to eq(both)
    end

    it "reads the target in a worker session, which a Ractor builds with none installed" do
      blueprint = Rigor::Plugin::Blueprint.new(klass_name: "TargetProbe", config: {})
      session = Rigor::Analysis::WorkerSession.new(configuration: settings, plugin_blueprints: [blueprint])
      allow(session).to receive(:analyze_attributed).and_wrap_original do |analyze, path|
        seen << [:analyze, Rigor::Source::ProjectParse.target_ruby]
        analyze.call(path)
      end
      guarded_session_analyze(session, "lib/use.rb")
      expect(seen).to eq([*both, [:analyze, "3.3"]])
    end
  end

  # An incremental session asks its plugins for source RBS and for their facts after its {Runner#run} has returned.
  describe "a plugin an incremental session asks outside its runs" do
    let(:seen) { [] }
    let(:session) do
      log = seen
      plugin = Class.new(Rigor::Plugin::Base) do
        manifest(id: "session-probe", version: "0.1.0", source_rbs_synthesizer: lambda { |_path|
          log << [:synthesizer, Rigor::Source::ProjectParse.target_ruby]
          nil
        })
        define_method(:incremental_state_fingerprint) do
          log << [:fingerprint, Rigor::Source::ProjectParse.target_ruby]
          "same"
        end
      end
      stub_const("SessionProbe", plugin)
      Rigor::Analysis::IncrementalSession.new(
        configuration: configuration("3.3", plugins: ["session-probe"]), cache_store: nil,
        plugin_requirer: ->(_name) { Rigor::Plugin.register(plugin) }
      )
    end

    before do
      Rigor::Plugin.unregister!
      project
    end

    after { Rigor::Plugin.unregister! }

    it "reads the target when a baseline stamps its files' source RBS" do
      guarded_baseline(session)
      expect(seen.uniq).to eq([[:synthesizer, "3.3"]])
    end

    it "reads the target in the plugin facts of an incremental run" do
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: ".cache")
      guarded_run_incremental(session, snapshot: snapshot, fingerprint: "same")
      expect(seen.uniq).to contain_exactly([:synthesizer, "3.3"], [:fingerprint, "3.3"])
    end

    it "reads the target in the plugin facts an edit replay needs first" do
      guarded_baseline(session)
      session.replay_edit(Rigor::Analysis::BufferBinding.new(logical_path: "lib/use.rb", physical_path: "lib/shop.rb"))
      expect(seen.uniq).to contain_exactly([:synthesizer, "3.3"], [:fingerprint, "3.3"])
    end
  end

  # `target_ruby` below the versions Prism supports: every command here parsed it itself and raised.
  it "reports an unsupported target as `rigor check`'s configuration error, not a crash" do
    project
    write(".rigor.yml" => "target_ruby: '2.7'\npaths: [lib]\ncache: { path: .cache }\n")
    results = [%w[annotate lib/use.rb], %w[trace lib/use.rb], %w[type-of lib/use.rb:1:1], %w[type-scan lib/use.rb],
               %w[coverage lib], %w[coverage --protection lib]].map do |args|
      status = Rigor::CLI.start(args, out: out = StringIO.new, err: err = StringIO.new)
      [status, out.string, err.string]
    end
    expect(results).to all(match([1, "", a_string_including('target_ruby "2.7" is not supported by this Rigor build')]))
  end

  it "reads the target when `--verify-incremental` derives its edits" do
    project
    write(".rigor.yml" => "target_ruby: '3.3'\npaths: [lib]\ncache: { path: .cache }\n")
    seen = []
    allow(Rigor::Analysis::EditReplay).to receive(:edits).and_wrap_original do |edits, source|
      seen << Rigor::Source::ProjectParse.target_ruby
      edits.call(source)
    end
    Rigor::CLI.start(%w[check --verify-incremental --verify-incremental-edits=1], out: StringIO.new, err: StringIO.new)
    expect(seen).to eq(["3.3"])
  end

  it "reads the target through a whole `rigor lens` run" do
    project
    run = Rigor::Lens::Run.new(configuration: configuration("3.3"), root: Dir.pwd, arguments: [], workers: 0)
    allow(run).to receive(:analyse_targets) { Rigor::Source::ProjectParse.target_ruby }
    expect(run.call).to eq("3.3")
  end

  it "names the line of an effect drift in a file of the target's syntax" do
    write(".rigor.yml" => "target_ruby: '3.3'\npaths: [lib]\ncache: { path: .cache }\n",
          "lib/fill.rb" => "class Fill\n  #{old_syntax}\n  def log = 1\nend\n")
    Rigor::CLI.start(%w[effects update], out: StringIO.new, err: StringIO.new)
    File.write("lib/fill.rb", "class Fill\n  #{old_syntax}\n  def log = puts(1)\nend\n")
    Rigor::CLI.start(%w[effects diff], out: out = StringIO.new, err: StringIO.new)
    expect(out.string).to include("lib/fill.rb:3")
  end

  it "reads the target when sig-gen observes calls" do
    project
    seen = []
    allow(Rigor::ProjectEnvironment).to receive(:build).and_wrap_original do |build, **kw|
      seen << Rigor::Source::ProjectParse.target_ruby
      build.call(**kw)
    end
    Rigor::SigGen::ObservationCollector.new(configuration: configuration("3.3"), paths: %w[lib]).collect
    expect(seen).to eq(["3.3"])
  end

  it "finds the line of a drifted method in a file of the target's syntax" do
    write("lib/fill.rb" => "class Fill\n  #{old_syntax}\nend\n")
    line = ->(target) { Rigor::Effects::DefinitionLines.new(target_ruby: target).for(key: "Fill#fill", path: "lib/fill.rb") }
    expect([line.call("3.3"), line.call("3.4")]).to eq([2, nil])
  end

  it "reads a missing gem's constants for the target, and the running Ruby's own library for the running Ruby" do
    write("gem.rb" => "class Fill\n  #{old_syntax}\nend\n")
    index = Rigor::Environment::MissingGemConstantIndex
    roots = Rigor::Source::ProjectParse.with_target("3.3") do
      [index.top_level_root_constants("gem.rb"), index.top_level_root_constants("gem.rb", version: nil)]
    end
    expect(roots.map(&:to_a)).to eq([["Fill"], []])
  end

  # `&&` leading a line is Ruby 4.0 syntax: the running Ruby's own files keep their constants under an older target.
  it "reads the running Ruby's library and bundled gems for the running Ruby" do
    write("ruby/own.rb" => "OWN = true\n  && true\n", "gems/csv-3.3.0/lib/csv.rb" => "CSV = true\n  && true\n")
    library = Rigor::Environment::RubyLibraryRoots
    stub_const("#{library}::RUBY_LIB_DIR", File.expand_path("ruby"))
    stub_const("#{library}::RUBY_GEMS_DIR", File.expand_path("gems"))
    stub_const("#{library}::STDLIB_ROOT", nil)
    roots = Rigor::Source::ProjectParse.with_target("3.3") { library.build }
    expect(roots).to eq("OWN" => Set["own"], "CSV" => Set["csv"])
  end

  describe "a plugin's discoverer" do
    before do
      require "rigor-factorybot"
      write("spec/factories/users.rb" => "class Setup\n  #{old_syntax}\nend\n" \
                                         "FactoryBot.define { factory(:user) { name { 1 } } }\n",
            "lib/use.rb" => "FactoryBot.create(:user)\n")
    end

    after { Rigor::Plugin.unregister! }

    def factory_rules(target, store)
      Rigor::Plugin.unregister!
      requirer = ->(_name) { Rigor::Plugin.register(Rigor::Plugin::Factorybot) }
      runner = Rigor::Analysis::Runner.new(configuration: configuration(target, plugins: ["rigor-factorybot"]),
                                           cache_store: store, plugin_requirer: requirer)
      guarded_run(runner).diagnostics.map(&:rule)
    end

    it "reads a file of the target's syntax" do
      expect(factory_rules("3.3", nil)).to include("factory-call")
    end

    it "does not serve a catalog cached under another target" do
      store = Rigor::Cache::Store.new(root: ".cache")
      expect(factory_rules("3.4", store)).not_to include("factory-call")
      expect(factory_rules("3.3", store)).to include("factory-call")
    end
  end
end
