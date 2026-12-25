# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"

require "rigor"
require "rigor/analysis/incremental_session"
require "rigor/analysis/runner"
require "rigor/cache/incremental_snapshot"
require "rigor/cli"
require "rigor/language_server"
require_relative "../support/recursive_definition_cases"

# Issue #4148 — the surfaces that aborted: `check`, the other commands, and the language server.
RSpec.describe "a definition that depends on itself", type: :integration do
  before do
    skip "rbs #{RBS::VERSION} has no `singleton(…)` self type" unless RecursiveDefinitionCases::SINGLETON_SELF_TYPES
    collected = notes
    allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) { |_, text| collected << text } # rubocop:disable RSpec/AnyInstance
  end

  around do |example|
    Dir.mktmpdir("rigor-recursive-definition-surfaces-") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  let(:notes) { [] }

  def write_project(rbs, ruby)
    FileUtils.mkdir_p("sig")
    File.write(File.join("sig", "a.rbs"), rbs)
    File.write("app.rb", ruby)
    File.write(".rigor.yml", "paths: [app.rb]\nsignature_paths: [sig]\n")
  end

  def configuration
    Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[app.rb], "signature_paths" => %w[sig])
    )
  end

  def diagnostics
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[app.rb]).diagnostics
  end

  def cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)
    [status, out.string, err.string]
  end

  # `K1.new.nope` is silent: `K1` reads `Dynamic[top]`, as for any definition that fails to build.
  it "reports one row and nothing about the calls into the class" do
    source, = RecursiveDefinitionCases::OVERFLOWING.fetch("a self type naming a class that includes the module")
    write_project(source, "K1.new.x\nK1.new.nope\n")

    found = diagnostics

    expect(found.map(&:rule)).to eq(["rbs.coverage.definition-build-failed"])
    expect(found.first.message).to include(
      "Rigor::Environment::RecursiveDefinitionError",
      "K1 -> singleton(::K1) -> ::K1",
      "(::M1 has the self type singleton(::K1))",
      "`singleton(…)` self type leads back to that module",
      "`rbs validate` aborts on this shape"
    )
    expect(found.first.message).not_to match(/run `rbs validate`|\(`rbs validate`\)/i)
  end

  it "says the same in the stderr note" do
    source, = RecursiveDefinitionCases::OVERFLOWING.fetch("a self type naming a class that includes the module")
    write_project(source, "K1.new.x\n")

    diagnostics

    expect(notes.join).to include(
      "definition of singleton(::K1) depends on itself: singleton(::K1) -> ::K1 -> singleton(::K1)",
      "`singleton(…)` self type leads back to that module",
      "`rbs validate` aborts on this shape"
    )
    expect(notes.join).not_to match(/run `rbs validate`/i)
  end

  RecursiveDefinitionCases::OVERFLOWING.each do |shape, (source, name, side)|
    it "keeps every command running over #{shape}" do
      receiver = side == :instance ? "#{name}.new" : name
      write_project(source, "#{receiver}.x\n")

      statuses = [
        cli("check", "--no-cache", "app.rb"),
        cli("type-of", "app.rb:1:1"),
        cli("sig-gen", "app.rb"),
        cli("coverage", "app.rb"),
        cli("annotate", "app.rb"),
        cli("type-scan", "app.rb")
      ].map { |status, _out, err| [status, err[/analysis aborted.*/]] }

      expect(statuses.map(&:first)).to all(satisfy { |status| status != Rigor::CLI::EXIT_INTERNAL_ERROR })
      expect(statuses.map(&:last)).to all(be_nil)
      expect(cli("check", "--no-cache", "app.rb")[1]).not_to include("internal analyzer error")
    end
  end

  it "answers a hover in the language server" do
    source, = RecursiveDefinitionCases::OVERFLOWING.fetch("a self type naming a class that includes the module")
    write_project(source, "K1.new.x\n")
    buffer_table = Rigor::LanguageServer::BufferTable.new
    uri = "file://#{File.join(Dir.pwd, 'app.rb')}"
    buffer_table.open(uri: uri, bytes: "K1.new.x\n", version: 1)
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    provider = Rigor::LanguageServer::HoverProvider.new(buffer_table: buffer_table, project_context: context)

    hover = provider.provide(uri: uri, line: 0, character: 7)

    expect(hover[:contents][:value]).to include("Dynamic[top]")
  end

  # The error names no source file, so a replayed row would outlive an edit that removes the loop. `M1` is in
  # `sig/`, the `include` that closes the loop is an inline annotation in `lib/a.rb`.
  describe "on an incremental recheck" do
    let(:with_include) { "class K1\n  include M1\n\n  #: () -> Integer\n  def z = 1\nend\n" }
    let(:without_include) { "class K1\n  #: () -> Integer\n  def z = 1\nend\n" }
    let(:row) { "rbs.coverage.definition-build-failed" }

    after { Rigor::Plugin.unregister! }

    def write_inline_project(class_source)
      FileUtils.mkdir_p(%w[sig lib])
      File.write("sig/m.rbs", "module M1 : singleton(K1)\n  def x: () -> Integer\nend\n")
      File.write("lib/m.rb", "module M1\n  def x = 1\nend\n")
      File.write("lib/a.rb", class_source)
      File.write("lib/b.rb", "K1.new.z\n")
      File.write("lib/other.rb", "1 + 1\n")
    end

    def inline_configuration
      Rigor::Configuration.new(
        "paths" => %w[lib], "signature_paths" => %w[sig],
        "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
                        "config" => { "require_magic_comment" => false } }]
      )
    end

    # One `--incremental` process: a fresh session and store over the persisted snapshot.
    def incremental_rows
      root = File.join(Dir.pwd, ".rigor", "cache")
      config = inline_configuration
      session = Rigor::Analysis::IncrementalSession.new(
        configuration: config, paths: %w[lib], cache_store: Rigor::Cache::Store.new(root: root),
        plugin_requirer: ->(_name) { Rigor::Plugin.register(Rigor::Plugin::RbsInline) }
      )
      diagnostics, warm = guarded_run_incremental(
        session, snapshot: Rigor::Cache::IncrementalSnapshot.new(root: root),
                 fingerprint: Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: %w[lib])
      )
      [diagnostics.count { |diagnostic| diagnostic.qualified_rule == row }, warm]
    end

    # `[rows of the cold run, rows after the edit, rows of one more run with no edit]`.
    def sequence(before, path, after)
      write_inline_project(before)
      cold, = incremental_rows
      File.write(path, after)
      edited, warm = incremental_rows
      again, = incremental_rows
      expect(warm).to be(true)
      [cold, edited, again]
    end

    before do
      require File.expand_path("../../plugins/rigor-rbs-inline/lib/rigor-rbs-inline", __dir__)
    end

    it "drops the row when an edit removes the loop" do
      expect(sequence(with_include, "lib/a.rb", without_include)).to eq([1, 0, 0])
    end

    it "adds the row when an edit makes the loop" do
      expect(sequence(without_include, "lib/a.rb", with_include)).to eq([0, 1, 1])
    end

    it "keeps the row when an edit leaves the loop in place" do
      expect(sequence(with_include, "lib/a.rb", "#{with_include}# edited\n")).to eq([1, 1, 1])
    end

    it "keeps the row after an edit to a file of neither class" do
      expect(sequence(with_include, "lib/other.rb", "2 + 2\n")).to eq([1, 1, 1])
    end
  end
end
