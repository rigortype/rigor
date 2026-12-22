# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"
require "rigor/language_server"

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
      result = Rigor::Analysis::Runner.new(configuration: configuration("3.3"), workers: workers, cache_store: nil).run
      expect(undefined(result.diagnostics)).to match(only_missing)
    end
  end

  it "discovers a file written with Ruby 4.1's `&nil`" do
    skip "prism 1.x does not parse `&nil` in a definition" if Prism::VERSION.start_with?("1.")

    write("lib/shop.rb" => "class Shop\n  def pick(x, &nil) = x\n  def close = 1\nend\n",
          "lib/use.rb" => "Shop.new.close\nShop.new.missing\n", "sig/shop.rbs" => "class Shop\nend\n")
    result = Rigor::Analysis::Runner.new(configuration: configuration("4.1", signature_paths: %w[sig]),
                                         cache_store: nil).run
    expect(undefined(result.diagnostics)).to match(only_missing)
  end

  it "keeps the target through an incremental session's own scans" do
    project
    session = Rigor::Analysis::IncrementalSession.new(configuration: configuration("3.3"), cache_store: nil)
    expect(undefined(session.baseline)).to match(only_missing)
    seen = []
    allow(Rigor::Inference::ScopeIndexer).to receive(:scan_summary_for_paths).and_wrap_original do |scan, *args, **kw|
      seen << Rigor::Source::ProjectParse.target_ruby
      scan.call(*args, **kw)
    end
    File.write("lib/shop.rb", "#{shop}# edited\n")
    File.write("lib/use.rb", "Shop.new.code.upcase\nShop.new.code.downcase\nShop.new.code.missing\n")
    expect(undefined(session.recheck.diagnostics)).to match(only_missing)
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
      runner.run.diagnostics.map(&:rule)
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
