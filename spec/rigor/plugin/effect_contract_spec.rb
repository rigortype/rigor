# frozen_string_literal: true

require "rigor"
require "rigor/effects/plugin_facts"

# ADR-103 WD2 / WD6 / WD10 / WD14 (#387) — the four manifest fields and the authority rules that decide
# what a plugin's declaration actually buys it.
#
# The rules only bite for a plugin the engine does NOT bundle, so every example here works with a
# manifest carrying a made-up id. `Rigor::Plugin::FirstParty` answers from the filesystem
# (`plugins/rigor-<id>/lib/rigor-<id>.rb`), so an id nobody ships is third-party by construction and no
# stubbing is needed.
RSpec.describe "the plugin effect contract" do
  def manifest(id:, **rest)
    Rigor::Plugin::Manifest.new(id: id, version: "0.1.0", **rest)
  end

  def contribution(manifest, **overrides)
    Rigor::Plugin::Registry::Contribution.new(
      id: manifest.id, owner: manifest.effect_owner, requested_root: manifest.effect_root,
      discharge_allowed: manifest.effect_discharge_allowed?, labels: manifest.effect_labels,
      attributions: manifest.effect_attributions, edges: manifest.effect_edges,
      entry_points: manifest.effect_entry_points, ancestry: manifest.effect_ancestry, **overrides
    )
  end

  def facts_for(*manifests, superclasses: {}, includes: {})
    Rigor::Effects::PluginFacts.new(
      contributions: manifests.map { |m| contribution(m) }, superclasses: superclasses, includes: includes
    )
  end

  describe "effect_root: and root ownership" do
    it "lets a bundled plugin open the framework root it models" do
      expect(manifest(id: "activerecord", effect_root: "rails").effect_owner).to eq("rails")
    end

    it "keeps a third-party plugin on the root named after itself" do
      expect(manifest(id: "acme-widgets", effect_root: "rails").effect_owner).to eq("acme-widgets")
    end

    # ADR-103 WD21 (#3897) — a root is one label segment, hyphenated, never underscored.
    it "lets a bundled plugin open a hyphenated root" do
      expect(manifest(id: "activerecord", effect_root: "rails-core").effect_owner).to eq("rails-core")
    end

    it "rejects an underscored root at construction" do
      expect do
        manifest(id: "acme-widgets", effect_root: "acme_widgets")
      end.to raise_error(ArgumentError, /effect_root/)
    end

    it "says so rather than renaming silently" do
      facts = facts_for(manifest(id: "acme-widgets", effect_root: "rails", effect_labels: ["acme-widgets.x"]))

      expect(facts.warnings.join).to include('may not open the effect-label root "rails"')
    end

    # The registry is the one place ownership is enforced, and it refuses the labels rather than the run:
    # one plugin overreaching must not un-name another's vocabulary.
    it "refuses a third-party plugin's labels under a root it does not own" do
      facts = facts_for(manifest(id: "acme-widgets", effect_labels: ["rails.acme"]))
      registry = facts.extend_registry(Rigor::Effects::Registry.default)

      expect(registry.known?("rails.acme")).to be(false)
      expect(facts.warnings.join).to include("were not registered")
    end

    it "registers a bundled plugin's framework labels" do
      facts = facts_for(manifest(id: "activerecord", effect_root: "rails",
                                 effect_labels: ["rails.schema.write"]))
      registry = facts.extend_registry(Rigor::Effects::Registry.default)

      expect(registry.known?("rails.schema.write")).to be(true)
    end
  end

  describe "discharge:" do
    def attribution(discharge:)
      Rigor::Plugin::EffectAttribution.new(
        receiver: "Acme::Client", method: :get, labels: ["io.network"], discharge: discharge,
        why: "spec fixture"
      )
    end

    it "honours a bundled plugin's discharge" do
      facts = facts_for(manifest(id: "activerecord", effect_attributions: [attribution(discharge: true)]))

      expect(facts.class_row("Acme::Client", false, "get")).to be_discharge
      expect(facts.warnings).to be_empty
    end

    it "ignores a third-party plugin's discharge, with a warning" do
      facts = facts_for(manifest(id: "acme-widgets", effect_attributions: [attribution(discharge: true)]))

      expect(facts.class_row("Acme::Client", false, "get")).not_to be_discharge
      expect(facts.warnings.join).to include("does not discharge the call site's taint")
    end

    it "leaves a non-discharging row alone whoever declared it" do
      facts = facts_for(manifest(id: "activerecord", effect_attributions: [attribution(discharge: false)]))

      expect(facts.class_row("Acme::Client", false, "get")).not_to be_discharge
      expect(facts.warnings).to be_empty
    end
  end

  describe "receiver matching" do
    def row(receiver, **rest)
      Rigor::Plugin::EffectAttribution.new(receiver: receiver, method: :call, labels: ["io"],
                                           why: "spec fixture", **rest)
    end

    # The whole reason a plugin row is not a catalogue row: `User.call` must find `Base#call`.
    it "reaches a subclass through the project's superclass table" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base")]),
                        superclasses: { "Middle" => "Base", "User" => "Middle" })

      expect(facts.class_row("User", false, "call")).not_to be_nil
    end

    it "stops where the project's own class declarations stop" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base")]))

      expect(facts.class_row("User", false, "call")).to be_nil
    end

    # #456 — a Sidekiq worker has no base class at all: `class TriggerWebhookWorker; include Sidekiq::Job`.
    # A superclass-only walk could not match a row about it however the plugin spelled one, so `job.enqueue`
    # shipped in the vocabulary with nothing on two Rails applications able to produce it.
    it "reaches a class through the modules it includes" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Sidekiq::Job")]),
                        includes: { "Worker" => ["Sidekiq::Job"] })

      expect(facts.class_row("Worker", false, "call")).not_to be_nil
    end

    it "walks includes and the superclass together, and through both at once" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base")]),
                        superclasses: { "Worker" => "Middle" }, includes: { "Middle" => ["Base"] })

      expect(facts.class_row("Worker", false, "call")).not_to be_nil
    end

    # The cap bounds work, not correctness. Rails concerns make breadth ordinary — Mastodon's `Account`
    # includes 21 modules — and a cap ordinary code can reach silently drops the base class the row is
    # actually written about.
    it "still reaches the superclass past a wide include list" do
      wide = Array.new(60) { |i| "Concern#{i}" }
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base")]),
                        superclasses: { "Model" => "Base" }, includes: { "Model" => wide })

      expect(facts.class_row("Model", false, "call")).not_to be_nil
    end

    it "survives a cyclic as-written include table" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base")]),
                        includes: { "A" => ["B"], "B" => ["A"] })

      expect(facts.class_row("A", false, "call")).to be_nil
    end

    # #465 — a chain that leaves project source never came back: `class UserMailer < Devise::Mailer` and
    # `Devise::Mailer < ActionMailer::Base` is a line in the gem, so rigor-actionmailer's rows stopped one
    # step short of every mailer a Devise application writes.
    it "continues the walk through an ancestry a bundled plugin declares" do
      claim = Rigor::Plugin::EffectAncestry.new(child: "GemBase", parent: "Base", why: "spec fixture")
      facts = Rigor::Effects::PluginFacts.new(
        contributions: [contribution(manifest(id: "acme", effect_attributions: [row("Base")],
                                              effect_ancestry: [claim]),
                                     discharge_allowed: true)],
        superclasses: { "User" => "GemBase" }, includes: {}
      )

      expect(facts.class_row("User", false, "call")).not_to be_nil
    end

    # The claim carries no labels, which is what makes it look harmless. What it does is make OTHER
    # plugins' rows reachable, so a third-party plugin asserting `Foo < ActiveRecord::Base` would pull
    # first-party discharging rows onto `Foo`.
    it "ignores an ancestry claim from a plugin the engine does not bundle, and says so" do
      claim = Rigor::Plugin::EffectAncestry.new(child: "GemBase", parent: "Base", why: "spec fixture")
      facts = Rigor::Effects::PluginFacts.new(
        contributions: [contribution(manifest(id: "acme-widgets", effect_attributions: [row("Base")],
                                              effect_ancestry: [claim]),
                                     discharge_allowed: false)],
        superclasses: { "User" => "GemBase" }, includes: {}
      )

      expect(facts.class_row("User", false, "call")).to be_nil
      expect(facts.warnings.join).to include("GemBase < Base ancestry claim is ignored")
    end

    it "lets the project's own declaration win the first-match race against a claim" do
      claim = Rigor::Plugin::EffectAncestry.new(child: "User", parent: "Claimed", why: "spec fixture")
      facts = Rigor::Effects::PluginFacts.new(
        contributions: [contribution(manifest(id: "acme",
                                              effect_attributions: [row("Written"), row("Claimed")],
                                              effect_ancestry: [claim]),
                                     discharge_allowed: true)],
        superclasses: { "User" => "Written" }, includes: {}
      )

      expect(facts.class_row("User", false, "call").key).to eq("Written#call")
    end

    it "survives a cyclic as-written superclass table" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base")]),
                        superclasses: { "A" => "B", "B" => "A" })

      expect(facts.class_row("A", false, "call")).to be_nil
    end

    it "matches a receiver path exactly" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Rails.cache")]))

      expect(facts.path_row("Rails.cache", "call")).not_to be_nil
      expect(facts.path_row("Rails.other", "call")).to be_nil
    end

    it "scopes a self path to the declared enclosing class" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("self.session", within: "Base")]),
                        superclasses: { "User" => "Base" })

      expect(facts.self_path_row("self.session", "call", "User")).not_to be_nil
      expect(facts.self_path_row("self.session", "call", "Unrelated")).to be_nil
    end

    it "rejects a self path with no within: class" do
      expect { row("self.session") }.to raise_error(ArgumentError, /must name a `within:` class/)
    end

    it "matches on_result: through the producing class's ancestry" do
      facts = facts_for(manifest(id: "acme", effect_attributions: [row("Base", on_result: true)]),
                        superclasses: { "User" => "Base" })

      expect(facts.result_row("User", "call")).not_to be_nil
      expect(facts.class_row("User", false, "call")).to be_nil
    end
  end

  describe "value-object validation" do
    it "requires a why: on every attribution" do
      expect { Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io"], why: "") }
        .to raise_error(ArgumentError, /needs a `why:` justification/)
    end

    it "requires at least one label" do
      expect { Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: [], why: "x") }
        .to raise_error(ArgumentError, /at least one label/)
    end

    it "closes the taint enum a plugin may name" do
      expect do
        Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io"], why: "x",
                                             taint: "budget")
      end.to raise_error(ArgumentError, /may only taint with/)
    end

    # #1065 — a lookup-order table is only meaningful on a row whose rule names a callee to retry.
    it "refuses `callee_fallbacks:` without a `callee:`" do
      expect do
        Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io"], why: "x",
                                             callee_fallbacks: { "js" => ["html"] })
      end.to raise_error(ArgumentError, /without a `callee:`/)
    end

    it "refuses a fallback selector that could never be spliced into a callee key" do
      expect do
        Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: [], why: "x",
                                             callee: "rails_render_partial",
                                             callee_fallbacks: { "js" => ["html.erb"] })
      end.to raise_error(ArgumentError, /one lowercase segment/)
    end

    it "keeps each fallback list in order, frozen, without a selector falling back to itself" do
      row = Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: [], why: "x",
                                                 callee: "rails_render_partial",
                                                 callee_fallbacks: { js: %i[js html text html] })

      expect(row.callee_fallbacks).to eq("js" => %w[html text])
      expect(row.callee_fallbacks).to be_frozen
      expect(row.callee_fallbacks["js"]).to be_frozen
    end

    # The enum IS the enforcement of "no `perform_later` edge" (ADR-103 WD4).
    it "closes the edge-strategy enum" do
      expect { Rigor::Plugin::EffectEdge.new(receiver: "A", target: :perform_later, why: "x") }
        .to raise_error(ArgumentError, /target must be one of/)
      expect(Rigor::Plugin::EffectEdge::TARGETS).not_to include(:perform_later)
    end

    it "rejects a preset with no globs" do
      expect { Rigor::Plugin::EffectEntryPoints.new(name: "x", globs: []) }
        .to raise_error(ArgumentError, /declares no globs/)
    end
  end

  describe "the identity digest" do
    def digest_for(*manifests)
      facts_for(*manifests).digest
    end

    # Two manifests built from the same declaration, independently: the digest must not pick up object
    # identity, insertion order or anything else that would make a warm cache miss for no reason.
    it "is stable for an unchanged plugin table" do
      def acme_manifest
        row = Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io"], why: "x")
        manifest(id: "acme", effect_attributions: [row], effect_labels: ["acme.a"])
      end

      first = digest_for(acme_manifest)

      expect(digest_for(acme_manifest)).to eq(first)
    end

    # A plugin upgrade that re-colours a row must invalidate the effects cache slot the same way a
    # re-audited `data/effects/core.yml` row does.
    it "moves when a row's labels move" do
      before = Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io"], why: "x")
      after = Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io.db.write"],
                                                   why: "x")

      expect(digest_for(manifest(id: "acme", effect_attributions: [before])))
        .not_to eq(digest_for(manifest(id: "acme", effect_attributions: [after])))
    end

    it "moves when a plugin opens a new label" do
      expect(digest_for(manifest(id: "acme", effect_labels: ["acme.a"])))
        .not_to eq(digest_for(manifest(id: "acme", effect_labels: ["acme.b"])))
    end

    it "reaches the effects cache identity" do
      configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("effects" => {}))
      facts = facts_for(manifest(id: "acme", effect_labels: ["acme.a"]))

      expect(Rigor::Effects::Identity.digest(configuration: configuration, plugin_facts: facts))
        .not_to eq(Rigor::Effects::Identity.digest(configuration: configuration))
    end
  end

  describe "the off path" do
    it "contributes nothing from a manifest that declares nothing" do
      expect(manifest(id: "acme")).not_to be_effects
      expect(Rigor::Effects::PluginFacts.build(nil)).to be_empty
    end

    # #1200 — the empty side of the parity `effects?` keeps with `Contribution#empty?`.
    it "answers effects? == false exactly when its Contribution is empty" do
      m = manifest(id: "acme")

      expect(m.effects?).to eq(!contribution(m).empty?)
    end
  end

  describe "effects?" do
    def attribution
      Rigor::Plugin::EffectAttribution.new(receiver: "A", method: :b, labels: ["io"], why: "spec fixture")
    end

    def edge
      Rigor::Plugin::EffectEdge.new(receiver: "A", target: :perform_now, why: "spec fixture")
    end

    def entry_points
      Rigor::Plugin::EffectEntryPoints.new(name: "jobs", globs: ["app/jobs/**/*.rb"])
    end

    def ancestry
      Rigor::Plugin::EffectAncestry.new(child: "GemBase", parent: "Base", why: "spec fixture")
    end

    # #1200 — an ancestry claim IS an effect-surface contribution: `rigor-devise` declares only
    # `effect_ancestry:` rows, and `Contribution#empty?` already counts them.
    it "answers true for a manifest whose only effect field is effect_ancestry:" do
      m = manifest(id: "acme", effect_ancestry: [ancestry])

      expect(m).to be_effects
      expect(contribution(m)).not_to be_empty
    end

    # `effects?` is the manifest-level spelling of `!Contribution#empty?`: each of the five effect
    # fields, alone, must flip both answers together.
    it "agrees with !Contribution#empty? across each effect field" do
      single_field = {
        "effect_labels" => { effect_labels: ["acme.a"] },
        "effect_attributions" => { effect_attributions: [attribution] },
        "effect_edges" => { effect_edges: [edge] },
        "effect_entry_points" => { effect_entry_points: [entry_points] },
        "effect_ancestry" => { effect_ancestry: [ancestry] }
      }

      single_field.each do |field, kwargs|
        m = manifest(id: "acme", **kwargs)
        c = contribution(m)

        expect(m.effects?).to eq(!c.empty?), "#{field} broke the effects?/Contribution#empty? parity"
        expect(m).to be_effects, "#{field}: expected effects? to be true"
        expect(c).not_to be_empty, "#{field}: expected a non-empty Contribution"
      end
    end
  end
end
