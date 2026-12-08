# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/scope/surface_write"

# ADR-137 WD1 (#3774 slice S1) — the surface-write row: plain frozen data, read only through these functions.
RSpec.describe Rigor::Scope::SurfaceWrite do
  def call_node(source) = Prism.parse(source).value.statements.body.last

  def row(**overrides)
    described_class.build(call_node("x = 1\nfoo(:a)"), verb: :define_method, side: :instance, kind: :table,
                                                       target: [:const, %w[Page]], payload: [:names, [:a]],
                                                       **overrides)
  end

  it "files the site, the verb as a String and the cell, deep-frozen" do
    built = row

    expect(built).to eq([6, 2, "define_method", :instance, :table, [:const, ["Page"]], [:names, [:a]]])
    expect(Ractor.shareable?(built)).to be(true)
    expect([described_class.start_offset(built), described_class.line(built), described_class.verb(built),
            described_class.side(built), described_class.kind(built)]).to eq([6, 2, "define_method", :instance, :table])
    expect([described_class.target(built), described_class.payload(built)])
      .to eq([[:const, ["Page"]], [:names, [:a]]])
  end

  it "calls a row unbounded only when no bound reaches its target and its names are not known" do
    expect(described_class.unbounded?(row(target: described_class::TOP, payload: described_class::EVERY))).to be(true)
    expect(described_class.unbounded?(row(target: described_class::TOP))).to be(false)
    expect(described_class.unbounded?(row(payload: described_class::EVERY))).to be(false)
    expect(described_class.top?(row(target: described_class::TOP))).to be(true)
    expect(described_class.every?(row(payload: described_class::EVERY))).to be(true)
  end

  it "files a classifier failure as one unbounded row" do
    unclassified = described_class::UNCLASSIFIED

    expect(described_class.unbounded?(unclassified)).to be(true)
    expect(described_class.unclassified?(unclassified)).to be(true)
    expect(Ractor.shareable?(unclassified)).to be(true)
    expect(described_class.describe(unclassified)).to eq("a file the surface-write classifier could not read")
  end

  it "describes a row for `rigor doctor`" do
    expect(described_class.describe(row(target: described_class::TOP, payload: described_class::EVERY)))
      .to eq("define_method on a receiver no bound reaches, with a computed name or module")
    expect(described_class.describe(row(target: [:sub, [:const, %w[Base]]])))
      .to eq("define_method on Base or a subclass, naming a")
    expect(described_class.describe(row(verb: :include, target: [:mixers, [:const, %w[T]], "included"],
                                        payload: [:closure, [%w[T::Loud Loud]]])))
      .to eq("include on what mixes in T (included), mixing in T::Loud")
    expect(described_class.describe(row(target: [:inst, [:fresh, nil]])))
      .to eq("define_method on an instance of a class made at the site, naming a")
  end

  it "describes an evaluator's row as an evaluation" do
    expect(described_class.describe(row(verb: :class_eval, target: described_class::TOP,
                                        payload: described_class::EVERY)))
      .to eq("string evaluation on a receiver no bound reaches (class_eval, or a block passed to it)")
    expect(described_class.describe(row(verb: :instance_exec, payload: described_class::EVERY)))
      .to eq("evaluation of a passed block on Page (instance_exec)")
    expect(described_class.describe(row(verb: :new, target: [:const, %w[K]], payload: described_class::EVERY)))
      .to eq("evaluation of a passed block on K (new)")
  end
end
