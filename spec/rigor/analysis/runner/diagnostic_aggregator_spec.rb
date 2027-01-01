# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# #194 slice 1 — the `plugin_loader.load-error` diagnostic names the file a plugin loaded from when the
# require SUCCEEDED but a later step (config / instantiation) failed, so an engine↔plugin version skew is a
# one-line diagnosis; a require that failed outright keeps its original message. That message composition
# lives in the aggregator, so it is exercised here directly against a hand-built registry — no real load
# path, no `$LOADED_FEATURES`.
#
# Issue #135 self-mutation sweep — the giant >300 LOC engine-file tier. This file's own convention spec
# originally covered only `plugin_load_diagnostics` (2 examples); the fused mutation pass found every other
# stream in the file (each project-level diagnostic emitter the aggregator concatenates in
# `pre_file_diagnostics`, plus the post-analysis streams `Runner` drains after `analyze_files`) had NO
# dedicated coverage — 166 survivors across nearly every method. The examples below exercise each stream
# directly with realistic per-domain fixtures (a real `Rigor::RbsExtended::Reporter` /
# `BoundaryCrossReporter` / `SourceRbsSynthesisReporter` rather than a mock, since all three are cheap
# accumulators with a public `#record*` API — building a real one and reading it back is no more code than
# a double and additionally proves the accumulator's own contract).
#
# Duck-typed against exactly what `#location_fields` / `#location_path` read (`respond_to?(:buffer)`,
# `buffer.name`, `start_line`, `start_column`) — the production contract is structural (any `RBS::Location`
# satisfies it), so a plain top-level Struct is the real contract, not a stand-in for one. Named constants
# (not block-local) so `RSpec/LeakyConstantDeclaration` stays clean, matching `registry_spec.rb`'s pattern.
RigorDiagnosticAggregatorSpecFakeBuffer = Struct.new(:name)
RigorDiagnosticAggregatorSpecFakeLocation = Struct.new(:buffer, :start_line, :start_column)

