# frozen_string_literal: true

require "tmpdir"
require "fileutils"

require "rigor"
require "rigor/analysis/runner"
require "rigor/analysis/incremental_session"
require "rigor/cache/incremental_snapshot"
require "rigor/configuration"
require "rigor/environment"

module DefinitionBuildAdviceCases
  QUOTED = {
    "a superclass cycle" => [
      "RecursiveAncestorError", "Detected recursive ancestors: ::A < ::B < ::A",
      "class A < B\n  def x: () -> Integer\nend\nclass B < A\nend\n"
    ],
    "a mixin cycle" => [
      "RecursiveAncestorError", "Detected recursive ancestors: ::A < ::M < ::N < ::M",
      "module M\n  include N\nend\nmodule N\n  include M\nend\nclass A\n  include M\nend\n"
    ],
    "a module that is its own self type" => [
      "RecursiveAncestorError", "Detected recursive ancestors: ::A < ::M < ::M",
      "module M : M\nend\nclass A\n  include M\nend\n"
    ],
    "an alias of an unknown method" => [
      "UnknownMethodAliasError", "Unknown method alias name: nope => x (::A)", "class A\n  alias x nope\nend\n"
    ],
    "an overloading `...` with no base" => [
      "InvalidOverloadMethodError", "Invalid method overloading: ::A#x",
      "class A\n  def x: (Integer) -> Integer | ...\nend\n"
    ],
    "a missing mixin" => [
      "NoMixinFoundError", "Could not find mixin: _Nope", "class A\n  include _Nope\nend\n"
    ],
    "a covariant parameter in a parameter position" => [
      "InvalidVarianceAnnotationError",
      "Type parameter variance error: T is covariant but used as incompatible variance",
      "class A[out T]\n  def x: (?T) -> Integer\nend\n"
    ]
  }.freeze
end

