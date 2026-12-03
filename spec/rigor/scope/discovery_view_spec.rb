# frozen_string_literal: true

require "spec_helper"

# ADR-134 invariant I1 (slice S2) — the recording view's pinned surface: each public method names the row it files,
# and a message outside the surface is answered by the table and filed as a whole-table read.
RSpec.describe Rigor::Scope::DiscoveryView do
  # Stands for `Rigor::ReadAudit`: it keeps what a view files.
  let(:audit) do
    Class.new do
      attr_reader :rows, :scans

      def initialize
        @rows = []
        @scans = []
      end

      def file(member, key, inner) = @rows << [member, key, inner].compact

      def file_scan(member, key, method, site) = @scans << [member, key, method, site]
    end.new
  end
  let(:table) { { "Foo" => { bar: 1, baz: 2 }, "List" => %w[a b], "Names" => Set[:x] }.freeze }
  let(:view) { described_class.new(:members, table, audit) }
  # A table whose entries are not nested tables.
  let(:flat) { described_class.new(:lists, { "List" => %w[a b], "Other" => %w[c] }.freeze, audit) }

  # What a view answers without reading an entry: identity, class tests, and the plumbing the audit reaches it by.
  let(:rowless) do
    described_class::META + %i[hash eql? __table__ __member__ respond_to_missing? method_missing]
  end

  describe "the pinned surface" do
    it "is exactly ROW_RULES: a public method with no row rule fails here" do
      surface = described_class.public_instance_methods(false) - rowless

      expect(surface).to match_array(described_class::ROW_RULES.keys)
      expect(described_class::ROW_RULES.values.uniq).to match_array(%i[point empty scan])
    end

    it "is exactly ROW_RULES for a bucket" do
      bucket = described_class::Bucket
      surface = bucket.public_instance_methods(false) - (rowless - [:__member__])

      expect(surface).to match_array(bucket::ROW_RULES.keys)
    end

    it "inherits no reader: the view is not an Object, a Hash or a Set" do
      expect(described_class.ancestors).to eq([described_class, BasicObject])
      expect(Hash === view).to be(false) # rubocop:disable Style/CaseEquality
    end
  end

  describe "a keyed read" do
    it "files (member, key) for an entry with no nested table, hit or miss" do
      expect(flat["List"]).to eq(%w[a b])
      expect(flat["Absent"]).to be_nil
      expect(flat.fetch("List")).to eq(%w[a b])
      expect(flat.fetch("Absent", :none)).to eq(:none)

      expect(audit.rows).to eq([[:lists, "List"], [:lists, "Absent"], [:lists, "List"], [:lists, "Absent"]])
    end

    it "files the miss of a fetch that raises" do
      expect { flat.fetch("Gone") }.to raise_error(KeyError)

      expect(audit.rows).to eq([[:lists, "Gone"]])
    end

    it "files (member, key) for key? and include?, which read no value" do
      expect(flat.key?("List")).to be(true)
      expect(flat.include?("Absent")).to be(false)

      expect(audit.rows).to eq([[:lists, "List"], [:lists, "Absent"]])
    end

    # ADR-134 WD1: a miss files the row a hit files. In a table of nested tables that row is the bucket's presence.
    it "files (member, key, PRESENT) for a hit and for a miss in a table of nested tables" do
      present = described_class::PRESENT
      view["Foo"]
      expect(view["Absent"]).to be_nil
      expect(view.fetch("Absent", :none)).to eq(:none)
      expect { view.fetch("Gone") }.to raise_error(KeyError)
      expect([view.key?("Foo"), view.include?("Absent")]).to eq([true, false])

      expect(audit.rows).to eq(%w[Foo Absent Absent Gone Foo Absent].map { |key| [:members, key, present] })
    end

    it "files (member, key) for a miss in an empty table, which has no entry to tell its shape by" do
      empty = described_class.new(:members, {}.freeze, audit)

      expect(empty["Absent"]).to be_nil
      expect(audit.rows).to eq([[:members, "Absent"]])
    end

    it "files the bucket's presence and answers a child view for a nested table" do
      bucket = view["Foo"]

      expect(audit.rows).to eq([[:members, "Foo", described_class::PRESENT]])
      expect(Hash === bucket).to be(false) # rubocop:disable Style/CaseEquality
      expect(view["Foo"]).to equal(bucket)
      expect(view["Names"].include?(:x)).to be(true)
      expect(audit.rows.last).to eq([:members, "Names", :x])
    end

    it "files (member, key, inner) for a bucket's keyed reads, hit or miss" do
      bucket = view["Foo"]
      audit.rows.clear

      expect([bucket[:bar], bucket[:nope], bucket.fetch(:baz), bucket.key?(:bar), bucket.include?(:nope)])
        .to eq([1, nil, 2, true, false])
      expect(audit.rows).to eq(%i[bar nope baz bar nope].map { |inner| [:members, "Foo", inner] })
    end

    it "files each level of a dig" do
      expect(view.dig("Foo", :bar)).to eq(1)
      expect(view.dig("Absent", :bar)).to be_nil
      expect(view.dig("List", 0)).to eq("a")

      expect(audit.rows).to eq([[:members, "Foo", described_class::PRESENT], [:members, "Foo", :bar],
                                [:members, "Absent", described_class::PRESENT], [:members, "List"]])
    end
  end

  describe "a read of more than one entry" do
    it "files (member, EMPTY) for empty?" do
      expect(view.empty?).to be(false)

      expect(audit.rows).to eq([[:members, described_class::EMPTY]])
    end

    it "files (member, key, ALL) when a bucket is enumerated" do
      bucket = view["Foo"]
      audit.rows.clear

      expect([bucket.keys, bucket.size, bucket.any? { |_, value| value > 1 }]).to eq([%i[bar baz], 2, true])
      expect(audit.rows).to eq([[:members, "Foo", described_class::ALL]] * 3)
    end

    it "files (member, ALL) under the site a scan names" do
      expect(view.scan("census")).to equal(table)

      expect(audit.scans).to eq([[:members, described_class::ALL, :scan, "census"]])
    end

    # Logging mode seals nothing: every message a Hash answers is answered, and filed with its name.
    it "answers an unpinned message from the table and files it as a whole-table read" do
      plain = %i[keys values size length count any? none? to_a to_h to_hash dup each_key each_value each_pair]
      blocks = %i[each select reject map filter_map transform_values min_by group_by sum]
      plain.each { |name| view.__send__(name) }
      blocks.each { |name| view.__send__(name) { 1 } }
      view.merge({})

      expect(audit.scans).to eq([*plain, *blocks, :merge].map { |name| [:members, described_class::ALL, name, nil] })
      expect(audit.rows).to eq([])
      expect(view.keys).to eq(table.keys)
      expect({ "Extra" => 1 }.merge(view).keys).to eq(["Extra", *table.keys])
    end

    it "raises NoMethodError for a message the table does not answer either" do
      expect { view.no_such_reader }.to raise_error(NoMethodError)
      expect(audit.scans).to eq([])
    end
  end

  describe "what reads no entry" do
    it "compares and hashes by identity" do
      twin = described_class.new(:members, table, audit)

      expect(view == twin).to be(false)
      expect(view.eql?(view)).to be(true)
      expect({ view => 1 }[twin]).to be_nil
      expect({ view => 1 }[view]).to eq(1)
    end

    it "answers the table's class tests without a row" do
      expect([view.nil?, view.is_a?(Hash), view.frozen?, view.respond_to?(:each_key), view.class])
        .to eq([false, true, true, true, Hash])
      expect(audit.rows + audit.scans).to eq([])
    end
  end
end