RSpec.describe Rigor::Analysis::Runner::DiagnosticAggregator do
  let(:services) do
    Rigor::Plugin::Services.new(
      reflection: Rigor::Reflection,
      type: Rigor::Type::Combinator,
      configuration: Rigor::Configuration.new
    )
  end

  # Every reader defaults to the same inert value the old two-example spec baked in, so each `describe`
  # below only overrides the collaborator its stream actually reads. `configuration:` is a plain object (not
  # behind a reader — the real aggregator takes it positionally too), so tests that need a non-default
  # `.rigor.yml` pass a partial Hash; `Configuration#initialize` falls back to `DEFAULTS` per-key.
  def build_aggregator(configuration: Rigor::Configuration.new(Rigor::Configuration::DEFAULTS), # rubocop:disable Metrics/ParameterLists
                       registry: Rigor::Plugin::Registry::EMPTY,
                       dependency_source_index: Rigor::Analysis::DependencySourceInference::Index::EMPTY,
                       rbs_extended_reporter: Rigor::RbsExtended::Reporter.new,
                       boundary_cross_reporter: Rigor::Analysis::DependencySourceInference::BoundaryCrossReporter.new,
                       source_rbs_synthesis_reporter: Rigor::Plugin::SourceRbsSynthesisReporter.new,
                       pool_mode: false,
                       cached_plugin_prepare_diagnostics: [],
                       pre_eval_diagnostics_from_scanner: [],
                       synthesized_namespaces_snapshot: nil,
                       quarantined_signatures_snapshot: [],
                       signature_standdowns_snapshot: [],
                       vendored_standdowns_snapshot: [],
                       env_build_failure_snapshot: nil,
                       definition_build_failures_snapshot: [],
                       hkt_scan_failure_snapshot: nil,
                       conformance_results_snapshot: nil)
    described_class.new(
      configuration: configuration,
      rbs_extended_reporter: rbs_extended_reporter,
      boundary_cross_reporter: boundary_cross_reporter,
      source_rbs_synthesis_reporter: source_rbs_synthesis_reporter,
      plugin_registry: -> { registry },
      dependency_source_index: -> { dependency_source_index },
      pool_mode: -> { pool_mode },
      cached_plugin_prepare_diagnostics: -> { cached_plugin_prepare_diagnostics },
      pre_eval_diagnostics_from_scanner: -> { pre_eval_diagnostics_from_scanner },
      snapshots: run_snapshots(
        synthesized_namespaces: synthesized_namespaces_snapshot,
        quarantined_signatures: quarantined_signatures_snapshot,
        signature_standdowns: signature_standdowns_snapshot,
        vendored_standdowns: vendored_standdowns_snapshot,
        env_build_failure: env_build_failure_snapshot,
        definition_build_failures: definition_build_failures_snapshot,
        hkt_scan_failure: hkt_scan_failure_snapshot,
        conformance_results: conformance_results_snapshot
      )
    )
  end

  # The run's keyed store (ADR-116 WD3), each slot assigned as given.
  def run_snapshots(values)
    snapshots = Rigor::Analysis::Runner::RunSnapshots.new
    values.each { |name, value| snapshots[name] = value }
    snapshots
  end

  def load_error(message, resolved_path: nil)
    error = Rigor::Plugin::LoadError.new(message, plugin_ref: "x")
    error.resolved_path = resolved_path
    error
  end

  describe "plugin_load_diagnostics" do
    it "appends the resolved file to a post-require failure so it names the loaded plugin copy" do
      registry = Rigor::Plugin::Registry.new(
        load_errors: [
          load_error('plugin "x" raised during init: RuntimeError: boom',
                     resolved_path: "/checkout/plugins/rigor-x/lib/rigor-x.rb")
        ]
      )

      diagnostic = build_aggregator(registry: registry).plugin_load_diagnostics.first

      expect(diagnostic.rule).to eq("load-error")
      expect(diagnostic.source_family).to eq(:plugin_loader)
      expect(diagnostic.message).to eq(
        'plugin "x" raised during init: RuntimeError: boom ' \
        "(loaded from /checkout/plugins/rigor-x/lib/rigor-x.rb)"
      )
    end

    it "leaves a require-failure message unchanged when no file was resolved" do
      registry = Rigor::Plugin::Registry.new(
        load_errors: [load_error('could not load plugin gem "rigor-y": cannot load such file')]
      )

      diagnostic = build_aggregator(registry: registry).plugin_load_diagnostics.first

      expect(diagnostic.message).to eq('could not load plugin gem "rigor-y": cannot load such file')
      expect(diagnostic.message).not_to include("loaded from")
    end
  end

  describe "pre_eval_diagnostics" do
    it "flags a configured pre_eval path that does not exist on disk" do
      configuration = Rigor::Configuration.new("pre_eval" => ["does/not/exist.rb"])

      diagnostics = build_aggregator(configuration: configuration).pre_eval_diagnostics

      expect(diagnostics.size).to eq(1)
      expect(diagnostics.first.rule).to eq("pre-eval.file-not-found")
      expect(diagnostics.first.severity).to eq(:error)
      expect(diagnostics.first.message).to include('"does/not/exist.rb"')
    end

    it "does not flag a pre_eval path that exists, and folds in the scanner's parse-error stream" do
      Dir.mktmpdir do |dir|
        real_path = File.join(dir, "boot.rb")
        File.write(real_path, "1")
        configuration = Rigor::Configuration.new("pre_eval" => [real_path])
        scanner_hash = { path: "app/models/x.rb", line: 3, column: 5,
                         message: "unexpected token", severity: :warning, rule: "pre-eval.parse-error" }

        diagnostics = build_aggregator(
          configuration: configuration, pre_eval_diagnostics_from_scanner: [scanner_hash]
        ).pre_eval_diagnostics

        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.rule).to eq("pre-eval.parse-error")
        expect(diagnostics.first.path).to eq("app/models/x.rb")
        expect(diagnostics.first.line).to eq(3)
        expect(diagnostics.first.column).to eq(5)
        expect(diagnostics.first.severity).to eq(:warning)
        expect(diagnostics.first.message).to eq("unexpected token")
        expect(diagnostics.first.source_family).to eq(:builtin)
      end
    end
  end

  describe "dependency_source_diagnostics" do
    it "surfaces one warning per unresolvable source_inference gem, naming the gem and the reason" do
      index = Rigor::Analysis::DependencySourceInference::Index.new(
        unresolvable: [
          Rigor::Analysis::DependencySourceInference::GemResolver::Unresolvable.new(
            gem_name: "not-a-real-gem", reason: :not_in_bundle
          )
        ]
      )

      diagnostic = build_aggregator(dependency_source_index: index).dependency_source_diagnostics.first

      expect(diagnostic.rule).to eq("dynamic.dependency-source.gem-not-found")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message).to include('"not-a-real-gem"')
      expect(diagnostic.message).to include("not_in_bundle")
    end
  end

  describe "dependency_source_budget_diagnostics" do
    it "names the gem and the configured per-gem cap when a gem's walk exceeded its budget" do
      configuration = Rigor::Configuration.new("dependencies" => { "budget_per_gem" => 1500 })
      index = Rigor::Analysis::DependencySourceInference::Index.new(budget_exceeded: ["huge_gem"])

      diagnostic = build_aggregator(
        configuration: configuration, dependency_source_index: index
      ).dependency_source_budget_diagnostics.first

      expect(diagnostic.rule).to eq("dynamic.dependency-source.budget-exceeded")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message).to include('"huge_gem"')
      expect(diagnostic.message).to include("1500")
    end
  end

  describe "dependency_source_config_conflict_diagnostics" do
    it "surfaces one warning per real dedupe-time mode conflict, verbatim from Dependencies#warnings" do
      # `Dependencies.from_h` dedupes `source_inference:` entries by gem name; two entries for the SAME gem
      # with DIFFERENT `mode:` is exactly the `includes:`-chain ambiguity `dedupe_entries` warns about (a
      # `Dependencies` instance is frozen at construction, so this drives the real merge rather than stubbing
      # the frozen `#warnings` reader).
      configuration = Rigor::Configuration.new(
        "dependencies" => { "source_inference" => [
          { "gem" => "foo", "mode" => "when_missing" },
          { "gem" => "foo", "mode" => "full" }
        ] }
      )

      diagnostic = build_aggregator(
        configuration: configuration
      ).dependency_source_config_conflict_diagnostics.first

      expect(diagnostic.rule).to eq("dynamic.dependency-source.config-conflict")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message).to eq(
        'dependencies.source_inference[].gem "foo" declared with conflicting modes ' \
        "(:when_missing vs :full); the later (:full) wins."
      )
    end
  end

  describe "rbs_coverage_diagnostics" do
    it "reports an :info diagnostic naming every locked gem none of the four RBS sources cover" do
      locked = { "totally-uncovered-gem" => Rigor::Environment::LockfileResolver::LockedGem.new(
        name: "totally-uncovered-gem", version: "1.0.0", platform: "ruby"
      ) }
      allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
      allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:discover).and_return([])

      diagnostic = build_aggregator.rbs_coverage_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.missing-gem")
      expect(diagnostic.severity).to eq(:info)
      expect(diagnostic.message).to include("totally-uncovered-gem")
      expect(diagnostic.message).to include("1 gem(s)")
    end

    # Two names, both under the 5-sample cap: with a SINGLE uncovered gem `sample.join(', ')` reads
    # identically under any separator (`["x"].join(nil) == "x"`), masking a dropped/altered `, `. Naming both
    # in one assertion bites that mutant.
    it "joins multiple uncovered gem names with a comma" do
      locked = %w[first-gem second-gem].to_h do |name|
        [name, Rigor::Environment::LockfileResolver::LockedGem.new(name: name, version: "1.0.0", platform: "ruby")]
      end
      allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
      allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:discover).and_return([])

      diagnostic = build_aggregator.rbs_coverage_diagnostics.first

      expect(diagnostic.message).to include("first-gem, second-gem")
    end

    it "leaves the project's own path gems out of the uncovered set (#2441)" do
      # A PATH gem whose directory holds a `paths:` entry is the analysed project, not a dependency missing RBS.
      # #2592 — it counts only with Ruby the file walker analyses, so the gem's `lib/` holds a file.
      Dir.mktmpdir("rigor-own-gem-") do |dir|
        Dir.chdir(dir) do
          FileUtils.mkdir_p("own-gem/lib")
          File.write("own-gem/lib/own_gem.rb", "")
          locked = {
            "own-gem" => Rigor::Environment::LockfileResolver::LockedGem.new(
              name: "own-gem", version: "1.0.0", platform: "ruby", path_source: File.join(Dir.pwd, "own-gem")
            ),
            "third-gem" => Rigor::Environment::LockfileResolver::LockedGem.new(
              name: "third-gem", version: "1.0.0", platform: "ruby"
            )
          }
          allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
          allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
          allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:discover).and_return([])
          configuration = Rigor::Configuration.new("paths" => ["own-gem/lib"])

          message = build_aggregator(configuration: configuration).rbs_coverage_diagnostics.first.message

          expect(message).to include("1 gem(s)").and include("third-gem")
          expect(message).not_to include("own-gem")
        end
      end
    end

    # Issue #2962 — the coverage check reads the same resolved library list the environment loads
    # (`Environment::BaseLibraries.resolve`), not `DEFAULT_LIBRARIES` alone: a gem named under
    # `libraries:` HAS RBS and must not be reported missing. `auto_detect: false` keeps the real
    # `stdlib_library_names` read deterministic regardless of the spec's cwd.
    it "does not report a locked gem covered through `libraries:`" do
      locked = {
        "minitest" => Rigor::Environment::LockfileResolver::LockedGem.new(
          name: "minitest", version: "5.0.0", platform: "ruby"
        ),
        "totally-uncovered-gem" => Rigor::Environment::LockfileResolver::LockedGem.new(
          name: "totally-uncovered-gem", version: "1.0.0", platform: "ruby"
        )
      }
      allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
      allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:discover).and_return([])
      configuration = Rigor::Configuration.new(
        "libraries" => ["minitest"], "rbs_collection" => { "auto_detect" => false }
      )

      message = build_aggregator(configuration: configuration).rbs_coverage_diagnostics.first.message

      expect(message).to include("1 gem(s)").and include("totally-uncovered-gem")
      expect(message).not_to include("minitest")
    end

    # Issue #2962 — same for a lockfile `source: { type: stdlib }` entry: it installs nothing under the
    # collection root (so `discover` stays real and returns []), but its name loads as an RBS library.
    it "does not report a locked gem covered through a lockfile stdlib entry" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "rbs_collection.lock.yaml"), <<~YAML)
          ---
          path: ".gem_rbs_collection"
          gems:
          - { name: ripper, version: '0', source: { type: stdlib } }
        YAML
        locked = {
          "ripper" => Rigor::Environment::LockfileResolver::LockedGem.new(
            name: "ripper", version: "0.1.0", platform: "ruby"
          ),
          "totally-uncovered-gem" => Rigor::Environment::LockfileResolver::LockedGem.new(
            name: "totally-uncovered-gem", version: "1.0.0", platform: "ruby"
          )
        }
        allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
        allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
        configuration = Rigor::Configuration.new(
          "rbs_collection" => { "lockfile" => File.join(dir, "rbs_collection.lock.yaml") }
        )

        message = build_aggregator(configuration: configuration).rbs_coverage_diagnostics.first.message

        expect(message).to include("1 gem(s)").and include("totally-uncovered-gem")
        expect(message).not_to include("ripper")
      end
    end

    # Issue #2962 review — a name RBS has no library for is dropped by the loader, so it covers nothing. The probe
    # is stubbed to know no library, so the rows do not depend on what the spec process can resolve.
    it "still reports a locked gem named under `libraries:` that RBS has no library for" do
      locked = {
        "foogem" => Rigor::Environment::LockfileResolver::LockedGem.new(
          name: "foogem", version: "1.0.0", platform: "ruby"
        )
      }
      allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
      allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:discover).and_return([])
      allow(Rigor::LibraryProbe).to receive(:predicate).and_return(->(_lib) { false })
      configuration = Rigor::Configuration.new(
        "libraries" => ["foogem"], "rbs_collection" => { "auto_detect" => false }
      )

      message = build_aggregator(configuration: configuration).rbs_coverage_diagnostics.first&.message

      expect(message).to include("1 gem(s)").and include("foogem")
    end

    it "still reports a locked gem named by a lockfile stdlib entry that RBS has no library for" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "rbs_collection.lock.yaml"), <<~YAML)
          ---
          path: ".gem_rbs_collection"
          gems:
          - { name: foogem, version: '0', source: { type: stdlib } }
        YAML
        locked = {
          "foogem" => Rigor::Environment::LockfileResolver::LockedGem.new(
            name: "foogem", version: "1.0.0", platform: "ruby"
          )
        }
        allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return(locked)
        allow(Rigor::Environment::BundleSigDiscovery).to receive(:discover).and_return([])
        allow(Rigor::LibraryProbe).to receive(:predicate).and_return(->(_lib) { false })
        configuration = Rigor::Configuration.new(
          "rbs_collection" => { "lockfile" => File.join(dir, "rbs_collection.lock.yaml") }
        )

        message = build_aggregator(configuration: configuration).rbs_coverage_diagnostics.first&.message

        expect(message).to include("1 gem(s)").and include("foogem")
      end
    end

    it "is silent when the project has no lockfile (nothing locked to classify)" do
      allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return({})

      expect(build_aggregator.rbs_coverage_diagnostics).to eq([])
    end
  end

  # Issue #3030 — the routing hint for a directory set up for an `rbs collection` lockfile that has none.
  describe "rbs_collection_setup_hint_diagnostics" do
    it "reports one :info naming the bin/test setup in a gem_rbs_collection test directory" do
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:missing_lockfile_hint)
        .and_return(:collection_test_dir)

      diagnostics = build_aggregator.rbs_collection_setup_hint_diagnostics

      expect(diagnostics.map(&:rule)).to eq(["rbs.coverage.collection-not-installed"])
      expect(diagnostics.first.severity).to eq(:info)
      expect(diagnostics.first.message).to include("rbs_collection.lock.yaml").and include("`bin/test`")
    end

    it "names `rbs collection install` beside an rbs_collection.yaml" do
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:missing_lockfile_hint)
        .and_return(:collection_config)

      expect(build_aggregator.rbs_collection_setup_hint_diagnostics.first.message)
        .to include("run `rbs collection install`")
    end

    it "passes the configured lockfile and auto-detect setting, and is silent with no hint" do
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:missing_lockfile_hint).and_return(nil)
      configuration = Rigor::Configuration.new(
        "rbs_collection" => { "lockfile" => "custom.lock.yaml", "auto_detect" => false }
      )

      expect(build_aggregator(configuration: configuration).rbs_collection_setup_hint_diagnostics).to eq([])
      expect(Rigor::Environment::RbsCollectionDiscovery).to have_received(:missing_lockfile_hint)
        .with(lockfile_path: "custom.lock.yaml", auto_detect: false)
    end
  end

  describe "rbs_inline_annotation_hint_diagnostics" do
    def expansion_for(*paths)
      { files: paths, errors: [] }
    end

    it "stays silent when the rbs-inline library already resolves" do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(true)

      expect(build_aggregator.rbs_inline_annotation_hint_diagnostics(expansion_for)).to eq([])
    end

    it "stays silent when an rbs-inline plugin is already active, even with the library absent" do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(false)
      plugin_class = Class.new(Rigor::Plugin::Base) { manifest(id: "rbs-inline", version: "0.1.0") }
      registry = Rigor::Plugin::Registry.new(plugins: [plugin_class.new(services: services)])

      diagnostics = build_aggregator(registry: registry).rbs_inline_annotation_hint_diagnostics(expansion_for)

      expect(diagnostics).to eq([])
    end

    it "names the first file carrying an inline-RBS-shaped comment when the library is absent" do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(false)
      Dir.mktmpdir do |dir|
        plain = File.join(dir, "plain.rb")
        annotated = File.join(dir, "annotated.rb")
        File.write(plain, "def foo; end\n")
        File.write(annotated, "#: (Integer) -> String\ndef foo(x); end\n")

        diagnostics = build_aggregator.rbs_inline_annotation_hint_diagnostics(expansion_for(plain, annotated))

        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.rule).to eq("rbs.coverage.inline-annotations-unsynthesized")
        expect(diagnostics.first.severity).to eq(:info)
        expect(diagnostics.first.message).to include("annotated.rb")
      end
    end

    # Issue #4167 — a file whose only annotations are `@extrbs` lines drew nothing.
    it "names a file whose only annotation is an `@extrbs` line, and the `rbs` this run is on" do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(false)
      stub_const("RBS::VERSION", "3.10.0")
      Dir.mktmpdir do |dir|
        annotated = File.join(dir, "annotated.rb")
        File.write(annotated, "# @extrbs name: non-empty-string\ndef label(name) = name\n")

        message = build_aggregator.rbs_inline_annotation_hint_diagnostics(expansion_for(annotated)).first.message

        expect(message).to include("annotated.rb", "`rbs` 3.10.0", "needs 4.1.0 or newer", "`gem install rbs`")
      end
    end

    it "does not read another tag that starts with `@extrbs` as an annotation" do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(false)
      Dir.mktmpdir do |dir|
        other = File.join(dir, "other.rb")
        File.write(other, "# @extrbs! x\n# @extrbsx: y\ndef foo; end\n")

        expect(build_aggregator.rbs_inline_annotation_hint_diagnostics(expansion_for(other))).to eq([])
      end
    end

    it "stays silent when no scanned file carries the annotation shape" do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(false)
      Dir.mktmpdir do |dir|
        plain = File.join(dir, "plain.rb")
        File.write(plain, "def foo; end\n# :nodoc:\n")

        expect(build_aggregator.rbs_inline_annotation_hint_diagnostics(expansion_for(plain))).to eq([])
      end
    end
  end

  describe "rbs_quarantined_signature_diagnostics" do
    it "names an absolute-path quarantined file relative to the project root" do
      # `relative_signature_path` only strips the cwd prefix when the loader-recorded path is absolute AND
      # under it — a plain relative fixture (`"sig/broken.rbs"`) never enters that branch at all.
      absolute = File.join(Dir.pwd, "sig/broken.rbs")
      quarantined = [[absolute, 4]]

      diagnostic = build_aggregator(
        quarantined_signatures_snapshot: quarantined
      ).rbs_quarantined_signature_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.quarantined-signature")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message)
        .to include("1 project RBS file(s) (under `signature_paths:` or the auto-discovered `sig/`)")
      expect(diagnostic.message).to include("sig/broken.rbs")
      expect(diagnostic.message).not_to include(Dir.pwd)
    end

    it "samples the first five names, comma-joined, and counts the rest into a `, and N more` suffix" do
      # Seven quarantined files: exercises the `quarantined.size > sample_size` suffix arm (line 426) AND the
      # multi-name `sample.join(', ')` separator (line 432) — a single-item fixture can distinguish neither
      # (a lone element renders identically under any separator, and 1 is never > 5).
      quarantined = (1..7).map { |i| ["sig/broken_#{i}.rbs", 1] }

      diagnostic = build_aggregator(
        quarantined_signatures_snapshot: quarantined
      ).rbs_quarantined_signature_diagnostics.first

      expect(diagnostic.message).to include("7 project RBS file(s)")
      expect(diagnostic.message).to include(
        "sig/broken_1.rbs, sig/broken_2.rbs, sig/broken_3.rbs, sig/broken_4.rbs, sig/broken_5.rbs, " \
        "and 2 more"
      )
    end

    it "is silent when nothing was quarantined" do
      expect(build_aggregator(quarantined_signatures_snapshot: []).rbs_quarantined_signature_diagnostics).to eq([])
    end
  end

  describe "rbs_environment_build_failed_diagnostics" do
    it "names the raised error class, the first line, and the conflicting signature files, comma-joined" do
      # Two conflicting buffers (not one) — `sample.join(', ')` (line 448) needs a multi-element array to
      # distinguish a separator mutation from the identical single-element rendering.
      failure = [RBS::DuplicatedDeclarationError, "Foo::Bar is duplicated",
                 ["sig/conflict_a.rbs", "sig/conflict_b.rbs"]]

      diagnostic = build_aggregator(
        env_build_failure_snapshot: failure
      ).rbs_environment_build_failed_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.environment-build-failed")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message).to include("RBS::DuplicatedDeclarationError")
      expect(diagnostic.message).to include("Foo::Bar is duplicated")
      expect(diagnostic.message).to include("sig/conflict_a.rbs, sig/conflict_b.rbs")
    end

    it "is silent (no `Conflicting signature file(s):` clause) when the failure names no buffers" do
      failure = [RBS::DuplicatedDeclarationError, "Foo::Bar is duplicated", []]

      diagnostic = build_aggregator(env_build_failure_snapshot: failure).rbs_environment_build_failed_diagnostics.first

      expect(diagnostic.message).not_to include("Conflicting signature file(s)")
    end

    it "is silent when the environment built successfully (no failure snapshot)" do
      expect(build_aggregator(env_build_failure_snapshot: nil).rbs_environment_build_failed_diagnostics).to eq([])
    end
  end

  # Issue #696 — the per-class rung between the two above.
  describe "rbs_definition_build_failed_diagnostics" do
    # `[class_name, error_class, member, buffers]` — the third slot is the MEMBER, taken off the error
    # object, not a line of its message (issue #696 review, F4).
    def definition_failure(class_name, member: "::Object#blank?", buffers: ["sig/acme.rbs"])
      [class_name, "RBS::DuplicatedMethodDefinitionError", member, buffers]
    end

    it "names the count, the failed classes, and the conflicting signature files, comma-joined" do
      diagnostic = build_aggregator(
        definition_build_failures_snapshot: [definition_failure("Acme", buffers: %w[sig/a.rbs sig/b.rbs]),
                                             definition_failure("Widget", buffers: %w[sig/a.rbs])]
      ).rbs_definition_build_failed_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.definition-build-failed")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.path).to eq(".rigor.yml")
      expect(diagnostic.message).to start_with("2 RBS class definition(s) failed to build")
      expect(diagnostic.message).to include("Acme, Widget")
      # Deduped across classes: one collision names one file pair, however many classes it took down.
      expect(diagnostic.message).to include("Conflicting signature file(s): sig/a.rbs, sig/b.rbs")
    end

    # F4 — the failed-class list is DESCENDANTS. `Acme` and `Widget` above are not where the fix goes; the
    # member is, and it is the only part of the message that survives a cache hit intact. The error class is
    # attributed to the first failure explicitly rather than to all of them, because the per-class memo keeps
    # only the first reason and one run can mix error classes.
    it "names the first failure's member and error class, scoped to that first failure" do
      diagnostic = build_aggregator(
        definition_build_failures_snapshot: [definition_failure("String"), definition_failure("Integer")]
      ).rbs_definition_build_failed_diagnostics.first

      expect(diagnostic.message)
        .to include("First failure: RBS::DuplicatedMethodDefinitionError on `::Object#blank?`.")
    end

    # `RecursiveAncestorError` and friends carry no member at all, so the clause names the error class alone
    # rather than inventing one.
    it "omits the member when the error carried none" do
      diagnostic = build_aggregator(
        definition_build_failures_snapshot: [definition_failure("Acme", member: nil)]
      ).rbs_definition_build_failed_diagnostics.first

      expect(diagnostic.message).to include("First failure: RBS::DuplicatedMethodDefinitionError.")
      expect(diagnostic.message).not_to include("on ``")
    end

    it "samples the first five class names, comma-joined, and counts the rest into a `, and N more` suffix" do
      failures = (1..7).map { |n| definition_failure("Acme#{n}") }

      diagnostic = build_aggregator(
        definition_build_failures_snapshot: failures
      ).rbs_definition_build_failed_diagnostics.first

      expect(diagnostic.message).to include("Acme1, Acme2, Acme3, Acme4, Acme5, and 2 more")
    end

    # Issue #1902 — the snapshot arrives in DEMAND order, which an `--incremental` recheck (its closure's
    # classes first, then the replayed set) and a worker pool (per-worker drain order) each change without
    # changing the set. The sample and the "First failure" clause (with the advice it selects) follow class
    # name, and the file list is sorted on its own (`base.rbs` belongs to `Zeta`, the last class).
    it "renders the same message whatever order the failures were recorded in" do
      zeta = ["Zeta", "RBS::GenericParameterMismatchError", "::Zeta", ["sig/base.rbs"]]
      alpha = definition_failure("Alpha", member: "::Alpha#label", buffers: ["sig/alpha.rbs"])
      mid = definition_failure("Mid", member: "::Mid#label", buffers: ["sig/mid.rbs"])

      messages = [[zeta, alpha, mid], [mid, alpha, zeta]].map do |failures|
        build_aggregator(definition_build_failures_snapshot: failures)
          .rbs_definition_build_failed_diagnostics.first.message
      end

      expect(messages.uniq.size).to eq(1)
      expect(messages.first).to include("failed to build: Alpha, Mid, Zeta.")
      expect(messages.first).to include("First failure: RBS::DuplicatedMethodDefinitionError on `::Alpha#label`.")
      expect(messages.first).to include("Conflicting signature file(s): sig/alpha.rbs, sig/base.rbs, sig/mid.rbs.")
      expect(messages.first).to include("remove the duplicate declaration")
    end

    it "omits the `Conflicting signature file(s):` clause when the error named no buffers" do
      diagnostic = build_aggregator(
        definition_build_failures_snapshot: [definition_failure("Acme", buffers: [])]
      ).rbs_definition_build_failed_diagnostics.first

      expect(diagnostic.message).to include("Acme")
      expect(diagnostic.message).not_to include("Conflicting signature file(s)")
    end

    it "is silent when every definition built" do
      expect(build_aggregator(definition_build_failures_snapshot: []).rbs_definition_build_failed_diagnostics)
        .to eq([])
    end
  end

  # Issue #784 — the fourth, narrowest rung: the implicit HKT scan over RBS `type` aliases raised.
  describe "rbs_hkt_scan_failed_diagnostics" do
    it "is silent when the scan built (or was never demanded)" do
      expect(build_aggregator(hkt_scan_failure_snapshot: nil).rbs_hkt_scan_failed_diagnostics).to eq([])
    end

    it "names the error class, the first message line, and the relativized raise-site frame" do
      failure = ["NameError", "simulated scan bug",
                 "/opt/gems/rigor-9.9.9/lib/rigor/inference/hkt_registry.rb:12:in 'scan_rbs_loader'", :scan]

      diagnostic = build_aggregator(hkt_scan_failure_snapshot: failure).rbs_hkt_scan_failed_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.hkt-scan-failed")
      expect(diagnostic.severity).to eq(:error)
      expect(diagnostic.path).to eq(".rigor.yml")
      expect(diagnostic.line).to eq(1)
      expect(diagnostic.column).to eq(1)
      expect(diagnostic.message).to start_with("The implicit HKT scan over RBS `type` aliases raised")
      expect(diagnostic.message).to include("NameError")
      expect(diagnostic.message).to include("simulated scan bug")
      expect(diagnostic.message).to include(" at lib/rigor/inference/hkt_registry.rb:12:in 'scan_rbs_loader'")
    end

    it "omits the ` at ` frame clause when the tuple carries no frame" do
      failure = ["NameError", "simulated scan bug", nil, :scan]

      diagnostic = build_aggregator(hkt_scan_failure_snapshot: failure).rbs_hkt_scan_failed_diagnostics.first

      expect(diagnostic.message).to include("simulated scan bug")
      expect(diagnostic.message).not_to include(" at ")
    end

    # Issue #791 — the same slot, the same rule id, a different stage: the plugin-manifest aggregation, not
    # the `type`-alias scan. The scan wording would send the reader to a `.rbs` that is not the problem, so
    # the row must say which build failed and which registry the run fell back to.
    it "words the overlay stage for the plugin, not for the user's `.rbs`" do
      failure = ["ArgumentError", 'plugin "hktboom" raised while contributing HKT registrations: boom',
                 "/opt/gems/rigor-9.9.9/lib/rigor/plugin/registry.rb:330:in 'hkt_overlay_registry'", :overlay]

      diagnostic = build_aggregator(hkt_scan_failure_snapshot: failure).rbs_hkt_scan_failed_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.hkt-scan-failed")
      expect(diagnostic.severity).to eq(:error)
      expect(diagnostic.path).to eq(".rigor.yml")
      expect(diagnostic.message).to start_with("Building the plugin HKT overlay raised")
      expect(diagnostic.message).to include('plugin "hktboom"')
      expect(diagnostic.message).to include(" at lib/rigor/plugin/registry.rb:330:in 'hkt_overlay_registry'")
      # The `.rbs` scan still ran on top of the bundled registrations — the row must not blame signatures.
      expect(diagnostic.message).to include("your own `.rbs` overlay")
      expect(diagnostic.message).not_to include("The implicit HKT scan over RBS `type` aliases raised")
    end
  end

  describe "rbs_synthesized_namespace_diagnostics" do
    it "names the synthesized namespaces" do
      diagnostic = build_aggregator(
        synthesized_namespaces_snapshot: ["Foo::Bar"]
      ).rbs_synthesized_namespace_diagnostics.first

      expect(diagnostic.rule).to eq("rbs.coverage.synthesized-namespace")
      expect(diagnostic.severity).to eq(:info)
      expect(diagnostic.message).to include("Foo::Bar")
    end

    it "samples the first five names, comma-joined, and counts the rest into a `, and N more` suffix" do
      # Seven namespaces: exercises the `synthesized.size > sample_size` suffix arm (line 474) AND the
      # multi-name `sample.join(', ')` separator (line 481) — a single-item fixture distinguishes neither.
      namespaces = (1..7).map { |i| "Foo::Ns#{i}" }

      diagnostic = build_aggregator(
        synthesized_namespaces_snapshot: namespaces
      ).rbs_synthesized_namespace_diagnostics.first

      expect(diagnostic.message).to include("7 RBS namespace(s)")
      expect(diagnostic.message).to include(
        "Foo::Ns1, Foo::Ns2, Foo::Ns3, Foo::Ns4, Foo::Ns5, and 2 more"
      )
    end

    it "is silent when the snapshot is nil (pool mode never fills it)" do
      expect(build_aggregator(synthesized_namespaces_snapshot: nil).rbs_synthesized_namespace_diagnostics).to eq([])
    end

    it "is silent when the snapshot is an empty set" do
      expect(build_aggregator(synthesized_namespaces_snapshot: []).rbs_synthesized_namespace_diagnostics).to eq([])
    end
  end

  describe "conforms_to_diagnostics" do
    it "names the missing methods for an Unsatisfied conformance record" do
      record = Rigor::RbsExtended::ConformanceChecker::Unsatisfied.new(
        class_name: "MyClass", interface_name: "_Comparable", missing_methods: [:<=>], location: nil
      )

      diagnostic = build_aggregator(conformance_results_snapshot: [record]).conforms_to_diagnostics.first

      expect(diagnostic.rule).to eq("rbs_extended.unsatisfied-conformance")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message).to include("MyClass")
      expect(diagnostic.message).to include("_Comparable")
      expect(diagnostic.message).to include("`#<=>`")
      expect(diagnostic.message).to include("required method")
      # Pluralization boundary — a single missing method reads "required method" (singular); the neighbouring
      # multi-method case below exercises the `#{count} required methods` (plural) arm of the same ternary.
    end

    it "pluralizes the required-method count and reports at the record's real location" do
      location = RigorDiagnosticAggregatorSpecFakeLocation.new(
        RigorDiagnosticAggregatorSpecFakeBuffer.new("lib/my_class.rb"), 10, 2
      )
      record = Rigor::RbsExtended::ConformanceChecker::Unsatisfied.new(
        class_name: "MyClass", interface_name: "_Comparable", missing_methods: %i[< >], location: location
      )

      diagnostic = build_aggregator(conformance_results_snapshot: [record]).conforms_to_diagnostics.first

      expect(diagnostic.message).to include("2 required methods")
      # Two names (not one) — `missing_methods.map { … }.join(', ')` (line 397) needs a multi-element array
      # to distinguish a separator mutation from the single-element rendering the case above cannot.
      expect(diagnostic.message).to include("`#<`, `#>`")
      expect(diagnostic.path).to eq("lib/my_class.rb")
      expect(diagnostic.line).to eq(10)
      expect(diagnostic.column).to eq(3)
    end

    it "names the method and the incompatibility detail for an IncompatibleSignature record" do
      record = Rigor::RbsExtended::ConformanceChecker::IncompatibleSignature.new(
        class_name: "MyClass", interface_name: "_Comparable", method_name: :<=>,
        detail: "return type is not a subtype", location: nil
      )

      diagnostic = build_aggregator(conformance_results_snapshot: [record]).conforms_to_diagnostics.first

      expect(diagnostic.rule).to eq("rbs_extended.unsatisfied-conformance")
      expect(diagnostic.method_name).to eq(:<=>)
      expect(diagnostic.message).to include("MyClass#<=>")
      expect(diagnostic.message).to include("return type is not a subtype")
    end

    # Issue #928 — the rule id stays the shared `dynamic.rbs-extended.unresolved`, but this producer stamps
    # `:warning` where the others stamp `:info`: the row says a directive the author wrote is checking
    # nothing, and it is visible only to a project that wrote one.
    it "flags an UnresolvedInterface record as a :warning, naming the unresolved interface" do
      record = Rigor::RbsExtended::ConformanceChecker::UnresolvedInterface.new(
        class_name: "MyClass", interface_name: "_Nope", location: nil
      )

      diagnostic = build_aggregator(conformance_results_snapshot: [record]).conforms_to_diagnostics.first

      expect(diagnostic.rule).to eq("dynamic.rbs-extended.unresolved")
      expect(diagnostic.severity).to eq(:warning)
      expect(diagnostic.message).to include("MyClass")
      expect(diagnostic.message).to include("_Nope")
    end

    it "is silent when the snapshot is nil or empty" do
      expect(build_aggregator(conformance_results_snapshot: nil).conforms_to_diagnostics).to eq([])
      expect(build_aggregator(conformance_results_snapshot: []).conforms_to_diagnostics).to eq([])
    end
  end

  describe "rbs_extended_reporter_diagnostics" do
    it "drains unresolved-payload and lossy-projection events into distinct diagnostic rules" do
      reporter = Rigor::RbsExtended::Reporter.new
      reporter.record_unresolved(payload: "rigor:v1:wat")
      reporter.record_lossy_projection(head: "pick_of")

      diagnostics = build_aggregator(rbs_extended_reporter: reporter).rbs_extended_reporter_diagnostics

      unresolved = diagnostics.find { |d| d.rule == "dynamic.rbs-extended.unresolved" }
      lossy = diagnostics.find { |d| d.rule == "dynamic.shape.lossy-projection" }
      expect(unresolved.message).to include("rigor:v1:wat")
      expect(lossy.message).to include("pick_of")
      expect(diagnostics.map(&:severity).uniq).to eq([:info])
    end

    # Issue #805 — the two older streams are positioned from the entry's own `(path, line, column)` triple
    # too, not from an `RBS::Location` the entry carries. Reading a location here is what forced the entries
    # to hold one, which is what killed every fork worker at drain time.
    it "positions the unresolved and lossy-projection rows from the entry's own primitives" do
      reporter = Rigor::RbsExtended::Reporter.new
      reporter.record_unresolved(payload: "rigor:v1:wat", path: "sig/widget.rbs", line: 2, column: 3)
      reporter.record_lossy_projection(head: "pick_of", path: "sig/other.rbs", line: 9, column: 5)

      diagnostics = build_aggregator(rbs_extended_reporter: reporter).rbs_extended_reporter_diagnostics

      expect(diagnostics.map { |d| [d.path, d.line, d.column] })
        .to eq([["sig/widget.rbs", 2, 3], ["sig/other.rbs", 9, 5]])
    end

    # ADR-109 WD3 — the deprecated-form stream names the replacement spelling and stays :info.
    it "drains deprecated-form events into dynamic.rbs-extended.deprecated-form rows naming the replacement" do
      reporter = Rigor::RbsExtended::Reporter.new
      reporter.record_deprecated_form(payload: "int<5, 10>", replacement: "Integer[5..10]",
                                      path: "sig/widget.rbs", line: 4, column: 3)

      diagnostics = build_aggregator(rbs_extended_reporter: reporter).rbs_extended_reporter_diagnostics

      expect(diagnostics.size).to eq(1)
      row = diagnostics.first
      expect(row.rule).to eq("dynamic.rbs-extended.deprecated-form")
      expect(row.severity).to eq(:info)
      expect(row.message).to include("`int<5, 10>`").and include("`Integer[5..10]`")
      expect([row.path, row.line, row.column]).to eq(["sig/widget.rbs", 4, 3])
    end

    it "falls back to .rigor.yml:1:1 for an unresolved payload with no position" do
      reporter = Rigor::RbsExtended::Reporter.new
      reporter.record_unresolved(payload: "rigor:v1:wat")

      diagnostic = build_aggregator(rbs_extended_reporter: reporter).rbs_extended_reporter_diagnostics.first

      expect([diagnostic.path, diagnostic.line, diagnostic.column]).to eq([".rigor.yml", 1, 1])
    end

    # Issue #785 — the third stream. Positioned from the entry's own `(path, line, column)` triple rather
    # than from an `RBS::Location`, so the pool drain can carry it.
    it "drains an hkt-directive failure at the annotation's own position" do
      reporter = Rigor::RbsExtended::Reporter.new
      reporter.record_hkt_error(message: "arity must be a positive Integer, got nil",
                                path: "sig/overlay.rbs", line: 7, column: 3)

      diagnostic = build_aggregator(rbs_extended_reporter: reporter)
                   .rbs_extended_reporter_diagnostics
                   .find { |d| d.rule == "dynamic.rbs-extended.hkt-directive-invalid" }

      expect(diagnostic.severity).to eq(:info)
      expect(diagnostic.source_family).to eq(:builtin)
      expect(diagnostic.path).to eq("sig/overlay.rbs")
      expect(diagnostic.line).to eq(7)
      expect(diagnostic.column).to eq(3)
      expect(diagnostic.message).to include("arity must be a positive Integer")
      expect(diagnostic.message).to include("Dynamic[top]")
    end

    it "falls back to .rigor.yml:1:1 for an hkt-directive failure with no location" do
      reporter = Rigor::RbsExtended::Reporter.new
      reporter.record_hkt_error(message: "params= is required")

      diagnostic = build_aggregator(rbs_extended_reporter: reporter)
                   .rbs_extended_reporter_diagnostics.first

      expect([diagnostic.path, diagnostic.line, diagnostic.column]).to eq([".rigor.yml", 1, 1])
    end

    it "is silent when the reporter accumulated nothing" do
      expect(build_aggregator.rbs_extended_reporter_diagnostics).to eq([])
    end
  end

  describe "source_rbs_synthesis_diagnostics" do
    it "reports a synthesis failure naming the plugin, the message, and the no-contribution fallback" do
      reporter = Rigor::Plugin::SourceRbsSynthesisReporter.new
      reporter.record(plugin_id: "rigor-rbs-inline", path: "lib/x.rb", message: "unexpected token", kind: :failed)

      diagnostic = build_aggregator(source_rbs_synthesis_reporter: reporter).source_rbs_synthesis_diagnostics.first

      expect(diagnostic.rule).to eq("source-rbs-synthesis-failed")
      expect(diagnostic.path).to eq("lib/x.rb")
      expect(diagnostic.message).to include("rigor-rbs-inline")
      expect(diagnostic.message).to include("unexpected token")
    end

    it "reports a not-honoured annotation on its own, distinct rule that does not distrust the whole file" do
      reporter = Rigor::Plugin::SourceRbsSynthesisReporter.new
      reporter.record(plugin_id: "rigor-rbs-inline", path: "lib/y.rb", message: "unknown directive @wat",
                      kind: :not_honoured)

      diagnostic = build_aggregator(source_rbs_synthesis_reporter: reporter).source_rbs_synthesis_diagnostics.first

      expect(diagnostic.rule).to eq("source-rbs-annotation-not-honoured")
      expect(diagnostic.message).to include("rigor-rbs-inline")
      expect(diagnostic.message).to include("unknown directive @wat")
      expect(diagnostic.message).to include("Unless that says otherwise, the file's other annotations are unaffected.")
    end

    it "is silent when the reporter accumulated nothing" do
      expect(build_aggregator.source_rbs_synthesis_diagnostics).to eq([])
    end

    # ADR-141 WD5 — a synthesizer that answers `#run_summary` totals its own notices in one run-level row.
    describe "a synthesizer's run summary" do
      let(:reporter) do
        Rigor::Plugin::SourceRbsSynthesisReporter.new.tap do |r|
          r.record(plugin_id: "rbs-inline", path: "lib/a.rb", message: "dropped A", kind: :not_honoured)
          r.record(plugin_id: "rbs-inline", path: "lib/b.rb", message: "failed B", kind: :failed)
          r.record(plugin_id: "other", path: "lib/c.rb", message: "dropped C", kind: :not_honoured)
        end
      end
      let(:summarizer) do
        Class.new do
          attr_reader :seen

          def run_summary(notices)
            @seen = notices
            "2 things dropped"
          end
        end.new
      end

      def registry_with(callable)
        plugin = Struct.new(:manifest).new(Struct.new(:id).new("rbs-inline"))
        Struct.new(:source_rbs_synthesizers).new([[plugin, callable]])
      end

      it "emits the summary once at the configuration file, from the plugin's own not-honoured notices" do
        rows = build_aggregator(source_rbs_synthesis_reporter: reporter, registry: registry_with(summarizer))
               .source_rbs_synthesis_diagnostics

        expect(rows.size).to eq(4)
        expect(rows.last).to have_attributes(
          path: Rigor::Configuration.new(Rigor::Configuration::DEFAULTS).config_display_path, line: 1, column: 1,
          severity: :info, rule: "source-rbs-annotation-not-honoured", message: "plugin `rbs-inline`: 2 things dropped"
        )
        expect(summarizer.seen).to eq([["lib/a.rb", "dropped A"]])
      end

      it "emits nothing for a summary of nil, or for a synthesizer that does not summarise" do
        silent = Class.new { def run_summary(_notices) = nil }.new

        [silent, ->(_path) {}].each do |callable|
          rows = build_aggregator(source_rbs_synthesis_reporter: reporter, registry: registry_with(callable))
                 .source_rbs_synthesis_diagnostics
          expect(rows.size).to eq(3)
        end
      end
    end
  end

  describe "boundary_cross_diagnostics" do
    it "names the class, method, RBS display, and the crossing gem" do
      reporter = Rigor::Analysis::DependencySourceInference::BoundaryCrossReporter.new
      reporter.record(class_name: "Foo", method_name: :bar, gem_name: "foo_gem", rbs_display: "() -> Integer")

      diagnostic = build_aggregator(boundary_cross_reporter: reporter).boundary_cross_diagnostics.first

      expect(diagnostic.rule).to eq("dynamic.dependency-source.boundary-cross")
      expect(diagnostic.severity).to eq(:info)
      expect(diagnostic.message).to include("Foo#bar")
      expect(diagnostic.message).to include("() -> Integer")
      expect(diagnostic.message).to include("foo_gem")
    end

    it "is silent when the reporter accumulated nothing" do
      expect(build_aggregator.boundary_cross_diagnostics).to eq([])
    end
  end

  describe "pre_file_diagnostics ordering" do
    # The class doc's constraint: "callers MUST NOT reorder the concatenation". One diagnostic per stream
    # (each with a distinguishable `rule`) proves both that every stream is actually invoked AND that the
    # documented order (`plugin_load, prepare, pre_eval, dependency_source, budget, config_conflict,
    # rbs_coverage, rbs_collection_setup_hint, rbs_inline_hint, expansion errors`) still holds — a `+`
    # swapped for the wrong operand (nil_inject/type_swap) would either drop a stream or shuffle this list.
    it "concatenates every pre-file stream in the documented order" do # rubocop:disable RSpec/ExampleLength
      registry = Rigor::Plugin::Registry.new(load_errors: [load_error("plugin load boom")])
      index = Rigor::Analysis::DependencySourceInference::Index.new(
        unresolvable: [
          Rigor::Analysis::DependencySourceInference::GemResolver::Unresolvable.new(
            gem_name: "g", reason: :not_in_bundle
          )
        ],
        budget_exceeded: ["g2"]
      )
      configuration = Rigor::Configuration.new(
        "dependencies" => { "source_inference" => [
          { "gem" => "foo", "mode" => "when_missing" },
          { "gem" => "foo", "mode" => "full" }
        ] }
      )
      allow(Rigor::Environment::LockfileResolver).to receive(:locked_gems).and_return({})
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(true)
      allow(Rigor::Environment::RbsCollectionDiscovery).to receive(:missing_lockfile_hint)
        .and_return(:collection_config)

      aggregator = build_aggregator(
        configuration: configuration, registry: registry, dependency_source_index: index,
        cached_plugin_prepare_diagnostics: [
          Rigor::Analysis::Diagnostic.new(path: ".rigor.yml", line: 1, column: 1, message: "prepare",
                                          severity: :error, rule: "prepare-rule")
        ],
        pre_eval_diagnostics_from_scanner: [
          { path: "x.rb", line: 1, column: 1, message: "scan", severity: :warning, rule: "pre-eval.parse-error" }
        ]
      )
      expansion = { files: [], errors: [
        Rigor::Analysis::Diagnostic.new(path: "bad.rb", line: 1, column: 1, message: "no such file",
                                        severity: :error)
      ] }

      rules = aggregator.pre_file_diagnostics(expansion).map(&:rule)

      expect(rules).to eq(%w[
        load-error prepare-rule pre-eval.parse-error dynamic.dependency-source.gem-not-found
        dynamic.dependency-source.budget-exceeded dynamic.dependency-source.config-conflict
        rbs.coverage.collection-not-installed
      ] + [nil])
    end

    it "omits the coordinator prepare-diagnostic slot under pool mode (each worker re-runs prepare)" do
      aggregator = build_aggregator(
        pool_mode: true,
        cached_plugin_prepare_diagnostics: [
          Rigor::Analysis::Diagnostic.new(path: ".rigor.yml", line: 1, column: 1, message: "prepare",
                                          severity: :error, rule: "prepare-rule")
        ]
      )

      rules = aggregator.pre_file_diagnostics({ files: [], errors: [] }).map(&:rule)

      expect(rules).not_to include("prepare-rule")
    end
  end

  describe "apply_severity_profile" do
    it "delegates to SeverityStamp, dropping a rule the profile resolves to :off" do
      configuration = Rigor::Configuration.new("severity_overrides" => { "some.rule" => "off" })
      diagnostics = [
        Rigor::Analysis::Diagnostic.new(path: "a.rb", line: 1, column: 1, message: "kept", severity: :warning,
                                        rule: "kept.rule"),
        Rigor::Analysis::Diagnostic.new(path: "b.rb", line: 1, column: 1, message: "dropped", severity: :warning,
                                        rule: "some.rule")
      ]

      result = build_aggregator(configuration: configuration).apply_severity_profile(diagnostics)

      expect(result.map(&:rule)).to eq(["kept.rule"])
    end

    it "preserves the structured fields when the profile re-stamps a diagnostic's severity" do
      # `def.return-type-mismatch` is authored :error and the default balanced profile resolves it to
      # :warning, so this exercises SeverityStamp's rebuild path — the one that must carry
      # receiver_type / method_name / project_definition_site through, not just the positional fields.
      diagnostic = Rigor::Analysis::Diagnostic.new(
        path: "a.rb", line: 3, column: 1, message: "return-type mismatch on `to_s'",
        severity: :error, rule: "def.return-type-mismatch",
        receiver_type: "String", method_name: "to_s", project_definition_site: "a.rb:3"
      )

      result = build_aggregator.apply_severity_profile([diagnostic]).first

      expect(result.severity).to eq(:warning)
      expect(result.method_name).to eq("to_s")
      expect(result.receiver_type).to eq("String")
      expect(result.project_definition_site).to eq("a.rb:3")
    end
  end

  # Issue #610 — the row for a plugin-contributed signature file that stood down against a colliding
  # generic arity. `:info`, because it reports the degradation Rigor CHOSE over a definition-build failure.
  describe "rbs_plugin_signature_stood_down_diagnostics" do
    it "emits one :info per file, naming the file, the class, both arities and the displacing source" do
      plugin_file = File.join(Dir.pwd, "plugins/rigor-activerecord/sig/active_record/relation.rbs")
      other = File.join(Dir.pwd, ".gem_rbs_collection/activerecord/8.0/activerecord.rbs")
      rows = build_aggregator(
        signature_standdowns_snapshot: [[plugin_file, "::ActiveRecord::Relation", 0, 1, other]]
      ).rbs_plugin_signature_stood_down_diagnostics

      expect(rows.size).to eq(1)
      row = rows.first
      expect(row.rule).to eq("rbs.coverage.plugin-signature-stood-down")
      expect(row.severity).to eq(:info)
      expect(row.path).to eq(".rigor.yml")
      expect(row.message).to include(
        "`plugins/rigor-activerecord/sig/active_record/relation.rbs` (a signature file a plugin contributes) " \
        "declares `ActiveRecord::Relation` with 1 type parameter, but " \
        "`.gem_rbs_collection/activerecord/8.0/activerecord.rbs` already declares it with no type parameters."
      )
      expect(row.message).not_to include(Dir.pwd)
    end

    it "names 'another loaded signature source' when the displacing declaration carries no file" do
      rows = build_aggregator(
        signature_standdowns_snapshot: [["sig/relation.rbs", "::Store::Relation", 2, 1, nil]]
      ).rbs_plugin_signature_stood_down_diagnostics

      expect(rows.first.message)
        .to include("another loaded signature source already declares it with 2 type parameters")
    end

    # Issues #2422 / #2439 — the per-member row also carries a superclass a plugin's class header gave up, so
    # its reason may not speak of methods and constants alone.
    it "words the per-member row so it covers a superclass stand-down too" do
      rows = build_aggregator(
        signature_standdowns_snapshot: [["sig/errors.rbs", "ActiveRecord::StatementInvalid < ActiveRecordError",
                                         nil, nil, "sig/collection.rbs", :member]]
      ).rbs_plugin_signature_stood_down_diagnostics

      expect(rows.first.message).to include("or two different superclasses of one class) fail the build")
      expect(rows.first.message).not_to include("Two declarations of one method or constant fail the build")
    end

    it "is silent when nothing stood down" do
      expect(build_aggregator(signature_standdowns_snapshot: []).rbs_plugin_signature_stood_down_diagnostics).to eq([])
    end
  end

  # Issue #1713 — what a required-feature-gated vendored directory left out for another source's declarations.
  describe "rbs_vendored_signature_stood_down_diagnostics" do
    it "emits one :info per directory, naming each declaration and the file that displaced it" do
      rows = build_aggregator(
        vendored_standdowns_snapshot: [
          ["prime", [["Integer#prime?", File.join(Dir.pwd, "sig/ext.rbs"), "member"],
                     ["Prime", File.join(Dir.pwd, "sig/prime.rbs"), "type"],
                     ["Prime::Generator23", nil, "open"]], false]
        ]
      ).rbs_coverage_notice_diagnostics

      expect(rows.map(&:rule)).to eq(["rbs.coverage.vendored-signature-stood-down"])
      expect(rows.first.severity).to eq(:info)
      expect(rows.first.path).to eq(".rigor.yml")
      expect(rows.first.message).to include(
        "left out 1 method declaration(s) another signature source also makes", "uses the other source's: " \
                                                                                "`Integer#prime?` (sig/ext.rbs).",
        "stood 1 type(s) down whole", "generic arity, or the type failed to build beside that source's " \
                                      "declaration: `Prime` (sig/prime.rbs).",
        "kept 1 type(s) without their superclass", "read untyped rather than undefined: `Prime::Generator23`."
      )
      expect(rows.first.message).not_to include(Dir.pwd)
    end

    it "claims a duplicated method only when a method stood down" do
      rows = build_aggregator(vendored_standdowns_snapshot: [["prime", [["Prime", "sig/prime.rbs", "type"]], false]])
             .rbs_vendored_signature_stood_down_diagnostics

      expect(rows.first.message).not_to include("declarations of one method")
    end

    it "says the directory stood down entirely, naming the clashes it can" do
      rows = build_aggregator(vendored_standdowns_snapshot: [["prime", [], true]])
             .rbs_vendored_signature_stood_down_diagnostics

      expect(rows.first.message).to include("stood down entirely")
      expect(rows.first.message).not_to include("clashed with")
    end

    it "is silent when nothing stood down" do
      expect(build_aggregator.rbs_vendored_signature_stood_down_diagnostics).to eq([])
    end
  end

  # Issue #610 — `GenericParameterMismatchError` is two declarations of one CLASS at different arity; the
  # generic "remove the duplicate member" advice sends its reader after a member that does not exist.
  describe "rbs_definition_build_failed_diagnostics advice" do
    it "speaks of generic arity when the first failure is a GenericParameterMismatchError" do
      failures = [["ActiveRecord::Relation", "RBS::GenericParameterMismatchError", "::ActiveRecord::Relation", []]]
      message = build_aggregator(
        definition_build_failures_snapshot: failures
      ).rbs_definition_build_failed_diagnostics.first.message

      expect(message).to include("declare the class with a different number of type parameters")
      expect(message).not_to include("remove the duplicate declaration")
    end

    it "keeps the duplicate-member advice for a DuplicatedMethodDefinitionError" do
      failures = [["Acme", "RBS::DuplicatedMethodDefinitionError", "::Acme#label", []]]
      message = build_aggregator(
        definition_build_failures_snapshot: failures
      ).rbs_definition_build_failed_diagnostics.first.message

      expect(message).to include("remove the duplicate declaration")
    end

    %w[DuplicatedInterfaceMethodDefinitionError DuplicatedDeclarationError].each do |name|
      it "keeps the duplicate-member advice for a #{name}" do
        message = advice_for("RBS::#{name}", "::Acme#label", ["#{Dir.pwd}/sig/a.rbs"])

        expect(message).to include("remove the duplicate declaration", "Conflicting signature file(s): sig/a.rbs.")
      end
    end

    %w[GenericParameterMismatchError InstanceVariableDuplicationError ClassInstanceVariableDuplicationError
       SuperclassMismatchError NoSuperclassFoundError InvalidTypeApplicationError].each do |name|
      it "keeps its own wording, unquoted, for a #{name}" do
        message = advice_for("RBS::#{name}", "::Acme", ["#{Dir.pwd}/sig/a.rbs"])

        expect(message).to include("Conflicting signature file(s): sig/a.rbs.")
        expect(message).not_to include("RBS rejects the definition")
      end
    end

    # Issue #4147 — the duplicate advice is a closed list, so a class this code has never seen is quoted.
    it "quotes RBS's message for an error class it has never seen" do
      failures = [["Acme", "RBS::BrandNewError", "::Acme", ["#{Dir.pwd}/sig/a.rbs"], nil, nil,
                   "Something new: ::Acme"]]
      message = build_aggregator(definition_build_failures_snapshot: failures)
                .rbs_definition_build_failed_diagnostics.first.message

      expect(message).to include("Signature file(s): sig/a.rbs.", "RBS reports: Something new: ::Acme. Fix")
      expect(message).not_to include("duplicate", "Conflicting")
    end

    it "names the error class and `rbs validate` when there is no stable message to quote" do
      message = advice_for("RBS::BrandNewError", "::Acme", [])

      expect(message).to include("RBS rejects the definition with RBS::BrandNewError; run `rbs validate`")
      expect(message).not_to include("duplicate", "RBS reports:")
    end

    # Issue #997 — a four-element failure tuple (every existing producer, and every cached blob written
    # before the fifth slot existed) destructures `unresolved` as `nil` and keeps the duplicate-declaration
    # wording rather than raising.
    it "keeps the duplicate-member advice for a four-element failure tuple with no fifth slot" do
      failures = [["Acme", "RBS::DuplicatedMethodDefinitionError", "::Acme#label", []]]
      message = build_aggregator(
        definition_build_failures_snapshot: failures
      ).rbs_definition_build_failed_diagnostics.first.message

      expect(message).to include("remove the duplicate declaration")
      expect(message).not_to include("does not name a type RBS can resolve")
    end

    # Issue #997 — one signature source naming a type RBS never resolved is not a duplicate: no other
    # declaration is in play, so "remove the duplicate declaration" sends the reader after nothing.
    it "names the unresolved token and its position instead of the duplicate-member advice" do
      failures = [["ProbeZZ", "RBS::NoTypeFoundError", "finite", [],
                   ["finite", "virtual:rbs-inline:probe.rb:4:14...4:20", nil]]]
      message = build_aggregator(
        definition_build_failures_snapshot: failures
      ).rbs_definition_build_failed_diagnostics.first.message

      expect(message).not_to include("remove the duplicate declaration")
      expect(message).to include("`finite`")
      expect(message).to include("virtual:rbs-inline:probe.rb:4:14...4:20")
      expect(message).to include("which is not a type RBS can resolve")
    end

    # Issue #997 — when the unresolved token is the start of a registered Rigor refinement name, the
    # message names the valid spelling instead of only telling the reader what is wrong.
    it "points at the valid %a{rigor:v1:...} spelling when the token matches a Rigor refinement" do
      failures = [["ProbeZZ", "RBS::NoTypeFoundError", "finite", [],
                   ["finite", "virtual:rbs-inline:probe.rb:4:14...4:20", "finite-float"]]]
      message = build_aggregator(
        definition_build_failures_snapshot: failures
      ).rbs_definition_build_failed_diagnostics.first.message

      expect(message).to include("Rigor refinement `finite-float`")
      expect(message).to include("%a{rigor:v1:param: name is finite-float}")
      expect(message).to include("docs/manual/16-rbs-extended-annotations.md")
    end

    # Issues #2440 / #2439 / #2437 — the error classes whose remediation is not "remove the duplicate".
    def advice_for(error_class, member, buffers, mixins = nil)
      build_aggregator(definition_build_failures_snapshot: [["Greeter", error_class, member, buffers, nil, mixins]])
        .rbs_definition_build_failed_diagnostics.first.message
    end

    it "tells a duplicated instance variable with an inline side to regenerate the committed RBS" do
      message = advice_for("RBS::InstanceVariableDuplicationError", "::Greeter",
                           ["#{Dir.pwd}/sig/generated/greeter.rbs", "virtual:rbs-inline:#{Dir.pwd}/lib/greeter.rb"])

      expect(message).to include("The same instance variable is declared twice in one class")
      expect(message).to include("regenerate the committed `.rbs` (`rbs-inline --output`)")
      expect(message).not_to include("remove the duplicate declaration")
      # The virtual buffer is named by the `.rb` file it came from.
      expect(message).to include(
        "Conflicting signature file(s): lib/greeter.rb (inline RBS via rbs-inline), sig/generated/greeter.rbs."
      )
    end

    it "tells two signature files duplicating an instance variable to keep one" do
      message = advice_for("RBS::InstanceVariableDuplicationError", "::Greeter",
                           ["#{Dir.pwd}/sig/a.rbs", "#{Dir.pwd}/sig/b.rbs"])

      expect(message).to include("Two signature files declare the same instance variable in one class")
      expect(message).not_to include("rbs-inline")
    end

    it "names a duplicated class instance variable as one" do
      message = advice_for("RBS::ClassInstanceVariableDuplicationError", "::Greeter",
                           ["#{Dir.pwd}/sig/a.rbs", "#{Dir.pwd}/sig/b.rbs"])

      expect(message).to include("the same class instance variable in one class")
    end

    it "says two inline annotations collide when every source is inline" do
      message = advice_for("RBS::InstanceVariableDuplicationError", "::Greeter",
                           ["virtual:rbs-inline:#{Dir.pwd}/lib/b.rb", "virtual:rbs-inline:#{Dir.pwd}/lib/c.rb"])

      expect(message).to include("Two inline `# @rbs` annotations declare the same instance variable")
      expect(message).not_to include("committed", "Two signature files")
    end

    it "never calls a single file two signature files" do
      message = advice_for("RBS::InstanceVariableDuplicationError", "::Greeter", ["#{Dir.pwd}/sig/a.rbs"])

      expect(message).to include("The same instance variable is declared twice in one class")
      expect(message).not_to include("Two signature files")
    end

    # g_mx1: both mixins may sit in one declaration, so the wording may not claim several.
    it "names the module and the double mixin when the tuple carries a mixin count" do
      message = advice_for("RBS::InstanceVariableDuplicationError", "::Helper", ["#{Dir.pwd}/sig/a.rbs"], 2)

      expect(message).to include("`Greeter` mixes in `Helper` (`include`, `extend` or `prepend`) more than once, " \
                                 "in one declaration or across several")
      expect(message).not_to include("Two signature files", "twice in one class", "more than one of its declarations")
    end

    # g_sup: the owner differs from the failing class because the variable is inherited, not mixed in twice.
    it "keeps the declaration-count wording when the owner differs but no mixin count is carried" do
      message = advice_for("RBS::InstanceVariableDuplicationError", "::Base",
                           ["#{Dir.pwd}/sig/a.rbs", "#{Dir.pwd}/sig/b.rbs"])

      expect(message).to include("Two signature files declare the same instance variable in one class")
      expect(message).not_to include("mixes in")
    end

    it "gives a superclass mismatch its own advice" do
      message = advice_for("RBS::SuperclassMismatchError", "::Greeter",
                           ["#{Dir.pwd}/sig/a.rbs", "virtual:rbs-inline:#{Dir.pwd}/lib/greeter.rb"])

      expect(message).to include("Two declarations of the class name different superclasses")
      expect(message).to include("fix the annotation and regenerate the committed `.rbs`")
      expect(message).not_to include("remove the duplicate declaration")
    end

    it "names the missing superclass and suggests declaring it or re-running sig-gen" do
      message = advice_for("RBS::NoSuperclassFoundError", "::ApplicationRecord", ["#{Dir.pwd}/sig/a.rbs"])

      expect(message).to include("`ApplicationRecord` is named as a superclass, but no loaded signature declares it")
      expect(message).to include("re-run `rigor sig-gen`")
      expect(message).not_to include("remove the duplicate declaration")
    end

    it "says a type was applied with the wrong number of arguments or to the wrong class" do
      message = advice_for("RBS::InvalidTypeApplicationError", "::Array", ["#{Dir.pwd}/sig/a.rbs"])

      expect(message).to include("A signature applies `Array` with the wrong number of type arguments")
      expect(message).to include("or applies them to the wrong class")
      expect(message).not_to include("remove the duplicate declaration")
    end
  end
end
