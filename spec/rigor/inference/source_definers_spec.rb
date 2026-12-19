# frozen_string_literal: true

require "spec_helper"

# ADR-140 WD1 (#3790, slice S2) — the reader's own edges. What it answers, and that each edge re-checks a caller, is
# `spec/rigor/analysis/source_definers_incremental_spec.rb`'s.
RSpec.describe Rigor::Inference::SourceDefiners do
  def edges(name, member)
    accumulator = Rigor::Analysis::DependencyRecorder.record_for("a.rb") do
      expect(described_class.reader(Rigor::Scope.empty).call(name, member)).to be(false)
    end
    accumulator.missing.to_a
  end

  it "is absent without a scope, so nothing is proven from silence" do
    expect(described_class.reader(nil)).to be_nil
  end

  it "files an edge for each place the member may appear, though every answer was no" do
    expect(edges("String", :to_int)).to include("defines:to_int", "class:String", "mark:String", "subclass_of:String",
                                                "subclass_of:*")
  end

  it "asks a root for itself alone" do
    expect(edges("Kernel", :to_int)).to include("defines:to_int", "class:Kernel", "mark:Kernel")
    expect(edges("Kernel", :to_int).grep(/subclass_of/)).to be_empty
  end

  it "asks a module for itself alone, since no class is below one" do
    expect(edges("Comparable", :to_int)).to include("defines:to_int", "class:Comparable", "mark:Comparable")
    expect(edges("Comparable", :to_int).grep(/subclass_of/)).to be_empty
  end

  # `ObjectMixins` files the key's class edge as well; the mark edge is the open-surface question's own.
  it "asks Object for a top-level include too" do
    key = Rigor::Inference::ObjectMixins::TOPLEVEL_INCLUDE_KEY
    expect(edges("Object", :to_int)).to include("class:#{key}", "mark:#{key}")
  end

  # A fresh environment is a fresh memo.
  def fresh_scope = Rigor::Scope.empty(environment: Rigor::Environment.new)

  def with_tables(scope, **tables) = scope.with_discovery(scope.discovery.with(**tables))

  def defining(scope, name)
    methods = { "Other" => { name => :instance } }
    with_tables(scope, discovered_methods: methods, possible_discovered_methods: methods)
  end

  it "computes one answer a run, and files its edges for each file that asks" do
    allow(Rigor::Inference::RefinedDispatch::OwnMethod).to receive(:each_subclass).and_call_original
    scope = fresh_scope
    asked = %w[a.rb b.rb].map do |path|
      Rigor::Analysis::DependencyRecorder.record_for(path) { described_class.reader(scope).call("String", :to_int) }
    end

    expect(Rigor::Inference::RefinedDispatch::OwnMethod).to have_received(:each_subclass).once
    expect(asked.first.missing).to include("defines:to_int", "subclass_of:*")
    expect(asked.last.missing).to eq(asked.first.missing)
  end

  it "answers each member apart, and each class" do
    reader = described_class.reader(defining(fresh_scope, :to_str))
    expect([reader.call("String", :to_int), reader.call("String", :to_str)]).to eq([false, true])
    reader = described_class.reader(with_tables(fresh_scope, discovered_includes: { "String" => ["Elsewhere"] }))
    expect([reader.call("Integer", :to_str), reader.call("String", :to_str)]).to eq([false, true])
  end

  it "keeps the answers of two projects apart where no run names them, though neither holds a def" do
    none = fresh_scope
    some = defining(none, :to_int)
    expect([none, some].map { |scope| described_class.reader(scope).call("String", :to_int) }).to eq([false, true])
  end
end
