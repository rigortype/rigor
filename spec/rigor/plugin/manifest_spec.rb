# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Plugin::Manifest do
  describe "construction" do
    it "stores the declared id, version, description, and config_schema" do
      manifest = described_class.new(
        id: "rails",
        version: "0.1.0",
        description: "Rails support",
        config_schema: { "eager_load" => :boolean }
      )

      expect(manifest.id).to eq("rails")
      expect(manifest.version).to eq("0.1.0")
      expect(manifest.description).to eq("Rails support")
      expect(manifest.config_schema).to eq({ "eager_load" => :boolean })
    end

    # ADR-96 WD1 — the gems a plugin models. Not derivable from the id, so it is declared.
    it "stores target_gems as declared, de-duplicated and frozen" do
      manifest = described_class.new(
        id: "factorybot", version: "0.1.0", target_gems: %w[factory_bot factory_bot]
      )

      expect(manifest.target_gems).to eq(["factory_bot"])
      expect(manifest.target_gems).to be_frozen
      expect(manifest.to_h["target_gems"]).to eq(["factory_bot"])
    end

    it "defaults target_gems to empty for a plugin that models no gem" do
      expect(described_class.new(id: "rails", version: "0.1.0").target_gems).to eq([])
    end

    it "rejects a target_gems entry that is not a non-empty String" do
      expect do
        described_class.new(id: "rails", version: "0.1.0", target_gems: [:railties])
      end.to raise_error(ArgumentError, /target_gems must be an Array of non-empty String/)
    end

    it "freezes the manifest after construction" do
      manifest = described_class.new(id: "rails", version: "0.1.0")
      expect(manifest).to be_frozen
      expect(manifest.config_schema).to be_frozen
    end

    it "rejects ids that violate the producer-id regex" do
      expect { described_class.new(id: "Rails", version: "0.1.0") }.to raise_error(ArgumentError, /must match/)
      expect { described_class.new(id: "1rails", version: "0.1.0") }.to raise_error(ArgumentError, /must match/)
      expect { described_class.new(id: "", version: "0.1.0") }.to raise_error(ArgumentError, /must match/)
    end

    it "rejects empty or non-string version strings" do
      expect { described_class.new(id: "rails", version: "") }.to raise_error(ArgumentError, /version/)
      expect { described_class.new(id: "rails", version: nil) }.to raise_error(ArgumentError, /version/)
      expect { described_class.new(id: "rails", version: 1.0) }.to raise_error(ArgumentError, /version/)
    end

    it "rejects unknown config_schema value kinds" do
      expect do
        described_class.new(id: "rails", version: "0.1.0", config_schema: { "foo" => :bogus })
      end.to raise_error(ArgumentError, /value kind must be one of/)
    end

    it "rejects a non-Hash config_schema, naming the offending value" do
      expect do
        described_class.new(id: "rails", version: "0.1.0", config_schema: :not_a_hash)
      end.to raise_error(ArgumentError, "plugin manifest config_schema must be a Hash, got :not_a_hash")
    end

    it "rejects a config_schema value that is neither a kind nor a {kind:, default:} Hash" do
      expect do
        described_class.new(id: "rails", version: "0.1.0", config_schema: { "foo" => 42 })
      end.to raise_error(
        ArgumentError,
        "plugin manifest config_schema value must be a kind Symbol/String or a " \
        "{kind:, default:} Hash, got 42"
      )
    end
  end

  describe "config_schema defaults (ADR-40)" do
    it "accepts the extended {kind:, default:} value form" do
      manifest = described_class.new(
        id: "states", version: "0.1.0",
        config_schema: {
          "dsl_method" => { kind: :string, default: "state_machine" },
          "paths" => { kind: :array, default: ["app"] }
        }
      )

      expect(manifest.config_schema).to eq({ "dsl_method" => :string, "paths" => :array })
      expect(manifest.config_defaults).to eq({ "dsl_method" => "state_machine", "paths" => ["app"] })
    end

    it "leaves config_defaults empty for the bare-kind form" do
      manifest = described_class.new(
        id: "states", version: "0.1.0",
        config_schema: { "dsl_method" => :string }
      )

      expect(manifest.config_defaults).to eq({})
      expect(manifest.config_defaults).to be_frozen
    end

    it "omits a key that declares a kind but no default" do
      manifest = described_class.new(
        id: "states", version: "0.1.0",
        config_schema: { "a" => { kind: :string, default: "x" }, "b" => { kind: :string } }
      )

      expect(manifest.config_defaults).to eq({ "a" => "x" })
      expect(manifest.config_schema).to eq({ "a" => :string, "b" => :string })
    end

    it "validates the declared default against the declared kind" do
      expect do
        described_class.new(
          id: "states", version: "0.1.0",
          config_schema: { "dsl_method" => { kind: :string, default: 5 } }
        )
      end.to raise_error(ArgumentError, /default for "dsl_method" expected string/)
    end

    it "rejects a {kind:, default:} Hash that omits :kind" do
      expect do
        described_class.new(
          id: "states", version: "0.1.0",
          config_schema: { "dsl_method" => { default: "x" } }
        )
      end.to raise_error(ArgumentError, /must declare :kind/)
    end

    it "freezes default values" do
      manifest = described_class.new(
        id: "states", version: "0.1.0",
        config_schema: { "name" => { kind: :string, default: "x" } }
      )

      expect(manifest.config_defaults["name"]).to be_frozen
    end

    it "accepts a {kind:, default:} entry using string keys (YAML round-trip)" do
      manifest = described_class.new(
        id: "states", version: "0.1.0",
        config_schema: { "dsl_method" => { "kind" => "string", "default" => "state_machine" } }
      )

      expect(manifest.config_schema).to eq({ "dsl_method" => :string })
      expect(manifest.config_defaults).to eq({ "dsl_method" => "state_machine" })
    end
  end

  describe "#validate_config" do
    let(:manifest) do
      described_class.new(
        id: "rails",
        version: "0.1.0",
        config_schema: {
          "eager_load" => :boolean,
          "paths" => :array,
          "name" => :string
        }
      )
    end

    it "returns no errors when every key is recognised and well-typed" do
      errors = manifest.validate_config(
        "eager_load" => true,
        "paths" => %w[app lib],
        "name" => "main"
      )
      expect(errors).to be_empty
    end

    it "flags unknown config keys" do
      errors = manifest.validate_config("typo" => true)
      expect(errors).to include(/unknown config key "typo"/)
    end

    it "flags wrong value kinds" do
      errors = manifest.validate_config("eager_load" => "yes")
      expect(errors).to include(/expected boolean/)
    end

    it "rejects non-Hash config" do
      errors = manifest.validate_config([])
      expect(errors).to eq(["plugin config must be a Hash, got Array"])
    end
  end

  describe "#to_h field rendering" do
    it "renders config_schema kinds as Strings" do
      manifest = described_class.new(
        id: "rails", version: "0.1.0",
        config_schema: { "eager_load" => :boolean, "name" => :string }
      )

      expect(manifest.to_h["config_schema"]).to eq({ "eager_load" => "boolean", "name" => "string" })
    end

    it "renders hkt_definitions as uri/params Hashes" do
      definition = Rigor::Inference::HktRegistry.definition_with_body_tree(
        uri: :"mymonad::Result", params: %i[t e], body_tree: nil
      )
      manifest = described_class.new(id: "hkt", version: "0.1.0", hkt_definitions: [definition])

      expect(manifest.to_h["hkt_definitions"]).to eq(
        [{ "uri" => :"mymonad::Result", "params" => %i[t e] }]
      )
    end
  end

  describe "equality" do
    it "treats manifests with identical fields as equal" do
      a = described_class.new(id: "rails", version: "0.1.0")
      b = described_class.new(id: "rails", version: "0.1.0")
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
    end

    it "treats manifests with different fields as unequal" do
      a = described_class.new(id: "rails", version: "0.1.0")
      b = described_class.new(id: "rails", version: "0.2.0")
      expect(a).not_to eq(b)
    end
  end

  describe "produces / consumes (ADR-9 slice 4)" do
    it "defaults to empty produces and consumes" do
      m = described_class.new(id: "rails", version: "0.1.0")
      expect(m.produces).to eq([])
      expect(m.consumes).to eq([])
    end

    it "canonicalises produces names to Symbol" do
      m = described_class.new(id: "ar", version: "0.1.0", produces: [:model_index, "schema_table"])
      expect(m.produces).to eq(%i[model_index schema_table])
    end

    it "rejects non-Symbol/String produces entries" do
      expect do
        described_class.new(id: "ar", version: "0.1.0", produces: [123])
      end.to raise_error(ArgumentError, /produces/)
    end

    it "accepts owns_receivers as an Array of class-name Strings (ADR-10 5a)" do
      m = described_class.new(
        id: "ar", version: "0.1.0",
        owns_receivers: ["ActiveRecord::Base", "ApplicationRecord"]
      )
      expect(m.owns_receivers).to eq(%w[ActiveRecord::Base ApplicationRecord])
      expect(m.owns_receivers).to be_frozen
    end

    it "defaults owns_receivers to an empty array" do
      m = described_class.new(id: "ar", version: "0.1.0")
      expect(m.owns_receivers).to eq([])
    end

    it "rejects non-String / empty-String owns_receivers entries" do
      expect do
        described_class.new(id: "ar", version: "0.1.0", owns_receivers: [:Foo])
      end.to raise_error(ArgumentError, /owns_receivers/)
    end

    it "accepts open_receivers as an Array of class-name Strings (ADR-26)" do
      m = described_class.new(
        id: "ar", version: "0.1.0",
        open_receivers: ["ActiveRecord::Relation"]
      )
      expect(m.open_receivers).to eq(%w[ActiveRecord::Relation])
      expect(m.open_receivers).to be_frozen
    end

    it "defaults open_receivers to an empty array" do
      m = described_class.new(id: "ar", version: "0.1.0")
      expect(m.open_receivers).to eq([])
    end

    it "rejects non-String / empty-String open_receivers entries" do
      expect do
        described_class.new(id: "ar", version: "0.1.0", open_receivers: [""])
      end.to raise_error(ArgumentError, /open_receivers/)
    end

    it "round-trips open_receivers through to_h" do
      m = described_class.new(id: "ar", version: "0.1.0", open_receivers: ["ActiveRecord::Relation"])
      expect(m.to_h["open_receivers"]).to eq(%w[ActiveRecord::Relation])
    end

    it "accepts per_invocation_classes as an Array of class-name Strings (ADR-125)" do
      m = described_class.new(id: "ap", version: "0.1.0",
                              per_invocation_classes: ["ActionController::Base", "::ActionController::API"])
      expect(m.per_invocation_classes).to eq(%w[ActionController::Base ActionController::API])
      expect(m.per_invocation_classes).to be_frozen
      expect(m.to_h["per_invocation_classes"]).to eq(%w[ActionController::Base ActionController::API])
    end

    it "defaults per_invocation_classes to an empty array" do
      expect(described_class.new(id: "ap", version: "0.1.0").per_invocation_classes).to eq([])
    end

    it "rejects a per_invocation_classes value that is not an Array of non-empty Strings" do
      [[:Foo], [""], "ActionController::Base"].each do |bad|
        expect do
          described_class.new(id: "ap", version: "0.1.0", per_invocation_classes: bad)
        end.to raise_error(ArgumentError, /per_invocation_classes/)
      end
    end

    it "accepts per_invocation_non_action_macros beside per_invocation_classes (ADR-125)" do
      m = described_class.new(id: "ap", version: "0.1.0", per_invocation_classes: ["ActionController::Base"],
                              per_invocation_non_action_macros: [:before_action, "helper_method"])
      expect(m.per_invocation_non_action_macros).to eq(%i[before_action helper_method])
      expect(m.to_h["per_invocation_non_action_macros"]).to eq(%w[before_action helper_method])
    end

    it "rejects per_invocation_non_action_macros without per_invocation_classes, or with a bad entry" do
      expect do
        described_class.new(id: "ap", version: "0.1.0", per_invocation_non_action_macros: [:before_action])
      end.to raise_error(ArgumentError, /per_invocation_non_action_macros/)
      expect do
        described_class.new(id: "ap", version: "0.1.0", per_invocation_classes: ["ActionController::Base"],
                            per_invocation_non_action_macros: [""])
      end.to raise_error(ArgumentError, /per_invocation_non_action_macros/)
    end

    it "accepts rbs_complete_ancestors as an Array of class-name Strings (ADR-43 WD4)" do
      m = described_class.new(
        id: "graphql", version: "0.1.0",
        rbs_complete_ancestors: ["GraphQL::Schema::Object"]
      )
      expect(m.rbs_complete_ancestors).to eq(%w[GraphQL::Schema::Object])
      expect(m.rbs_complete_ancestors).to be_frozen
    end

    it "defaults rbs_complete_ancestors to an empty array" do
      m = described_class.new(id: "graphql", version: "0.1.0")
      expect(m.rbs_complete_ancestors).to eq([])
    end

    it "rejects non-String / empty-String rbs_complete_ancestors entries" do
      expect do
        described_class.new(id: "graphql", version: "0.1.0", rbs_complete_ancestors: [:Foo])
      end.to raise_error(ArgumentError, /rbs_complete_ancestors/)
    end

    it "round-trips rbs_complete_ancestors through to_h" do
      m = described_class.new(
        id: "graphql", version: "0.1.0", rbs_complete_ancestors: ["GraphQL::Schema::Object"]
      )
      expect(m.to_h["rbs_complete_ancestors"]).to eq(%w[GraphQL::Schema::Object])
    end

    it "accepts rbs_complete_extends as an Array of module-name Strings" do
      m = described_class.new(
        id: "sorbet", version: "0.1.0",
        rbs_complete_extends: ["T::Sig", "T::Helpers"]
      )
      expect(m.rbs_complete_extends).to eq(%w[T::Sig T::Helpers])
      expect(m.rbs_complete_extends).to be_frozen
    end

    it "defaults rbs_complete_extends to an empty array" do
      m = described_class.new(id: "sorbet", version: "0.1.0")
      expect(m.rbs_complete_extends).to eq([])
    end

    it "rejects non-String / empty-String rbs_complete_extends entries" do
      expect do
        described_class.new(id: "sorbet", version: "0.1.0", rbs_complete_extends: [:Foo])
      end.to raise_error(ArgumentError, /rbs_complete_extends/)
    end

    it "round-trips rbs_complete_extends through to_h" do
      m = described_class.new(
        id: "sorbet", version: "0.1.0", rbs_complete_extends: ["T::Sig"]
      )
      expect(m.to_h["rbs_complete_extends"]).to eq(%w[T::Sig])
    end

    it "accepts signature_paths as an Array of relative-path Strings (ADR-25)" do
      m = described_class.new(
        id: "as", version: "0.1.0", signature_paths: ["sig", "sig/overlay"]
      )
      expect(m.signature_paths).to eq(%w[sig sig/overlay])
      expect(m.signature_paths).to be_frozen
    end

    it "defaults signature_paths to an empty array" do
      m = described_class.new(id: "as", version: "0.1.0")
      expect(m.signature_paths).to eq([])
    end

    it "rejects non-String / empty-String signature_paths entries" do
      expect do
        described_class.new(id: "as", version: "0.1.0", signature_paths: [:sig])
      end.to raise_error(ArgumentError, /signature_paths/)
      expect do
        described_class.new(id: "as", version: "0.1.0", signature_paths: [""])
      end.to raise_error(ArgumentError, /signature_paths/)
    end

    it "round-trips signature_paths through #to_h" do
      m = described_class.new(id: "as", version: "0.1.0", signature_paths: ["sig"])
      expect(m.to_h["signature_paths"]).to eq(["sig"])
    end

    it "accepts protocol_contracts as an Array of ProtocolContract (ADR-28)" do
      contract = Rigor::Plugin::ProtocolContract.new(
        path_glob: "lib/controller/**/*.rb", method_name: :get, return_type_name: "Object"
      )
      m = described_class.new(id: "web", version: "0.1.0", protocol_contracts: [contract])
      expect(m.protocol_contracts).to eq([contract])
      expect(m.protocol_contracts).to be_frozen
    end

    it "defaults protocol_contracts to an empty array" do
      expect(described_class.new(id: "web", version: "0.1.0").protocol_contracts).to eq([])
    end

    it "rejects protocol_contracts entries that are not ProtocolContract instances" do
      expect do
        described_class.new(id: "web", version: "0.1.0", protocol_contracts: [{ method_name: :get }])
      end.to raise_error(ArgumentError, /protocol_contracts/)
    end

    it "round-trips protocol_contracts through #to_h" do
      contract = Rigor::Plugin::ProtocolContract.new(
        path_glob: "lib/controller/**/*.rb", method_name: :get, return_type_name: "Object"
      )
      m = described_class.new(id: "web", version: "0.1.0", protocol_contracts: [contract])
      expect(m.to_h["protocol_contracts"]).to eq([contract.to_h])
    end

    it "accepts additional_initializers as an Array of AdditionalInitializer (ADR-38)" do
      entry = Rigor::Plugin::AdditionalInitializer.new(
        receiver_constraint: "Minitest::Test", methods: [:setup]
      )
      m = described_class.new(id: "minitest", version: "0.1.0", additional_initializers: [entry])
      expect(m.additional_initializers).to eq([entry])
      expect(m.additional_initializers).to be_frozen
    end

    it "defaults additional_initializers to an empty array" do
      expect(described_class.new(id: "minitest", version: "0.1.0").additional_initializers).to eq([])
    end

    it "rejects additional_initializers entries that are not AdditionalInitializer instances" do
      expect do
        described_class.new(id: "minitest", version: "0.1.0",
                            additional_initializers: [{ methods: [:setup] }])
      end.to raise_error(ArgumentError, /additional_initializers/)
    end

    it "round-trips additional_initializers through #to_h" do
      entry = Rigor::Plugin::AdditionalInitializer.new(
        receiver_constraint: "Minitest::Test", methods: [:setup]
      )
      m = described_class.new(id: "minitest", version: "0.1.0", additional_initializers: [entry])
      expect(m.to_h["additional_initializers"]).to eq([entry.to_h])
    end

    it "accepts source_rbs_synthesizer as a callable (ADR-32 WD4)" do
      synth = ->(path) { "# from #{path}" }
      m = described_class.new(id: "ri", version: "0.1.0", source_rbs_synthesizer: synth)
      expect(m.source_rbs_synthesizer).to be(synth)
    end

    it "accepts any object that responds to :call as source_rbs_synthesizer" do
      callable = Object.new
      def callable.call(_path)
        nil
      end
      m = described_class.new(id: "ri", version: "0.1.0", source_rbs_synthesizer: callable)
      expect(m.source_rbs_synthesizer).to be(callable)
    end

    it "defaults source_rbs_synthesizer to nil" do
      m = described_class.new(id: "ri", version: "0.1.0")
      expect(m.source_rbs_synthesizer).to be_nil
    end

    it "rejects source_rbs_synthesizer that does not respond to :call" do
      expect do
        described_class.new(id: "ri", version: "0.1.0", source_rbs_synthesizer: "not callable")
      end.to raise_error(ArgumentError, /source_rbs_synthesizer/)
    end

    it "round-trips source_rbs_synthesizer through #to_h as the class name" do
      synth = ->(_path) {}
      m = described_class.new(id: "ri", version: "0.1.0", source_rbs_synthesizer: synth)
      expect(m.to_h["source_rbs_synthesizer"]).to eq("Proc")
    end

    it "round-trips a nil source_rbs_synthesizer through #to_h as nil" do
      m = described_class.new(id: "ri", version: "0.1.0")
      expect(m.to_h["source_rbs_synthesizer"]).to be_nil
    end

    # ADR-103 WD21 (#3897) — `effect_root:` is one effect-label segment: hyphens inside, no underscores.
    it "accepts a hyphenated effect_root" do
      m = described_class.new(id: "acme-widgets", version: "0.1.0", effect_root: "acme-widgets")
      expect(m.effect_root).to eq("acme-widgets")
    end

    it "rejects an effect_root with an underscore" do
      expect do
        described_class.new(id: "acme-widgets", version: "0.1.0", effect_root: "acme_widgets")
      end.to raise_error(ArgumentError, /effect_root/)
    end

    it "rejects an effect_root with a trailing hyphen" do
      expect do
        described_class.new(id: "acme-widgets", version: "0.1.0", effect_root: "acme-")
      end.to raise_error(ArgumentError, /effect_root/)
    end

    it "coerces consumes hashes into Consumption value objects" do
      m = described_class.new(
        id: "ap",
        version: "0.1.0",
        consumes: [{ plugin_id: "activerecord", name: :model_index }]
      )
      expect(m.consumes.size).to eq(1)
      cm = m.consumes.first
      expect(cm).to be_a(Rigor::Plugin::Manifest::Consumption)
      expect(cm.plugin_id).to eq("activerecord")
      expect(cm.name).to eq(:model_index)
      expect(cm.optional).to be(false)
    end

    it "honours optional: true on consumes entries" do
      m = described_class.new(
        id: "factorybot",
        version: "0.1.0",
        consumes: [{ plugin_id: "activerecord", name: :model_index, optional: true }]
      )
      expect(m.consumes.first.optional).to be(true)
    end

    it "accepts string keys on consumes entries (YAML round-trip)" do
      m = described_class.new(
        id: "ap",
        version: "0.1.0",
        consumes: [{ "plugin_id" => "ar", "name" => "model_index" }]
      )
      expect(m.consumes.first.plugin_id).to eq("ar")
    end

    it "reads a string-keyed optional when no Symbol :optional key is present" do
      m = described_class.new(
        id: "ap",
        version: "0.1.0",
        consumes: [{ plugin_id: "ar", name: :model_index, "optional" => true }]
      )
      expect(m.consumes.first.optional).to be(true)
    end

    it "rejects malformed consumes entries (missing plugin_id or name)" do
      expect do
        described_class.new(id: "ap", version: "0.1.0", consumes: [{ plugin_id: "ar" }])
      end.to raise_error(ArgumentError, /consumes/)
      expect do
        described_class.new(id: "ap", version: "0.1.0", consumes: [{ name: :x }])
      end.to raise_error(ArgumentError, /consumes/)
    end

    it "rejects malformed consumes entries, naming the offending entry" do
      expect do
        described_class.new(id: "ap", version: "0.1.0", consumes: [{ plugin_id: "ar" }])
      end.to raise_error(
        ArgumentError,
        'plugin manifest consumes entry missing plugin_id/name: {plugin_id: "ar"}'
      )
    end

    it "rejects non-Array consumes" do
      expect do
        described_class.new(id: "ap", version: "0.1.0", consumes: "model_index")
      end.to raise_error(ArgumentError, /consumes/)
    end

    it "rejects a consumes entry that is not a Hash or Consumption, naming the offending value" do
      expect do
        described_class.new(id: "ap", version: "0.1.0", consumes: [:not_a_hash])
      end.to raise_error(
        ArgumentError,
        "plugin manifest consumes entry must be a Hash or Consumption, got :not_a_hash"
      )
    end

    it "round-trips produces / consumes through #to_h" do
      m = described_class.new(
        id: "ap",
        version: "0.1.0",
        produces: [:strong_params_validation],
        consumes: [{ plugin_id: "activerecord", name: :model_index, optional: true }]
      )
      expect(m.to_h["produces"]).to eq(["strong_params_validation"])
      expect(m.to_h["consumes"]).to eq(
        [{ "plugin_id" => "activerecord", "name" => "model_index", "optional" => true }]
      )
    end
  end

  describe "type_node_resolvers (ADR-13 slice 2)" do
    let(:pick_resolver_class) do
      Class.new(Rigor::Plugin::TypeNodeResolver) do
        def self.name = "PickResolver"
      end
    end
    let(:omit_resolver_class) do
      Class.new(Rigor::Plugin::TypeNodeResolver) do
        def self.name = "OmitResolver"
      end
    end

    it "defaults to an empty Array" do
      m = described_class.new(id: "ts", version: "0.1.0")
      expect(m.type_node_resolvers).to eq([])
      expect(m.type_node_resolvers).to be_frozen
    end

    it "stores TypeNodeResolver instances in declaration order" do
      pick = pick_resolver_class.new
      omit = omit_resolver_class.new
      m = described_class.new(
        id: "ts", version: "0.1.0",
        type_node_resolvers: [pick, omit]
      )
      expect(m.type_node_resolvers).to eq([pick, omit])
      expect(m.type_node_resolvers).to be_frozen
    end

    it "rejects non-Array type_node_resolvers" do
      expect do
        described_class.new(id: "ts", version: "0.1.0", type_node_resolvers: pick_resolver_class.new)
      end.to raise_error(ArgumentError, /type_node_resolvers must be an Array/)
    end

    it "rejects entries that are not TypeNodeResolver instances" do
      expect do
        described_class.new(id: "ts", version: "0.1.0", type_node_resolvers: ["not-a-resolver"])
      end.to raise_error(ArgumentError, /TypeNodeResolver instances/)
    end

    it "rejects a bare TypeNodeResolver class (instances required)" do
      expect do
        described_class.new(id: "ts", version: "0.1.0", type_node_resolvers: [pick_resolver_class])
      end.to raise_error(ArgumentError, /TypeNodeResolver instances/)
    end

    it "serialises resolver class names through #to_h" do
      m = described_class.new(
        id: "ts", version: "0.1.0",
        type_node_resolvers: [pick_resolver_class.new, omit_resolver_class.new]
      )
      expect(m.to_h["type_node_resolvers"]).to eq(%w[PickResolver OmitResolver])
    end
  end

  describe "block_as_methods (ADR-16 slice 1a)" do
    let(:sinatra_entry) do
      Rigor::Plugin::Macro::BlockAsMethod.new(
        receiver_constraint: "Sinatra::Base",
        method_names: %i[get post put delete]
      )
    end

    it "defaults to an empty Array" do
      m = described_class.new(id: "sinatra", version: "0.1.0")
      expect(m.block_as_methods).to eq([])
      expect(m.block_as_methods).to be_frozen
    end

    it "stores BlockAsMethod entries in declaration order" do
      m = described_class.new(
        id: "sinatra", version: "0.1.0",
        block_as_methods: [sinatra_entry]
      )
      expect(m.block_as_methods).to eq([sinatra_entry])
      expect(m.block_as_methods).to be_frozen
    end

    it "rejects a non-Array block_as_methods argument" do
      expect do
        described_class.new(id: "sinatra", version: "0.1.0", block_as_methods: sinatra_entry)
      end.to raise_error(ArgumentError, /block_as_methods must be an Array/)
    end

    it "rejects entries that are not BlockAsMethod instances" do
      expect do
        described_class.new(id: "sinatra", version: "0.1.0", block_as_methods: ["not-an-entry"])
      end.to raise_error(ArgumentError, /BlockAsMethod instances/)
    end

    it "serialises entries as stable Hashes through #to_h" do
      m = described_class.new(
        id: "sinatra", version: "0.1.0",
        block_as_methods: [sinatra_entry]
      )
      expect(m.to_h["block_as_methods"]).to eq(
        [{
          "receiver_constraint" => "Sinatra::Base",
          "method_names" => %w[get post put delete],
          "self_type" => "receiver_instance",
          "refinements" => []
        }]
      )
    end

    it "treats two manifests with equal block_as_methods as equal" do
      a = described_class.new(id: "sinatra", version: "0.1.0", block_as_methods: [sinatra_entry])
      b = described_class.new(id: "sinatra", version: "0.1.0", block_as_methods: [sinatra_entry])
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
    end
  end

  describe "heredoc_templates (ADR-16 slice 2a)" do
    let(:dry_struct_entry) do
      Rigor::Plugin::Macro::HeredocTemplate.new(
        receiver_constraint: "Dry::Struct",
        method_name: :attribute,
        symbol_arg_position: 0,
        emit: [{ name: "\#{name}", returns: "Object" }]
      )
    end

    it "defaults to an empty Array" do
      m = described_class.new(id: "drystruct", version: "0.1.0")
      expect(m.heredoc_templates).to eq([])
      expect(m.heredoc_templates).to be_frozen
    end

    it "stores HeredocTemplate entries in declaration order" do
      m = described_class.new(
        id: "drystruct", version: "0.1.0",
        heredoc_templates: [dry_struct_entry]
      )
      expect(m.heredoc_templates).to eq([dry_struct_entry])
      expect(m.heredoc_templates).to be_frozen
    end

    it "rejects a non-Array heredoc_templates argument" do
      expect do
        described_class.new(id: "drystruct", version: "0.1.0", heredoc_templates: dry_struct_entry)
      end.to raise_error(ArgumentError, /heredoc_templates must be an Array/)
    end

    it "rejects entries that are not HeredocTemplate instances" do
      expect do
        described_class.new(id: "drystruct", version: "0.1.0", heredoc_templates: ["not-an-entry"])
      end.to raise_error(ArgumentError, /HeredocTemplate instances/)
    end

    it "serialises entries as stable Hashes through #to_h" do
      m = described_class.new(
        id: "drystruct", version: "0.1.0",
        heredoc_templates: [dry_struct_entry]
      )
      expect(m.to_h["heredoc_templates"]).to eq(
        [{
          "receiver_constraint" => "Dry::Struct",
          "method_name" => "attribute",
          "symbol_arg_position" => 0,
          "emit" => [{ "name" => "\#{name}", "returns" => "Object" }],
          "class_level_emit" => []
        }]
      )
    end

    it "treats two manifests with equal heredoc_templates as equal" do
      a = described_class.new(id: "drystruct", version: "0.1.0", heredoc_templates: [dry_struct_entry])
      b = described_class.new(id: "drystruct", version: "0.1.0", heredoc_templates: [dry_struct_entry])
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
    end
  end

  describe "trait_registries (ADR-16 slice 3a)" do
    let(:devise_entry) do
      Rigor::Plugin::Macro::TraitRegistry.new(
        receiver_constraint: "ActiveRecord::Base",
        method_name: :devise,
        symbol_arg_position: :rest,
        modules_by_symbol: { database_authenticatable: "Devise::Models::DatabaseAuthenticatable" },
        always_included: ["Devise::Models::Authenticatable"]
      )
    end

    it "defaults to an empty Array" do
      m = described_class.new(id: "devise", version: "0.1.0")
      expect(m.trait_registries).to eq([])
      expect(m.trait_registries).to be_frozen
    end

    it "stores TraitRegistry entries in declaration order" do
      m = described_class.new(
        id: "devise", version: "0.1.0",
        trait_registries: [devise_entry]
      )
      expect(m.trait_registries).to eq([devise_entry])
      expect(m.trait_registries).to be_frozen
    end

    it "rejects a non-Array trait_registries argument" do
      expect do
        described_class.new(id: "devise", version: "0.1.0", trait_registries: devise_entry)
      end.to raise_error(ArgumentError, /trait_registries must be an Array/)
    end

    it "rejects entries that are not TraitRegistry instances" do
      expect do
        described_class.new(id: "devise", version: "0.1.0", trait_registries: ["not-an-entry"])
      end.to raise_error(ArgumentError, /TraitRegistry instances/)
    end

    it "serialises entries as stable Hashes through #to_h" do
      m = described_class.new(
        id: "devise", version: "0.1.0",
        trait_registries: [devise_entry]
      )
      expect(m.to_h["trait_registries"]).to eq(
        [{
          "receiver_constraint" => "ActiveRecord::Base",
          "method_name" => "devise",
          "symbol_arg_position" => "rest",
          "modules_by_symbol" => { "database_authenticatable" => "Devise::Models::DatabaseAuthenticatable" },
          "always_included" => ["Devise::Models::Authenticatable"]
        }]
      )
    end

    it "treats two manifests with equal trait_registries as equal" do
      a = described_class.new(id: "devise", version: "0.1.0", trait_registries: [devise_entry])
      b = described_class.new(id: "devise", version: "0.1.0", trait_registries: [devise_entry])
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
    end
  end

  # Pins the exact reject message of every Array-of-X field. The thirteen validators delegate to one
  # `validate_array_of!`, so the message format and each per-field label live in a single place; this table guards
  # against any of them drifting (the messages are part of the plugin-author experience even though no analysis path
  # exercises them).
  describe "array-field validation messages" do
    [
      [:produces, [123], "Symbol/String"],
      [:owns_receivers, [""], "non-empty String"],
      [:open_receivers, [""], "non-empty String"],
      [:rbs_complete_ancestors, [""], "non-empty String"],
      [:rbs_complete_extends, [""], "non-empty String"],
      [:type_node_resolvers, [:x], "Rigor::Plugin::TypeNodeResolver instances"],
      [:block_as_methods, [:x], "Rigor::Plugin::Macro::BlockAsMethod instances"],
      [:heredoc_templates, [:x], "Rigor::Plugin::Macro::HeredocTemplate instances"],
      [:nested_class_templates, [:x], "Rigor::Plugin::Macro::NestedClassTemplate instances"],
      [:trait_registries, [:x], "Rigor::Plugin::Macro::TraitRegistry instances"],
      [:hkt_registrations, [:x], "Rigor::Inference::HktRegistry::Registration instances"],
      [:hkt_definitions, [:x], "Rigor::Inference::HktRegistry::Definition instances"],
      [:signature_paths, [""], "non-empty String"],
      [:protocol_contracts, [:x], "Rigor::Plugin::ProtocolContract instances"],
      [:additional_initializers, [:x], "Rigor::Plugin::AdditionalInitializer instances"]
    ].each do |field, bad_value, label|
      it "rejects a bad #{field} with the uniform message" do
        expect do
          described_class.new(**{ id: "x", version: "0.1.0", field => bad_value })
        end.to raise_error(
          ArgumentError,
          "plugin manifest #{field} must be an Array of #{label}, got #{bad_value.inspect}"
        )
      end
    end
  end
end
