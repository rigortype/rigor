# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "rigor/plugin/base"
require_relative "../../fixtures/template_units/view_demo_plugin"

# ADR-85 WD1 fixture — a synthetic producer-bearing plugin. Its `:probe` producer bumps a class-level
# scan counter and reads nothing (empty dependency descriptor → always fresh after the first write),
# and `#prepare` consults it on every run. So a warm recheck that serves the producer from the disk
# cache never re-runs the block; `.scans` is the scan-count seam the WD1 spec asserts on. Guarded so a
# re-load of this spec file does not redeclare the manifest/producer.
module Rigor
  module Plugin
    unless defined?(Wd1CacheProbe)
      class Wd1CacheProbe < Base
        @scans = 0
        class << self
          attr_accessor :scans
        end

        manifest(id: "wd1-cache-probe", version: "0.1.0")

        producer :probe do |_params|
          Wd1CacheProbe.scans += 1
          "probe-value"
        end

        def prepare(_services)
          producer_value(:probe)
        end
      end

      # ADR-88 WD1 fixture — a plugin whose producer value is a class-level toggle standing in for a Sorbet
      # catalog built from sig files OUTSIDE `signature_paths:`. Flipping `.state` between two "processes"
      # (with no store, so the block recomputes and reflects the toggle) simulates a sig edit that moves the
      # fact surface without touching any analyzed file — the case the global snapshot fingerprint misses.
      class Wd1FactSurfaceProbe < Base
        @state = "s1"
        class << self
          attr_accessor :state
        end
        manifest(id: "wd1-fact-surface", version: "0.1.0")
        producer :catalog do |_params|
          Wd1FactSurfaceProbe.state
        end

        def prepare(_services)
          producer_value(:catalog)
        end
      end

      # ADR-88 WD1 fixture — CONTRIBUTES a per-call type (`dynamic_return`) but declares no fact / producer /
      # hook. The fingerprint cannot see its stale-able state, so it is OPAQUE: the snapshot is never reused.
      class Wd1OpaqueProbe < Base
        manifest(id: "wd1-opaque", version: "0.1.0")
        dynamic_return methods: [:thing] do |_call_node, _scope|
          nil
        end
      end

      # Issue #1579 fixture — publishes a fact whose value no digest can read (a Proc), beside a surface of its own.
      class Wd1UndigestibleFactProbe < Base
        manifest(id: "wd1-undigestible-fact", version: "0.1.0")

        def prepare(services)
          services.fact_store.publish(plugin_id: manifest.id, name: :callback, value: -> {})
        end

        def incremental_state_fingerprint
          "static"
        end
      end

      # #588 fixture — stands in for rigor-railties' `Rails.` reader gate: a contribution that types
      # `Widget.build` only while the PROJECT does not define that singleton method itself, asked through
      # `Rigor::Reflection.discovered_method?`. `incremental_state_fingerprint` mirrors railties so the
      # fixture is non-opaque (ADR-88 WD1) and its snapshot is reusable, which is the state the staleness
      # this exercises appears in.
      class ProjectDefGateProbe < Base
        manifest(id: "project-def-gate", version: "0.1.0")

        dynamic_return methods: [:build] do |call_node, scope|
          next nil unless call_node.is_a?(Prism::CallNode)
          next nil unless call_node.receiver.is_a?(Prism::ConstantReadNode)
          next nil unless call_node.receiver.name == :Widget
          next nil if Rigor::Reflection.discovered_method?("Widget", :build, kind: :singleton, scope: scope)

          Rigor::Type::Combinator.nominal_of("PluginGadget")
        end

        def incremental_state_fingerprint
          "static-widget-gate"
        end
      end

      # Issue #1536 fixture — a source-RBS synthesizer that is NOT rigor-rbs-inline, so the declaration gate is
      # shown to digest whatever synthesizer is loaded rather than one plugin it knows by name. Each
      # `# fake-rbs: <member>` comment line becomes a member of the file's first class.
      class FakeRbsSynthesizerProbe < Base
        SYNTHESIZER = lambda do |path|
          source = File.read(path)
          members = source.scan(/^\s*# fake-rbs: (.+)$/).flatten
          class_name = source[/^class (\w+)/, 1]
          next nil if members.empty? || class_name.nil?

          "class #{class_name}\n#{members.map { |member| "  #{member}\n" }.join}end\n"
        end

        manifest(id: "fake-rbs-synth", version: "0.1.0", source_rbs_synthesizer: SYNTHESIZER)
      end

      # Issue #1536 fixture — the same synthesizer, but built in `#prepare`: the shape the source-RBS gate cannot
      # see from the unprepared registry it digests with. `.building` toggles whether `#prepare` builds it,
      # standing in for a synthesizer that first appears in a later run.
      class PrepareBuiltSynthesizerProbe < Base
        @building = true
        class << self
          attr_accessor :building
        end

        manifest(id: "prepare-built-synth", version: "0.1.0")

        def prepare(_services)
          return unless PrepareBuiltSynthesizerProbe.building

          @prepared_manifest = Manifest.new(id: "prepare-built-synth", version: "0.1.0",
                                            source_rbs_synthesizer: FakeRbsSynthesizerProbe::SYNTHESIZER)
        end

        def manifest
          @prepared_manifest || self.class.manifest
        end
      end
    end
  end
end

# ADR-46 slice 2 — the in-memory incremental orchestrator. The acceptance property (the `--verify-incremental` gate,
# here without disk persistence or CLI wiring): after a real on-disk edit, `#recheck` re-analyzes only the affected
# closure and serves the rest from cache, yet its merged diagnostics are byte-identical — as a sorted set — to a full
# re-analysis of the edited tree.
RSpec.describe Rigor::Analysis::IncrementalSession, :neutral_cwd do
  def configuration(dir)
    Rigor::Configuration.new("paths" => [dir])
  end

  def shared_environment
    @shared_environment ||= Rigor::Environment.for_project
  end

  def full_run(dir)
    config = configuration(dir)
    runner = Rigor::Analysis::Runner.new(
      configuration: config, cache_store: nil, environment: shared_environment
    )
    guarded_run(runner).diagnostics
  end

  def session_for(config, paths: nil)
    described_class.new(configuration: config, paths: paths, environment: shared_environment)
  end

  def sorted(diagnostics)
    diagnostics.map(&:to_h).sort_by { |hash| [hash["path"], hash["line"], hash["column"], hash["rule"]] }
  end

  def write_once(path, content)
    File.write(path, content) unless File.exist?(path)
  end

  def fingerprint(config, dir)
    Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: [dir])
  end

  # A self-contained `def.override-visibility-reduced` (balanced profile → :warning) plus a referenceable class.
  # `reduced:` toggles the diagnostic.
  def write_unit(path, prefix:, reduced: true)
    File.write(path, <<~RUBY)
      class #{prefix}Base
        def tag
          "x"
        end
      end

      class #{prefix}Sub < #{prefix}Base
        #{"private\n" if reduced}
        def tag
          "y"
        end
      end
    RUBY
  end

  it "matches a full re-analysis after a leaf body edit while re-checking one file" do
    Dir.mktmpdir do |dir|
      a = File.join(dir, "a.rb")
      b = File.join(dir, "b.rb")
      write_unit(a, prefix: "A")
      write_unit(b, prefix: "B")

      session = session_for(configuration(dir))
      guarded_baseline(session)

      # Body edit to a.rb only — erase its diagnostic. b.rb is untouched.
      write_unit(a, prefix: "A", reduced: false)

      recheck = guarded_recheck(session)

      # Only a.rb was re-analyzed; b.rb was served from cache.
      expect(recheck.changed).to eq(Set[a])
      expect(recheck.affected).to eq(Set[a])
      expect(recheck.reused).to include(b)

      # The merged result equals a full re-analysis of the edited tree.
      expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
    end
  end

  it "matches a full re-analysis when nothing changed (all served from cache)" do
    Dir.mktmpdir do |dir|
      a = File.join(dir, "a.rb")
      write_unit(a, prefix: "A")

      session = session_for(configuration(dir))
      guarded_baseline(session)
      recheck = guarded_recheck(session)

      expect(recheck.changed).to be_empty
      expect(recheck.affected).to be_empty
      expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
    end
  end

  it "stays correct across two successive edits (multi-round state)" do
    Dir.mktmpdir do |dir|
      a = File.join(dir, "a.rb")
      b = File.join(dir, "b.rb")
      write_unit(a, prefix: "A")
      write_unit(b, prefix: "B")

      session = session_for(configuration(dir))
      guarded_baseline(session)

      # Round 1: erase a.rb's diagnostic.
      write_unit(a, prefix: "A", reduced: false)
      r1 = guarded_recheck(session)
      expect(sorted(r1.diagnostics)).to eq(sorted(full_run(dir)))

      # Round 2: erase b.rb's diagnostic too. The session's cache for a.rb must already reflect round 1, so the merge
      # stays correct.
      write_unit(b, prefix: "B", reduced: false)
      r2 = guarded_recheck(session)
      expect(r2.changed).to eq(Set[b])
      expect(sorted(r2.diagnostics)).to eq(sorted(full_run(dir)))
    end
  end

  # ADR-46 slice 3 — negative-dependency tracking. A top-level call has no class ancestry to walk, so a miss records no
  # positive edge; without the negative edge a caller's `call.unresolved-toplevel` would be served stale after the
  # method is defined elsewhere.
  describe "negative (appeared-symbol) dependencies" do
    it "re-checks a caller whose missed top-level method is defined by an edit" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        File.write(a, "helper()\n")
        File.write(b, "class Placeholder\nend\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        # Baseline: a.rb fires call.unresolved-toplevel for the undefined helper.
        expect(baseline.map(&:rule)).to include("call.unresolved-toplevel")

        # Define the top-level helper in b.rb — a.rb's diagnostic must clear.
        File.write(b, "def helper\n  1\nend\n")
        recheck = guarded_recheck(session)

        # a.rb is pulled into the affected closure by the appeared `helper`, so the merged result matches a full
        # re-analysis (no stale FP).
        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(sorted(recheck.diagnostics).map { |h| h["rule"] }).not_to include("call.unresolved-toplevel")
      end
    end

    it "re-checks a subclass when its previously-undefined superclass is added" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        # ASub overrides tag with reduced visibility, but NewBase does not yet exist, so no def.override-* fires at
        # baseline.
        File.write(a, "class ASub < NewBase\n  private\n\n  def tag\n    \"y\"\n  end\nend\n")
        File.write(b, "class Placeholder\nend\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        expect(baseline.map(&:rule)).not_to include("def.override-visibility-reduced")

        # Define NewBase (with a public tag) in b.rb — ASub now reduces its visibility, so the override diagnostic must
        # appear.
        File.write(b, "class NewBase\n  def tag\n    \"x\"\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(sorted(recheck.diagnostics).map { |h| h["rule"] }).to include("def.override-visibility-reduced")
      end
    end

    it "does not re-check a caller when an unrelated symbol appears" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        File.write(a, "missing_helper()\n")
        File.write(b, "class Thing\n  def existing\n    1\n  end\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)
        # Add an unrelated top-level method — a.rb missed `missing_helper`, not `other`, so it must stay served from
        # cache.
        File.write(b, "class Thing\n  def existing\n    1\n  end\nend\n\ndef other\n  2\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).not_to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  # #588 — the same negative edge for a PLUGIN's project-definition gate. `Rigor::Reflection.discovered_method?`
  # is the facade a contribution tier reads to ask "does the project define this method itself?", and a
  # contribution answers BEFORE dispatch reaches the engine's recording accessors (`Scope#user_def_for` /
  # `#singleton_def_for`), so nothing else records the miss. Without the edge a warm recheck kept serving the
  # plugin's answer after the project added the def — rigor-railties' `Rails.logger` gate is the live caller.
  describe "plugin project-definition gate (#588)" do
    def gate_requirer
      lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::ProjectDefGateProbe)
        true
      end
    end

    def gate_config(dir)
      Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [dir], "plugins" => ["project-def-gate"])
      )
    end

    def gate_session(config, dir)
      Rigor::Plugin.unregister!
      described_class.new(configuration: config, paths: [dir], plugin_requirer: gate_requirer)
    end

    # The oracle: a full re-analysis of the edited tree under the same plugin.
    def gate_full_run(config)
      Rigor::Plugin.unregister!
      runner = Rigor::Analysis::Runner.new(
        configuration: config, cache_store: nil, plugin_requirer: gate_requirer
      )
      guarded_run(runner).diagnostics
    end

    before { Rigor::Plugin.unregister! }
    after { Rigor::Plugin.unregister! }

    it "re-checks the gated consumer when the project defines the gated method" do
      Dir.mktmpdir do |dir|
        definer = File.join(dir, "widget.rb")
        consumer = File.join(dir, "consumer.rb")
        File.write(definer, "module Widget\nend\n")
        File.write(consumer, "Rigor.dump_type(Widget.build)\n")

        config = gate_config(dir)
        session = gate_session(config, dir)
        # Baseline: the project defines no `Widget.build`, so the plugin's contribution stands.
        expect(guarded_baseline(session).map(&:message)).to include("dump_type: PluginGadget")

        # The project now answers `Widget.build` itself — the gate declines, so the consumer's cached
        # answer is stale and only the negative edge can pull it back into the closure.
        File.write(definer, "module Widget\n  def self.build\n    1\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(consumer)
        expect(recheck.diagnostics.map(&:message)).not_to include("dump_type: PluginGadget")
        expect(sorted(recheck.diagnostics)).to eq(sorted(gate_full_run(config)))
      end
    end

    it "does not re-check the gated consumer when an unrelated method appears" do
      Dir.mktmpdir do |dir|
        definer = File.join(dir, "widget.rb")
        consumer = File.join(dir, "consumer.rb")
        File.write(definer, "module Widget\nend\n")
        File.write(consumer, "Rigor.dump_type(Widget.build)\n")

        config = gate_config(dir)
        session = gate_session(config, dir)
        guarded_baseline(session)

        # `Widget.other` is not the symbol the gate missed, so the consumer must stay served from cache —
        # the negative edge is per-symbol, not "any edit to a file the gate looked at".
        File.write(definer, "module Widget\n  def self.other\n    1\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).not_to include(consumer)
        expect(recheck.diagnostics.map(&:message)).to include("dump_type: PluginGadget")
        expect(sorted(recheck.diagnostics)).to eq(sorted(gate_full_run(config)))
      end
    end
  end

  # Issue #622 — the constant half of the structural tier. A receiver constant that resolves to NOTHING types
  # `Dynamic[top]` and short-circuits *before* the method lookup, so `read_missing(:method, …)` never fired and
  # the read left no edge at all: declaring the constant later never re-checked its readers, and a warm session
  # kept serving the pre-declaration answer. `ExpressionTyper#unresolved_constant_fallback` now records the
  # `class:Name` negative edge that `Incremental.appeared_classes` inverts.
  describe "negative (unresolved-constant) dependencies" do
    it "re-checks a reader of an unresolved constant when an edit declares it" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        File.write(a, "Rails.logger.info(\"x\")\n")
        File.write(b, "class Placeholder\nend\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        # Baseline: nothing declares `Rails`, so the receiver is Dynamic[top] and nothing fires.
        expect(baseline.map(&:rule)).not_to include("call.undefined-method")

        # Declare `Rails` in b.rb — `Rails.logger` now answers `:sym`, which has no `info`.
        File.write(b, "module Rails\n  def self.logger\n    :sym\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(sorted(recheck.diagnostics).map { |h| h["rule"] }).to include("call.undefined-method")
      end
    end

    it "re-checks a reader of an unresolved qualified constant when a new file declares it" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        File.write(a, "Rails::Config.logger.info(\"x\")\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        expect(baseline.map(&:rule)).not_to include("call.undefined-method")

        # The added file declares the path's LAST segment as a nested class — `appeared_classes` reports it
        # qualified (`Rails::Config`) and `negative_affected` matches it by simple name.
        File.write(File.join(dir, "b.rb"),
                   "module Rails\n  class Config\n    def self.logger\n      :sym\n    end\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(sorted(recheck.diagnostics).map { |h| h["rule"] }).to include("call.undefined-method")
      end
    end

    # The last segment is the whole key, which rests on every cross-file-resolvable constant form appearing
    # in the pre-pass's class sources. The constant-assigned `Data.define` form is the one that looks like a
    # value assignment and is not, so it is the case that would silently fall out of the key.
    it "re-checks a reader of a constant-assigned Data class when a new file declares it" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        File.write(a, "Rigor.dump_type(Point.new(1, 2))\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        expect(baseline.map(&:message)).to include(a_string_including("Dynamic[top]"))

        File.write(File.join(dir, "b.rb"), "Point = Data.define(:x, :y)\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(recheck.diagnostics.map(&:message)).to include(a_string_including("Point(x: 1, y: 2)"))
      end
    end

    it "does not re-check a constant reader when an unrelated class appears" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        # `Rails` is never declared anywhere in this example, so a.rb's own diagnostics would otherwise be
        # empty throughout — the trailing `Rigor.dump_type` gives the oracle comparison below a real
        # diagnostic to match, per the `write_pair` comment above.
        File.write(a, "Rails.logger.info(\"x\")\nRigor.dump_type(1)\n")
        File.write(b, "class Placeholder\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)
        # a.rb missed `Rails`, not `Unrelated` — the appeared class must not widen the closure to it.
        File.write(b, "class Placeholder\nend\n\nmodule Unrelated\n  def self.thing\n    1\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).not_to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "re-checks a top-level constant reader when a NESTED class of the same simple name appears" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        # See the sibling example above — `Rails` stays unresolved throughout, so `Rigor.dump_type` is what
        # keeps the oracle comparison below off two coincidentally-equal empty sides.
        File.write(a, "Rails.logger.info(\"x\")\nRigor.dump_type(1)\n")
        File.write(b, "class Placeholder\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)

        # `MyApp::Rails` cannot satisfy a.rb's top-level `Rails` read (a.rb is outside `MyApp`), but the class
        # negatives are matched by SIMPLE name — the grammar `CheckRules`'s override-ancestor negatives already
        # use — so this re-checks a.rb needlessly. Pinned deliberately: over-invalidation is the sound
        # direction, and the merged diagnostics still equal a full run (the read stays unresolved).
        File.write(b, "module MyApp\n  module Rails\n    def self.logger\n      :sym\n    end\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(sorted(recheck.diagnostics).map { |h| h["rule"] }).not_to include("call.undefined-method")
      end
    end
  end

  # Issue #690 — the constant-WRITE half of the same tier. `Holder::DEFAULT = …` inside `module Admin` is
  # keyed under the namespace the spelling resolves to, so the key is a function of ANOTHER file's class
  # declarations. No edge the reader records covers that: a reference's negative key names the constant that
  # failed to resolve, whereas this key moves because a MIDDLE segment appeared. `ScopeIndexer`'s namespace
  # probe records both edges itself.
  describe "negative (appeared-namespace) dependencies for a path constant write" do
    let(:writer_source) do
      "module Admin
  Holder::DEFAULT = :sym
end

Rigor.dump_type(Admin::Holder::DEFAULT)
"
    end

    it "re-checks a path write's file when an edit declares the namespace it resolves through" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        File.write(a, "module Admin
end
")
        File.write(b, writer_source)

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        expect(baseline.map(&:message)).to include(a_string_including("Dynamic[top]"))

        File.write(a, "module Admin
  class Holder
  end
end
")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(b)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(recheck.diagnostics.map(&:message)).to include(a_string_including(":sym"))
      end
    end

    # The must-still-succeed twin, and the half a negative edge alone cannot serve: deleting the namespace
    # moves the key BACK, which only the positive edge on the declaring file re-checks.
    it "re-checks it again when the namespace it resolved through goes away" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        File.write(a, "module Admin
  class Holder
  end
end
")
        File.write(b, writer_source)

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        expect(baseline.map(&:message)).to include(a_string_including(":sym"))

        File.write(a, "module Admin
end
")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(b)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(recheck.diagnostics.map(&:message)).to include(a_string_including("Dynamic[top]"))
      end
    end
  end

  # ADR-88 WD3 — `Scope#user_def_site_for` now records the cross-file method edge the sibling `#user_def_for`
  # records, so a caller whose `call.undefined-method` names a project monkey-patch's definition site
  # (`project_definition_site`, a `"path:line"` embedded in the message) re-checks when that site MOVES. A
  # line-shift edit above the def (its body — and so its symbol fingerprint — unchanged) previously left the
  # caller served from cache with the stale line; the file-level edge the recorded read establishes now pulls
  # it back in.
  describe "definition-site line shift (WD3)" do
    it "re-checks the call.undefined-method consumer when the definition site moves" do
      Dir.mktmpdir do |dir|
        patch = File.join(dir, "patch.rb")
        caller = File.join(dir, "caller.rb")
        # patch.rb reopens a core class with a method Rigor will not apply cross-file; the def is at line 2.
        File.write(patch, "class String\n  def shout\n    upcase\n  end\nend\n")
        File.write(caller, "x = \"hi\"\nputs x.shout\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        caller_diag = baseline.find { |d| d.path == caller && d.rule == "call.undefined-method" }
        expect(caller_diag).not_to be_nil
        expect(caller_diag.project_definition_site).to eq("#{patch}:2")

        # Move the def down one line by inserting a blank line above `class String` — the def BODY (its symbol
        # fingerprint) is unchanged, only its `path:line` moves to line 3.
        File.write(patch, "\nclass String\n  def shout\n    upcase\n  end\nend\n")
        recheck = guarded_recheck(session)

        # The caller must be re-analysed (via the WD3 edge) so its cached site line is refreshed; the merged
        # result is byte-identical to a full re-analysis, which now names `patch.rb:3`.
        expect(recheck.affected).to include(caller)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        moved = recheck.diagnostics.find { |d| d.path == caller && d.rule == "call.undefined-method" }
        expect(moved.project_definition_site).to eq("#{patch}:3")
      end
    end
  end

  # ADR-46 slice 3 (structural tier) — files added / removed between runs are reconciled incrementally (the `paths:` set
  # is no longer in the snapshot fingerprint), leaning on the appeared-symbol/class negative edges for additions and the
  # positive dependents of removed files for removals.
  describe "file addition / removal" do
    it "re-checks a caller when a new file defines its missing top-level method" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        File.write(a, "helper()\n")

        session = session_for(configuration(dir))
        baseline = guarded_baseline(session)
        # Baseline: `helper` is undefined, so the diagnostic this test then watches disappear is real.
        expect(baseline.map(&:rule)).to include("call.unresolved-toplevel")

        File.write(File.join(dir, "b.rb"), "def helper\n  1\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(sorted(recheck.diagnostics).map { |h| h["rule"] }).not_to include("call.unresolved-toplevel")
      end
    end

    it "re-checks a subclass when a new file defines its missing superclass" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        File.write(a, "class ASub < NewBase\n  private\n\n  def tag\n    \"y\"\n  end\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)

        File.write(File.join(dir, "b.rb"), "class NewBase\n  def tag\n    \"x\"\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(a)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "re-checks dependents and drops the cache entry when a file is removed" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        File.write(a, "helper()\n")
        File.write(b, "def helper\n  1\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)

        File.delete(b)
        recheck = guarded_recheck(session)

        # a.rb re-checked (now fires unresolved-toplevel); b.rb gone from the analyzed set and the merged diagnostics.
        expect(recheck.affected).to include(a)
        expect(session.analyzed_files).not_to include(b)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        expect(recheck.diagnostics.map { |d| d.path.to_s }).not_to include(b)
      end
    end

    it "does not re-check unrelated files when a new file is added" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        # `Rigor.dump_type` — see the `write_pair` comment above; a.rb is never re-analyzed here, so its
        # baseline diagnostic is what the oracle comparison below matches.
        File.write(a, "x = 1\nputs x\nRigor.dump_type(x)\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)

        added = File.join(dir, "b.rb")
        File.write(added, "class Wholly\n  def z\n    1\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).not_to include(a)
        expect(recheck.affected).to include(added)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "reconciles an added file across processes via the snapshot" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        File.write(a, "helper()\n")
        config = configuration(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, dir)

        # Process 1 — cold baseline. `helper` is undefined yet, so the diagnostic this test then watches
        # disappear is real, not two coincidentally-equal empty sides.
        d1, warm1 = guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot, fingerprint: fp)
        expect(warm1).to be(false)
        expect(d1.map(&:rule)).to include("call.unresolved-toplevel")

        # A new file appears between processes; the roots-keyed fingerprint is unchanged, so the snapshot still loads.
        File.write(File.join(dir, "b.rb"), "def helper\n  1\nend\n")
        diags2, warm2 = guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot,
                                                                                   fingerprint: fp)
        expect(warm2).to be(true)
        expect(sorted(diags2)).to eq(sorted(full_run(dir)))
      end
    end
  end

  describe "#run_incremental (cross-process persistence)" do
    it "is cold on first run and warm (snapshot-reusing) afterwards, matching a full run" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        write_unit(a, prefix: "A")
        write_unit(b, prefix: "B")

        config = configuration(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, dir)

        # Process 1 — cold: no snapshot yet, full analysis, persists.
        _diags, warm1 = guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot,
                                                                                   fingerprint: fp)
        expect(warm1).to be(false)

        # An edit between "processes" — erase a.rb's diagnostic. Content is not part of the fingerprint, so the snapshot
        # still loads.
        write_unit(a, prefix: "A", reduced: false)

        # Process 2 — warm: a fresh session restores the snapshot and re-analyzes only the changed closure.
        diags2, warm2 = guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot,
                                                                                   fingerprint: fp)
        expect(warm2).to be(true)
        expect(sorted(diags2)).to eq(sorted(full_run(dir)))
      end
    end

    it "falls back to a cold full run when the fingerprint does not match" do
      Dir.mktmpdir do |dir|
        write_unit(File.join(dir, "a.rb"), prefix: "A")
        config = configuration(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))

        guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot, fingerprint: "fp-original")
        # A different fingerprint (config / gem / version drift) → cold.
        _diags, warm = guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot,
                                                                                  fingerprint: "fp-changed")
        expect(warm).to be(false)
      end
    end

    # ADR-87 WD3 — a warm recheck with NO file change leaves the session state byte-equivalent to the
    # snapshot it restored, so `run_incremental` must NOT rewrite it (the 209 ms + 2 MB gitlab null tax). A
    # real edit still persists, and a cold baseline always writes the first snapshot.
    it "skips the snapshot save on a zero-change warm recheck, but writes on cold and on an edit" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        write_unit(a, prefix: "A")
        config = configuration(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, dir)

        allow(snapshot).to receive(:save).and_call_original

        # Cold baseline: no prior snapshot → MUST save.
        guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot, fingerprint: fp)
        expect(snapshot).to have_received(:save).once

        # Warm, zero changes → MUST NOT save (byte-equivalent snapshot already on disk); the call count stays 1.
        _diags, warm = guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot, fingerprint: fp)
        expect(warm).to be(true)
        expect(snapshot).to have_received(:save).once

        # A real edit → MUST save again so the new state persists (count advances to 2).
        write_unit(a, prefix: "A", reduced: false)
        guarded_run_incremental(session_for(config, paths: [dir]), snapshot: snapshot, fingerprint: fp)
        expect(snapshot).to have_received(:save).twice
      end
    end
  end

  # ADR-85 WD1 — the cross-process win: a warm `--incremental` recheck must serve plugin `#prepare`
  # producers from the disk cache instead of recomputing (the fresh-runner-with-nil-store bug that made a
  # Rails warm incremental ~86% plugin `#prepare`). Two fresh sessions share a cache root + snapshot — the
  # faithful simulation of two `rigor check --incremental` processes, the established pundit /
  # cache-producer cross-process pattern: a fresh `Store` has an empty in-memory memo, so a hit is a real
  # disk read.
  # #146 — editor mode option B: whole-project scope with the editor's buffer substituted for one file. Before
  # this, `--incremental` plus a buffer silently analysed the file on disk.
  describe "#run_buffer_recheck (editor mode option B)" do
    # `other.rb` reads `Widget#name`'s return type, so a buffer that changes it must light up the DEPENDENT —
    # the thing option A (single-file scope) structurally cannot report.
    # The editor's temp file lives OUTSIDE the analysed tree, as a real editor's does — inside it, the buffer
    # would be analysed as a second project file declaring the same class.
    def write_editor_project(dir)
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib", "widget.rb"), "class Widget\n  def name\n    \"w\"\n  end\nend\n")
      File.write(File.join(dir, "lib", "other.rb"),
                 "class Other\n  def go\n    Widget.new.name.upcase\n  end\nend\n")
      buffer = File.join(dir, "buffer_widget.rb")
      File.write(buffer, "class Widget\n  def name\n    1\n  end\nend\n")
      Rigor::Analysis::BufferBinding.new(
        logical_path: File.join(dir, "lib", "widget.rb"), physical_path: buffer
      )
    end

    def analysis_root(dir)
      File.join(dir, "lib")
    end

    # The run-level gem-RBS info diagnostic is keyed on `.rigor.yml` and recomputed every run; it is not a
    # per-file result and says nothing about scope.
    def project_diagnostics(diagnostics)
      diagnostics.reject { |diagnostic| diagnostic.path.to_s.end_with?(".rigor.yml") }
    end

    def buffer_session(config, dir, buffer)
      described_class.new(configuration: config, paths: [analysis_root(dir)],
                          environment: shared_environment, buffer: buffer)
    end

    def editor_config(dir)
      Rigor::Configuration.new("paths" => [analysis_root(dir)])
    end

    def warm_snapshot(config, dir, snapshot, fingerprint)
      guarded_run_incremental(session_for(config, paths: [analysis_root(dir)]), snapshot: snapshot,
                                                                                fingerprint: fingerprint)
    end

    it "reports a dependent's diagnostic caused by the unsaved buffer, and serves the rest from the snapshot" do
      Dir.mktmpdir do |dir|
        buffer = write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))

        # Warm the snapshot from the files on disk: clean.
        warm_snapshot(config, dir, snapshot, fp)
        expect(project_diagnostics(full_run(analysis_root(dir)))).to be_empty

        result = guarded_run_buffer_recheck(buffer_session(config, dir, buffer), snapshot: snapshot, fingerprint: fp)

        expect(result.diagnostics.map(&:message)).to include(a_string_matching(/undefined method `upcase' for 1/))
        # The diagnostic is attributed to the DEPENDENT, not the buffer, and the buffer reports under its
        # logical path so the editor highlights the file the user is looking at.
        expect(result.diagnostics.map(&:path)).to all(satisfy { |path| !path.to_s.include?("buffer_widget") })
        expect(result.affected).to include(File.join(dir, "lib", "widget.rb"), File.join(dir, "lib", "other.rb"))
      end
    end

    it "never persists the buffer's state — the next on-disk recheck is unaffected" do
      Dir.mktmpdir do |dir|
        buffer = write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)
        before = File.binread(snapshot.path)

        guarded_run_buffer_recheck(buffer_session(config, dir, buffer), snapshot: snapshot, fingerprint: fp)

        expect(File.binread(snapshot.path)).to eq(before)
        # And the on-disk truth is still what a full run says.
        diags, warm = warm_snapshot(config, dir, snapshot, fp)
        expect(warm).to be(true)
        expect(sorted(diags)).to eq(sorted(full_run(analysis_root(dir))))
      end
    end

    # The closure decision reads the CHANGED files to fingerprint their symbols. Reading the buffer's logical
    # path from disk there looks harmless — the run itself substitutes correctly — but it compares the
    # snapshot against bytes the user already edited away, so every dependent of the unsaved change is served
    # from cache. Caught by this example while building #146; the CLI-level smoke test had passed by luck.
    it "puts the dependents of the UNSAVED change in the closure, not just the buffer's own file" do
      Dir.mktmpdir do |dir|
        buffer = write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)

        result = guarded_run_buffer_recheck(buffer_session(config, dir, buffer), snapshot: snapshot, fingerprint: fp)

        expect(result.affected).to include(File.join(dir, "lib", "other.rb"))
        expect(result.reused).not_to include(File.join(dir, "lib", "other.rb"))
      end
    end

    it "declines (nil) when there is no reusable snapshot, so the caller can fall back to single-file scope" do
      Dir.mktmpdir do |dir|
        buffer = write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))

        # Nothing written yet: a baseline here would repeat on every keystroke, since this session cannot save.
        session = buffer_session(config, dir, buffer)
        fp = fingerprint(config, analysis_root(dir))
        expect(guarded_run_buffer_recheck(session, snapshot: snapshot, fingerprint: fp)).to be_nil
      end
    end

    # #960 — `--instead-of` carries whatever spelling the editor hands the CLI, while the analysed set carries
    # the spelling the run's path arguments produce. A binding whose logical path is not character-identical to
    # a member of that set used to substitute nothing anywhere: the run read the file on disk, reported an
    # empty closure, and served the pre-buffer answers — a wrong answer that looked like a fast one.
    it "substitutes the buffer when the logical path is spelled differently from the analysed set's member" do
      Dir.mktmpdir do |dir|
        buffer = write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)

        detour = Rigor::Analysis::BufferBinding.new(
          logical_path: File.join(dir, "lib", "..", "lib", "widget.rb"),
          physical_path: buffer.physical_path
        )
        result = guarded_run_buffer_recheck(buffer_session(config, dir, detour), snapshot: snapshot, fingerprint: fp)

        expect(result.diagnostics.map(&:message)).to include(a_string_matching(/undefined method `upcase' for 1/))
        expect(result.affected).to include(File.join(dir, "lib", "widget.rb"), File.join(dir, "lib", "other.rb"))
      end
    end

    # #2191 — a new buffer file, absent from disk, named under another spelling by the run's arguments. Pre-fix the
    # argument was admitted by the runner but the binding's real path came back nil, so the run reported the file as
    # missing and lost the buffer's diagnostic. The baseline spells the argument as the logical path.
    describe "a new buffer file absent from disk (#2191)" do
      let(:new_source) { "class NewThing\n  def go\n    1.nosuchmethod\n  end\nend\n" }

      def write_new_file_project(dir, logical:)
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "lib", "foo.rb"), "class Foo\n  def a = 1\nend\n")
        buffer = File.join(dir, "buffer_new.rb")
        File.write(buffer, new_source)
        Rigor::Analysis::BufferBinding.new(logical_path: logical, physical_path: buffer)
      end

      # `[rule, message]` of the buffer run whose arguments are the new file, then `lib/foo.rb`. The path is left out:
      # `rebind_buffer` re-spells the binding onto the argument's own spelling, so the diagnostic's path is the
      # argument's and the comparison is on what the buffer says.
      def new_file_rows(dir, buffer, argument)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)
        session = described_class.new(configuration: config, paths: [argument, File.join(dir, "lib", "foo.rb")],
                                      environment: shared_environment, buffer: buffer)
        guarded_run_buffer_recheck(session, snapshot: snapshot, fingerprint: fp).diagnostics.map do |d|
          [d.rule, d.message]
        end
      end

      it "reports the buffer's own diagnostic under the logical spelling, with no missing file (positive control)" do
        Dir.mktmpdir do |dir|
          logical = File.join(dir, "lib", "new.rb")
          rows = new_file_rows(dir, write_new_file_project(dir, logical: logical), logical)

          expect(rows.map(&:first)).to include("call.undefined-method")
          expect(rows.map(&:last)).not_to include(a_string_matching(/no such file/i))
        end
      end

      it "accepts the argument spelled relative to the working directory, as the baseline" do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            logical = File.join(dir, "lib", "new.rb")
            baseline = new_file_rows(dir, write_new_file_project(dir, logical: logical), logical)

            expect(new_file_rows(dir, write_new_file_project(dir, logical: logical), "lib/new.rb")).to eq(baseline)
            expect(baseline).not_to be_empty
          end
        end
      end

      it "accepts the argument through a `..` detour, as the baseline" do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            logical = File.join(dir, "lib", "new.rb")
            baseline = new_file_rows(dir, write_new_file_project(dir, logical: logical), logical)

            expect(new_file_rows(dir, write_new_file_project(dir, logical: logical),
                                 "lib/../lib/new.rb")).to eq(baseline)
          end
        end
      end

      it "accepts the argument through a symlinked root, as the baseline" do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            File.symlink(dir, "link")
            logical = File.join(dir, "lib", "new.rb")
            baseline = new_file_rows(dir, write_new_file_project(dir, logical: logical), logical)

            linked = File.join(dir, "link", "lib", "new.rb")
            expect(new_file_rows(dir, write_new_file_project(dir, logical: logical), linked)).to eq(baseline)
          end
        end
      end

      it "accepts a new file in a directory that does not exist yet, as the baseline" do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            logical = File.join(dir, "lib", "sub", "new.rb")
            baseline = new_file_rows(dir, write_new_file_project(dir, logical: logical), logical)

            expect(new_file_rows(dir, write_new_file_project(dir, logical: logical), "lib/sub/new.rb")).to eq(baseline)
            expect(baseline).not_to be_empty
          end
        end
      end

      it "accepts a new file under a symlinked parent directory, as the baseline" do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            FileUtils.mkdir_p(%w[real lib])
            File.symlink(File.join(dir, "real"), File.join(dir, "lib", "sub"))
            logical = File.join(dir, "lib", "sub", "new.rb")
            baseline = new_file_rows(dir, write_new_file_project(dir, logical: logical), logical)

            expect(new_file_rows(dir, write_new_file_project(dir, logical: logical),
                                 File.join(dir, "real", "new.rb"))).to eq(baseline)
            expect(baseline).not_to be_empty
          end
        end
      end
    end

    it "leaves the closure empty when the buffer's bytes match the file on disk" do
      Dir.mktmpdir do |dir|
        write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)

        identical = File.join(dir, "identical_buffer.rb")
        File.write(identical, File.read(File.join(dir, "lib", "widget.rb")))
        binding_to_identical = Rigor::Analysis::BufferBinding.new(
          logical_path: File.join(dir, "lib", "widget.rb"), physical_path: identical
        )
        result = guarded_run_buffer_recheck(buffer_session(config, dir, binding_to_identical), snapshot: snapshot,
                                                                                               fingerprint: fp)

        # The buffer's own content digest is the authority (#960), and it equals the one the snapshot recorded
        # for the file it stands in for — so the cached answers describe these very bytes. The example above
        # is the must-still-fire counterpart: a buffer that differs still drags its dependents in.
        expect(result.affected).to be_empty
        expect(sorted(result.diagnostics)).to eq(sorted(full_run(analysis_root(dir))))
      end
    end

    # #960's report shape — the buffer is the changed-set's only witness to its own edit, so the two edits an
    # editor makes most (change the declaring file; change the file that reads it) are pinned against the
    # oracle: a whole-project, uncached run over the SAME buffer. The banner's "re-analysed 0 file(s)" was the
    # symptom; the equality is the contract, whichever side of the dependency edge the buffer sits on.
    def oracle_run(config, dir, buffer)
      runner = Rigor::Analysis::Runner.new(
        configuration: config, cache_store: nil, environment: shared_environment, buffer: buffer
      )
      project_diagnostics(guarded_run(runner, [analysis_root(dir)]).diagnostics)
    end

    it "matches an uncached run of the buffer when the buffer edits the declaring file" do
      Dir.mktmpdir do |dir|
        write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)

        grown = File.join(dir, "grown_buffer.rb")
        File.write(grown, "class Widget\n  def name\n    \"w\"\n  end\n\n  def self.q\n    1\n  end\nend\n" \
                          "Rigor.dump_type(Widget.q)\n")
        binding_to_grown = Rigor::Analysis::BufferBinding.new(
          logical_path: File.join(dir, "lib", "widget.rb"), physical_path: grown
        )
        result = guarded_run_buffer_recheck(buffer_session(config, dir, binding_to_grown), snapshot: snapshot,
                                                                                           fingerprint: fp)

        expect(result.affected).to include(File.join(dir, "lib", "widget.rb"))
        expect(sorted(project_diagnostics(result.diagnostics))).to eq(sorted(oracle_run(config, dir, binding_to_grown)))
        expect(result.diagnostics.map(&:message)).to include(a_string_matching(/dump_type: 1\b/))
      end
    end

    it "matches an uncached run of the buffer when the buffer edits the dependent" do
      Dir.mktmpdir do |dir|
        write_editor_project(dir)
        config = editor_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, analysis_root(dir))
        warm_snapshot(config, dir, snapshot, fp)

        reader = File.join(dir, "reader_buffer.rb")
        File.write(reader, "class Other\n  def go\n    Rigor.dump_type(Widget.new.name)\n  end\nend\n")
        binding_to_reader = Rigor::Analysis::BufferBinding.new(
          logical_path: File.join(dir, "lib", "other.rb"), physical_path: reader
        )
        result = guarded_run_buffer_recheck(buffer_session(config, dir, binding_to_reader), snapshot: snapshot,
                                                                                            fingerprint: fp)

        expect(result.affected).to include(File.join(dir, "lib", "other.rb"))
        expect(result.reused).to include(File.join(dir, "lib", "widget.rb"))
        expect(sorted(project_diagnostics(result.diagnostics))).to eq(sorted(oracle_run(config, dir,
                                                                                        binding_to_reader)))
        expect(result.diagnostics.map(&:message)).to include(a_string_matching(/dump_type: "w"/))
      end
    end
  end

  describe "#run_incremental plugin-producer cache reuse (WD1)" do
    let(:probe_producer_id) { "plugin.wd1-cache-probe.probe" }

    def probe_requirer
      lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::Wd1CacheProbe)
        true
      end
    end

    def probe_config(dir)
      Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [dir], "plugins" => ["wd1-cache-probe"])
      )
    end

    def run_probe_incremental(config, dir, snapshot, fingerprint_hex, cache_store)
      # Each "process" unregisters first so the loader's newly-registered diff sees a fresh registration.
      Rigor::Plugin.unregister!
      session = described_class.new(
        configuration: config, paths: [dir], cache_store: cache_store, plugin_requirer: probe_requirer
      )
      guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint_hex)
    end

    before { Rigor::Plugin.unregister! }
    after { Rigor::Plugin.unregister! }

    it "serves the producer from cache on the second process's recheck (no recompute)" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
        config = probe_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        fp = fingerprint(config, dir)
        Rigor::Plugin::Wd1CacheProbe.scans = 0

        # Process 1 — cold baseline: the producer misses and computes once, warming the disk cache.
        store1 = Rigor::Cache::Store.new(root: cache_root)
        _d1, warm1 = run_probe_incremental(config, dir, snapshot, fp, store1)
        expect(warm1).to be(false)
        expect(Rigor::Plugin::Wd1CacheProbe.scans).to eq(1)
        expect(store1.stats[:by_producer][probe_producer_id]).to include(misses: 1, writes: 1)

        # Process 2 — warm recheck (fresh session, fresh Store, same disk root): `#prepare` consults the
        # producer, which now serves from disk. The block never re-runs (scans stays 1) and the store records a
        # hit with no miss. The ADR-88 WD1 fact-surface fingerprint reads this producer POST-HOC from the
        # recheck runner (its `producer_value` already memoised by `#prepare`), so it adds no extra `#prepare`
        # and no extra recompute.
        store2 = Rigor::Cache::Store.new(root: cache_root)
        _d2, warm2 = run_probe_incremental(config, dir, snapshot, fp, store2)
        expect(warm2).to be(true)
        expect(Rigor::Plugin::Wd1CacheProbe.scans).to eq(1)
        expect(store2.stats[:by_producer][probe_producer_id]).to include(hits: 1, misses: 0)
      end
    end

    it "recomputes the producer every process when no store is threaded (the pre-WD1 behaviour)" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
        config = probe_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".rigor", "cache"))
        fp = fingerprint(config, dir)
        Rigor::Plugin::Wd1CacheProbe.scans = 0

        run_probe_incremental(config, dir, snapshot, fp, nil)
        run_probe_incremental(config, dir, snapshot, fp, nil)

        # With no store, each process re-runs `#prepare`'s producer block — the regression ADR-85 WD1 fixes.
        # The ADR-88 WD1 fact-surface fingerprint adds no extra scan: it reads the producer POST-HOC from the
        # analysis runner (whose `#prepare` already ran the block), so the count stays at one per process.
        expect(Rigor::Plugin::Wd1CacheProbe.scans).to eq(2)
      end
    end
  end

  # ADR-88 WD1 — the fact-surface fingerprint gates snapshot reuse: a plugin sig/catalog edit that moves the
  # fact surface without touching an analyzed file (a Sorbet `.rbi` outside `signature_paths:`) invalidates the
  # snapshot even though the global fingerprint stays fresh. Opaque plugins (types with no surface) make the
  # snapshot permanently un-reusable.
  describe "#run_incremental fact-surface fingerprint (WD1)" do
    def surface_requirer
      lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::Wd1FactSurfaceProbe)
        true
      end
    end

    def opaque_requirer
      lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::Wd1OpaqueProbe)
        true
      end
    end

    def surface_config(dir)
      Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [dir], "plugins" => ["wd1-fact-surface"])
      )
    end

    def run_surface(config, dir, snapshot, fingerprint_hex, requirer)
      Rigor::Plugin.unregister!
      session = described_class.new(
        configuration: config, paths: [dir], cache_store: nil, plugin_requirer: requirer
      )
      guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint_hex)
    end

    before { Rigor::Plugin.unregister! }
    after { Rigor::Plugin.unregister! }

    it "warm-reuses the snapshot when the plugin fact surface is unchanged" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
        config = surface_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".rigor", "cache"))
        fp = fingerprint(config, dir)
        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s1"

        _d1, warm1 = run_surface(config, dir, snapshot, fp, surface_requirer)
        expect(warm1).to be(false) # cold baseline

        _d2, warm2 = run_surface(config, dir, snapshot, fp, surface_requirer)
        expect(warm2).to be(true) # unchanged fact surface + unchanged files → warm
      ensure
        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s1"
      end
    end

    it "runs a full analysis (not warm) when the fact surface changed but no analyzed file did" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
        config = surface_config(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".rigor", "cache"))
        fp = fingerprint(config, dir)

        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s1"
        run_surface(config, dir, snapshot, fp, surface_requirer) # cold baseline, stores digest(s1)

        # Flip the fact surface — as a Sorbet `.rbi` edit outside `signature_paths:` would — WITHOUT touching
        # a.rb. The global fingerprint is unchanged, but the fact digest now differs.
        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s2"
        session = described_class.new(
          configuration: config, paths: [dir], cache_store: nil, plugin_requirer: surface_requirer
        )
        Rigor::Plugin.unregister!
        _diags, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fp)

        expect(warm).to be(false) # snapshot invalidated → full analysis
        expect(session.fact_surface_invalidated?).to be(true)
        expect(session.opaque_plugin_ids).to be_empty
      ensure
        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s1"
      end
    end

    it "never warm-reuses (and names the plugin) when a contributing plugin declares no fingerprint surface" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
        config = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge("paths" => [dir], "plugins" => ["wd1-opaque"])
        )
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".rigor", "cache"))
        fp = fingerprint(config, dir)

        run_surface(config, dir, snapshot, fp, opaque_requirer) # baseline

        session = described_class.new(
          configuration: config, paths: [dir], cache_store: nil, plugin_requirer: opaque_requirer
        )
        Rigor::Plugin.unregister!
        _diags, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fp)

        expect(warm).to be(false) # opaque → never warm, even with unchanged files
        expect(session.opaque_plugin_ids).to eq(["wd1-opaque"])
      end
    end

    # Issue #1579 — the reason a real run records reaches the --incremental note: the session's reasons, and the
    # note the CLI prints from that same session, both name the undigestible fact and its value's class.
    def undigestible_fact_session(dir)
      File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
      config = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [dir], "plugins" => ["wd1-undigestible-fact"])
      )
      requirer = lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::Wd1UndigestibleFactProbe)
        true
      end
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".rigor", "cache"))
      fp = fingerprint(config, dir)
      Rigor::Plugin.unregister!
      session = described_class.new(configuration: config, paths: [dir], cache_store: nil, plugin_requirer: requirer)
      _diags, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fp)
      [session, warm]
    end

    it "carries an undigestible fact's reason from a real run into the --incremental note" do
      require "rigor/cli/check_command"

      Dir.mktmpdir do |dir|
        session, warm = undigestible_fact_session(dir)

        expect(warm).to be(false)
        expect(session.opaque_reasons).to eq(
          "wd1-undigestible-fact" => Rigor::Analysis::PluginFactFingerprint::OpaqueReason.new(
            kind: :undigestible, input: "fact callback", class_name: "Proc"
          )
        )
        err = StringIO.new
        Rigor::CLI::CheckCommand.new(argv: [], out: StringIO.new, err: err)
                                .send(:emit_incremental_fact_surface_notes, session)
        expect(err.string).to include(
          "plugin wd1-undigestible-fact's fact callback has a value the incremental fingerprint cannot digest (a Proc)"
        )
      end
    end

    it "makes the invalidation decision independent of the session's worker count (pooled/sequential parity)" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\nputs x\n")
        config = surface_config(dir)
        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s1"

        # A SEQUENTIAL session reads the fingerprint POST-HOC from its analysis runner (`from_registry`); a
        # POOLED session (whose main process SKIPS `#prepare`) falls back to the always-sequential probe. Both
        # must reach the SAME fact-surface digest and the SAME opacity verdict — the reuse decision cannot
        # diverge by pool mode. The sequential path here is exercised after a `baseline` seeds `@last_runner`;
        # the pooled path via a fresh session (no run yet → probe fallback).
        sequential = described_class.new(
          configuration: config, paths: [dir], cache_store: nil, plugin_requirer: surface_requirer, workers: 0
        )
        Rigor::Plugin.unregister!
        guarded_baseline(sequential) # seeds @last_runner so `compute_plugin_fact_fingerprint` takes the post-hoc path
        d_seq = sequential.send(:compute_plugin_fact_fingerprint)

        pooled = described_class.new(
          configuration: config, paths: [dir], cache_store: nil, plugin_requirer: surface_requirer, workers: 4
        )
        Rigor::Plugin.unregister!
        d_pool = pooled.send(:compute_plugin_fact_fingerprint) # no run → probe fallback (the pooled path)

        expect(d_pool.digest).to eq(d_seq.digest)
        expect(d_pool.opaque_plugin_ids).to eq(d_seq.opaque_plugin_ids)
      ensure
        Rigor::Plugin::Wd1FactSurfaceProbe.state = "s1"
      end
    end
  end

  # ADR-87 WD1 (PR item 1) — change detection stats rather than SHA-256s unchanged files.
  describe "stat-tier change detection" do
    it "detects no change for an unchanged recheck without hashing any content bytes" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        b = File.join(dir, "b.rb")
        write_unit(a, prefix: "A")
        write_unit(b, prefix: "B")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # `Digest::SHA256.file` is the sole content-hashing call; the stat tier must not reach it for an
        # unchanged file (the recon anomaly: the old path SHA-256'd every file every recheck).
        allow(Digest::SHA256).to receive(:file).and_call_original
        changed = session.send(:changed_paths, session.analyzed_files)

        expect(changed).to be_empty
        expect(Digest::SHA256).not_to have_received(:file)
      end
    end

    it "detects a touched-but-identical file as fresh (moved stat tuple, unchanged content)" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        write_unit(a, prefix: "A")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # Move mtime/ctime without changing content (a `git checkout` / `touch`); the digest is the authority.
        future = Time.now + 5
        File.utime(future, future, a)

        expect(session.send(:changed_paths, [a])).to be_empty
      end
    end

    it "detects an edited file" do
      Dir.mktmpdir do |dir|
        a = File.join(dir, "a.rb")
        write_unit(a, prefix: "A")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        write_unit(a, prefix: "A", reduced: false)

        expect(session.send(:changed_paths, [a])).to eq([a])
      end
    end
  end

  # ADR-46 (PR item 2) — the `--incremental` closure re-analysis is wired to the fork pool.
  describe "fork-pool wiring" do
    def write_greeter(dir, body:)
      base = File.join(dir, "greeter_base.rb")
      File.write(base, "class GreeterBase\n  def greet\n    #{body}\n  end\nend\n")
      base
    end

    it "matches a full re-analysis with workers > 0 across successive edits" do
      skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)
      Dir.mktmpdir do |dir|
        write_greeter(dir, body: '"hi"')
        # A subclass whose implicit-self call resolves `greet` cross-file (records an edge to greeter_base.rb)
        # plus filler files so the pool distributes real slices.
        File.write(File.join(dir, "greeter_sub.rb"), <<~RUBY)
          class GreeterSub < GreeterBase
            def announce
              greet
            end
          end
        RUBY
        3.times { |i| write_unit(File.join(dir, "u#{i}.rb"), prefix: "U#{i}") }

        session = described_class.new(configuration: configuration(dir), environment: shared_environment, workers: 3)
        guarded_baseline(session)

        write_greeter(dir, body: '"edited"')
        recheck = guarded_recheck(session)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))

        # A second edit exercises the graph the FIRST pooled recheck rebuilt from the marshalled records.
        write_greeter(dir, body: '"again"')
        recheck2 = guarded_recheck(session)
        expect(sorted(recheck2.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  # ADR-46 slice 4 singleton extension (PR item 3) — a class/singleton-method body edit gets symbol
  # granularity: its closure scopes to the method's call sites, not the file's coarse dependents.
  # Issue #1459 — `LastLine.reads_line?` declines a reader whose name the program defines anywhere
  # (`BlockCallTiming.project_defines_anywhere?`), so the reader's file records a `defines:<name>` edge, and an edit
  # that makes another file start or stop defining the name in any spelling re-checks it.
  describe "a project definition of a line reader anywhere (#1459)" do
    plain = "class Reader\n  def other = nil\nend\n"
    gets_def = "class Reader\n  def gets(*) = nil\nend\n"
    truthy = "flow.always-truthy-condition"
    undefined = "call.undefined-method"

    def reader_source
      <<~RUBY
        def st
          while $stdin.gets
            nil
          end
          puts "tail" if $_
        end

        def rl
          if $stdin.readline
            $_.no_such_method
          end
        end
      RUBY
    end

    def reader_rules(diagnostics, reader_path)
      diagnostics.select { |diagnostic| diagnostic.path == reader_path }.map(&:rule)
    end

    def seeded_session(dir, before, workers)
      d = File.join(dir, "d.rb")
      File.write(d, reader_source)
      File.write(File.join(dir, "b.rb"), before)
      File.write(File.join(dir, "c.rb"), "def unrelated = 1\n")
      session = described_class.new(configuration: configuration(dir), environment: shared_environment,
                                    workers: workers)
      [session, d, guarded_baseline(session)]
    end

    def run_reader_edit(dir, before, after, workers)
      session, d, baseline = seeded_session(dir, before, workers)
      File.write(File.join(dir, "b.rb"), after)
      [d, baseline, guarded_recheck(session)]
    end

    cases = {
      "a def of gets in another class" => [plain, gets_def, [undefined]],
      "a def of readline in another class" => [plain, "class Reader\n  def readline(*) = nil\nend\n", [truthy]],
      "a define_method of gets" => [plain, "class Reader\n  define_method(:gets) { nil }\nend\n", [undefined]],
      "an alias_method naming gets" => [plain, "class Reader\n  def x = nil\n  alias_method :gets, :x\nend\n",
                                        [undefined]],
      "an attr_reader of gets" => [plain, "class Reader\n  attr_reader :gets\nend\n", [undefined]],
      "a singleton def of gets" => [plain, "class Reader\n  def self.gets = nil\nend\n", [undefined]],
      "a def of gets in a module" => [plain, "module Readable\n  def gets = nil\nend\n", [undefined]],
      "the def of gets removed" => [gets_def, plain, [truthy, undefined]],
      "the def of gets renamed" => [gets_def, "class Reader\n  def fetch_line(*) = nil\nend\n", [truthy, undefined]]
    }
    [0, 2].each do |workers|
      cases.each do |label, (before, after, expected)|
        it "re-checks the reader after #{label} (workers: #{workers})" do
          skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
          Dir.mktmpdir do |dir|
            d, _baseline, recheck = run_reader_edit(dir, before, after, workers)

            expect(recheck.affected).to include(d)
            expect(reader_rules(recheck.diagnostics, d)).to match_array(expected)
            expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
          end
        end
      end

      it "keeps the reader's cached result when another file adds an unrelated method (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          d, baseline, recheck = run_reader_edit(dir, "class Reader\n  def other = nil\nend\n",
                                                 "class Reader\n  def other = nil\n  def another = nil\nend\n", workers)

          expect(reader_rules(baseline, d)).to contain_exactly("flow.always-truthy-condition", "call.undefined-method")
          expect(recheck.affected).to eq(Set[File.join(dir, "b.rb")])
          expect(recheck.reused).to include(d)
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      it "re-checks the reader when the only file defining gets is deleted (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          session, d = seeded_session(dir, "class Reader\n  def gets(*) = nil\nend\n", workers)
          File.delete(File.join(dir, "b.rb"))
          recheck = guarded_recheck(session)

          expect(recheck.affected).to include(d)
          expect(reader_rules(recheck.diagnostics, d)).to contain_exactly("flow.always-truthy-condition",
                                                                          "call.undefined-method")
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      it "re-checks the reader when an added file defines gets (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          session, d = seeded_session(dir, "class Reader\n  def other = nil\nend\n", workers)
          File.write(File.join(dir, "e.rb"), "class Other\n  def gets = nil\nend\n")
          recheck = guarded_recheck(session)

          expect(recheck.affected).to include(d)
          expect(reader_rules(recheck.diagnostics, d)).to eq(["call.undefined-method"])
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      # The edge is recorded inside `project_defines_anywhere?`, so its other readers follow it too: a block that
      # cannot complete through `raise` (`BlockCallTiming.never_completes_normally?`) and the `$@` a rescue binds
      # (`ErrorInfo.rescue_entry`).
      it "re-checks a caller whose block-return reading rests on raise when another file defines raise " \
         "(workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          d = File.join(dir, "d.rb")
          b = File.join(dir, "b.rb")
          File.write(File.join(dir, "x.rb"),
                     "class X\n  def self.foo\n    ints = [1, 2]\n    ints.tap { raise \"x\" }\n  end\nend\n")
          File.write(d, "X.foo.zzz\n")
          File.write(b, "class Placeholder\nend\n")
          session = described_class.new(configuration: configuration(dir), environment: shared_environment,
                                        workers: workers)
          expect(reader_rules(guarded_baseline(session), d)).to be_empty

          File.write(b, "class Other\n  def raise(*) = nil\nend\n")
          recheck = guarded_recheck(session)

          expect(recheck.affected).to include(d)
          expect(reader_rules(recheck.diagnostics, d)).to eq(["call.undefined-method"])
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      it "re-checks a $@ reader when another file defines backtrace (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          d = File.join(dir, "d.rb")
          b = File.join(dir, "b.rb")
          File.write(d, "def bt\n  begin\n    1\n  rescue\n    $@.zzz\n  end\nend\n")
          File.write(b, "class Placeholder\nend\n")
          session = described_class.new(configuration: configuration(dir), environment: shared_environment,
                                        workers: workers)
          expect(reader_rules(guarded_baseline(session), d)).to eq(["call.undefined-method"])

          File.write(b, "class Other\n  def backtrace = nil\nend\n")
          recheck = guarded_recheck(session)

          expect(recheck.affected).to include(d)
          expect(reader_rules(recheck.diagnostics, d)).to be_empty
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      # Issue #1967 item 2 — only a clause that reads `$@` asks whether the program defines `backtrace`, so a rescue
      # that never reads it records no edge and stays out of the closure (net-ssh: 28 files re-checked for 3 readers).
      it "does not re-check a rescue that never reads $@ when another file defines backtrace (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          d = File.join(dir, "d.rb")
          r = File.join(dir, "r.rb")
          b = File.join(dir, "b.rb")
          File.write(d, "def bt\n  begin\n    1\n  rescue\n    $@.zzz\n  end\nend\n")
          File.write(r, "def quiet\n  begin\n    1\n  rescue => e\n    e.message\n  end\nend\n")
          File.write(b, "class Placeholder\nend\n")
          session = described_class.new(configuration: configuration(dir), environment: shared_environment,
                                        workers: workers)
          guarded_baseline(session)

          File.write(b, "class Other\n  def backtrace = nil\nend\n")
          recheck = guarded_recheck(session)

          expect(recheck.affected).to include(d)
          expect(recheck.affected).not_to include(r)
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end
    end
  end

  # Issue #2615 — a local's construction fact is withheld when the project defines a method of a call's name anywhere
  # (`Scope#project_method_name?`), and the fact decides whether a store joins `Hash.new(0)`'s value side. The
  # reader's file records a `defines:[]` edge whatever the answer, so a file that starts or stops defining `[]`
  # re-checks it.
  describe "a project definition of a Hash reader's name anywhere (#2615)" do
    plain = "class Lookup\n  def other = nil\nend\n"
    reader_def = "class Lookup\n  def [](key) = key\nend\n"

    def store_source
      <<~RUBY
        def m
          h = Hash.new(0)
          h[:y] = "s"
          h[:y].upcase
        end
      RUBY
    end

    {
      "a def of [] in another class" => [plain, reader_def, ["call.undefined-method"]],
      "the def of [] removed" => [reader_def, plain, []]
    }.each do |label, (before, after, expected)|
      it "re-checks the reader after #{label}" do
        Dir.mktmpdir do |dir|
          d = File.join(dir, "d.rb")
          File.write(d, store_source)
          File.write(File.join(dir, "b.rb"), before)
          session = described_class.new(configuration: configuration(dir), environment: shared_environment)
          baseline = guarded_baseline(session)
          expect(baseline.select do |diagnostic|
            diagnostic.path == d
          end.map(&:rule)).to eq(["call.undefined-method"] - expected)

          File.write(File.join(dir, "b.rb"), after)
          recheck = guarded_recheck(session)

          expect(recheck.affected).to include(d)
          expect(recheck.diagnostics.select { |diagnostic| diagnostic.path == d }.map(&:rule)).to eq(expected)
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end
    end
  end

  describe "singleton-method symbol granularity" do
    def write_util(dir, unused_body:)
      util = File.join(dir, "util.rb")
      File.write(util, <<~RUBY)
        class Util
          def self.used
            "u"
          end

          def self.unused
            #{unused_body}
          end
        end
      RUBY
      util
    end

    it "scopes a class-method body edit to that method's callers (not the file's dependents)" do
      Dir.mktmpdir do |dir|
        util = write_util(dir, unused_body: '"n"')
        ca = File.join(dir, "caller_a.rb")
        cb = File.join(dir, "caller_b.rb")
        # `ca` is served from cache below (`reused`), so its `Rigor.dump_type` is what keeps the oracle
        # comparison off two coincidentally-equal empty sides for the MERGE half specifically — util.rb
        # itself carries no diagnostic either. See the `write_pair` comment further down for the pattern.
        File.write(ca, "class CallerA\n  def go\n    Rigor.dump_type(1)\n    Util.used\n  end\nend\n")
        File.write(cb, "class CallerB\n  def go\n    Util.used\n  end\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)

        # Edit the UNUSED class method's body — nobody calls it, so no caller is affected.
        write_util(dir, unused_body: '"CHANGED"')
        recheck = guarded_recheck(session)

        expect(recheck.changed).to eq(Set[util])
        expect(recheck.affected).to eq(Set[util])
        expect(recheck.reused).to include(ca, cb)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "re-checks the callers of an edited class method" do
      Dir.mktmpdir do |dir|
        util = File.join(dir, "util.rb")
        File.write(util, "class Util\n  def self.used\n    \"u\"\n  end\nend\n")
        ca = File.join(dir, "caller_a.rb")
        File.write(ca, "class CallerA\n  def go\n    Util.used\n  end\nend\n")

        session = session_for(configuration(dir))
        guarded_baseline(session)

        # Edit the CALLED class method's body — its caller must be re-analysed.
        File.write(util, "class Util\n  def self.used\n    \"CHANGED\"\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(util, ca)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  # B1 — the bundle-equality propagation gate: a changed file whose CODE (comments stripped) is unchanged is
  # declaration-stable, so its ancestry / file-level dependents are skipped. Every case also asserts the
  # merged diagnostics equal a full re-analysis (the `--verify-incremental` soundness property).
  describe "bundle-equality propagation gate" do
    # A base class (with a leading comment) and a subclass that reads its ancestry (an ancestry edge to the
    # base), so an edit to the base normally re-checks the subclass.
    def write_pair(dir, base_comment:)
      base = File.join(dir, "base.rb")
      File.write(base, <<~RUBY)
        # #{base_comment}
        class Base
          def greet
            "hi"
          end
        end
      RUBY
      sub = File.join(dir, "sub.rb")
      # `Rigor.dump_type` gives every case below a REAL diagnostic to compare against `full_run` — none of
      # this section's edits (a comment, a CONST/ivar/cvar/global value) otherwise produces one, so without
      # it the oracle-equality assertions below would hold on two coincidentally-equal EMPTY lists under a
      # crashed check rule just as readily as on a correct recheck (issue #683 review).
      unless File.exist?(sub)
        File.write(sub,
                   "class Sub < Base\n  def announce\n    Rigor.dump_type(greet)\n  end\nend\n")
      end
      [base, sub]
    end

    it "collapses an in-place comment edit to the edited file, skipping its dependents" do
      Dir.mktmpdir do |dir|
        base, sub = write_pair(dir, base_comment: "the original comment")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # Reword the comment — same line count, so the code (and every def's start line) is byte-identical.
        write_pair(dir, base_comment: "a completely different but single-line comment")
        recheck = guarded_recheck(session)

        expect(recheck.changed).to eq(Set[base])
        expect(recheck.affected).to eq(Set[base]) # sub is skipped despite its ancestry edge to base.rb
        expect(recheck.reused).to include(sub)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    # Issue #3712 — the gate's scan now propagates a walker defect instead of skipping the file; a
    # gate that cannot scan cannot bound the closure, so the recheck falls back to the whole project.
    it "falls back to the whole-project closure when the gate scan fails" do
      Dir.mktmpdir do |dir|
        base, sub = write_pair(dir, base_comment: "c")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # A comment-only edit the gate would normally skip dependents for.
        File.write(base, "# a different comment\nclass Base\n  def greet\n    \"hi\"\n  end\nend\n")
        allow(Rigor::Inference::ScopeIndexer).to receive(:scan_summary_for_paths)
          .and_raise(TypeError, "scan boom")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(base, sub)
      end
    end

    it "still re-checks dependents on a body edit (the gate must not fire on a code change)" do
      Dir.mktmpdir do |dir|
        base, sub = write_pair(dir, base_comment: "c")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # A body edit changes the code fingerprint — the gate must NOT skip the dependent.
        File.write(base, "# c\nclass Base\n  def greet\n    \"HELLO\"\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(base, sub)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "takes the same skip decision on a pooled (workers > 0) recheck as on a sequential one" do
      skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)
      Dir.mktmpdir do |dir|
        base, sub = write_pair(dir, base_comment: "the original comment")
        session = described_class.new(configuration: configuration(dir), environment: shared_environment,
                                      workers: 2)
        guarded_baseline(session)

        # The gate decision (`affected_closure` → `analyze_set`) happens session-side BEFORE worker
        # dispatch, so a pooled recheck must skip exactly the same dependents a sequential one does.
        write_pair(dir, base_comment: "a different comment, same line count")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to eq(Set[base])
        expect(recheck.reused).to include(sub)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    # Fabricated-edit soundness battery — one per surface the audit flagged as a suspect (constant, class
    # ivar, class cvar, global). Each is a CODE edit, so the gate does not fire and the dependent is
    # re-checked; every case asserts byte-identical-to-full, the soundness backstop.
    def write_state_holder(dir, assignment)
      reader = assignment.split(" = ").first
      base = File.join(dir, "base.rb")
      File.write(base, <<~RUBY)
        # note
        class Base
          #{assignment}
          def read
            #{reader}
          end
        end
      RUBY
      # See the matching comment in `write_pair` above — `Rigor.dump_type` keeps the oracle comparisons
      # below off two coincidentally-equal empty lists.
      unless File.exist?(File.join(dir, "consumer.rb"))
        File.write(File.join(dir, "consumer.rb"),
                   "class Consumer < Base\n  def use\n    Rigor.dump_type(read)\n  end\nend\n")
      end
      base
    end

    {
      "a cross-file constant value" => ["CONST = 1", "CONST = 2"],
      "a class ivar write" => ["@field = 1", "@field = 2"],
      "a class cvar write" => ["@@shared = 1", "@@shared = 2"],
      "a program global write" => ["$g = 1", "$g = 2"]
    }.each do |desc, (before, after)|
      it "stays byte-identical to a full run when #{desc} changes (gate declines a code edit)" do
        Dir.mktmpdir do |dir|
          write_state_holder(dir, before)
          session = session_for(configuration(dir))
          guarded_baseline(session)

          write_state_holder(dir, after)
          recheck = guarded_recheck(session)

          # A code edit → the gate declines → the merged result still equals a full re-analysis.
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end
    end
  end

  # Issue #1536 (ADR-89 WD1 amendment) — the gates read a file's Ruby side; what a source-RBS synthesizer derives
  # from its comments is compared through the synthesizers' OUTPUT, never through which plugins the
  # configuration names. A project without annotations keeps every gate with `rigor-rbs-inline` loaded, and an
  # edit that moves what a synthesizer contributes re-analyses the whole project, because a reader of that RBS
  # may hold no edge to the file it came from. Each example runs the real plugin, listed exactly as
  # `Configuration.autowire_default_plugins` lists it, with no shared environment (a shared one would carry no
  # synthesized RBS at all), and compares the merged result with a full `--no-cache` run.
  describe "source-RBS synthesizer output gate (#1536)" do
    let(:rbs_inline_entry) do
      { "gem" => "rigor-rbs-inline", "id" => "rbs-inline", "config" => { "require_magic_comment" => false } }
    end
    # An example whose synthesized text moves through grammar only the `rbs-inline` gem reads (`@rbs!`, the comment
    # it copies to the top of its RBS) names the gem reader; the built-in reader is the default since ADR-141.
    let(:gem_reader_entry) do
      { "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
        "config" => { "require_magic_comment" => false, "reader" => "rbs-inline" } }
    end

    # `Configuration.new` never auto-wires the plugin (spec_helper pins the probe off), so it is listed here and
    # its class registered from source, as `spec/integration/arity_declared_source_method_spec.rb` does.
    let(:rbs_inline_requirer) do
      plugin_lib = File.expand_path("../../../plugins/rigor-rbs-inline/lib", __dir__)
      $LOAD_PATH.unshift(plugin_lib) unless $LOAD_PATH.include?(plugin_lib)
      require "rigor-rbs-inline"
      Rigor::Plugin.unregister!
      lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::RbsInline)
        true
      end
    end

    after { Rigor::Plugin.unregister! }

    def inline_config(paths, entry: rbs_inline_entry, extra: {})
      Rigor::Configuration.new({ "paths" => paths, "plugins" => [entry] }.merge(extra))
    end

    def inline_session(config, paths, requirer: rbs_inline_requirer)
      described_class.new(configuration: config, paths: paths, plugin_requirer: requirer)
    end

    def inline_full_run(config, paths, requirer: rbs_inline_requirer)
      runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, plugin_requirer: requirer)
      guarded_run(runner, paths).diagnostics
    end

    def messages_for(diagnostics, basename)
      diagnostics.select { |diagnostic| File.basename(diagnostic.path) == basename }.map(&:message)
    end

    def loaded_synthesizer_ids(session)
      session.instance_variable_get(:@last_runner).plugin_registry.source_rbs_synthesizers
             .map { |plugin, _| plugin.manifest.id }
    end

    # What pins an example to the synthesizer channel: the edit left the file's declaration signature
    # byte-identical, so only the synthesized output can tell the recheck anything moved.
    def expect_declaration_signature_unmoved(session, path)
      stored = session.instance_variable_get(:@seed_bundles).fetch(path).fetch(:declaration_signature)
      current = Rigor::Inference::ScopeIndexer.scan_summary_for_paths([path])[:declaration_signatures][path]
      expect(current).to eq(stored)
    end

    # The recheck re-analysed every file named in `files`, the `reader` file now answers `message` (the
    # positive control: the harness can see the new type), and the merged result equals a full run's.
    def expect_rechecked(recheck, config, paths, files, reader, message, requirer: rbs_inline_requirer)
      expect(recheck.affected.map { |path| File.basename(path) }).to include(*files)
      expect(messages_for(recheck.diagnostics, reader)).to eq([message])
      expect(sorted(recheck.diagnostics)).to eq(sorted(inline_full_run(config, paths, requirer: requirer)))
    end

    # A hub with no annotation and an ANCESTRY dependent: Sub resolves the inherited `common` through Hub's
    # ancestry. Nothing calls `build`, so a body edit to it has no symbol dependent either.
    def write_hub(dir, build_body: '"b"', trailer: "")
      hub = File.join(dir, "hub.rb")
      File.write(hub, <<~RUBY + trailer)
        class Hub
          def common
            "c"
          end

          def build
            #{build_body}
          end
        end
      RUBY
      write_once(File.join(dir, "sub.rb"), "class Sub < Hub\n  def name\n    Rigor.dump_type(common)\n  end\nend\n")
      hub
    end

    def expect_hub_collapse(config, dir, requirer: rbs_inline_requirer)
      hub = write_hub(dir)
      session = inline_session(config, [dir], requirer: requirer)
      guarded_baseline(session)
      expect(session.instance_variable_get(:@ancestry_dependents)[hub]).to include(File.join(dir, "sub.rb"))
      yield session

      recheck = guarded_recheck(session)

      expect(recheck.changed).to eq(Set[hub])
      expect(recheck.affected).to eq(Set[hub])
      expect(sorted(recheck.diagnostics)).to eq(sorted(inline_full_run(config, [dir], requirer: requirer)))
    end

    it "collapses a comment appended to an annotation-free hub to the hub, with rbs-inline loaded" do
      Dir.mktmpdir do |dir|
        config = inline_config([dir])
        expect_hub_collapse(config, dir) do |session|
          expect(loaded_synthesizer_ids(session)).to eq(["rbs-inline"])
          write_hub(dir, trailer: "# appended\n")
        end
      end
    end

    it "collapses a same-line body edit to an annotation-free hub to the hub, with rbs-inline loaded" do
      Dir.mktmpdir do |dir|
        config = inline_config([dir])
        expect_hub_collapse(config, dir) do |session|
          expect(loaded_synthesizer_ids(session)).to eq(["rbs-inline"])
          write_hub(dir, build_body: '"changed"')
        end
      end
    end

    it "honours `enabled: false`: the plugin does not load and the gate still collapses" do
      Dir.mktmpdir do |dir|
        config = inline_config([dir], entry: { "gem" => "rigor-rbs-inline", "enabled" => false })
        expect_hub_collapse(config, dir) do |session|
          expect(session.instance_variable_get(:@last_runner).plugin_registry.plugins).to be_empty
          write_hub(dir, trailer: "# appended\n")
        end
      end
    end

    it "digests nothing for an `enabled: false` entry, so an annotation edit keeps the gated closure" do
      # The hub above carries no annotation, so it cannot tell a session that loaded the disabled plugin anyway
      # from one that did not. Here an annotation edit would move a loaded rbs-inline's output and send the
      # recheck to the whole project; with the plugin disabled it moves nothing, and only the edited file runs.
      Dir.mktmpdir do |dir|
        greeter = write_greeter(dir, "  #: () -> String\n")
        config = inline_config([dir], entry: { "gem" => "rigor-rbs-inline", "enabled" => false })
        session = inline_session(config, [dir])
        guarded_baseline(session)

        write_greeter(dir, "  #: () -> Integer\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to eq(Set[greeter])
        expect(sorted(recheck.diagnostics)).to eq(sorted(inline_full_run(config, [dir])))
      end
    end

    # An annotated class with both kinds of dependent: Caller reads `greet` (a symbol edge) and Sub its
    # ancestry. The ancestry dependent is what hid the stale Caller before this gate existed: with one present
    # the closure takes the symbol-granular route, and an annotation edit changes no method body, so no symbol
    # pair moved and Caller kept serving the old return type.
    def write_greeter(dir, annotation_lines, body: '"hi"')
      greeter = File.join(dir, "greeter.rb")
      File.write(greeter, "class Greeter\n#{annotation_lines}  def greet\n    #{body}\n  end\nend\n")
      write_once(File.join(dir, "caller.rb"),
                 "class Caller\n  def go\n    Rigor.dump_type(Greeter.new.greet)\n  end\nend\n")
      write_once(File.join(dir, "sub.rb"), "class Sub < Greeter\n  def other\n    Rigor.dump_type(1)\n  end\nend\n")
      greeter
    end

    def expect_greeter_recheck(before:, after:, before_type:)
      Dir.mktmpdir do |dir|
        greeter = write_greeter(dir, before)
        config = inline_config([dir])
        session = inline_session(config, [dir])
        expect(messages_for(guarded_baseline(session), "caller.rb")).to eq(["dump_type: #{before_type}"])

        write_greeter(dir, after)
        expect_declaration_signature_unmoved(session, greeter)

        expect_rechecked(guarded_recheck(session), config, [dir], %w[greeter.rb caller.rb sub.rb], "caller.rb",
                         "dump_type: Integer")
      end
    end

    it "re-checks the dependents of a `#:` annotation edit that changes a return type" do
      expect_greeter_recheck(before: "  #: () -> String\n", after: "  #: () -> Integer\n", before_type: "String")
    end

    it "re-checks the dependents when a plain comment rebinds an annotation to a declaration" do
      # A blank line becomes a comment: no code, no def line and no annotation text moves. But rbs-inline binds a
      # comment block by adjacency — the blank line left `# @rbs return: Integer` bound to nothing, and the
      # comment joins it to `greet` — so only the synthesized output can see the edit.
      expect_greeter_recheck(before: "  # @rbs return: Integer\n\n",
                             after: "  # @rbs return: Integer\n  # a plain comment\n", before_type: '"hi"')
    end

    it "keeps the gate for a body edit to an annotated file, with the digests read through a cache store" do
      # The bundle's digest is taken at baseline through a `Cache::Store` HIT (the environment build wrote the
      # entry first) and the edited file's through a MISS, so the two must agree byte for byte; if they did not,
      # every edit to an annotated file would take the whole-project path.
      Dir.mktmpdir do |dir|
        project = File.join(dir, "project")
        FileUtils.mkdir_p(project)
        greeter = write_greeter(project, "  #: () -> String\n")
        config = inline_config([project])
        store = Rigor::Cache::Store.new(root: File.join(dir, "cache"))
        session = described_class.new(configuration: config, paths: [project], plugin_requirer: rbs_inline_requirer,
                                      cache_store: store)
        guarded_baseline(session)
        # Two hits per project file: the stamps really were read back through the store, once by the analysis
        # environment and once by the effect-envelope walk's own whole-project environment (#795), which runs
        # because effect collection is on by default (v0.5.0, #409).
        expect(store.stats.fetch(:by_producer).fetch("plugin.source_rbs_synthesizer")).to include(hits: 6)

        write_greeter(project, "  #: () -> String\n", body: '"hello"')
        recheck = guarded_recheck(session)

        expect(recheck.changed).to eq(Set[greeter])
        expect(recheck.affected).not_to include(File.join(project, "sub.rb"))
        expect(sorted(recheck.diagnostics)).to eq(sorted(inline_full_run(config, [project])))
      end
    end

    it "re-checks the readers when a leading magic comment changes how the synthesized RBS resolves" do
      # rbs-inline copies the file's first comment line to the top of its RBS, and RBS reads a
      # `# resolve-type-names:` magic comment there: flipping it turns `Baz` into an unresolvable name. The
      # synthesized text moves only in a comment line, which is why the digest keeps comments (#1549).
      Dir.mktmpdir do |dir|
        ns = File.join(dir, "ns.rb")
        source = lambda do |first|
          "#{first}\nmodule Foo\n  class Baz\n  end\n\n  " \
            "class Bar\n    #: () -> Baz\n    def x\n      nil\n    end\n  end\nend\n"
        end
        File.write(ns, source.call("# resolve-type-names: true"))
        File.write(File.join(dir, "caller.rb"),
                   "class Caller\n  def go\n    Rigor.dump_type(Foo::Bar.new.x)\n  end\nend\n")
        config = inline_config([dir], entry: gem_reader_entry)
        session = inline_session(config, [dir])
        expect(messages_for(guarded_baseline(session), "caller.rb")).to eq(["dump_type: Foo::Baz"])

        File.write(ns, source.call("# resolve-type-names: false"))
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(File.join(dir, "caller.rb"))
        expect(sorted(recheck.diagnostics)).to eq(sorted(inline_full_run(config, [dir])))
      end
    end

    it "re-checks a reader that holds no edge at all to the annotated file" do
      # `Holder.new.label` resolves through the `@rbs!` declaration holder_types.rb synthesizes, and nothing in
      # holder_types.rb is read as Ruby: User has no edge of any kind to it, so no dependent set can reach it. This
      # is why a moved synthesized output re-analyses the project rather than the file's dependents. (An
      # `attr_reader :name #: String` holder no longer serves: the reader's `discovered_method?` hit records the
      # class edge to the file, #2121.)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "holder.rb"), "class Holder\n  def label\n    \"x\"\n  end\nend\n")
        types = File.join(dir, "holder_types.rb")
        write_types = lambda do |type|
          File.write(types, "class Holder\n  # @rbs!\n  #   def label: () -> #{type}\nend\n")
        end
        write_types.call("String")
        user = File.join(dir, "user.rb")
        File.write(user, "class User\n  def go\n    Rigor.dump_type(Holder.new.label)\n  end\nend\n")
        config = inline_config([dir], entry: gem_reader_entry)
        session = inline_session(config, [dir])
        expect(messages_for(guarded_baseline(session), "user.rb")).to eq(["dump_type: String"])
        expect(session.instance_variable_get(:@dependents)[types].to_a).not_to include(user)

        write_types.call("Integer")

        expect_rechecked(guarded_recheck(session), config, [dir], %w[holder_types.rb user.rb], "user.rb",
                         "dump_type: Integer")
      end
    end

    # A file whose whole contribution is an `@rbs!` block for a class declared elsewhere. Nothing reaches it
    # through an edge: User meets `Holder` only through `sig/`'s `Factory.make`, never by name, and holder.rb —
    # judged against the declared return — does not read another file to be judged.
    def write_label_project(dir)
      app = File.join(dir, "app")
      sig = File.join(dir, "sig")
      FileUtils.mkdir_p([app, sig])
      File.write(File.join(sig, "factory.rbs"), "class Factory\n  def self.make: () -> Holder\nend\n")
      File.write(File.join(app, "holder.rb"), "class Holder\n  def label\n    \"x\"\n  end\nend\n")
      File.write(File.join(app, "factory.rb"), "class Factory\n  def self.make\n    Holder.new\n  end\nend\n")
      File.write(File.join(app, "user.rb"),
                 "class User\n  def go\n    Rigor.dump_type(Factory.make.label)\n  end\nend\n")
      [app, File.join(app, "holder_types.rb")]
    end

    def label_types
      "class Holder\n  # @rbs!\n  #   def label: () -> Integer\nend\n"
    end

    def expect_label_recheck(dir, app, before_type:, after_type:)
      config = inline_config([app], entry: gem_reader_entry, extra: { "signature_paths" => [File.join(dir, "sig")] })
      session = inline_session(config, [app])
      expect(messages_for(guarded_baseline(session), "user.rb")).to eq(["dump_type: #{before_type}"])
      yield

      expect_rechecked(guarded_recheck(session), config, [app], %w[holder.rb user.rb], "user.rb",
                       "dump_type: #{after_type}")
    end

    it "re-analyses the project when a file contributing synthesized RBS is added" do
      Dir.mktmpdir do |dir|
        app, types = write_label_project(dir)
        expect_label_recheck(dir, app, before_type: '"x"', after_type: "Integer") { File.write(types, label_types) }
      end
    end

    it "re-analyses the project when a file that contributed synthesized RBS is removed" do
      Dir.mktmpdir do |dir|
        app, types = write_label_project(dir)
        File.write(types, label_types)
        expect_label_recheck(dir, app, before_type: "Integer", after_type: '"x"') { File.delete(types) }
      end
    end

    it "digests every loaded synthesizer, not only rbs-inline" do
      Dir.mktmpdir do |dir|
        requirer = lambda do |_name|
          Rigor::Plugin.register(Rigor::Plugin::FakeRbsSynthesizerProbe)
          true
        end
        config = inline_config([dir], entry: "fake-rbs-synth")
        write_greeter(dir, "  # fake-rbs: def greet: () -> String\n")
        session = inline_session(config, [dir], requirer: requirer)
        expect(messages_for(guarded_baseline(session), "caller.rb")).to eq(["dump_type: String"])
        expect(loaded_synthesizer_ids(session)).to eq(["fake-rbs-synth"])

        write_greeter(dir, "  # fake-rbs: def greet: () -> Integer\n")

        expect_rechecked(guarded_recheck(session), config, [dir], %w[greeter.rb caller.rb], "caller.rb",
                         "dump_type: Integer", requirer: requirer)
      end
    end

    # A synthesizer built in `#prepare` is invisible to the unprepared registry the gate digests with, so
    # these run through `#run_incremental`, which compares the two sets after each run. Each process is a
    # fresh session over one snapshot, as the CLI's are.
    def prepare_built_requirer
      lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::PrepareBuiltSynthesizerProbe)
        true
      end
    end

    def prepare_built_run(config, project, snapshot)
      session = described_class.new(configuration: config, paths: [project], plugin_requirer: prepare_built_requirer)
      guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint(config, project))
    end

    def expect_prepare_built_answer(diagnostics, config, project, message)
      expect(messages_for(diagnostics, "caller.rb")).to eq([message])
      expect(sorted(diagnostics)).to eq(sorted(inline_full_run(config, [project], requirer: prepare_built_requirer)))
    end

    it "stays trusted across processes with rbs-inline, whose synthesizer exists before `#prepare`" do
      # The comparison after each run must not misfire on the plugin every bundle carries: a false mismatch
      # would stamp every digest unknown and send every edit to the whole project.
      Dir.mktmpdir do |dir|
        project = File.join(dir, "project")
        FileUtils.mkdir_p(project)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, "cache"))
        config = inline_config([project])
        write_greeter(project, "  #: () -> String\n")
        run = lambda do
          session = described_class.new(configuration: config, paths: [project], plugin_requirer: rbs_inline_requirer)
          guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint(config, project))
        end
        run.call
        write_greeter(project, "  #: () -> String\n", body: '"hello"')
        _, warm = run.call

        stamps = snapshot.load(fingerprint: fingerprint(config, project)).seed_bundles.values
                         .map { |bundle| bundle[:source_rbs_digest] }
        expect(warm).to be(true)
        expect(stamps).to all(be_a(String))
      end
    end

    it "re-analyses the project when a synthesizer exists only after `#prepare`" do
      Dir.mktmpdir do |dir|
        project = File.join(dir, "project")
        FileUtils.mkdir_p(project)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, "cache"))
        config = inline_config([project], entry: "prepare-built-synth")
        write_greeter(project, "  # fake-rbs: def greet: () -> String\n")
        diagnostics, = prepare_built_run(config, project, snapshot)
        expect(messages_for(diagnostics, "caller.rb")).to eq(["dump_type: String"])

        write_greeter(project, "  # fake-rbs: def greet: () -> Integer\n")
        diagnostics, warm = prepare_built_run(config, project, snapshot)

        expect(warm).to be(true)
        expect_prepare_built_answer(diagnostics, config, project, "dump_type: Integer")
      end
    end

    it "re-analyses the edit that first exposes a synthesizer built in `#prepare`" do
      # The first run builds no synthesizer, so its digests are honest and it stamps them. The second builds
      # one only in `#prepare`: the gate, digesting without it, sees nothing move and takes a narrow closure,
      # and only the comparison after the run can send the edit to a whole-project re-analysis.
      Dir.mktmpdir do |dir|
        project = File.join(dir, "project")
        FileUtils.mkdir_p(project)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, "cache"))
        config = inline_config([project], entry: "prepare-built-synth")
        write_greeter(project, "  # fake-rbs: def greet: () -> String\n")
        Rigor::Plugin::PrepareBuiltSynthesizerProbe.building = false
        diagnostics, = prepare_built_run(config, project, snapshot)
        expect(messages_for(diagnostics, "caller.rb")).to eq(['dump_type: "hi"'])

        Rigor::Plugin::PrepareBuiltSynthesizerProbe.building = true
        write_greeter(project, "  # fake-rbs: def greet: () -> Integer\n")
        diagnostics, warm = prepare_built_run(config, project, snapshot)

        expect(warm).to be(false)
        expect_prepare_built_answer(diagnostics, config, project, "dump_type: Integer")
      ensure
        Rigor::Plugin::PrepareBuiltSynthesizerProbe.building = true
      end
    end

    # A long-lived session (the language server's) primes with `run_incremental` and then calls `recheck`
    # directly, so the check after its priming is the only one it gets. A priming that changed nothing digests
    # nothing, and must still compare the two synthesizer sets.
    def primed_session(config, project, snapshot)
      session = described_class.new(configuration: config, paths: [project], plugin_requirer: prepare_built_requirer)
      guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint(config, project), persist: false)
      session
    end

    def prepare_built_project(dir)
      project = File.join(dir, "project")
      FileUtils.mkdir_p(project)
      write_greeter(project, "  # fake-rbs: def greet: () -> String\n")
      [project, Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, "cache")),
       inline_config([project], entry: "prepare-built-synth")]
    end

    it "verifies even a priming that changed nothing, so later direct rechecks stay whole-project" do
      Dir.mktmpdir do |dir|
        project, snapshot, config = prepare_built_project(dir)
        prepare_built_run(config, project, snapshot)
        session = primed_session(config, project, snapshot)
        write_greeter(project, "  # fake-rbs: def greet: () -> Integer\n")
        guarded_recheck(session)

        write_greeter(project, "  # fake-rbs: def greet: () -> Float\n")
        recheck = guarded_recheck(session)

        expect_prepare_built_answer(recheck.diagnostics, config, project, "dump_type: Float")
      end
    end

    it "re-analyses the project when a file is added under an untrusted gate" do
      # Under an untrusted gate the unprepared registry says nothing about what an added file contributes, so
      # an edit that only adds a file must not take the gated closure either.
      Dir.mktmpdir do |dir|
        project, snapshot, config = prepare_built_project(dir)
        prepare_built_run(config, project, snapshot)
        session = primed_session(config, project, snapshot)
        File.write(File.join(project, "extra.rb"),
                   "class Extra\n  # fake-rbs: def extra: () -> Integer\n  def extra\n    1\n  end\nend\n")

        recheck = guarded_recheck(session)

        expect(recheck.reused).to be_empty
        expect(sorted(recheck.diagnostics)).to eq(sorted(inline_full_run(config, [project],
                                                                         requirer: prepare_built_requirer)))
      end
    end

    # One `--incremental` process over `snapshot`; the block sees the session before it runs.
    def rbs_inline_process(config, project, snapshot)
      session = described_class.new(configuration: config, paths: [project], plugin_requirer: rbs_inline_requirer)
      yield session if block_given?
      guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint(config, project))
    end

    # Saves the block's rewrite of `path` right after `session` decides its closure, keeping the older mtime.
    def save_after_closure(session, path)
      allow(session.send(:source_rbs_gate)).to receive(:moved?).and_wrap_original do |original, *args|
        original.call(*args).tap do
          before = File.stat(path)
          File.write(path, yield(File.read(path)))
          File.utime(before.atime, before.mtime, path)
        end
      end
    end

    it "re-analyses, on the next run, a file saved between the closure decision and the runner's discovery" do
      # Process B decides its closure on the pre-save bytes, where nothing moved, and its runner then reads the
      # saved annotation edit. Its readers' cached answers predate that save, so the file must not be stamped
      # with the post-save digest: process C, with no further edit, would read it as unmoved and serve them.
      # The save keeps the file's older mtime, as a sync tool or `cp -p` does, so C's stat check cannot see
      # it either (ADR-87's racy-entry rule re-hashes only a file whose mtime falls inside B's run).
      Dir.mktmpdir do |dir|
        project = File.join(dir, "project")
        FileUtils.mkdir_p(project)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, "cache"))
        config = inline_config([project])
        greeter = write_greeter(project, "  #: () -> String\n")
        rbs_inline_process(config, project, snapshot)
        sleep 0.05
        File.write(greeter, "#{File.read(greeter)}# touch\n")
        rbs_inline_process(config, project, snapshot) do |session|
          save_after_closure(session, greeter) { |text| text.sub("#: () -> String", "#: () -> Integer") }
        end

        diagnostics, = rbs_inline_process(config, project, snapshot)

        expect(messages_for(diagnostics, "caller.rb")).to eq(["dump_type: Integer"])
        expect(sorted(diagnostics)).to eq(sorted(inline_full_run(config, [project])))
      end
    end

    # The rbs-inline twin of {#prepare_built_project}: the greeter tree plus a snapshot and a configuration.
    def rbs_inline_project(dir)
      project = File.join(dir, "project")
      FileUtils.mkdir_p(project)
      write_greeter(project, "  #: () -> String\n")
      [project, Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, "cache")), inline_config([project])]
    end

    def expect_integer_caller(diagnostics, config, project)
      expect(messages_for(diagnostics, "caller.rb")).to eq(["dump_type: Integer"])
      expect(sorted(diagnostics)).to eq(sorted(inline_full_run(config, [project])))
    end

    it "re-analyses, on the next run, an annotated file saved outside the closure while a recheck ran" do
      # Process B's closure is `other.rb`. greeter.rb, outside it, is saved (keeping its mtime) just after the
      # closure is decided, so B's runner rebuilds its bundle from bytes no reading vouches for. Only a run that
      # re-analysed every file may stamp such a bundle from a reading taken afterwards; here greeter.rb's readers
      # were served from cache, so it is stamped unknown and process C re-detects it.
      Dir.mktmpdir do |dir|
        project, snapshot, config = rbs_inline_project(dir)
        greeter = File.join(project, "greeter.rb")
        other = File.join(project, "other.rb")
        File.write(other, "class Other\n  def run\n    1\n  end\nend\n")
        rbs_inline_process(config, project, snapshot)
        sleep 0.05
        File.write(other, "class Other\n  def run\n    2\n  end\nend\n")
        rbs_inline_process(config, project, snapshot) do |session|
          save_after_closure(session, greeter) { |text| text.sub("#: () -> String", "#: () -> Integer") }
        end

        diagnostics, = rbs_inline_process(config, project, snapshot)

        expect_integer_caller(diagnostics, config, project)
      end
    end

    it "re-analyses, on the next run, a file saved while a baseline was stamping it" do
      # The baseline's reading, taken after the run, no longer matches the bytes discovery built the bundle
      # from; the file's readers were analysed before the save, so it is stamped unknown and its recorded
      # content digest (taken after the save, with the older mtime kept) is dropped.
      Dir.mktmpdir do |dir|
        project, snapshot, config = rbs_inline_project(dir)
        greeter = File.join(project, "greeter.rb")
        rbs_inline_process(config, project, snapshot) do |session|
          allow(session.send(:source_rbs_gate)).to receive(:stamp).and_wrap_original do |original, *args, **kwargs|
            before = File.stat(greeter)
            File.write(greeter, File.read(greeter).sub("#: () -> String", "#: () -> Integer"))
            File.utime(before.atime, before.mtime, greeter)
            original.call(*args, **kwargs)
          end
        end

        diagnostics, = rbs_inline_process(config, project, snapshot)

        expect_integer_caller(diagnostics, config, project)
      end
    end

    it "re-stamps unknown digests on the next whole-project run once the gate is trusted again" do
      # A distrust episode leaves every stamp unknown. Once the synthesizer sets agree again, the next edit
      # re-analyses every file, which vouches for every stamp; left unknown, each untouched file's first edit
      # would re-analyse the project once more.
      Dir.mktmpdir do |dir|
        project, snapshot, config = prepare_built_project(dir)
        prepare_built_run(config, project, snapshot)
        Rigor::Plugin::PrepareBuiltSynthesizerProbe.building = false
        write_greeter(project, "  # fake-rbs: def greet: () -> Integer\n")
        prepare_built_run(config, project, snapshot)

        stamps = snapshot.load(fingerprint: fingerprint(config, project)).seed_bundles.values
                         .map { |bundle| bundle[:source_rbs_digest] }
        expect(stamps).to all(be_a(String))
      ensure
        Rigor::Plugin::PrepareBuiltSynthesizerProbe.building = true
      end
    end

    it "keeps a run that changed nothing a null run under an untrusted gate" do
      # Under an untrusted gate every edit re-analyses the whole project, so the snapshot a later null run
      # serves is whole; re-analysing it would turn every null run into a baseline.
      Dir.mktmpdir do |dir|
        project, snapshot, config = prepare_built_project(dir)
        prepare_built_run(config, project, snapshot)

        warm = Array.new(2) { prepare_built_run(config, project, snapshot).last }

        stamps = snapshot.load(fingerprint: fingerprint(config, project)).seed_bundles.values
                         .map { |bundle| bundle[:source_rbs_digest] }
        expect(stamps).to all(be_nil) # the gate really was untrusted
        expect(warm).to eq([true, true])
      end
    end
  end

  # ADR-89 WD1 — the declaration-shape gate. It generalises B1 (comment-only) to BODY edits: a changed file
  # whose per-def SIGNATURE shape (parameter structure / visibility / ancestry / member layout / def line,
  # bodies excluded) is unchanged is declaration-stable, so its ancestry / file-level dependents are skipped
  # even when the code changed. Symbol dependents of a changed method body are still re-checked (the ADR-46
  # symbol tier). Every case asserts byte-identical-to-full — the `--verify-incremental` soundness property.
  describe "declaration-shape propagation gate (WD1)" do
    # A base class carrying an inherited instance method `common` and a utility singleton method `build`, an
    # ANCESTRY dependent that subclasses it and calls the INHERITED `common` (so it reads App's ancestry — a
    # real ancestry edge — but does NOT call `build`), and a SYMBOL dependent that calls `build`. The S5a
    # gitlab shape at unit scale: a `build` body edit should re-check the `build` caller but skip the model
    # (which depends only on App's declaration + `common`, both unchanged).
    def write_wd1_tree(dir, body:, arity: "(value)", extra_method: false)
      added = extra_method ? "def self.added; 1; end" : "# no extra"
      File.write(File.join(dir, "app.rb"), <<~RUBY)
        class App
          def common
            "c"
          end
          def self.build#{arity}
            #{body}
          end
          #{added}
        end
      RUBY
      # Ancestry dependent: reads App's ancestry to resolve the inherited `common`; never touches `build`.
      write_once(File.join(dir, "model.rb"), "class Model < App\n  def name\n    common\n  end\nend\n")
      # `Rigor.dump_type(1)` is deliberately UNRELATED to `App.build` (whose arity/return the tests below
      # edit) — see the `write_pair` comment above for why the oracle comparisons need a real diagnostic
      # somewhere in the merged result at all.
      write_once(File.join(dir, "caller.rb"),
                 "class Caller\n  def go\n    Rigor.dump_type(1)\n    App.build(1)\n  end\nend\n")
    end

    it "collapses a same-line body edit to the edited file + its symbol callers, skipping ancestry dependents" do
      Dir.mktmpdir do |dir|
        app = File.join(dir, "app.rb")
        model = File.join(dir, "model.rb")
        write_wd1_tree(dir, body: 'prefix = "p"; prefix + value.to_s')
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # model.rb IS a recorded ancestry dependent of app.rb (it reads App's ancestry to resolve `common`) —
        # under B1 (code fingerprint) a body edit would re-check it. WD1 must skip it.
        expect(session.instance_variable_get(:@ancestry_dependents)[app]).to include(model)

        # Same-line body edit: rename the local. No signature, line, or ancestry change → App is
        # declaration-stable → the ancestry dependent (model.rb) is skipped.
        write_wd1_tree(dir, body: 'pre = "p"; pre + value.to_s')
        recheck = guarded_recheck(session)

        expect(recheck.changed).to eq(Set[app])
        expect(recheck.affected).not_to include(model) # ancestry dependent skipped — the WD1 collapse
        expect(recheck.reused).to include(model)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "propagates an arity change to ancestry dependents (declaration signature moves, not swallowed)" do
      Dir.mktmpdir do |dir|
        app = File.join(dir, "app.rb")
        model = File.join(dir, "model.rb")
        write_wd1_tree(dir, body: "value", arity: "(value)")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # An arity change moves App.build's declaration signature (its parameter shape), so app is NOT
        # declaration-stable — its ancestry dependents re-check (WD1 must not swallow a signature change),
        # unlike the same-line body edit above which skips them.
        write_wd1_tree(dir, body: "value", arity: "(value, extra)")
        # Directly assert the arity edit is NOT declaration-stable — before the recheck refreshes the bundle.
        sigs = Rigor::Inference::ScopeIndexer.scan_summary_for_paths([app])[:declaration_signatures]
        expect(session.send(:declaration_unstable, [app], sigs)).to eq([app])

        recheck = guarded_recheck(session)
        expect(recheck.affected).to include(model) # ancestry dependent re-checks on a declaration change
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "propagates a visibility change to ancestry dependents (declaration signature moves)" do
      Dir.mktmpdir do |dir|
        base = File.join(dir, "base.rb")
        File.write(base, "class Base\n  def tag\n    \"x\"\n  end\nend\n")
        sub = File.join(dir, "sub.rb")
        # `Rigor.dump_type(1)` — see the `write_pair` comment above.
        File.write(sub, "class Sub < Base\n  def relay\n    Rigor.dump_type(1)\n    tag\n  end\nend\n")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # Add `private` — Base#tag's body is byte-identical, only its visibility (a declaration surface the
        # ADR-35 override rule and private-call diagnostics consume) changes.
        File.write(base, "class Base\n  private\n  def tag\n    \"x\"\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(sub)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "propagates an added method to negative (appeared-symbol) dependents" do
      Dir.mktmpdir do |dir|
        write_wd1_tree(dir, body: "value")
        # A consumer that calls a method not yet defined on App — records a negative edge.
        consumer = File.join(dir, "consumer.rb")
        File.write(consumer, "class Consumer\n  def use\n    App.added\n  end\nend\n")
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # Define `added` — it APPEARS, so the negative-dependent consumer must re-check.
        write_wd1_tree(dir, body: "value", extra_method: true)
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(consumer)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "propagates a return-visible body edit to symbol dependents (changed fingerprint)" do
      Dir.mktmpdir do |dir|
        caller = File.join(dir, "caller.rb")
        write_wd1_tree(dir, body: '"a"')
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # A same-line literal change moves App.build's return (Constant["a"] → Constant["b"]) — its symbol
        # fingerprint changes, so the symbol dependent (caller.rb) re-checks even though the declaration is
        # stable (ancestry deps still collapse).
        write_wd1_tree(dir, body: '"b"')
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(caller)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  # ADR-89 WD2 — the observed-key return-summary gate. A declaration-stable changed def whose return type is
  # unchanged at every previously-observed call key AND whose content-mutation effects are unchanged is
  # behaviourally stable, so its symbol dependents are skipped. The gate is restricted to defs whose only
  # cross-file body surfaces are return + content-mutation (no ivar/cvar write, no yield, no self-call), so
  # the two-surface comparison is complete. Every case asserts byte-identical-to-full (soundness).
  describe "observed-key return-summary gate (WD2)" do
    # A gate-ELIGIBLE leaf helper (no self-call / ivar write / yield) and a caller that dispatches to it.
    # `body` is the helper's return expression; `probe` toggles a same-line, return-PRESERVING refactor.
    def write_wd2_tree(dir, body:)
      File.write(File.join(dir, "fmt.rb"), <<~RUBY)
        class Fmt
          def self.label(value)
            #{body}
          end
        end
      RUBY
      # See the `write_pair` comment above — `Rigor.dump_type(1)` is stable across every body variant.
      write_once(File.join(dir, "user.rb"),
                 "class User\n  def show\n    Rigor.dump_type(1)\n    Fmt.label(\"x\")\n  end\nend\n")
    end

    it "skips symbol dependents on a return-preserving refactor (returns unchanged at observed keys)" do
      Dir.mktmpdir do |dir|
        fmt = File.join(dir, "fmt.rb")
        user = File.join(dir, "user.rb")
        write_wd2_tree(dir, body: 'prefix = "tag-"; prefix + value')
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # user.rb IS a symbol dependent of Fmt.label (it calls it) — a naive body-fingerprint gate re-checks it.
        expect(session.instance_variable_get(:@symbol_dependents).keys).to include([fmt, "Fmt.label"])
        # The baseline observed Fmt.label at User's call key and persisted its return summary.
        expect(session.instance_variable_get(:@return_summaries)).to have_key([fmt, "Fmt.label"])

        # A same-line, return-preserving refactor: rename the local. The return at every observed key is
        # unchanged, so WD2 skips the symbol dependent user.rb.
        write_wd2_tree(dir, body: 'pre = "tag-"; pre + value')
        recheck = guarded_recheck(session)

        expect(recheck.changed).to eq(Set[fmt])
        expect(recheck.affected).not_to include(user) # symbol dependent skipped — the WD2 collapse
        expect(recheck.reused).to include(user)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    # Issue #1237 — a call with a positional splat re-types the callee with no positional correspondence and stores
    # it under a key of its own, which the summary carries as `[receiver, arg_types, true]` and the gate re-drives
    # the same way. Without it the gate re-drove only the positional keys, saw no change there, and skipped the
    # splat reader, which kept a warning a cold run no longer reports.
    describe "a splat reader of an edited callee" do
      let(:row_b) { "class Row\n  def v(*k) = k.size > 5 ? :b : :b\nend\n" }
      let(:row_a) { "class Row\n  def v(*k) = k.size > 5 ? :a : :b\nend\n" }
      let(:top_b) { "def v(*k) = k.size > 5 ? :b : :b\n" }
      let(:top_a) { "def v(*k) = k.size > 5 ? :a : :b\n" }

      # `row` is the callee file's first content and `edited` its second; `call` is how the readers reach it.
      def recheck_after_edit(row, edited, call)
        Dir.mktmpdir do |dir|
          callee = File.join(dir, "row.rb")
          File.write(callee, row)
          reader = "class S\n  def go(idx)\n    puts 'hit' if #{call}(*idx) == :a\n  end\nend\n"
          File.write(File.join(dir, "spl.rb"), reader)
          File.write(File.join(dir, "pos.rb"), "class P\n  def go = Rigor.dump_type(#{call}(1))\nend\n")
          session = session_for(configuration(dir))
          guarded_baseline(session)

          File.write(callee, edited)
          recheck = guarded_recheck(session)
          yield session, callee if block_given?
          [sorted(recheck.diagnostics), sorted(full_run(dir))]
        end
      end

      it "observes the splat call's key" do
        recheck_after_edit(row_b, row_b, "Row.new.v") do |session, callee|
          keys = session.instance_variable_get(:@return_summaries).fetch([callee, "Row#v"])[:keys]
          expect(keys.map { |key| key.size == 3 && key.last }).to include(true)
        end
      end

      it "matches a full run when the edit makes the splat reader's branch reachable" do
        warm, cold = recheck_after_edit(row_b, row_a, "Row.new.v")
        expect(warm).to eq(cold)
      end

      it "matches a full run when the edit makes the splat reader's branch unreachable" do
        warm, cold = recheck_after_edit(row_a, row_b, "Row.new.v")
        expect(warm).to eq(cold)
      end

      it "matches a full run for a top-level def" do
        warm, cold = recheck_after_edit(top_b, top_a, "v")
        expect(warm).to eq(cold)
        warm, cold = recheck_after_edit(top_a, top_b, "v")
        expect(warm).to eq(cold)
      end
    end

    # Issue #3116 — the summary holds at most `RETURN_SUMMARY_KEYS_PER_DEF` (8) keys per def. A def observed under
    # more used to keep the first eight and pass the gate on them, so an edit that moved the return only at the
    # ninth key left that key's reader on its cached rows. Such a def now records no summary at all (issue #3160:
    # an entry marked `overflow` failed open for a reader that ignored the mark), and the gate keeps every symbol
    # dependent.
    describe "a def observed under more keys than the per-def cap" do
      let(:callee_a) { "def v(k) = k == 99 ? :a : :b\n" }
      let(:callee_z) { "def v(k) = k == 99 ? :z : :b\n" }
      let(:callee_same) { "def v(k) = k == 99 ? :a : (:b)\n" } # the same return at every key

      # A tree whose callee `a.rb` is read under `plain` literal keys by `r1.rb`.. and under `99` by `z.rb`, the
      # last file analysed, so `99` is the last key observed.
      def write_capped_tree(dir, callee, plain:)
        File.write(File.join(dir, "a.rb"), callee)
        plain.times { |i| File.write(File.join(dir, "r#{i + 1}.rb"), "v(#{i + 1})\n") }
        File.write(File.join(dir, "z.rb"), "puts 'hit' if v(99) == :a\n")
      end

      # Baselines `plain` readers plus `z.rb`, rewrites the callee to `edited` and rechecks.
      def recheck_capped(callee, edited, plain:, workers: 0)
        Dir.mktmpdir do |dir|
          write_capped_tree(dir, callee, plain: plain)
          session = described_class.new(configuration: configuration(dir), environment: shared_environment,
                                        workers: workers)
          guarded_baseline(session)
          baseline_summary = session.instance_variable_get(:@return_summaries)[[File.join(dir, "a.rb"), "<toplevel>#v"]]
          File.write(File.join(dir, "a.rb"), edited)
          recheck = guarded_recheck(session)
          yield recheck, baseline_summary, dir
        end
      end

      def basenames(paths) = paths.map { |path| File.basename(path) }.sort

      it "records every key of a def observed under exactly the cap, and still skips its readers" do
        recheck_capped(callee_a, callee_same, plain: 7) do |recheck, summary, dir|
          expect(summary[:keys].size).to eq(Rigor::Analysis::Runner::RETURN_SUMMARY_KEYS_PER_DEF)
          expect(basenames(recheck.affected)).to eq(["a.rb"])
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      it "re-checks the reader when the edit moves the return at a kept key" do
        recheck_capped(callee_a, callee_z, plain: 7) do |recheck, _summary, dir|
          expect(basenames(recheck.affected)).to include("z.rb")
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      it "records no summary instead of the first eight keys" do
        recheck_capped(callee_a, callee_a, plain: 8) do |_recheck, summary, _dir|
          expect(summary).to be_nil
        end
      end

      it "re-checks the reader of the ninth key when the edit moves the return only there" do
        recheck_capped(callee_a, callee_z, plain: 8) do |recheck, _summary, dir|
          expect(basenames(recheck.affected)).to include("z.rb")
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
          expect(recheck.diagnostics.map(&:message)).to include(a_string_matching(/always falsey/))
        end
      end

      it "keeps every reader when the edit moves no return (the accepted cost)" do
        recheck_capped(callee_a, callee_same, plain: 8) do |recheck, _summary, dir|
          expect(basenames(recheck.affected)).to eq(basenames(Dir[File.join(dir, "*.rb")]))
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      it "counts a splat call's key toward the cap" do
        splat_callee = "def v(*k) = k.size > 5 ? :a : :b\n"
        splat_reader = "class S\n  def go(idx)\n    puts 'hit' if v(*idx) == :a\n  end\nend\n"
        Dir.mktmpdir do |dir|
          write_capped_tree(dir, splat_callee, plain: 7) # eight positional keys: 1..7 and 99
          key = [File.join(dir, "a.rb"), "<toplevel>#v"]
          session = session_for(configuration(dir))
          guarded_baseline(session)
          expect(session.instance_variable_get(:@return_summaries)[key][:keys].size).to eq(8)

          File.write(File.join(dir, "spl.rb"), splat_reader)
          session = session_for(configuration(dir))
          guarded_baseline(session)
          expect(session.instance_variable_get(:@return_summaries)).not_to have_key(key)
        end
      end

      # A guard, not a pin of #3116's fix: a pooled run types the callee in its workers, so this process harvests
      # no summary for it and there is no per-worker key set to merge. Ten keys split across two workers therefore
      # keep every reader. A change that starts merging worker harvests has to make this hold on its own.
      it "keeps every reader in pool mode, where no summary is harvested" do
        recheck_capped(callee_a, callee_z, plain: 9, workers: 2) do |recheck, summary, dir|
          expect(summary).to be_nil
          expect(basenames(recheck.affected)).to eq(basenames(Dir[File.join(dir, "*.rb")]))
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
        end
      end

      # A guard: the cap costs a def under it nothing when nothing was edited.
      it "re-analyses nothing on two rechecks with no edit" do
        Dir.mktmpdir do |dir|
          write_capped_tree(dir, callee_a, plain: 3)
          session = session_for(configuration(dir))
          guarded_baseline(session)
          2.times do
            recheck = guarded_recheck(session)
            expect(recheck.affected).to be_empty
            expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
          end
        end
      end
    end

    # Issue #3160 — the summary's key set has to cover every key a CURRENT reader observes the def under, whichever
    # run recorded it. It used to be replaced by whatever the run that analysed the callee's file happened to see,
    # so a reader added later was never recorded and a recheck of the callee beside some of its readers forgot the
    # rest. Every row replays a sequence of edits and compares each warm answer with a cold run.
    describe "a key set that tracks the readers that exist now" do
      let(:v5_a) { "def v(k) = k == 5 ? :a : :b\n" }
      let(:v5_z) { "def v(k) = k == 5 ? :z : :b\n" }
      let(:v99_a) { "def v(k) = k == 99 ? :a : :b\n" }
      let(:v99_z) { "def v(k) = k == 99 ? :z : :b\n" }

      # Writes (or, for a nil content, deletes) each file of `step`.
      def apply_step(dir, step)
        step.each do |name, content|
          path = File.join(dir, name)
          content.nil? ? File.delete(path) : File.write(path, content)
        end
      end

      # Baselines the first step, rechecks after each later one, and returns the rechecks. Every recheck is
      # compared with a cold run of the tree it saw.
      def replay(dir, steps, workers: 0, session: nil, recheck_workers: nil)
        apply_step(dir, steps.first)
        session ||= described_class.new(configuration: configuration(dir), environment: shared_environment,
                                        workers: workers)
        guarded_baseline(session)
        session.instance_variable_set(:@workers, recheck_workers) if recheck_workers
        steps.drop(1).map do |step|
          apply_step(dir, step)
          recheck = guarded_recheck(session)
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
          yield session if block_given?
          recheck
        end
      end

      def basenames(paths) = paths.map { |path| File.basename(path) }.sort

      def summary_of(session, dir, symbol = "<toplevel>#v")
        session.instance_variable_get(:@return_summaries)[[File.join(dir, "a.rb"), symbol]]
      end

      def key_args(summary) = summary[:keys].map { |(_receiver, args)| args.map { |type| type.describe(:short) } }

      it "records the key of a reader added after the baseline (grow)" do
        Dir.mktmpdir do |dir|
          rechecks = replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n" },
                                  { "b.rb" => "puts 'hit' if v(5) == :a\n" },
                                  { "a.rb" => v5_z }])
          expect(basenames(rechecks.last.affected)).to include("b.rb")
          expect(rechecks.last.diagnostics.map(&:message)).to include(a_string_matching(/always falsey/))
        end
      end

      it "keeps the key of a reader the recheck did not re-analyse (shrink)" do
        Dir.mktmpdir do |dir|
          # The second step edits the callee without moving a return and re-analyses only one of its readers.
          keys = []
          rechecks = replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => "puts 'hit' if v(5) == :a\n" },
                                  { "a.rb" => "def v(k) = k == 5 ? :a : (:b)\n", "m.rb" => "v(1)\n\n" },
                                  { "a.rb" => v5_z }]) { |s| keys << key_args(summary_of(s, dir)) }
          expect(basenames(rechecks.first.affected)).to eq(%w[a.rb m.rb])
          expect(keys.first).to contain_exactly(["1"], ["5"]) # the re-observed key is not recorded twice
          expect(basenames(rechecks.last.affected)).to include("b.rb")
        end
      end

      it "keeps a def's keys when a sibling def of its file is edited" do
        Dir.mktmpdir do |dir|
          v3 = "def v(k) = k == 3 ? :a : :b\n"
          readers = "#{(1..7).map { |i| "v(#{i})\n" }.join}puts 'hit3' if v(3) == :a\n"
          rechecks = replay(dir, [{ "a.rb" => "#{v3}def w = 1\n", "b.rb" => readers, "c.rb" => "v(99)\nw\n" },
                                  { "a.rb" => "#{v3}def w = 2\n" },
                                  { "a.rb" => "def v(k) = k == 3 ? :z : :b\ndef w = 2\n" }])
          expect(basenames(rechecks.first.affected)).to eq(%w[a.rb c.rb])
          expect(basenames(rechecks.last.affected)).to include("b.rb")
        end
      end

      it "drops the summary when an added reader takes the def past the per-def cap" do
        Dir.mktmpdir do |dir|
          baseline = { "a.rb" => v99_a }
          8.times { |i| baseline["r#{i + 1}.rb"] = "v(#{i + 1})\n" }
          rechecks = replay(dir, [baseline, { "c.rb" => "puts 'hit' if v(99) == :a\n" }, { "a.rb" => v99_z }]) do |s|
            expect(summary_of(s, dir)).to be_nil
          end
          expect(basenames(rechecks.last.affected)).to include("c.rb")
        end
      end

      it "matches a cold run after a reader file is deleted, and forgets the summary with the last reader" do
        Dir.mktmpdir do |dir|
          session = session_for(configuration(dir))
          replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => "puts 'hit' if v(5) == :a\n" },
                       { "b.rb" => nil }, { "a.rb" => v5_z }, { "m.rb" => nil }], session: session)
          expect(summary_of(session, dir)).to be_nil
        end
      end

      it "matches a cold run after a reader file is renamed" do
        Dir.mktmpdir do |dir|
          reader = "puts 'hit' if v(5) == :a\n"
          rechecks = replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => reader },
                                  { "b.rb" => nil, "d.rb" => reader },
                                  { "a.rb" => v5_z }])
          expect(basenames(rechecks.last.affected)).to include("d.rb")
        end
      end

      it "re-checks a reader whose own edit changed the key it observes" do
        Dir.mktmpdir do |dir|
          rechecks = replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => "puts 'hit' if v(2) == :a\n" },
                                  { "b.rb" => "puts 'hit' if v(5) == :a\n" },
                                  { "a.rb" => v5_z }])
          expect(basenames(rechecks.last.affected)).to include("b.rb")
        end
      end

      # The added reader alone observes the def under more keys than the cap, so this run lists none of them and
      # the keys the summary already held prove nothing about `big.rb`.
      it "drops the summary when an added reader's keys cannot be listed" do
        Dir.mktmpdir do |dir|
          big = "#{(10..17).map { |i| "v(#{i})\n" }.join}puts 'hit' if v(99) == :a\n"
          rechecks = replay(dir, [{ "a.rb" => v99_a, "m.rb" => "v(1)\n" }, { "big.rb" => big }, { "a.rb" => v99_z }])
          expect(basenames(rechecks.last.affected)).to include("big.rb")
        end
      end

      it "replaces the keys when every reader was re-analysed, and starts a summary with the first reader" do
        Dir.mktmpdir do |dir|
          session = session_for(configuration(dir))
          keys = []
          rechecks = replay(dir, [{ "a.rb" => v5_a },
                                  { "b.rb" => "puts 'hit' if v(2) == :a\n" },
                                  { "b.rb" => "puts 'hit' if v(5) == :a\n" },
                                  { "a.rb" => "def v(k) = k == 5 ? :a : (:b)\n" }],
                            session: session) { |s| keys << key_args(summary_of(s, dir) || { keys: [] }) }
          expect(keys).to eq([[["2"]], [["5"]], [["5"]]])
          expect(basenames(rechecks.last.affected)).to eq(["a.rb"])
        end
      end

      it "still skips every reader, edit after edit, when no return moves and the readers are unchanged" do
        Dir.mktmpdir do |dir|
          session = session_for(configuration(dir))
          rechecks = replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => "puts 'hit' if v(5) == :a\n" },
                                  { "a.rb" => "def v(k) = k == 5 ? :a : (:b)\n" },
                                  { "a.rb" => "def v(k) = k == 5 ? (:a) : (:b)\n" },
                                  { "a.rb" => "def v(k) = (k == 5) ? (:a) : (:b)\n" }], session: session)
          expect(rechecks.map { |recheck| basenames(recheck.affected) }).to all(eq(["a.rb"]))
          expect(key_args(summary_of(session, dir))).to contain_exactly(["1"], ["5"])
        end
      end

      it "re-analyses nothing on two rechecks with no edit, and leaves the summaries as they were" do
        Dir.mktmpdir do |dir|
          session = session_for(configuration(dir))
          tree = { "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => "puts 'hit' if v(5) == :a\n" }
          summaries = nil
          rechecks = replay(dir, [tree, {}, {}], session: session) do |s|
            summaries ||= s.instance_variable_get(:@return_summaries).dup
            expect(s.instance_variable_get(:@return_summaries)).to eq(summaries)
          end
          expect(rechecks.map(&:affected)).to all(be_empty)
          expect(summaries).not_to be_empty
        end
      end

      # A call whose result the return memo refused to store (ADR-84 WD3) still handed that result to its caller,
      # so the stored entries are not every key the def was observed under. Here `burn(30)`'s unroll leaves
      # `dig(6)` too little fuel, the memo refuses that degraded result, and the later top-level `dig(6)` stores a
      # full one (return_memo_taint_spec.rb's shape). No end-to-end stale answer was built from this: it pins the
      # summary's absence, which is what keeps the readers.
      it "records no summary for a def one of whose calls the return memo refused to store" do
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "a.rb"), <<~RUBY)
            class R
              def dig(n)
                return 0 if n.zero?

                dig(n - 1)
              end

              def burn(n)
                return dig(n + 6) if n.zero?

                burn(n - 1)
              end
            end
          RUBY
          File.write(File.join(dir, "m.rb"), "R.new.burn(30)\nR.new.dig(6)\n")
          session = session_for(configuration(dir))
          guarded_baseline(session)

          expect(summary_of(session, dir, "R#burn")).not_to be_nil
          expect(summary_of(session, dir, "R#dig")).to be_nil
        end
      end

      # Pool mode harvests no summary (the workers type the calls in memos this process never sees), so the gate
      # stays inert there: a pooled session records none, whatever the shape.
      it "matches a cold run for each shape in pool mode, and records no summary" do
        grow = [{ "a.rb" => v5_a, "m.rb" => "v(1)\n" }, { "b.rb" => "puts 'hit' if v(5) == :a\n" }, { "a.rb" => v5_z }]
        shrink = [{ "a.rb" => v5_a, "m.rb" => "v(1)\n", "b.rb" => "puts 'hit' if v(5) == :a\n" },
                  { "a.rb" => "def v(k) = k == 5 ? :a : (:b)\n", "m.rb" => "v(1)\n\n" }, { "a.rb" => v5_z }]
        [grow, shrink].each do |steps|
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, steps, workers: 2) { |s| expect(summary_of(s, dir)).to be_nil }
            expect(basenames(rechecks.last.affected)).to include("b.rb")
          end
        end
      end

      # A def with no stored summary and a dependent this run did not analyse stays without one: the run's keys are
      # not that dependent's. A pooled baseline stores nothing, so the added reader's key alone would let an edit
      # that moves the return only at `m.rb`'s key skip `m.rb`.
      it "starts no summary from a run that analysed only some readers of a def that had none" do
        Dir.mktmpdir do |dir|
          session = described_class.new(configuration: configuration(dir), environment: shared_environment, workers: 2)
          summaries = []
          rechecks = replay(dir, [{ "a.rb" => "def v(k) = k == 1 ? :a : :b\n", "m.rb" => "puts 'hit' if v(1) == :a\n" },
                                  { "b.rb" => "v(5)\n" },
                                  { "a.rb" => "def v(k) = k == 1 ? :z : :b\n" }],
                            session: session, recheck_workers: 0) { |s| summaries << summary_of(s, dir) }
          expect(summaries.first).to be_nil
          expect(basenames(rechecks.last.affected)).to include("m.rb")
        end
      end

      # Two memo entries can share `[receiver, args]` and differ in the `:self` grant or the yield frame, so a kept
      # row is dropped only for a fresh row with the same key AND return. Kept beside a fresh row whose return
      # differs, it leaves a pair no re-evaluation satisfies, and the gate keeps the dependents. A unit row: no
      # project was built in which the two polarities reach different readers.
      it "keeps a kept row beside a fresh row with the same key and another return" do
        session = session_for(configuration(Dir.tmpdir))
        kept = { keys: [[:recv, [1]], [:recv, [2]]], returns: [":a", ":b"], effects: [] }
        fresh = { keys: [[:recv, [1]], [:recv, [2]]], returns: [":a", "Dynamic[top]"], effects: [0],
                  guard_constants: ["X"] }

        expect(session.send(:merged_return_summary, kept, fresh))
          .to eq(keys: [[:recv, [1]], [:recv, [2]], [:recv, [2]]], returns: [":a", "Dynamic[top]", ":b"], effects: [0],
                 guard_constants: ["X"])
      end

      it "holds the stored summaries to the total cap" do
        stub_const("Rigor::Analysis::Runner::RETURN_SUMMARY_TOTAL_CAP", 2)
        session = session_for(configuration(Dir.tmpdir))

        expect(session.send(:capped_return_summaries, { a: 1, b: 2, c: 3 })).to eq(a: 1, b: 2)
        expect(session.send(:capped_return_summaries, { a: 1, b: 2 })).to eq(a: 1, b: 2)
      end

      # A sequential baseline's summary must not outlive a pooled recheck that analysed one of the def's readers:
      # that run observed a key this process cannot list.
      it "drops a summary when a pooled recheck analyses a reader of its def" do
        Dir.mktmpdir do |dir|
          session = session_for(configuration(dir))
          rechecks = replay(dir, [{ "a.rb" => v5_a, "m.rb" => "v(1)\n" },
                                  { "b.rb" => "puts 'hit' if v(5) == :a\n" },
                                  { "a.rb" => v5_z }], session: session, recheck_workers: 2)
          expect(basenames(rechecks.last.affected)).to include("b.rb")
        end
      end

      # Issue #3180 — a reader the gate skips still reaches whatever the edited def reaches now: a callee it did
      # not call before, or one it calls under another key. The gate's probe evaluated the def at every stored
      # key, so what it read and observed is folded into the skipped readers' edges and the callees' summaries.
      # `r.rb` reads `A.v` only through `w`; each row passes the gate on an edit of the middle def, then edits what
      # the middle def reaches now.
      describe "a reader that reaches a def through another def the gate passed" do
        def a_v = "class A; def self.v(k) = k == 5 ? k + 1 : k + 2; end\n"
        def a_v_moved_at5 = "class A; def self.v(k) = k == 5 ? k + 7 : k + 2; end\n"
        def b_u = "class B; def self.u(k) = k + 5; end\n"
        def w_plain = "def w(k) = A.v(k)\n"
        def w_new_key = "def w(k) = A.v(k + 4) == 6 ? A.v(k) : 0\n"
        def w_new_callee = "def w(k) = B.u(k) == 6 ? A.v(k) : 0\n"
        def reader = "puts 'hit' if w(1) == 3\n"
        def tree = { "a.rb" => a_v, "b.rb" => b_u, "c.rb" => w_plain, "r.rb" => reader }
        def b_u_moved = { "b.rb" => "class B; def self.u(k) = k + 6; end\n" }

        def falsey?(recheck) = recheck.diagnostics.map(&:message).any?(/always falsey/)

        def summary_in(session, dir, name, symbol)
          session.instance_variable_get(:@return_summaries)[[File.join(dir, name), symbol]]
        end

        it "re-checks the reader when the callee moves at a key the middle def's edit introduced" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => w_new_key }, { "a.rb" => a_v_moved_at5 }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"]) # the gate passed
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(falsey?(rechecks.last)).to be(true)
          end
        end

        it "re-checks the reader when a callee the middle def's edit introduced moves" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            keys = []
            rechecks = replay(dir, [tree, { "c.rb" => w_new_callee }, b_u_moved],
                              session: session) { |s| keys << key_args(summary_in(s, dir, "b.rb", "B.u")) }
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            # `B.u` had no reader, so its summary starts here: `c.rb`'s own key and the one `r.rb` reaches it under.
            expect(keys.first).to contain_exactly(["Dynamic[top]"], ["1"])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(falsey?(rechecks.last)).to be(true)
          end
        end

        it "re-checks the reader when the file of a callee the middle def's edit introduced is deleted" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => w_new_callee }, { "b.rb" => nil }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
          end
        end

        def edges_of(session, dir, name, table = :@symbol_sources)
          held = session.instance_variable_get(table)[File.join(dir, name)] || []
          basenames(held.respond_to?(:keys) ? held.keys : held)
        end

        # State rows: the edge tables themselves, where no later edit tells the difference.
        it "keeps a skipped reader's file-level sources the union of its finer edges" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            replay(dir, [tree, { "c.rb" => w_new_callee }], session: session)
            expect(edges_of(session, dir, "r.rb")).to contain_exactly("a.rb", "b.rb", "c.rb")
            expect(edges_of(session, dir, "r.rb", :@sources)).to contain_exactly("a.rb", "b.rb", "c.rb")
          end
        end

        it "gives a skipped reader no edge to its own file when the middle def comes to call a def of it" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            rechecks = replay(dir, [tree.merge("r.rb" => "class R; def self.h(k) = k + 5; end\n#{reader}"),
                                    { "c.rb" => "def w(k) = R.h(k) == 6 ? A.v(k) : 0\n" }], session: session)
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(edges_of(session, dir, "r.rb")).to contain_exactly("a.rb", "c.rb")
            expect(edges_of(session, dir, "r.rb", :@sources)).to contain_exactly("a.rb", "c.rb")
          end
        end

        # `m.rb` reaches `w` under a key whose evaluation never calls `B.u`, and is re-analysed for its own edit:
        # its edges are the ones its analysis recorded. `n.rb`, skipped, gets the probe's.
        it "leaves a reader the recheck analysed with the edges its own analysis recorded" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            readers = { "r.rb" => "w(2)\n", "m.rb" => "w(1)\n" }
            rechecks = replay(dir, [tree.merge(readers),
                                    { "c.rb" => "def w(k) = k == 2 ? B.u(k) - 3 : A.v(k)\n", "m.rb" => "w(1)\n\n" }],
                              session: session)
            expect(basenames(rechecks.first.affected)).to eq(%w[c.rb m.rb])
            expect(edges_of(session, dir, "r.rb")).to include("b.rb")
            expect(edges_of(session, dir, "m.rb")).not_to include("b.rb")
          end
        end

        # A recheck that passed the gate and then re-baselined never absorbed what the probe observed. The next
        # recheck starts without it: here it is planted, and a recheck with no edit folds nothing into `r.rb`.
        it "drops the probe's observations of a recheck that did not absorb them" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            replay(dir, [tree], session: session)
            stray = Rigor::Analysis::DependencyRecorder::Record.new(
              consumer: "", sources: Set[File.join(dir, "b.rb")], missing: Set.new,
              symbol_sources: { File.join(dir, "b.rb") => Set["B.u"] }, ancestry_sources: Set.new
            )
            reads = { [File.join(dir, "c.rb"), "<toplevel>#w"] => stray }
            observations = described_class.const_get(:GateObservations).new(reads: reads, summaries: nil,
                                                                            plugin_reads: {})
            session.instance_variable_set(:@gate_observations, observations)

            guarded_recheck(session)
            expect(edges_of(session, dir, "r.rb")).to contain_exactly("a.rb", "c.rb")
          end
        end

        # The probe lists no key for a def it observed under more than the per-def cap, so the def has no summary.
        it "drops a callee's summary when the middle def's edit observes it under keys the probe cannot list" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            many = "def w(k) = (#{(10..18).map { |i| "A.v(k + #{i})" }.join('; ')}; A.v(k))\n"
            summaries = []
            rechecks = replay(dir, [tree, { "c.rb" => many },
                                    { "a.rb" => "class A; def self.v(k) = k == 15 ? k + 1 : k + 2; end\n" }],
                              session: session) { |s| summaries << summary_in(s, dir, "a.rb", "A.v") }
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(summaries.first).to be_nil
            expect(basenames(rechecks.last.affected)).to include("r.rb")
          end
        end

        # `t` fails the gate in the recheck that passes `w`, and every reader of `t` is re-analysed: its keys are
        # this run's, and the probe's evaluation of `t` at the key it had stored adds nothing to them.
        it "leaves the keys of a def the gate did not pass to the run that re-analysed its readers" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            keys = []
            rechecks = replay(dir, [tree.merge("t.rb" => v5_a.sub("v", "t"), "m.rb" => "puts 'hit' if t(5) == :a\n"),
                                    { "c.rb" => "def w(k) = (A.v(k))\n", "t.rb" => v5_z.sub("v", "t"),
                                      "m.rb" => "puts 'hit' if t(2) == :a\n" }],
                              session: session) { |s| keys << key_args(summary_in(s, dir, "t.rb", "<toplevel>#t")) }
            expect(basenames(rechecks.first.affected)).to eq(%w[c.rb m.rb t.rb]) # `w` passed
            expect(keys).to eq([[["2"]]])
          end
        end

        # The introduced callee sits in the edited def's own file: the probe's reads are not filtered as that
        # file's self-reads, since they are filed for other files' readers.
        it "re-checks the reader when the introduced callee is a def of the middle def's own file" do
          Dir.mktmpdir do |dir|
            h = "class H; def self.h(k) = k + 5; end\n"
            rechecks = replay(dir, [tree.merge("c.rb" => "#{h}#{w_plain}"),
                                    { "c.rb" => "#{h}def w(k) = H.h(k) == 6 ? A.v(k) : 0\n" },
                                    { "c.rb" => "#{h.sub('+ 5', '+ 6')}def w(k) = H.h(k) == 6 ? A.v(k) : 0\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(falsey?(rechecks.last)).to be(true)
          end
        end

        it "re-checks the reader when a class the middle def's edit names first appears" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree.merge("a.rb" => "class A; def self.v(k) = k.nope; end\n"),
                                    { "c.rb" => "def w(k) = Zed.z(k)\n" },
                                    { "z.rb" => "class Zed; def self.z(k) = 3; end\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(rechecks.last.diagnostics.map(&:message)).to include(a_string_matching(/always truthy/))
          end
        end

        it "re-checks the reader when the ancestry of a class the middle def's edit introduced moves" do
          Dir.mktmpdir do |dir|
            classes = { "p.rb" => "class P; def v(k) = k + 2; end\n", "q.rb" => "class Q; def v(k) = k + 9; end\n",
                        "s.rb" => "class S < P; end\n" }
            rechecks = replay(dir, [tree.merge(classes), { "c.rb" => "def w(k) = S.new.v(k)\n" },
                                    { "s.rb" => "class S < Q; end\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(falsey?(rechecks.last)).to be(true)
          end
        end

        it "follows the middle def through two gate-passing edits" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => w_new_callee }, { "c.rb" => w_new_key },
                                    { "a.rb" => a_v_moved_at5 }])
            expect(rechecks.first(2).map { |recheck| basenames(recheck.affected) }).to all(eq(["c.rb"]))
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(falsey?(rechecks.last)).to be(true)
          end
        end

        it "answers as a cold run does once the middle def stops calling the callee" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => "def w(k) = B.u(k) - 3\n" }, { "a.rb" => a_v_moved_at5 },
                                    { "a.rb" => "class A; def self.v(k) = k == 5 ? k + 7 : k + 9; end\n" },
                                    b_u_moved])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(rechecks.map { |recheck| falsey?(recheck) }).to eq([false, false, false, true])
          end
        end

        it "still skips the reader for a return-preserving edit that calls the same defs under the same keys" do
          Dir.mktmpdir do |dir|
            session = session_for(configuration(dir))
            summaries = []
            rechecks = replay(dir, [tree, { "c.rb" => "def w(k) = (A.v(k))\n" },
                                    { "c.rb" => "def w(k) = ((A.v(k)))\n" },
                                    { "a.rb" => "class A; def self.v(k) = k == 5 ? k + 1 : (k + 2); end\n" }],
                              session: session) { |s| summaries << summary_of(s, dir, "A.v") }
            expect(rechecks.first(2).map { |recheck| basenames(recheck.affected) }).to all(eq(["c.rb"]))
            expect(basenames(rechecks.last.affected)).to eq(["a.rb"])
            expect(summaries.map { |summary| key_args(summary) }.uniq.size).to eq(1)
          end
        end

        it "reaches a callee two defs away, whichever of the two the gate passed" do
          x = "class X; def self.x(k) = A.v(k); end\n"
          far = tree.merge("x.rb" => x, "c.rb" => "def w(k) = X.x(k)\n")
          [{ "x.rb" => "class X; def self.x(k) = A.v(k + 4) == 6 ? A.v(k) : A.v(k + 4); end\n" },
           { "c.rb" => "def w(k) = X.x(k + 4) == 6 ? X.x(k) : 0\n" }].each do |edit|
            Dir.mktmpdir do |dir|
              rechecks = replay(dir, [far, edit, { "a.rb" => a_v_moved_at5 }])
              expect(basenames(rechecks.first.affected)).to eq(edit.keys) # the gate passed
              expect(basenames(rechecks.last.affected)).to include("r.rb")
              expect(falsey?(rechecks.last)).to be(true)
            end
          end
        end

        it "matches a cold run for both shapes in pool mode, where no gate passes" do
          [[{ "c.rb" => w_new_key }, { "a.rb" => a_v_moved_at5 }],
           [{ "c.rb" => w_new_callee }, b_u_moved]].each do |edits|
            Dir.mktmpdir do |dir|
              rechecks = replay(dir, [tree, *edits], workers: 2)
              expect(basenames(rechecks.first.affected)).to include("r.rb")
              expect(falsey?(rechecks.last)).to be(true)
            end
          end
        end

        # A pooled recheck harvests no summary, yet it can pass the gate on the summaries a sequential run stored.
        # The reader it skips needs the probe's edges all the same: with no summary left for `B.u`, they alone
        # bring `r.rb` into the next edit's closure.
        it "gives a reader skipped by a pooled recheck the edges the probe recorded" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => w_new_callee }, b_u_moved],
                              session: session_for(configuration(dir)), recheck_workers: 2)
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(falsey?(rechecks.last)).to be(true)
          end
        end
      end

      # Issue #3186 — `flow.always-truthy-condition` withholds on `C.w(1) == 3` once `w`'s body reads a constant
      # another file published (`PublishedConstantGuard`'s one hop), whatever `w` returns. An edit that keeps every
      # return but adds or drops such a read moves the reader's answer, so the gate must keep the reader.
      describe "a return-preserving edit that changes the published constants the def reads" do
        def a_v = "class A; def self.v(k) = k == 5 ? k + 1 : k + 2; end\n"
        def reader = "puts 'hit' if C.w(1) == 3\n"
        def w_plain = "class C; def self.w(k) = A.v(k); end\n"
        def w_cross = "class C; def self.w(k) = B::X == 6 ? A.v(k) : 0; end\n"
        def c_x = "class C; X = 6; def self.w(k) = A.v(k); end\n"
        def w_lexical = "class C; X = 6; def self.w(k) = X == 6 ? A.v(k) : 0; end\n"
        def tree = { "a.rb" => a_v, "b.rb" => "class B; X = 6; end\n", "c.rb" => w_plain, "r.rb" => reader }

        def truthy?(recheck)
          recheck.diagnostics.any? { |d| File.basename(d.path) == "r.rb" && d.message.include?("always truthy") }
        end

        it "re-checks the reader when the edit starts reading another file's constant" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => w_cross }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        it "re-checks the reader when the edit starts reading a constant of the def's own class" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree.merge("c.rb" => c_x), { "c.rb" => w_lexical }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        it "re-checks the reader when the edit stops reading the constant" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree.merge("c.rb" => w_cross), { "c.rb" => w_plain }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(true)
          end
        end

        # A pooled recheck passes the gate on the summaries a sequential run stored, so it compares them too.
        it "re-checks the reader in a pooled recheck over a sequential baseline" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => w_cross }],
                              session: session_for(configuration(dir)), recheck_workers: 2)
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        # The control: an edit that keeps the published read and adds a callee, whose class name no file writes as
        # a constant, still passes the gate.
        it "still skips the reader when the edit keeps the published read and adds a callee" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree.merge("c.rb" => w_cross, "d.rb" => "class D; def self.d(k) = k; end\n"),
                                    { "c.rb" => "class C; def self.w(k) = B::X == 6 ? A.v(D.d(k)) : 0; end\n" }])
            expect(basenames(rechecks.last.affected)).to eq(["c.rb"])
            expect(truthy?(rechecks.last)).to be(false)
          end
        end
      end

      # Issue #3437 — the hop matches a reader's own constant by the names the body's reference resolves to, and a
      # leading `::` names the top level alone. Rooting the read keeps every return (the top-level `X` has the value
      # of the reader's own `N::X`) and moves the constant from the reader's file to another one, so the reader stops
      # firing. The gate's list keeps the `::`, or the two spellings would compare equal and skip the reader.
      describe "a return-preserving edit that roots a constant the def reads" do
        def c_file(read) = "module N; class C; def self.w(k) = #{read} == 6 ? A.v(k) : A.v(k); end; end\n"
        def reader = "module N; X = 6; end\nputs 'hit' if N::C.w(1) == 3\n"

        def tree
          { "a.rb" => "class A; def self.v(k) = k == 5 ? k + 1 : k + 2; end\n", "t.rb" => "X = 6\n",
            "c.rb" => c_file("X"), "r.rb" => reader }
        end

        def truthy?(recheck)
          recheck.diagnostics.any? { |d| File.basename(d.path) == "r.rb" && d.message.include?("always truthy") }
        end

        it "re-checks the reader when the edit adds the leading `::`" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree, { "c.rb" => c_file("::X") }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        it "re-checks the reader when the edit drops the leading `::`" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree.merge("c.rb" => c_file("::X")), { "c.rb" => c_file("X") }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(true)
          end
        end
      end

      # Issue #3199 — the one hop also withholds on a constant the callee's body only probes (`defined?(B::X)`),
      # which no typing step reads, so `Scope#published_constant?` records the `constant:` edge itself. A change to
      # `B::X`'s publication alone (`c.rb` and `r.rb` untouched) must then re-check the reader; `replay` holds every
      # recheck equal to a cold run.
      describe "a callee that only probes another file's constant" do
        def w_probe = "class C; def self.w(k); defined?(B::X); A.v(k); end; end\n"

        def tree(value)
          { "a.rb" => "class A; def self.v(k) = k == 5 ? k + 1 : k + 2; end\n",
            "b.rb" => "class B; X = #{value}; end\n", "c.rb" => w_probe,
            "r.rb" => "puts 'hit' if C.w(1) == 3\n" }
        end

        def truthy?(recheck)
          recheck.diagnostics.any? { |d| File.basename(d.path) == "r.rb" && d.message.include?("always truthy") }
        end

        it "re-checks the reader when the probed constant becomes published, with nothing published before" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree("rand(9)"), { "b.rb" => "class B; X = 6; end\n" }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        # Another file already publishes a constant, so the guard's empty-table shortcut is not what hides the edge.
        it "re-checks the reader when the probed constant becomes published beside another published one" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree("rand(9)").merge("d.rb" => "class D; Y = 1; end\n"),
                                    { "b.rb" => "class B; X = 6; end\n" }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        it "re-checks the reader when the probed constant stops being published" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree("6"), { "b.rb" => "class B; X = rand(9); end\n" }])
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(true)
          end
        end

        # A reader the ADR-89 WD2 gate skips is not re-analysed, so its guard never asks about a spelling the edited
        # callee newly probes. The gate compares only the spellings whose last segment some file writes, and no file
        # writes `X` yet, so the edit passes. The gate probe's edges give the skipped reader the `constant:` edge.
        def w_plain = "class C; def self.w(k); A.v(k); end; end\n"
        def unpublished = tree("6").except("b.rb").merge("c.rb" => w_plain)

        it "re-checks a reader the gate skipped when a constant its callee newly probes is published later" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [unpublished, { "c.rb" => w_probe }, { "b.rb" => "class B; X = 6; end\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"]) # the gate passed
            expect(basenames(rechecks.last.affected)).to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        it "re-checks such a reader beside an unrelated published constant" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [unpublished.merge("d.rb" => "class D; Y = 1; end\n"), { "c.rb" => w_probe },
                                    { "b.rb" => "class B; X = 6; end\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        it "re-checks such a reader when the newly probed constant is a bare top-level one" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [unpublished,
                                    { "c.rb" => "class C; def self.w(k); defined?(LIMIT); A.v(k); end; end\n" },
                                    { "l.rb" => "LIMIT = 6\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(truthy?(rechecks.last)).to be(false)
          end
        end

        # The precision control: the probe's edges reach the readers of the pair it passed, not every dependent of the
        # edited file, so `r.rb`, which reads only the untouched `w`, is not re-analysed when `B::X` is published.
        it "re-checks only the readers of the def that newly probes the constant" do
          two = "class C; def self.w(k); A.v(k); end; def self.w2(k); %sA.v(k); end; end\n"
          Dir.mktmpdir do |dir|
            base = unpublished.merge("c.rb" => format(two, ""), "r2.rb" => "puts 'hit' if C.w2(1) == 3\n")
            rechecks = replay(dir, [base,
                                    { "c.rb" => format(two, "defined?(B::X); ") },
                                    { "b.rb" => "class B; X = 6; end\n" }])
            expect(basenames(rechecks.first.affected)).to eq(["c.rb"])
            expect(basenames(rechecks.last.affected)).to include("r2.rb")
            expect(basenames(rechecks.last.affected)).not_to include("r.rb")
          end
        end

        # The control: an edit to `b.rb` that leaves `B::X`'s publication where it was re-checks no reader.
        it "still skips the reader when the edit leaves the probed constant's publication alone" do
          Dir.mktmpdir do |dir|
            rechecks = replay(dir, [tree("6"), { "b.rb" => "class B; X = 6; Z = rand(9); end\n" }])
            expect(basenames(rechecks.last.affected)).not_to include("r.rb")
            expect(truthy?(rechecks.last)).to be(false)
          end
        end
      end
    end

    it "propagates a return-visible body edit to symbol dependents (return moved at observed key)" do
      Dir.mktmpdir do |dir|
        user = File.join(dir, "user.rb")
        write_wd2_tree(dir, body: '"a-" + value')
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # The return literal moves ("a-…" → "b-…"), so the re-evaluation at the observed key mismatches and
        # WD2 keeps the symbol dependent.
        write_wd2_tree(dir, body: '"b-" + value')
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(user)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    # Issue #3536 — the gate compares a stored return with the re-evaluated one, and two unequal types must never
    # compare equal. Each row is an edit that moves the callee's return between two types `describe(:short)`
    # renders alike, read by a file whose answer depends on which of the two it is. The gate has to keep the reader:
    # skipping it serves the answer of the type the def no longer returns.
    describe "an edit between two return types that render alike (#3536)" do
      def write_callee(dir, body)
        File.write(File.join(dir, "callee.rb"), "class Callee\n  def self.make\n    #{body}\n  end\nend\n")
      end

      def reader_dump(diagnostics)
        diagnostics.select { |diagnostic| File.basename(diagnostic.path) == "user.rb" }.map(&:message)
                   .grep(/dump_type/)
      end

      {
        "a Struct class gaining keyword_init" => {
          before: "Struct.new(:x)", after: "Struct.new(:x, keyword_init: true)",
          reader: "Rigor.dump_type(Callee.make.new(1))\n    Callee.make.new(1).x.upcase",
          warm: "Dynamic[top]"
        },
        "a String constant changing encoding" => {
          before: '"\\xFF"', after: '"\\xFF".b',
          reader: "Rigor.dump_type(Callee.make.valid_encoding?)\n    Callee.make.valid_encoding? ? :ok : :bad",
          warm: "true"
        }
      }.each do |desc, row|
        it "re-checks the reader of #{desc}, as a full run answers" do
          Dir.mktmpdir do |dir|
            user = File.join(dir, "user.rb")
            File.write(user, "class User\n  def run\n    #{row[:reader]}\n  end\nend\n")
            write_callee(dir, row[:before])
            session = session_for(configuration(dir))
            before = reader_dump(guarded_baseline(session))

            write_callee(dir, row[:after])
            recheck = guarded_recheck(session)

            expect(recheck.affected).to include(user)
            expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
            # The positive control: the reader's answer is one the edit moves, to the type a cold run names.
            expect(reader_dump(recheck.diagnostics)).to contain_exactly(a_string_including(row[:warm]))
            expect(reader_dump(recheck.diagnostics)).not_to eq(before)
          end
        end
      end
    end

    # Issue #3536 — a return type with no exact key is stored as nil, and nil equals nothing. The edit is the
    # return-preserving refactor the gate passes in the first example above; with no key to compare, it cannot.
    it "keeps the reader when a return type has no exact key, even on a return-preserving refactor" do
      Dir.mktmpdir do |dir|
        user = File.join(dir, "user.rb")
        write_wd2_tree(dir, body: 'prefix = "tag-"; prefix + value')
        allow(Rigor::Cache::ValueDigest).to receive(:exact_digest)
          .and_raise(Rigor::Cache::ValueDigest::Uncanonicalisable, "no key")
        session = session_for(configuration(dir))
        guarded_baseline(session)
        expect(session.instance_variable_get(:@return_summaries).fetch([File.join(dir, "fmt.rb"), "Fmt.label"]))
          .to include(returns: [nil])

        write_wd2_tree(dir, body: 'pre = "tag-"; pre + value')
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(user)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "propagates a mutation-effect change (a param the callee starts mutating) to symbol dependents" do
      Dir.mktmpdir do |dir|
        # An eligible def that mutates its array argument's content, and a caller that reads the argument
        # after the call — its post-call type depends on the callee's arg-flooring effect.
        acc = File.join(dir, "acc.rb")
        File.write(acc, "class Acc\n  def self.fill(items)\n    items\n  end\nend\n")
        caller = File.join(dir, "caller.rb")
        # `Rigor.dump_type(1)` — see the `write_pair` comment above.
        File.write(caller, <<~RUBY)
          class Reader
            def run
              Rigor.dump_type(1)
              a = [1]
              Acc.fill(a)
              a.first
            end
          end
        RUBY
        session = session_for(configuration(dir))
        guarded_baseline(session)

        # The callee STARTS mutating its argument's content — a caller-visible arg-flooring effect change,
        # even though the return (`items`) is nominally unchanged. WD2's effect channel keeps the dependent.
        File.write(acc, "class Acc\n  def self.fill(items)\n    items << 2\n    items\n  end\nend\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(caller)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end

    it "keeps dependents for an INELIGIBLE def (ivar write) even when returns match" do
      Dir.mktmpdir do |dir|
        st = File.join(dir, "st.rb")
        # A def that writes an ivar is ineligible: a same-class caller could consume its definite-assignment,
        # a surface WD2 does not compare — so its dependents always re-check (the conservative direction).
        File.write(st, "class St\n  def self.tag(value)\n    @seen = value\n    \"t-\" + value\n  end\nend\n")
        user = File.join(dir, "user.rb")
        # `Rigor.dump_type(1)` — see the `write_pair` comment above.
        File.write(user, "class User\n  def show\n    Rigor.dump_type(1)\n    St.tag(\"x\")\n  end\nend\n")
        session = session_for(configuration(dir))
        guarded_baseline(session)
        # The summary IS harvested (harvest is unconditional); the GATE rejects it because the def is
        # ineligible (an ivar write), so the dependent is never dropped.
        expect(session.instance_variable_get(:@return_summaries)).to have_key([st, "St.tag"])

        # A same-line return-preserving refactor: WD2 must still keep the dependent (ineligible def).
        File.write(st, <<~RUBY)
          class St
            def self.tag(value)
              @seen = value
              prefix = "t-"; prefix + value
            end
          end
        RUBY
        recheck = guarded_recheck(session)

        expect(recheck.affected).to include(user)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  # ADR-67 WD6c lift — `parameter_inference:` composes with the incremental session. The collector pre-pass
  # is whole-project by design, so each recheck recomputes the seed table and diffs it against the
  # snapshot's copy: a changed entry re-checks the CALLEE file (whose own text never moved) and its symbol
  # dependents. `Rigor.dump_type` on the seeded parameter makes the seed byte-visible in the diagnostics —
  # the WD6b guard means a seed change never ADDS a negative diagnostic, so without it the full-run oracle
  # comparison would be vacuous.
  describe "parameter_inference composition (ADR-67 WD6c lift)" do
    def pi_configuration(dir)
      Rigor::Configuration.new("paths" => [dir], "parameter_inference" => true)
    end

    def pi_full_run(dir)
      runner = Rigor::Analysis::Runner.new(
        configuration: pi_configuration(dir), cache_store: nil, environment: shared_environment
      )
      guarded_run(runner).diagnostics
    end

    def pi_session(dir)
      described_class.new(configuration: pi_configuration(dir), environment: shared_environment)
    end

    def write_callee(dir)
      path = File.join(dir, "callee.rb")
      write_once(path, <<~RUBY)
        class Callee
          def run(x)
            Rigor.dump_type(x)
          end
        end
      RUBY
      path
    end

    def write_caller(dir, arg:, extra: nil)
      path = File.join(dir, "caller.rb")
      File.write(path, <<~RUBY)
        class Caller
          def go
            #{extra}
            Callee.new.run(#{arg})
          end
        end
      RUBY
      path
    end

    def dump_messages(diagnostics)
      diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
    end

    it "re-checks the callee when a caller's argument type changes (the callee's own text unchanged)" do
      Dir.mktmpdir do |dir|
        callee = write_callee(dir)
        caller_path = write_caller(dir, arg: "1")
        session = pi_session(dir)
        baseline = guarded_baseline(session)
        expect(dump_messages(baseline)).to eq(["dump_type: Integer"])

        write_caller(dir, arg: '"s"')
        recheck = guarded_recheck(session)

        # The file-digest tier sees only the caller; the param-table diff is what pulls the callee in.
        expect(recheck.changed).to eq(Set[caller_path])
        expect(recheck.affected).to include(callee)
        expect(dump_messages(recheck.diagnostics)).to eq(["dump_type: String"])
        expect(sorted(recheck.diagnostics)).to eq(sorted(pi_full_run(dir)))
      end
    end

    it "keeps the callee cached when a caller edit leaves the argument types unchanged" do
      Dir.mktmpdir do |dir|
        callee = write_callee(dir)
        caller_path = write_caller(dir, arg: "1")
        session = pi_session(dir)
        guarded_baseline(session)

        write_caller(dir, arg: "1", extra: "@noise = :extra")
        recheck = guarded_recheck(session)

        # Same seed table on both sides of the diff → no param invalidation; the callee is served from
        # cache. This is the precision half — the diff must not degrade every caller edit into a
        # whole-project re-check.
        expect(recheck.affected).to eq(Set[caller_path])
        expect(recheck.reused).to include(callee)
        expect(sorted(recheck.diagnostics)).to eq(sorted(pi_full_run(dir)))
      end
    end

    it "invalidates across the persisted snapshot (the diff runs against Marshal-restored types)" do
      Dir.mktmpdir do |dir|
        callee = write_callee(dir)
        write_caller(dir, arg: "1")
        config = pi_configuration(dir)
        fp = fingerprint(config, dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))

        cold_session = described_class.new(configuration: config, environment: shared_environment)
        _cold, warm_first = guarded_run_incremental(cold_session, snapshot: snapshot, fingerprint: fp)
        expect(warm_first).to be(false)

        write_caller(dir, arg: '"s"')
        session = described_class.new(configuration: config, environment: shared_environment)
        diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fp)

        expect(warm).to be(true)
        expect(dump_messages(diagnostics)).to eq(["dump_type: String"])
        expect(sorted(diagnostics)).to eq(sorted(pi_full_run(dir)))
        expect(session.analyzed_files).to include(callee)
      end
    end

    it "matches the full-run oracle on a no-edit warm recheck without re-collecting the table" do
      Dir.mktmpdir do |dir|
        write_callee(dir)
        write_caller(dir, arg: "1")
        session = pi_session(dir)
        guarded_baseline(session)
        oracle = sorted(pi_full_run(dir)) # computed BEFORE the mock — the oracle's own collect is legitimate

        # No file moved → the collector's inputs are unchanged, so the recheck must skip the whole-project
        # re-collect (the ADR-87 null-recheck fast path) and still serve the exact baseline result.
        allow(Rigor::Inference::ParameterInferenceCollector).to receive(:collect)
        recheck = guarded_recheck(session)

        expect(Rigor::Inference::ParameterInferenceCollector).not_to have_received(:collect)
        expect(recheck.affected).to be_empty
        expect(sorted(recheck.diagnostics)).to eq(oracle)
      end
    end
  end

  # Issue #1524 — the merged diagnostics come out in the order a full run of the same tree prints them, not
  # merely as the same set, so warm output is byte-identical to cold. A full run lists run-level rows before
  # the per-file stream (`pre-eval.file-not-found`) and after it (`rbs.coverage.synthesized-namespace`), and
  # the per-file stream in file order. Merging by concatenation put the re-analysed file first and every
  # reused file after the trailing run-level row. `b.rb` is the edited file, so a reused file sorts on each
  # side of it; the comparison is of the JSON rows, in order.
  describe "diagnostic order (#1524)" do
    after { Rigor::Plugin.unregister!("view-demo") }

    def ordered_fixture(dir, names: %w[a b c], plugins: [])
      FileUtils.mkdir_p(File.join(dir, "sig"))
      File.write(File.join(dir, "sig", "widget.rbs"), "class Acme::Widget\n  def size: () -> Integer\nend\n")
      names.each { |name| write_caller(dir, name) }
      # No lockfile discovery: this repository's own `Gemfile.lock` would add `rbs.coverage.missing-gem` rows
      # that depend on the checkout, not on the fixture.
      Rigor::Configuration.new(
        "paths" => [dir], "signature_paths" => [File.join(dir, "sig")],
        "pre_eval" => [File.join(dir, "missing_pre_eval.rb")], "bundler" => { "auto_detect" => false },
        "plugins" => plugins
      )
    end

    def write_caller(dir, name, tail: "")
      File.write(File.join(dir, "#{name}.rb"), "s = \"hi\"\ns.no_such_method_#{name}\n#{tail}")
    end

    def full_rows(config, plugin_requirer: nil)
      runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, plugin_requirer: plugin_requirer)
      guarded_run(runner).diagnostics.map(&:to_h)
    end

    def listing(rows)
      rows.map { |row| [File.basename(row["path"]), row["line"], row["rule"]] }
    end

    # What "the full run's order" is, pinned so the comparisons below cannot pass on a fixture that lost a
    # run-level row or a file.
    let(:full_order) do
      [[".rigor.yml", 1, "pre-eval.file-not-found"],
       ["a.rb", 2, "call.undefined-method"], ["b.rb", 2, "call.undefined-method"],
       ["c.rb", 2, "call.undefined-method"],
       [".rigor.yml", 1, "rbs.coverage.synthesized-namespace"]]
    end

    [0, 2].each do |workers|
      it "lists a recheck after an edit in the full run's order (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          config = ordered_fixture(dir)
          session = described_class.new(configuration: config, paths: [dir], cache_store: nil, workers: workers)
          guarded_baseline(session)

          write_caller(dir, "b", tail: "t = 1\n")
          recheck = guarded_recheck(session)
          expect(recheck.affected.map { |path| File.basename(path) }).to eq(["b.rb"])
          expect(recheck.reused.map { |path| File.basename(path) }).to contain_exactly("a.rb", "c.rb")

          full = full_rows(config)
          expect(listing(full)).to eq(full_order)
          expect(recheck.diagnostics.map(&:to_h)).to eq(full)
        end
      end
    end

    it "keeps the full run's order on a nothing-changed recheck and on a --verify-incremental partition" do
      Dir.mktmpdir do |dir|
        config = ordered_fixture(dir)
        session = described_class.new(configuration: config, paths: [dir], cache_store: nil)
        guarded_baseline(session)
        full = full_rows(config)
        expect(listing(full)).to eq(full_order)

        recheck = guarded_recheck(session)
        expect(recheck.affected).to be_empty
        expect(recheck.diagnostics.map(&:to_h)).to eq(full)

        subset = session.analyzed_files.select { |path| File.basename(path) == "b.rb" }
        expect(guarded_reanalyze_subset(session, subset).map(&:to_h)).to eq(full)
      end
    end

    # A re-analysed file that reports nothing marks no place in the stream, so the reused files on either side
    # of it are placed by the next re-analysed file that does report: `b.rb` goes quiet, `d.rb` keeps its row.
    it "places the reused files around a re-analysed file that reports nothing" do
      Dir.mktmpdir do |dir|
        config = ordered_fixture(dir, names: %w[a b c d])
        session = described_class.new(configuration: config, paths: [dir], cache_store: nil)
        guarded_baseline(session)

        File.write(File.join(dir, "b.rb"), "x = 1\n")
        write_caller(dir, "d", tail: "t = 1\n")
        recheck = guarded_recheck(session)
        expect(recheck.affected.map { |path| File.basename(path) }).to contain_exactly("b.rb", "d.rb")
        expect(recheck.reused.map { |path| File.basename(path) }).to contain_exactly("a.rb", "c.rb")

        full = full_rows(config)
        expect(listing(full)).to eq(
          [[".rigor.yml", 1, "pre-eval.file-not-found"],
           ["a.rb", 2, "call.undefined-method"], ["c.rb", 2, "call.undefined-method"],
           ["d.rb", 2, "call.undefined-method"],
           [".rigor.yml", 1, "rbs.coverage.synthesized-namespace"]]
        )
        expect(recheck.diagnostics.map(&:to_h)).to eq(full)
      end
    end

    # A template unit is analysed on every run and listed after the project's `.rb` files, so a reused file
    # that sorts after the edited one still goes before the unit's rows. The unit's path is not one of the
    # expanded files; only the run's own targets give it a place.
    it "places the reused files before a template unit's rows" do
      requirer = ->(_name) { Rigor::Plugin.register(RigorViewDemoPlugin) }
      Dir.mktmpdir do |dir|
        config = ordered_fixture(dir, plugins: ["rigor-view-demo"])
        FileUtils.mkdir_p(File.join(dir, "app", "views", "users"))
        File.write(File.join(dir, "app", "views", "users", "show.rbx"), "\"x\".upcasee\n")
        Dir.chdir(dir) do
          session = described_class.new(configuration: config, paths: [dir], cache_store: nil,
                                        plugin_requirer: requirer)
          guarded_baseline(session)

          write_caller(dir, "b", tail: "t = 1\n")
          recheck = guarded_recheck(session)
          expect(recheck.reused.map { |path| File.basename(path) }).to contain_exactly("a.rb", "c.rb")

          full = full_rows(config, plugin_requirer: requirer)
          expect(listing(full)).to eq(full_order[0..-2] + [["show.rbx", 1, "call.undefined-method"], full_order.last])
          expect(recheck.diagnostics.map(&:to_h)).to eq(full)
        end
      end
    end
  end

  # #788 rounds 5–6 — a narrowed run now builds its environment over the whole project (#793), so every
  # run-level row that is POSITIONED at a project file is regenerated for files the run did not analyse:
  # `source-rbs-annotation-not-honoured` at the annotated source. The per-file cache must therefore hold only
  # what per-file analysis produced (`Runner#per_file_diagnostics`), or a recheck serves the cached copy beside
  # the fresh one and `--verify-incremental` goes red. The fixtures use the bundled rbs-inline plugin, the
  # shipping ADR-93 shape.
  describe "run-level rows positioned at project files across incremental paths (#788)" do
    rbs_inline_lib = File.expand_path("../../../plugins/rigor-rbs-inline/lib", __dir__)
    $LOAD_PATH.unshift(rbs_inline_lib) unless $LOAD_PATH.include?(rbs_inline_lib)
    require "rigor-rbs-inline"

    after { Rigor::Plugin.unregister! }

    def requirer = ->(_name) { Rigor::Plugin.register(Rigor::Plugin::RbsInline) }

    # `# @rbs module-self:` is the spelling the `rbs-inline` gem does not honour; the built-in reader, the default since
    # ADR-141, reads it. The row under test is the gem reader's.
    def inline_config(dir)
      Rigor::Configuration.new(
        "paths" => [dir],
        "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
                        "config" => { "require_magic_comment" => false, "reader" => "rbs-inline" } }]
      )
    end

    def inline_session(config, dir, cache_store: nil)
      described_class.new(configuration: config, paths: [dir], cache_store: cache_store, plugin_requirer: requirer)
    end

    def rows(diagnostics, rule)
      diagnostics.select { |d| d.qualified_rule == rule }.map { |d| [File.basename(d.path), d.line] }
    end

    # `# @rbs module-self:` is an annotation rbs-inline synthesizes RBS for but Rigor does not honour, so
    # the synthesis reporter records one `source-rbs-annotation-not-honoured` at b_provider.rb — a run-level
    # row at a project file. A subset run over a_consumer.rb alone must report it exactly once, and match
    # the full-run oracle.
    it "keeps one source-rbs-annotation-not-honoured on a subset run and a recheck, matching the full run" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a_consumer.rb"), "x = 1\n")
        File.write(File.join(dir, "b_provider.rb"), <<~RUBY)
          # rbs_inline: enabled
          # @rbs module-self: Comparable
          module Sortable
            # @rbs () -> Integer
            def rank = 1
          end
        RUBY
        config = inline_config(dir)
        rule = "source-rbs-annotation-not-honoured"

        session = inline_session(config, dir)
        expect(rows(guarded_baseline(session), rule)).to eq([["b_provider.rb", 1]])

        subset = session.analyzed_files.select { |p| File.basename(p) == "a_consumer.rb" }
        merged = guarded_reanalyze_subset(session, subset)
        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil,
                                                       plugin_requirer: requirer)).diagnostics
        expect(rows(merged, rule)).to eq([["b_provider.rb", 1]])
        expect(rows(full, rule)).to eq([["b_provider.rb", 1]])

        File.write(File.join(dir, "a_consumer.rb"), "x = 2\n")
        expect(rows(guarded_recheck(session).diagnostics, rule)).to eq([["b_provider.rb", 1]])
      end
    end

    def stamped(diagnostics)
      diagnostics.reject { |d| d.rule.to_s.start_with?("rbs.coverage") }
                 .map { |d| [File.basename(d.path), d.line, d.rule, d.severity] }.sort
    end

    # Round 7 (Opus review, P1) — the per-file cache serves reused files WITHOUT re-stamping, so what it holds
    # must already be the severity-resolved stream. Caching the raw `analyze_files` return resurrected a rule
    # the profile resolves to `:off` on every reused file — on the DEFAULT configuration, where the balanced
    # profile ships `static.value-use.void` off (ADR-100) — and served the authored `:error` where an
    # override re-stamps `call.undefined-method` to `:warning`. Baseline, recheck and the full run must agree
    # row for row, severity included; `b.rb` is the reused file on the recheck.
    it "serves reused files severity-resolved: an :off rule stays off and an override's severity holds" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "sig"))
        File.write(File.join(dir, "sig", "void_box.rbs"), "class VoidBox\n  def log: (String) -> void\nend\n")
        File.write(File.join(dir, "a.rb"), "x = 1\n")
        File.write(File.join(dir, "b.rb"), <<~RUBY)
          l = VoidBox.new
          assigned = l.log("assign")
          puts assigned
          s = "hi"
          s.no_such_method_at_all
        RUBY
        config = Rigor::Configuration.new(
          "paths" => [dir], "signature_paths" => [File.join(dir, "sig")],
          "severity_overrides" => { "call.undefined-method" => "warning" }
        )

        session = described_class.new(configuration: config, paths: [dir], cache_store: nil)
        baseline = stamped(guarded_baseline(session))
        expect(baseline).to eq([["b.rb", 5, "call.undefined-method", :warning]])

        File.write(File.join(dir, "a.rb"), "x = 2\n")
        recheck = guarded_recheck(session)
        expect(recheck.reused.map { |p| File.basename(p) }).to eq(["b.rb"])
        expect(stamped(recheck.diagnostics)).to eq(baseline)

        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics
        expect(stamped(full)).to eq(baseline)
      end
    end

    # The `--verify-incremental` shape of the same defect: a partition that reuses `b.rb` from the cache
    # served the `:off` row the full-run oracle never prints, and the gate went red on a correct tree.
    it "keeps a --verify-incremental partition equal to the full run under an :off override" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "x = 1\n")
        File.write(File.join(dir, "b.rb"), "s = \"hi\"\ns.no_such_method_at_all\n")
        config = Rigor::Configuration.new(
          "paths" => [dir], "severity_overrides" => { "call.undefined-method" => "off" }
        )
        session = described_class.new(configuration: config, paths: [dir], cache_store: nil)
        guarded_baseline(session)

        subset = session.analyzed_files.select { |p| File.basename(p) == "a.rb" }
        merged = stamped(guarded_reanalyze_subset(session, subset))
        full = stamped(guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics)

        expect(full).to be_empty
        expect(merged).to eq(full)
      end
    end

    # Round 9 (user's reviewer, P1) — the `.rigor.yml`-positioned project-signature rows have no per-file
    # producer at all, so on an empty closure the coordinator's empty branch is their ONLY source. It used to
    # snapshot just the carrier and the HKT outcome: on the shipping `--incremental` path a quarantined
    # `signature_paths:` file was reported cold and vanished on the warm run that changed nothing, and so did
    # a synthesized namespace. Cold, warm, a no-edit recheck and the full run must agree.
    # `data-contrast:` is a record key `rbs` rejects, so `broken.rbs` is quarantined; the qualified
    # declaration with no enclosing `module Acme` is the namespace the loader synthesizes; `DupDemo#read`
    # declared twice fails the definition build, and the `conforms-to` annotation is what DEMANDS that
    # build on a run whose only Ruby file never names the class — the conformance scan's demand, which the
    # empty path must read after the scan (round 11; the row went 1 → 0 warm under
    # `reject-unparseable-signatures`, where it is an `:error`).
    def project_signature_fixture(dir)
      FileUtils.mkdir_p(File.join(dir, "sig"))
      File.write(File.join(dir, "a.rb"), "x = 1\n")
      File.write(File.join(dir, "sig", "broken.rbs"), "class Broken\n  def h: () -> { data-contrast: Integer }\nend\n")
      File.write(File.join(dir, "sig", "widget.rbs"), "class Acme::Widget\n  def size: () -> Integer\nend\n")
      File.write(File.join(dir, "sig", "dup.rbs"), <<~RBS)
        interface _Reads
          def read: () -> String
        end

        %a{rigor:v1:conforms-to _Reads}
        class DupDemo
          def read: () -> String
        end
      RBS
      File.write(File.join(dir, "sig", "dup2.rbs"), "class DupDemo\n  def read: () -> String\nend\n")
      File.write(File.join(dir, "sig", "conform.rbs"), <<~RBS)
        interface _Probes
          def probe: () -> String
        end

        %a{rigor:v1:conforms-to _Probes}
        class NeedsProbe
        end
      RBS
      Rigor::Configuration.new("paths" => [dir], "signature_paths" => [File.join(dir, "sig")])
    end

    # `[quarantined-signature, synthesized-namespace, definition-build-failed]` counts.
    def project_signature_counts(diagnostics)
      %w[rbs.coverage.quarantined-signature rbs.coverage.synthesized-namespace
         rbs.coverage.definition-build-failed].map { |rule| diagnostics.count { |d| d.qualified_rule == rule } }
    end

    # Issue #799 — the unsatisfied `conforms-to` row is the one project-signature row positioned at a `.rbs`
    # LINE rather than at `.rigor.yml:1:1`, and it reads that line off an annotation the cached environment
    # hands back. So "the row survives" is not the whole contract: it has to survive at the same place.
    def conformance_position(diagnostics)
      row = diagnostics.find { |d| d.qualified_rule == "rbs_extended.unsatisfied-conformance" }
      row && [File.basename(row.path), row.line, row.column]
    end

    it "keeps the project-signature rows across a warm nothing-changed run and an empty-closure recheck" do
      Dir.mktmpdir do |dir|
        config = project_signature_fixture(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        fp = fingerprint(config, dir)
        # A fresh `Store` per call, because a warm run is a second PROCESS: `Store#fetch_or_compute`
        # memoises per instance, so a shared one would hand the second run the very environment object the
        # first one built and never exercise the Marshal round trip the rows below are about (#799).
        incremental = lambda do
          store = Rigor::Cache::Store.new(root: cache_root)
          guarded_run_incremental(described_class.new(configuration: config, paths: [dir], cache_store: store),
                                  snapshot: snapshot, fingerprint: fp)
        end

        cold, warm1 = incremental.call
        warm, warm2 = incremental.call
        expect([warm1, warm2]).to eq([false, true])
        expect([project_signature_counts(cold), project_signature_counts(warm)]).to eq([[1, 1, 1], [1, 1, 1]])

        session = described_class.new(configuration: config, paths: [dir], cache_store: nil)
        guarded_baseline(session)
        recheck = guarded_recheck(session).diagnostics
        expect(project_signature_counts(recheck)).to eq([1, 1, 1])

        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics
        expect(project_signature_counts(full)).to eq([1, 1, 1])

        # Issue #799: the annotation sits on line 5 of `conform.rbs`, and the warm run reads it out of the
        # Marshal-loaded environment. It used to come back as `1:1` there, which moved the row on a tree
        # nothing had changed and made `--verify-incremental` fail against the full run below.
        positions = [cold, warm, recheck, full].map { |rows| conformance_position(rows) }
        expect(positions).to eq([["conform.rbs", 5, 1]] * 4)
      end
    end
  end

  # Issue #784 — the `rbs.coverage.hkt-scan-failed` row is regenerated by every run from a demand the run
  # makes ITSELF, so it survives every incremental path even when the analysed closure contains no
  # `Klass.method` call: the per-file cache holds only `Runner#per_file_diagnostics`, so no run-level row is
  # ever served from it, and before the run demanded on its own behalf these three paths each lost the row
  # and turned a red project
  # green. Every session here is built the way `CheckCommand#run_incremental_check` builds it — with NO
  # `environment:` — because the first cut of the fix passed only under an injected environment the CLI
  # never supplies (the empty-closure recheck then had nothing to demand on). A side effect is that each
  # run builds its own Environment, so the raising scan never touches `shared_environment`.
  describe "the hkt-scan-failed row across the incremental paths (issue #784)" do
    before do
      allow(Rigor::Inference::HktRegistry).to receive(:scan_rbs_loader).and_raise(NameError, "simulated scan bug")
    end

    def hkt_rows(diagnostics)
      diagnostics.select { |d| d.rule == "rbs.coverage.hkt-scan-failed" }
    end

    # The CLI shape: no `environment:`, no `cache_store:`.
    def own_session(config, dir)
      described_class.new(configuration: config, paths: [dir])
    end

    # `app.rb` demands the registry (a Singleton-receiver call); `notes.rb` never does.
    def write_fixture(dir)
      File.write(File.join(dir, "app.rb"), "JSON.parse(\"{}\")\n")
      File.write(File.join(dir, "notes.rb"), "x = 1\n")
    end

    it "keeps the row on a warm run_incremental whose changed closure never demands the registry" do
      Dir.mktmpdir do |dir|
        write_fixture(dir)
        config = configuration(dir)
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(dir, ".cache"))
        fp = fingerprint(config, dir)

        d1, warm1 = guarded_run_incremental(own_session(config, dir), snapshot: snapshot, fingerprint: fp)
        expect(warm1).to be(false)
        expect(hkt_rows(d1).size).to eq(1)

        File.write(File.join(dir, "notes.rb"), "x = 2\n")
        d2, warm2 = guarded_run_incremental(own_session(config, dir), snapshot: snapshot, fingerprint: fp)
        expect(warm2).to be(true)
        expect(hkt_rows(d2).size).to eq(1)
      end
    end

    # The `--verify-incremental` shape: a fresh Runner over a partition that misses every demanding file
    # must still carry the row, and carry the SAME row the full-run oracle does.
    it "regenerates the row on a subset run whose files never demand the registry" do
      Dir.mktmpdir do |dir|
        write_fixture(dir)
        config = configuration(dir)
        subset = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil,
                                                         analyze_only: Set[File.join(dir, "notes.rb")]))
        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil))

        expect(hkt_rows(subset.diagnostics).size).to eq(1)
        expect(hkt_rows(full.diagnostics).size).to eq(1)
        expect(hkt_rows(subset.diagnostics).map(&:message)).to eq(hkt_rows(full.diagnostics).map(&:message))
      end
    end

    it "regenerates the row on an empty-closure recheck" do
      Dir.mktmpdir do |dir|
        write_fixture(dir)
        config = configuration(dir)
        session = own_session(config, dir)
        guarded_baseline(session)

        recheck = guarded_recheck(session)

        expect(recheck.affected).to be_empty
        expect(hkt_rows(recheck.diagnostics).size).to eq(1)
      end
    end
  end

  # Issue #795 — `Runner#envelope_rbs_loader` resolved its OWN environment (separate from the per-file
  # analysis one #793 fixed) over `target_files(expansion)`, the narrowed analyze set, rather than the
  # whole project. `effect.unknown-label` (and its envelope-pass siblings, `effect.envelope-exceeded` /
  # `effect.liskov-widened`) is positioned at the declaration — a project `.rb` line for an inline
  # rbs-inline annotation — the same shape `source-rbs-annotation-not-honoured` is in the describe block above.
  # But it is not a per-file cache duplication risk the way that row was: `IncrementalSession` caches only
  # `Runner#per_file_diagnostics` (#788 round 7), and the envelope pass's findings are produced by
  # `EffectEnvelopePass`, never by per-file analysis, so they were never in that cache to begin with. The
  # bug here is narrower and different in kind: a subset run's envelope walk saw a SMALLER RBS universe
  # than the full run's, so it could miss an envelope declared only in an excluded file entirely.
  # `provider.rb` carries the misspelled label and is never a member of the re-analyzed subset;
  # `consumer.rb` is the file the subset actually re-analyzes.
  describe "the effects-check envelope loader resolves over the whole project (#795)" do
    rbs_inline_lib = File.expand_path("../../../plugins/rigor-rbs-inline/lib", __dir__)
    $LOAD_PATH.unshift(rbs_inline_lib) unless $LOAD_PATH.include?(rbs_inline_lib)
    require "rigor-rbs-inline"

    after { Rigor::Plugin.unregister! }

    def requirer = ->(_name) { Rigor::Plugin.register(Rigor::Plugin::RbsInline) }

    # The own-line `# @rbs %a{…}` is the `rbs-inline` gem's grammar (ADR-141), so the gem reader is named.
    def envelope_config(dir)
      Rigor::Configuration.new(
        "paths" => [dir], "effects" => {},
        "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
                        "config" => { "require_magic_comment" => false, "reader" => "rbs-inline" } }]
      )
    end

    def write_envelope_fixture(dir)
      File.write(File.join(dir, "provider.rb"), <<~RUBY)
        # rbs_inline: enabled
        class Provider
          # @rbs %a{rigor:v1:effect io.bd}
          # @rbs return: Integer
          def n
            1
          end
        end
      RUBY
      File.write(File.join(dir, "consumer.rb"), "x = 1\n")
    end

    def unknown_label_rows(diagnostics)
      diagnostics.select { |d| d.rule == "effect.unknown-label" }.map { |d| [File.basename(d.path), d.line] }
    end

    it "keeps one effect.unknown-label on a --verify-incremental partition excluding the annotation's file" do
      Dir.mktmpdir do |dir|
        write_envelope_fixture(dir)
        config = envelope_config(dir)
        full = guarded_run(
          Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, plugin_requirer: requirer)
        ).diagnostics
        expect(unknown_label_rows(full)).to eq([["provider.rb", 3]])

        session = described_class.new(configuration: config, paths: [dir], plugin_requirer: requirer)
        guarded_baseline(session)
        subset = session.analyzed_files.select { |p| File.basename(p) == "consumer.rb" }
        merged = guarded_reanalyze_subset(session, subset)

        expect(unknown_label_rows(merged)).to eq(unknown_label_rows(full))
      end
    end

    it "keeps one effect.unknown-label on a recheck whose changed closure excludes the annotation's file" do
      Dir.mktmpdir do |dir|
        write_envelope_fixture(dir)
        config = envelope_config(dir)
        session = described_class.new(configuration: config, paths: [dir], plugin_requirer: requirer)
        baseline = guarded_baseline(session)
        expect(unknown_label_rows(baseline)).to eq([["provider.rb", 3]])

        File.write(File.join(dir, "consumer.rb"), "x = 2\n")
        recheck = guarded_recheck(session)

        expect(recheck.affected).not_to include(File.join(dir, "provider.rb"))
        expect(unknown_label_rows(recheck.diagnostics)).to eq(unknown_label_rows(baseline))
      end
    end
  end

  # Issues #796 / #794 — the two run-level rows a NARROWED run cannot re-derive from the files it analyses,
  # and the snapshot section that carries them from the full run that could. `definition-build-failed` is
  # produced by the ANALYSIS's own demand for a class's method surface, which an empty closure never makes
  # and which #696 forbids Rigor making on its behalf; `hkt-scan-failed` is produced by an environment that a
  # nothing-changed recheck otherwise builds for that one row alone. Both are fresh under the global
  # fingerprint, which already covers the whole signature set and configuration they are functions of.
  describe "the run-level rows the snapshot carries (#796, #794)" do
    # The inline examples below register `Plugin::RbsInline` by hand; clear the global registry on both
    # sides so neither a leftover registration nor this group's own reaches another example.
    before { Rigor::Plugin.unregister! }
    after { Rigor::Plugin.unregister! }

    # `DupDemo#read` is declared twice, so building the class's definition collapses; `app.rb` is the only
    # thing that DEMANDS that definition, which is exactly what makes the row invisible to a run whose
    # closure is empty. `notes.rb` demands nothing, so it is the partition member that excludes `app.rb`.
    def write_definition_failure_fixture(dir)
      FileUtils.mkdir_p(File.join(dir, "sig"))
      File.write(File.join(dir, "app.rb"), "DupDemo.new.read\n")
      File.write(File.join(dir, "notes.rb"), "x = 1\n")
      File.write(File.join(dir, "sig", "dup.rbs"), "class DupDemo\n  def read: () -> String\nend\n")
      File.write(File.join(dir, "sig", "dup2.rbs"), "class DupDemo\n  def read: () -> String\nend\n")
    end

    def definition_failure_config(dir)
      Rigor::Configuration.new("paths" => [dir], "signature_paths" => [File.join(dir, "sig")])
    end

    def definition_rows(diagnostics)
      diagnostics.select { |d| d.qualified_rule == "rbs.coverage.definition-build-failed" }.map(&:message)
    end

    def hkt_messages(diagnostics)
      diagnostics.select { |d| d.qualified_rule == "rbs.coverage.hkt-scan-failed" }.map(&:message)
    end

    # A fresh `Store` per call, because a warm run is a second PROCESS: `Store#fetch_or_compute` memoises per
    # instance, so a shared one would hand the second run the environment the first one built.
    def incremental_runner(config, dir, cache_root, snapshot, fingerprint)
      lambda do
        store = Rigor::Cache::Store.new(root: cache_root)
        guarded_run_incremental(described_class.new(configuration: config, paths: [dir], cache_store: store),
                                snapshot: snapshot, fingerprint: fingerprint)
      end
    end

    it "reports the cold run's definition-build-failed row on a warm nothing-changed run (#796)" do
      Dir.mktmpdir do |dir|
        write_definition_failure_fixture(dir)
        config = definition_failure_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))

        cold, cold_warm = run.call
        warm, warm_warm = run.call
        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics

        expect([cold_warm, warm_warm]).to eq([false, true])
        expect(definition_rows(cold).size).to eq(1)
        expect([definition_rows(warm), definition_rows(full)]).to eq([definition_rows(cold)] * 2)
      end
    end

    # Issue #1902 — a recheck records the classes ITS closure demanded before it unions in the replayed
    # set, so editing the file that demands `AlphaDup` used to list it ahead of `ZetaDup`, which the cold
    # run (analysing `a.rb` first) lists first. Same set, different text; the warm run must read as cold.
    it "lists the failed classes in the cold run's order on a warm run after an edit (#1902)" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "sig"))
        %w[ZetaDup AlphaDup].each do |name|
          File.write(File.join(dir, "sig", "#{name.downcase}.rbs"),
                     "class #{name}\n  def read: () -> String\n  def read: () -> String\nend\n")
        end
        File.write(File.join(dir, "a.rb"), "ZetaDup.new.read\n")
        File.write(File.join(dir, "b.rb"), "AlphaDup.new.read\n")
        config = definition_failure_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))

        cold, = run.call
        File.write(File.join(dir, "b.rb"), "AlphaDup.new.read\n# edited\n")
        edited, warm = run.call
        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics

        expect(warm).to be(true)
        expect(definition_rows(cold).first).to include("failed to build: AlphaDup, ZetaDup.")
        expect([definition_rows(edited), definition_rows(full)]).to eq([definition_rows(cold)] * 2)
      end
    end

    # Issue #1902 — `Berry`'s instance and singleton sides fail for different members, and `a.rb` demands
    # one while `b.rb` demands the other. A recheck after editing either file demands only that file's
    # side; the cold run, both rechecks, a `--no-cache` run and a two-worker pool must all name the same
    # first failure and files.
    def write_two_sided_fixture(dir)
      FileUtils.mkdir_p(File.join(dir, "sig"))
      File.write(File.join(dir, "sig", "berry.rbs"), <<~RBS)
        class Berry
          def self.s: () -> Integer
          def self.s: () -> Integer
          def i: () -> Integer
          def i: () -> Integer
        end
      RBS
      File.write(File.join(dir, "sig", "mango.rbs"),
                 "class Mango\n  def m: () -> Integer\n  def m: () -> Integer\nend\n")
      { "a.rb" => "Berry.new.i\n", "b.rb" => "Berry.s\n", "c.rb" => "Mango.new.m\n" }.each do |name, body|
        File.write(File.join(dir, name), body)
      end
    end

    def pooled_full_run(config, dir)
      store = Rigor::Cache::Store.new(root: File.join(dir, ".rigor", "pool-cache"))
      guarded_run(Rigor::Analysis::Runner.new(configuration: config, workers: 2, cache_store: store)).diagnostics
    end

    it "names the same failure for a two-sided class across cold, edited and pooled runs (#1902)" do
      Dir.mktmpdir do |dir|
        write_two_sided_fixture(dir)
        config = definition_failure_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))

        cold, = run.call
        rows = %w[b.rb a.rb].map do |edited|
          File.write(File.join(dir, edited), "# edited\n", mode: "a")
          diagnostics, warm = run.call
          expect(warm).to be(true)
          definition_rows(diagnostics)
        end
        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics

        expect(definition_rows(cold).first).to include("RBS::DuplicatedMethodDefinitionError on `::Berry#i`.")
        expect(rows + [definition_rows(full), definition_rows(pooled_full_run(config, dir))])
          .to eq([definition_rows(cold)] * 4)
      end
    end

    it "drops the row and rebuilds both rows once the duplicate declaration is gone (#796)" do
      Dir.mktmpdir do |dir|
        write_definition_failure_fixture(dir)
        config = definition_failure_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))
        run.call
        run.call

        # The must-still-fire arm: a moved signature set moves the fingerprint, so nothing is replayed and
        # the row is re-derived from an environment this run resolves for itself.
        File.delete(File.join(dir, "sig", "dup2.rbs"))
        allow(Rigor::Environment).to receive(:for_project).and_call_original
        fixed, warm = incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir)).call

        expect(warm).to be(false)
        expect(definition_rows(fixed)).to be_empty
        expect(Rigor::Environment).to have_received(:for_project).at_least(:once)
      end
    end

    it "agrees with the full-run oracle on a --verify-incremental partition that excludes the demand (#796)" do
      Dir.mktmpdir do |dir|
        write_definition_failure_fixture(dir)
        config = definition_failure_config(dir)
        session = described_class.new(configuration: config, paths: [dir], cache_store: nil)
        guarded_baseline(session)

        partition = guarded_reanalyze_subset(session, [File.join(dir, "notes.rb")])
        full = guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics

        expect(definition_rows(full).size).to eq(1)
        expect(definition_rows(partition)).to eq(definition_rows(full))
      end
    end

    # ADR-93 auto-wires `rigor-rbs-inline` from `Configuration.load` only, never from a bare
    # `Configuration.new`, so a unit-constructed configuration has to list it to reach the shape a real
    # project runs in — which is the whole point of the two examples below.
    def inline_config(dir)
      Rigor::Configuration.new(
        "paths" => [dir],
        "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
                        "config" => { "require_magic_comment" => false } }]
      )
    end

    # The suite calls `Rigor::Plugin.unregister!` pervasively while `require` is a once-per-process no-op, so
    # the default requirer would leave the registry empty for whichever example runs second and synthesize
    # nothing. Registering the class directly is the suite's standing answer (see
    # `spec/rigor/effects/envelope_rbs_inline_spec.rb`).
    def inline_requirer
      ->(_name) { Rigor::Plugin.register(Rigor::Plugin::RbsInline) }
    end

    # {#incremental_runner}'s sibling for an inline-annotated project: a fresh `Store` per call (a warm run
    # is a second PROCESS) plus the requirer above.
    def inline_incremental_runner(config, dir, cache_root, snapshot, fingerprint)
      lambda do
        store = Rigor::Cache::Store.new(root: cache_root)
        session = described_class.new(configuration: config, paths: [dir], cache_store: store,
                                      plugin_requirer: inline_requirer)
        guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
      end
    end

    def inline_full_run(config)
      runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil,
                                           plugin_requirer: inline_requirer)
      guarded_run(runner).diagnostics
    end

    # High 2 of the PR's adversarial review — `#reanalyze_subset` replays the rows off the SAME process's
    # fresh baseline, so a `--verify-incremental` partition verifies the union logic and nothing about the
    # PERSISTED snapshot. Only a second `Store` over the same snapshot directory can see a replayed row
    # outlive its cause, so the oracle below is cross-process by construction: two sessions, an edit to a
    # `.rb` file between them, and the `--no-cache` full run as the answer both must agree with.
    #
    # The duplicate is declared INLINE (ADR-93's auto-wired `rigor-rbs-inline` turns each `#:` into a
    # `virtual:` buffer), which is precisely the signature source the snapshot fingerprint cannot digest
    # without building an environment — so the edit that fixes the program moves no fingerprint and the
    # replay is what has to notice.
    it "agrees with the full-run oracle after a .rb edit removes an inline duplicate (#796)" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), <<~RUBY)
          class InlineDup
            #: () -> String
            def read
              "a"
            end
          end
          InlineDup.new.read
        RUBY
        b = File.join(dir, "b.rb")
        File.write(b, "class InlineDup\n  #: () -> String\n  def read\n    \"b\"\n  end\nend\n")
        config = inline_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = inline_incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))

        cold, = run.call
        expect(definition_rows(cold).size).to eq(1)

        File.write(b, "class InlineDup\n  def read\n    \"b\"\n  end\nend\n")
        fixed, warm = run.call
        full = inline_full_run(config)

        expect(warm).to be(true)
        expect(definition_rows(full)).to be_empty
        expect(definition_rows(fixed)).to eq(definition_rows(full))
      end
    end

    # The must-still-fire counterpart: the same cross-process shape in the other direction. A duplicate that
    # APPEARS in an edited `.rb` is derived by the run that analyses it, so nothing here depends on the drop
    # above being conservative.
    it "reports an inline duplicate introduced by a .rb edit between processes (#796)" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), <<~RUBY)
          class InlineDup
            #: () -> String
            def read
              "a"
            end
          end
          InlineDup.new.read
        RUBY
        b = File.join(dir, "b.rb")
        File.write(b, "class InlineDup\n  def read\n    \"b\"\n  end\nend\n")
        config = inline_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = inline_incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))

        cold, = run.call
        expect(definition_rows(cold)).to be_empty

        File.write(b, "class InlineDup\n  #: () -> String\n  def read\n    \"b\"\n  end\nend\n")
        broken, warm = run.call
        full = inline_full_run(config)

        expect(warm).to be(true)
        expect(definition_rows(full).size).to eq(1)
        expect(definition_rows(broken)).to eq(definition_rows(full))
      end
    end

    # Issue #1929 — `helper.rb` declares `Base < Missing` inline, so `Base` and its `sig/` subclass `Child`
    # both fail with a tuple naming `helper.rb`'s virtual buffer. Only `user.rb` demands `Child`. A recheck
    # after a comment edit to `helper.rb` analyses `helper.rb` alone, finds both replayed tuples stale, and
    # used to drop them; its own analysis re-demanded `Base` but not `Child`, so `Child` left the row.
    def write_missing_superclass_fixture(dir)
      FileUtils.mkdir_p(File.join(dir, "sig"))
      File.write(File.join(dir, "helper.rb"), "class Base < Missing\n  #: () -> Integer\n  def bar = 1\nend\n")
      File.write(File.join(dir, "sig", "child.rbs"), "class Child < Base\n  def foo: () -> Integer\nend\n")
      File.write(File.join(dir, "user.rb"), "Child.new.foo\n")
    end

    def inline_sig_config(dir)
      Rigor::Configuration.new(
        "paths" => [dir], "signature_paths" => [File.join(dir, "sig")],
        "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
                        "config" => { "require_magic_comment" => false } }]
      )
    end

    def inline_session(config, dir, cache_root, workers: 0)
      store = cache_root && Rigor::Cache::Store.new(root: cache_root)
      described_class.new(configuration: config, paths: [dir], cache_store: store, workers: workers,
                          plugin_requirer: inline_requirer)
    end

    [0, 2].each do |workers|
      it "keeps a still-failing class after editing the inline source its tuple names (#1929, workers: #{workers})" do
        Dir.mktmpdir do |dir|
          write_missing_superclass_fixture(dir)
          config = inline_sig_config(dir)
          cache_root = File.join(dir, ".rigor", "cache")
          snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
          run = lambda do
            guarded_run_incremental(inline_session(config, dir, cache_root, workers: workers),
                                    snapshot: snapshot, fingerprint: fingerprint(config, dir))
          end

          cold, = run.call
          File.write(File.join(dir, "helper.rb"), "# edited\n", mode: "a")
          edited, warm = run.call
          full = inline_full_run(config)

          expect(warm).to be(true)
          expect(definition_rows(cold).first).to include("failed to build: Base, Child.")
          expect([definition_rows(edited), definition_rows(full)]).to eq([definition_rows(cold)] * 2)
        end
      end
    end

    it "agrees with the full-run oracle on a --verify-incremental partition of the edited source (#1929)" do
      Dir.mktmpdir do |dir|
        write_missing_superclass_fixture(dir)
        config = inline_sig_config(dir)
        session = inline_session(config, dir, nil)
        guarded_baseline(session)

        partition = guarded_reanalyze_subset(session, [File.join(dir, "helper.rb")])
        full = inline_full_run(config)

        expect(definition_rows(full).first).to include("failed to build: Base, Child.")
        expect(definition_rows(partition)).to eq(definition_rows(full))
      end
    end

    it "drops the stale classes once the edit gives the inline source a resolvable superclass (#1929)" do
      Dir.mktmpdir do |dir|
        write_missing_superclass_fixture(dir)
        config = inline_sig_config(dir)
        cache_root = File.join(dir, ".rigor", "cache")
        snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
        run = lambda do
          guarded_run_incremental(inline_session(config, dir, cache_root),
                                  snapshot: snapshot, fingerprint: fingerprint(config, dir))
        end

        run.call
        File.write(File.join(dir, "helper.rb"), "class Base\n  #: () -> Integer\n  def bar = 1\nend\n")
        fixed, warm = run.call

        expect(warm).to be(true)
        expect(definition_rows(fixed)).to be_empty
        expect(definition_rows(inline_full_run(config))).to be_empty
      end
    end

    def inline_sig_incremental_runner(config, dir)
      cache_root = File.join(dir, ".rigor", "cache")
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
      lambda do
        guarded_run_incremental(inline_session(config, dir, cache_root),
                                snapshot: snapshot, fingerprint: fingerprint(config, dir))
      end
    end

    # `Base extend`s an undefined module, so only the SINGLETON sides of `Base` and `Child` fail, and
    # `user.rb` demands only `Child`'s. Re-deriving `Child` must ask for its singleton side too.
    it "re-derives a stale class whose singleton side alone fails (#1929)" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "sig"))
        File.write(File.join(dir, "helper.rb"),
                   "class Base\n  extend Nope\n\n  #: () -> Integer\n  def self.bar = 1\nend\n")
        File.write(File.join(dir, "sig", "child.rbs"), "class Child < Base\n  def self.baz: () -> Integer\nend\n")
        File.write(File.join(dir, "user.rb"), "Child.baz\n")
        config = inline_sig_config(dir)
        run = inline_sig_incremental_runner(config, dir)

        cold, = run.call
        File.write(File.join(dir, "helper.rb"), "# edited\n", mode: "a")
        edited, warm = run.call
        full = inline_full_run(config)

        expect(warm).to be(true)
        expect(definition_rows(cold).first).to include("failed to build: Base, Child.")
        expect([definition_rows(edited), definition_rows(full)]).to eq([definition_rows(cold)] * 2)
      end
    end

    # Deleting `helper.rb` removes `Base`'s inline declaration; a full run then reports `Child` alone, failing
    # on the missing `Base`, where the replayed tuples name the deleted file's buffer and `Missing`.
    it "re-derives the classes whose tuple names a deleted inline source (#1929)" do
      Dir.mktmpdir do |dir|
        write_missing_superclass_fixture(dir)
        config = inline_sig_config(dir)
        run = inline_sig_incremental_runner(config, dir)

        cold, = run.call
        File.delete(File.join(dir, "helper.rb"))
        deleted, warm = run.call
        full = inline_full_run(config)

        expect(warm).to be(true)
        expect(definition_rows(cold).first).to include("failed to build: Base, Child.")
        expect(definition_rows(full).first)
          .to include("failed to build: Child. First failure: RBS::NoSuperclassFoundError on `Base`.")
        expect(definition_rows(deleted)).to eq(definition_rows(full))
      end
    end

    context "when the HKT registry scan raises (#794)" do
      before do
        allow(Rigor::Inference::HktRegistry).to receive(:scan_rbs_loader).and_raise(NameError, "simulated scan bug")
      end

      # `effects: false`: with collection on (the default since v0.5.0) the effect-envelope walk resolves its own
      # whole-project environment on every run the result cache does not serve (`Runner#envelope_rbs_loader`),
      # which is not the #794 saving this pins.
      it "replays the cold run's hkt-scan-failed row on a warm nothing-changed run, resolving no environment" do
        Dir.mktmpdir do |dir|
          # From inside the project: a `sig/` in the working directory (this repository's own) is auto-discovered,
          # and opens the signature-state gate that re-reads the quarantined files (#3839).
          Dir.chdir(dir) do
            File.write(File.join(dir, "app.rb"), "JSON.parse(\"{}\")\n")
            config = Rigor::Configuration.new("paths" => [dir], "effects" => false)
            cache_root = File.join(dir, ".rigor", "cache")
            snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
            run = incremental_runner(config, dir, cache_root, snapshot, fingerprint(config, dir))

            cold, = run.call
            allow(Rigor::Environment).to receive(:for_project).and_call_original
            warm, warm_warm = run.call

            expect(warm_warm).to be(true)
            expect(hkt_messages(cold).size).to eq(1)
            expect(hkt_messages(warm)).to eq(hkt_messages(cold))
            expect(Rigor::Environment).not_to have_received(:for_project)
          end
        end
      end
    end
  end
end
