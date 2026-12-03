# frozen_string_literal: true

require "spec_helper"
require "rigor/read_audit/report"

# ADR-134 slice S2 — how the census judges a filed row against the consumer's ADR-46 edges, on rows, edges and
# contributors written out by hand.
RSpec.describe Rigor::ReadAudit::Report do
  let(:view) { Rigor::Scope::DiscoveryView }
  let(:record_class) { Rigor::Analysis::DependencyRecorder::Record }
  let(:contributors) do
    Rigor::ReadAudit::Contributors.new.tap do |table|
      table.add([[:discovered_def_nodes, "Foo", view::PRESENT], [:discovered_def_nodes, "Foo", :bar]], "a.rb")
      table.add([[:discovered_def_nodes, "Foo", view::PRESENT], [:discovered_def_nodes, "Foo", :baz]], "b.rb")
      table.add([[:discovered_def_nodes, "Own", :mine]], "c.rb")
      table.add([[:discovered_superclasses, "Foo", nil]], "a.rb")
    end
  end

  def record(sources: [], missing: [])
    record_class.new(consumer: "c.rb", sources: sources.to_set, missing: missing.to_set, symbol_sources: {},
                     ancestry_sources: Set[])
  end

  # The report of one window of `c.rb` that filed `rows` and closed with `record`.
  def report(rows, record, replayed: nil)
    log = Rigor::ReadAudit.audit(sites: false) do
      Rigor::ReadAudit.window("c.rb") do |window|
        rows.each { |member, key, inner| Rigor::ReadAudit.file(member, key, inner) }
        window.replays[replayed] = true if replayed
        window.records << record
      end
    end
    described_class.new(log, contributors)
  end

  def coverage(row, **edges) = report([row], record(**edges)).rows.first.coverage

  describe "a row's coverage" do
    let(:bar) { [:discovered_def_nodes, "Foo", :bar] }

    it "is :path when the consumer holds an edge to every other contributor" do
      expect(coverage(bar, sources: ["a.rb"])).to eq(:path)
      expect(coverage([:discovered_def_nodes, "Foo", nil], sources: ["a.rb"])).to eq(:none)
      expect(coverage([:discovered_def_nodes, "Foo", nil], sources: %w[a.rb b.rb])).to eq(:path)
    end

    it "is :own when no other file contributes" do
      expect(coverage([:discovered_def_nodes, "Own", :mine])).to eq(:own)
    end

    it "is :name when only a name-keyed edge names the entry, whatever its kind" do
      expect(coverage(bar, missing: ["method:Foo#bar"])).to eq(:name)
      expect(coverage(bar, missing: ["visibility:*#bar"])).to eq(:name)
      expect(coverage([:discovered_superclasses, "Foo", nil], missing: ["class:Foo"])).to eq(:name)
      expect(coverage([:discovered_def_nodes, "Foo", view::PRESENT], missing: ["method:Foo#other"])).to eq(:name)
    end

    it "is :none when no edge covers a present entry" do
      expect(coverage(bar)).to eq(:none)
      expect(coverage(bar, sources: ["b.rb"], missing: ["method:Foo#baz", "class:Bar"])).to eq(:none)
    end

    it "splits an absent entry by whether a name-keyed edge names it" do
      absent = [:discovered_def_nodes, "Foo", :nope]

      expect(coverage(absent, missing: ["method:Foo#nope"])).to eq(:absent_named)
      expect(coverage(absent)).to eq(:absent_unnamed)
      helper = [:discovered_def_nodes, "<toplevel>", :helper]
      expect(coverage(helper, missing: ["toplevel:helper"])).to eq(:absent_named)
      expect(coverage(helper, missing: ["toplevel:other"])).to eq(:absent_unnamed)
      expect(coverage([:discovered_def_nodes, "<toplevel>", nil], missing: ["toplevel:other"])).to eq(:absent_named)
      expect(coverage([:discovered_def_nodes, "<toplevel>", nil], missing: ["method:Foo#other"])).to eq(:absent_unnamed)
    end

    it "is :unmodelled for a member with no fold part, and for an absent entry of a member with another part" do
      expect(coverage([:class_ivars, "Foo", nil])).to eq(:unmodelled)
      expect(coverage([:in_source_constants, "LIMIT", nil])).to eq(:unmodelled)
    end
  end

  describe "what it reports" do
    it "lists the keyed rows no edge covers, and leaves a whole-table read to the scan sites" do
      found = report([[:discovered_def_nodes, "Foo", :bar], [:discovered_def_nodes, view::ALL, nil],
                      [:discovered_def_nodes, view::EMPTY, nil]], record)

      expect(found.rows.map(&:kind)).to eq(%i[inner table_all empty])
      expect(found.uncovered.map { |row| [row.member, row.key, row.inner, row.others] })
        .to eq([[:discovered_def_nodes, "Foo", :bar, 1]])
      expect(found.tally.fetch(:discovered_def_nodes))
        .to eq(inner: { none: 1 }, table_all: { none: 1 }, empty: { none: 1 })
      expect(found.clean?).to be(false)
    end

    it "lists an edge to a file no keyed row names, and marks one a memo hit replayed" do
      replayed = Rigor::Analysis::DependencyRecorder::ReadSet.new(reads: Set[["b.rb", nil]], missing: Set[])
      found = report([[:discovered_def_nodes, "Foo", :bar], [:discovered_def_nodes, view::ALL, nil]],
                     record(sources: %w[a.rb b.rb z.rb]), replayed: replayed)

      expect(found.unexplained_edges.map { |edge| [edge.path, edge.replayed] }).to eq([["b.rb", true], ["z.rb", false]])
      expect(found.uncovered).to eq([])
      expect(found.clean?).to be(false)
    end

    # A row every folded file contributes to names every file, as a whole-table read does.
    it "lets a row every file contributes to explain no edge, and counts it" do
      everywhere = Rigor::ReadAudit::Contributors.new(2).tap do |table|
        table.add([[:discovered_parameter_envelopes, "<marker>", nil]], "a.rb")
        table.add([[:discovered_parameter_envelopes, "<marker>", nil]], "b.rb")
        table.add([[:discovered_def_nodes, "Foo", :bar]], "a.rb")
      end
      marker = [:discovered_parameter_envelopes, "<marker>", nil]
      found = lambda do |rows|
        log = Rigor::ReadAudit.audit(sites: false) do
          Rigor::ReadAudit.window("c.rb") do |window|
            rows.each { |row| Rigor::ReadAudit.file(*row) }
            window.records << record(sources: %w[a.rb b.rb])
          end
        end
        described_class.new(log, everywhere)
      end

      expect(found.call([marker]).unexplained_edges.map(&:path)).to eq(%w[a.rb b.rb])
      expect(found.call([marker, [:discovered_def_nodes, "Foo", :bar]]).unexplained_edges.map(&:path)).to eq(["b.rb"])
      expect(found.call([marker]).universal_rows).to eq(marker => 1)
    end

    it "counts the rows filed outside every window" do
      log = Rigor::ReadAudit.audit(sites: false) do
        Rigor::ReadAudit.file(:discovered_def_nodes, "Foo", :bar)
        Rigor::ReadAudit.file_scan(:discovered_classes, view::ALL, :keys, nil)
        Rigor::ReadAudit.window("c.rb") { Rigor::ReadAudit.file(:discovered_superclasses, "Foo", nil) }
      end

      expect(described_class.new(log, contributors).outside_rows).to eq(discovered_def_nodes: 1, discovered_classes: 1)
    end

    it "is clean when every keyed row is covered and every edge explained" do
      found = report([[:discovered_def_nodes, "Foo", :bar], [:discovered_def_nodes, "Foo", :nope]],
                     record(sources: ["a.rb"]))

      expect(found.clean?).to be(true)
      expect(found.absent_unnamed.size).to eq(1)
    end

    it "skips a window that closed with no record" do
      log = Rigor::ReadAudit.audit(sites: false) do
        Rigor::ReadAudit.window("c.rb") { Rigor::ReadAudit.file(:discovered_def_nodes, "Foo", :bar) }
      end

      expect(described_class.new(log, contributors).rows).to eq([])
    end
  end
end