# Issue #4147 — `rbs.coverage.definition-build-failed` blamed a duplicate declaration for every RBS build
# error. Only a duplicate is called one now; every other error without wording of its own is explained by
# RBS's message. Each row asserts the failure happened before it asserts what the text does not say.
RSpec.describe "definition build failure advice" do
  let(:duplicate_advice) { "Two signature sources declare the same member; remove the duplicate declaration" }
  let(:notes) { [] }

  after { Rigor::Plugin.unregister! }

  around do |example|
    Dir.mktmpdir("rigor-definition-build-advice-") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  before do
    collected = notes
    allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) { |_, text| collected << text } # rubocop:disable RSpec/AnyInstance
  end

  def write_project(rbs)
    FileUtils.mkdir_p("sig")
    File.write(File.join("sig", "a.rbs"), rbs)
    File.write("app.rb", "A.new.x\n")
  end

  def config
    Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[app.rb], "signature_paths" => %w[sig])
    )
  end

  def rows(diagnostics)
    diagnostics.select { |d| d.rule == "rbs.coverage.definition-build-failed" }.map(&:message)
  end

  def run_rows(cache_store: nil)
    rows(guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: cache_store), %w[app.rb])
           .diagnostics)
  end

  # A project whose only signature source is the inline annotations of `app.rb`; `sig/` is empty. The suite
  # unregisters plugins between examples and `require` runs once, so the class is registered directly.
  def inline_rows(source, reader: nil)
    FileUtils.mkdir_p("sig")
    File.write("app.rb", source)
    plugin_lib = File.expand_path("../../plugins/rigor-rbs-inline/lib", __dir__)
    $LOAD_PATH.unshift(plugin_lib) unless $LOAD_PATH.include?(plugin_lib)
    require "rigor-rbs-inline"
    Rigor::Plugin.unregister!
    configuration = Rigor::Configuration.new(
      "paths" => %w[app.rb], "signature_paths" => %w[sig],
      "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline", "config" => { "reader" => reader }.compact }]
    )
    requirer = ->(_name) { Rigor::Plugin.register(Rigor::Plugin::RbsInline) }
    runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, plugin_requirer: requirer)
    rows(guarded_run(runner).diagnostics)
  end

  DefinitionBuildAdviceCases::QUOTED.each do |label, (error_class, rbs_message, rbs)|
    it "quotes RBS for #{label}" do
      write_project(rbs)
      row = run_rows.fetch(0)

      expect(row).to include("First failure: RBS::#{error_class}")
      expect(row).to include("Signature file(s): sig/a.rbs.")
      expect(row).to include("RBS reports: #{rbs_message}. Fix what it reports (`rbs validate`)")
      expect(row).not_to include("duplicate", "Conflicting")

      note = notes.join("\n")
      expect(note).to include("RBS::#{error_class}", rbs_message, "Signature file(s):")
      expect(note).to include("Run `rbs validate` to locate the error and fix it.")
      expect(note).not_to include("duplicate", "Colliding")
    end
  end

  it "keeps the duplicate wording for two declarations of one method" do
    write_project("class A\n  def x: () -> Integer\n  def x: () -> String\nend\n")
    row = run_rows.fetch(0)

    expect(row).to include("First failure: RBS::DuplicatedMethodDefinitionError on `::A#x`.")
    expect(row).to include("Conflicting signature file(s): sig/a.rbs.", duplicate_advice)
    expect(row).not_to include("RBS reports:")
    expect(notes.join).to include("Colliding declaration(s):")
    expect(notes.join).not_to include("rbs validate")
  end

  {
    "a missing superclass" => ["class A < Nope\nend\n", "`Nope` is named as a superclass"],
    "a generic arity mismatch" => ["class A[T]\nend\nclass A\nend\n", "a different number of type parameters"]
  }.each do |label, (rbs, advice)|
    it "leaves the wording of #{label} as it was" do
      write_project(rbs)
      row = run_rows.fetch(0)

      expect(row).to include(advice)
      expect(row).not_to include("RBS reports:", duplicate_advice)
      expect(notes.join).not_to include("rbs validate")
    end
  end

  # An unresolved type name has wording of its own, so its files stay "conflicting" (#4314 tracks that label).
  it "keeps the labels of an unresolved type name" do
    # The gem reader's synthesis: the built-in one drops the unparseable tag and declares no `finite`.
    row = inline_rows("# rbs_inline: enabled\nclass A\n  # @rbs g: finite-float\n  def x(g) = g.to_s\n" \
                      "end\nA.new.x(1)\n", reader: "rbs-inline").fetch(0)

    expect(row).to include("First failure: RBS::NoTypeFoundError", "Conflicting signature file(s): app.rb")
    expect(notes.join).to include("RBS::NoTypeFoundError", "Colliding declaration(s):")
  end

  it "stores no RBS message for an error with wording of its own" do
    write_project("class A < Nope\nend\n")
    loader = Rigor::Environment::RbsLoader.new(signature_paths: [File.join(Dir.pwd, "sig")])
    loader.instance_definition("A")

    expect(loader.definition_build_failures.map { |failure| failure.values_at(1, 6) })
      .to eq([["RBS::NoSuperclassFoundError", nil]])
  end

  # `rbs validate` reads signature files only, and here there are none.
  it "does not send an inline-only failure to `rbs validate`" do
    row = inline_rows("# rbs_inline: enabled\nclass A\n  include Nope\n  #: () -> Integer\n  def x = 1\n" \
                      "end\nA.new.x\n").fetch(0)

    expect(row).to include("RBS reports: Could not find mixin: Nope.",
                           "Fix the inline `# @rbs` annotation it reports to restore type coverage.")
    expect(notes.join).to include("RBS::NoMixinFoundError", "(inline RBS via rbs-inline)")
    expect([row, notes.join].join).not_to include("rbs validate")
  end

  it "carries the same message out of a cached environment for every quoted class" do
    FileUtils.mkdir_p("sig")
    names = DefinitionBuildAdviceCases::QUOTED.values.each_with_index.map do |(_, _, rbs), index|
      prefixed = rbs.gsub(/\b(A|B|M|N)\b/) { "#{Regexp.last_match(1)}#{index}" }
      File.write(File.join("sig", "case#{index}.rbs"), prefixed)
      "A#{index}"
    end
    store = File.join(Dir.pwd, ".rigor", "cache")
    failures = lambda do
      loader = Rigor::Environment::RbsLoader.new(signature_paths: [File.join(Dir.pwd, "sig")],
                                                 cache_store: Rigor::Cache::Store.new(root: store))
      names.each { |name| loader.instance_definition(name) }
      loader.definition_build_failures
    end

    cold = failures.call
    allow(Rigor::Environment::RbsLoader).to receive(:build_env_for).and_call_original
    warm = failures.call
    expect(Rigor::Environment::RbsLoader).not_to have_received(:build_env_for)

    expect(cold.map { |failure| failure[6] }).to all(be_a(String))
    expect(cold.size).to eq(DefinitionBuildAdviceCases::QUOTED.size)
    expect(warm.map { |failure| failure.values_at(0, 1, 6) }).to eq(cold.map { |failure| failure.values_at(0, 1, 6) })
  end

  it "writes one row whether the run is cold, warm or incremental" do
    write_project(DefinitionBuildAdviceCases::QUOTED.fetch("a superclass cycle").last)
    cache_root = File.join(Dir.pwd, ".rigor", "cache")
    store = -> { Rigor::Cache::Store.new(root: cache_root) }
    snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: [Dir.pwd])
    incremental = lambda do
      session = Rigor::Analysis::IncrementalSession.new(configuration: config, paths: %w[app.rb],
                                                        cache_store: store.call)
      diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
      [rows(diagnostics), warm]
    end

    cold = run_rows(cache_store: store.call)
    # An edit misses the stored run result, so this run reads the cached environment and analyses again.
    File.write("app.rb", "A.new.x\n# edited\n")
    warm = run_rows(cache_store: store.call)
    baseline, baseline_warm = incremental.call
    replayed, replayed_warm = incremental.call
    File.write("app.rb", "A.new.x\n# edited again\n")
    edited, = incremental.call

    expect([baseline_warm, replayed_warm]).to eq([false, true])
    expect(cold.size).to eq(1)
    expect([warm, baseline, replayed, edited]).to all(eq(cold))
    expect(cold.first).to include("RBS reports: Detected recursive ancestors")
    # A replayed tuple gained a slot, so an older snapshot must not load (#4147).
    expect(Rigor::Cache::IncrementalSnapshot::SCHEMA).to be >= 60
  end
end
