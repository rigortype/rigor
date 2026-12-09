# frozen_string_literal: true

# Issue #3597 — an interface member a plugin supplies as a SYNTHETIC method (ADR-16 Tier C), end to end.
# `rigor-dry-struct` emits a reader for each `attribute :name, T`; no `def` and no RBS declares it. An `Address`
# passed to a parameter whose interface requires `city` has the method, so `call.argument-type-mismatch` must not
# report it (`MethodDispatcher.plugin_member_possible?`, the synthetic-method half).

require "spec_helper"
require "fileutils"
require "tmpdir"

unless defined?(DRY_STRUCT_PLUGIN_LIB)
  DRY_STRUCT_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-dry-struct/lib", __dir__)
end
$LOAD_PATH.unshift(DRY_STRUCT_PLUGIN_LIB) unless $LOAD_PATH.include?(DRY_STRUCT_PLUGIN_LIB)
require "rigor-dry-struct"

RSpec.describe "an interface parameter and a reader the dry-struct plugin synthesises (#3597)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::DryStruct }

  let(:files) do
    {
      "sig/atlas.rbs" => <<~RBS
        module Dry
          class Struct
            def self.attribute: (Symbol, untyped) -> void
          end
        end
        module Types
          String: untyped
        end
        interface _Located
          def city: () -> untyped
        end
        interface _Quacker
          def quack: () -> String
        end
        class Address < Dry::Struct
        end
        class Atlas
          def place: (_Located item) -> void
          def hear: (_Quacker item) -> void
        end
      RBS
    }
  end

  let(:source) do
    <<~RUBY
      class Address < Dry::Struct
        attribute :city, Types::String
      end
      address = Address.new
      atlas = Atlas.new
      atlas.place(address)
      atlas.hear(address)
    RUBY
  end

  it "is silent for the synthesised reader and reports a method nothing supplies" do
    result = run_plugin(source: source, files: files, signature_paths: ["sig"])
    # Line 7 is the control: `Address` is a class the check does speak about in this run.
    expect(result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map(&:line)).to eq([7])
  end
end
