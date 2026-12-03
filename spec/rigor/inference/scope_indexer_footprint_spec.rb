# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# ADR-134 invariant I4 (slice S2, measurement O4) — the per-file discovery index is a function of the file's bytes
# and of its footprint in the project world. Each example edits a file OTHER than the consumer and requires every
# entry of the consumer's index that moved to be accounted for: by the project entry at the same key (a `fold`
# member), by the header anchors, or by a row the consumer's builder filed (a `file_derived` member).
# `spec/support/footprint_harness.rb` defines the two checks.
#
# The name-agreement half of I4 (a per-file index names its own declarations as the fold does) is slice F4's:
# `spec/integration/compact_header_anchor_spec.rb`.
RSpec.describe "ScopeIndexer per-file index footprint (ADR-134 I4)", type: :runner do
  include FootprintHarness

  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-footprint-")) }
  let(:shared) { "class Shared\n  def own = other\nend\n" }

  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  def write(relative, body)
    path = File.join(tmp, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end

  # Observes `lib/consumer.rb` before and after `lib/other.rb` becomes `edited`.
  def perturb(consumer:, other:, edited:)
    write("lib/consumer.rb", consumer)
    write("lib/other.rb", other)
    before = observe(tmp, "lib/consumer.rb")
    write("lib/other.rb", edited)
    [before, observe(tmp, "lib/consumer.rb")]
  end

  def index_moved(before, after, members = Rigor::Scope::DiscoveryIndex::WorldRegistry.viewed_members)
    moved_rows(before.index, after.index, members)
  end

  describe "key correspondence of the fold members" do
    it "holds when another file edits a def body" do
      before, after = perturb(consumer: shared, other: "class Shared\n  def other = 1\nend\n",
                              edited: "class Shared\n  def other = \"s\"\nend\n")

      expect(index_moved(before, after)).to include([:discovered_def_nodes, "Shared", :other])
      expect(correspondence_violations(before, after)).to eq([])
    end

    it "holds when another file adds an include to a class the consumer reopens" do
      before, after = perturb(consumer: shared, other: "module Helper\nend\n\nclass Shared\n  def other = 1\nend\n",
                              edited: "module Helper\nend\n\nclass Shared\n  include Helper\n  def other = 1\nend\n")

      expect(index_moved(before, after)).to include([:discovered_includes, "Shared", nil])
      expect(correspondence_violations(before, after)).to eq([])
    end

    it "holds when another file adds an extend, whose fold derives singleton entries" do
      helper = "module Helper\n  def build = 1\nend\n"
      before, after = perturb(consumer: shared, other: "#{helper}\nclass Shared\nend\n",
                              edited: "#{helper}\nclass Shared\n  extend Helper\nend\n")

      expect(index_moved(before, after)).to include([:discovered_extends, "Shared", nil])
      expect(correspondence_violations(before, after)).to eq([])
    end

    it "holds when another file contests a slot the consumer defines" do
      before, after = perturb(consumer: shared, other: "class Shared\nend\n",
                              edited: "class Shared\n  if ENV[\"X\"]\n    def own = 2\n  end\nend\n")

      expect(index_moved(before, after)).not_to eq([])
      expect(correspondence_violations(before, after)).to eq([])
    end

    it "holds when another file gives a class a Class.new superclass" do
      before, after = perturb(consumer: "class Shared\n  def own = Made.new\nend\n",
                              other: "class Base\nend\n\nMade = Class.new\n",
                              edited: "class Base\nend\n\nMade = Class.new(Base)\n")

      expect(index_moved(before, after)).to include([:discovered_parameter_envelopes, "Made", :"<meta-superclass>"])
      expect(correspondence_violations(before, after)).to eq([])
    end

    # Slice F4's shape: `class Outer::Leaf` in `module Wrap` is `::Outer::Leaf` until a `Wrap::Outer` exists. The
    # consumer's entries move under a key no other file names, and the anchor row is what accounts for them.
    it "is accounted for by the header anchors when another file re-anchors the consumer's compact header" do
      leaf = "module Wrap\n  class Outer::Leaf\n    def leaf = 1\n  end\nend\n"
      before, after = perturb(consumer: leaf, other: "class Outer\nend\n",
                              edited: "class Outer\nend\n\nmodule Wrap\n  class Outer\n  end\nend\n")

      expect(before.seed[:header_anchors]).not_to eq(after.seed[:header_anchors])
      expect(index_moved(before, after).map { |row| row[1] }).to include("Outer::Leaf", "Wrap::Outer::Leaf")
      expect(reanchored_names(before, after)).to eq(Set["Outer::Leaf", "Wrap::Outer::Leaf"])
      expect(correspondence_violations(before, after)).to eq([])
    end

    # A moved anchor accounts for the names it moved between and for nothing else.
    it "still reports an entry under another key when an anchor moved" do
      leaf = "module Wrap\n  class Outer::Leaf\n    def leaf = 1\n  end\nend\n"
      before, after = perturb(consumer: leaf, other: "class Outer\nend\n",
                              edited: "class Outer\nend\n\nmodule Wrap\n  class Outer\n  end\nend\n")
      superclasses = after.index.fetch(:discovered_superclasses, {}).merge("Stray" => "Base")
      strayed = after.with(index: after.index.merge(discovered_superclasses: superclasses))

      expect(correspondence_violations(before, strayed)).to eq([[:discovered_superclasses, "Stray", nil]])
      # An anchor that moved for a class the consumer does not declare accounts for nothing in its index.
      foreign = [before, after].map { |seen| seen.with(index: seen.index.merge(discovered_classes: {})) }
      expect(correspondence_violations(*foreign).map { |row| row[1] }).to include("Outer::Leaf", "Wrap::Outer::Leaf")
    end
  end

  describe "the builder reads of the file-derived members" do
    # The class-ivar builder types the consumer's own write through another file's method.
    let(:box) { "class Box\n  def fill\n    @value = Maker.make\n  end\nend\n" }
    let(:maker) { "class Maker\n  def self.make = 1\nend\n" }
    let(:edited_maker) { "class Maker\n  def self.make = \"s\"\nend\n" }
    let(:maker_row) { [:discovered_singleton_def_nodes, "Maker", :make] }

    it "meets a moved project row when the method an ivar write is typed through changes its return" do
      before, after = perturb(consumer: box, other: maker, edited: edited_maker)

      expect(index_moved(before, after, [:class_ivars])).to eq([[:class_ivars, "Box", :@value]])
      expect(before.rows.fetch(:class_ivars)).to include(maker_row)
      expect(builder_violations(before, after)).to eq([])
    end

    # The three ways the check could pass with nothing behind it, each of which it must report.
    it "reports the move when the builder files nothing" do
      builder = Rigor::Inference::ScopeIndexer::ClassIvarIndex
      allow(builder).to receive(:build_class_ivar_index).and_wrap_original do |original, *args, **options|
        Rigor::ReadAudit.with_fault(:*) { original.call(*args, **options) }
      end
      before, after = perturb(consumer: box, other: maker, edited: edited_maker)

      expect(before.rows.fetch(:class_ivars)).to eq([])
      expect(builder_violations(before, after)).to eq([[:class_ivars, "Box", :@value]])
    end

    it "reports the move when the one row that meets it is taken away" do
      before, after = perturb(consumer: box, other: maker, edited: edited_maker)
      without = before.with(rows: before.rows.merge(class_ivars: before.rows.fetch(:class_ivars) - [maker_row]))

      expect(builder_violations(without, after)).to eq([[:class_ivars, "Box", :@value]])
    end

    it "reports the move when the builder read only the bucket's presence" do
      before, after = perturb(consumer: box, other: maker, edited: edited_maker)
      present = [[:discovered_singleton_def_nodes, "Maker", Rigor::Scope::DiscoveryView::PRESENT]]

      expect(builder_violations(before.with(rows: { class_ivars: present }), after))
        .to eq([[:class_ivars, "Box", :@value]])
    end

    it "reports the move when only another part's builder, or a whole-table read, names the member" do
      before, after = perturb(consumer: box, other: maker, edited: edited_maker)
      elsewhere = { class_cvars: [maker_row],
                    class_ivars: [[:discovered_singleton_def_nodes, Rigor::Scope::DiscoveryView::ALL, nil]] }

      expect(builder_violations(before.with(rows: elsewhere), after)).to eq([[:class_ivars, "Box", :@value]])
    end

    it "moves nothing when the edit touches no entry the builder reads" do
      before, after = perturb(consumer: box, other: "class Maker\n  def self.make = 1\nend\n",
                              edited: "class Maker\n  def self.make = 1\n\n  def self.spare = 2\nend\n")

      expect(index_moved(before, after, [:class_ivars])).to eq([])
      expect(builder_violations(before, after)).to eq([])
    end
  end

  # The harness can fail: an index that moved over a seed that did not, and a builder with no row behind its move.
  describe "the harness" do
    it "reports an entry that moved with no project entry or filed row behind it" do
      before, after = perturb(consumer: "class Box\n  def fill\n    @value = Maker.make\n  end\nend\n",
                              other: "class Maker\n  def self.make = 1\nend\n",
                              edited: "class Maker\n  def self.make = \"s\"\nend\n")
      unmoved = after.with(seed: before.seed)
      unread = before.with(rows: {})

      expect(correspondence_violations(before, unmoved)).to include([:discovered_singleton_def_nodes, "Maker", :make])
      expect(builder_violations(unread, after)).to eq([[:class_ivars, "Box", :@value]])
    end
  end
end
