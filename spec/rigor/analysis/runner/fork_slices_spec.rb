# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #3513 — the fork pool's size-balanced slices and the file-order merge of what the children drain.
RSpec.describe Rigor::Analysis::Runner::ForkSlices do
  def partition(sizes, workers)
    files = sizes.keys
    described_class.partition(files, workers, size_of: sizes.method(:fetch))
  end

  def load_of(slice, sizes) = slice.sum { |path| sizes.fetch(path) }

  describe ".partition" do
    it "gives the large file a slice of its own instead of an equal share of the count" do
      sizes = { **(1..10).to_h { |i| ["s#{i}.rb", 1] }, "z_big.rb" => 10 }

      slices = partition(sizes, 2)

      expect(slices).to eq([["z_big.rb"], (1..10).map { |i| "s#{i}.rb" }])
      expect(slices.map { |slice| load_of(slice, sizes) }).to eq([10, 10])
    end

    it "puts every file in exactly one slice, each slice in file order" do
      sizes = { "a.rb" => 3, "b.rb" => 9, "c.rb" => 1, "d.rb" => 7, "e.rb" => 2, "f.rb" => 7 }

      slices = partition(sizes, 3)

      expect(slices.flatten.sort).to eq(sizes.keys.sort)
      expect(slices.flatten.size).to eq(sizes.size)
      expect(slices).to all(satisfy { |slice| slice == (sizes.keys & slice) })
    end

    it "breaks equal sizes and equal loads by file order and the lower slice, the same cut every time" do
      sizes = %w[a b c d e].to_h { |name| ["#{name}.rb", 5] }

      expect(partition(sizes, 2)).to eq([%w[a.rb c.rb e.rb], %w[b.rb d.rb]])
      expect(partition(sizes, 2)).to eq(partition(sizes.dup, 2))
    end

    it "never leaves a slice empty when the first files are empty" do
      sizes = { "a.rb" => 0, "b.rb" => 0, "c.rb" => 0 }

      expect(partition(sizes, 2)).to eq([%w[a.rb c.rb], %w[b.rb]])
    end

    it "hands out one file per slice when there are more workers than files" do
      sizes = { "a.rb" => 1, "b.rb" => 2 }

      expect(partition(sizes, 8)).to eq([%w[b.rb], %w[a.rb]])
    end

    it "makes one slice of a single file, and none of no files" do
      expect(partition({ "a.rb" => 4 }, 4)).to eq([%w[a.rb]])
      expect(described_class.partition([], 4)).to eq([])
    end

    it "sizes a file that cannot be stat'ed as 0 and keeps it in the run" do
      Dir.mktmpdir do |dir|
        present = File.join(dir, "present.rb")
        File.write(present, "x = 1\n" * 50)
        missing = File.join(dir, "missing.rb")

        expect(described_class.file_size(missing)).to eq(0)
        expect(described_class.partition([missing, present], 1)).to eq([[missing, present]])
        expect(described_class.partition([missing, present], 2)).to eq([[present], [missing]])
      end
    end
  end

  # Two children over the interleaved slices [a, c] and [b], and the parent's re-analysis of d.rb, whose
  # child died. Each child's reporter carried the inherited pre-fork row `pre`, recorded `x` on its first
  # file, and the harvest added `post`; child 0 also recorded `y` on c.rb. A sequential run records x on
  # a.rb, z on b.rb, y on c.rb. The registrations follow the same pattern: c.rb registered `k` first in
  # child 0, b.rb in child 1, d.rb on the parent.
  describe "the file-order merge" do
    let(:marks) { Rigor::Analysis::Runner::ForkSlices::Marks }
    let(:entries) do
      [
        [payload(%w[pre x y post0], refusals: [:residue0], disclosures: [:table0]),
         marks.new(start: lengths(1), files: { "a.rb" => [lengths(2), [:ra], []],
                                               "c.rb" => [lengths(3), [:rc], [:k_from_c]] })],
        [payload(%w[pre z post1], refusals: [:residue1], disclosures: [:table1]),
         marks.new(start: lengths(1), files: { "b.rb" => [lengths(2), [:rb], [:k_from_b]] })],
        [payload(%w[pre], refusals: [:residue_parent], disclosures: [:table_parent]),
         marks.new(start: lengths(1), files: { "d.rb" => [lengths(1), [:rd], [:k_from_d]] })]
      ]
    end

    def payload(boundary_cross, refusals: [], disclosures: [])
      Rigor::Analysis::Runner::WorkerPayload.new(
        results: {}, reporters: { boundary_cross: boundary_cross, rbs_extended: { unresolved_payloads: [] } },
        dependencies: {}, analysis_reads: {}, analysis_disclosures: {}, disclosures: disclosures,
        refusals: refusals, effects: nil
      )
    end

    def lengths(count) = { boundary_cross: count, rbs_extended: { unresolved_payloads: 0 } }

    it "replays the reporter entries prefixes first, then by file position, then the harvest suffixes" do
      drains = described_class.reporter_drains(%w[a.rb b.rb c.rb d.rb], entries)

      expect(drains.map { |drained| drained[:boundary_cross] })
        .to eq([%w[pre], %w[pre], %w[pre], %w[x], %w[z], %w[y], [], %w[post0], %w[post1], []])
      expect(drains.map { |drained| drained[:rbs_extended] }.uniq).to eq([{ unresolved_payloads: [] }])
    end

    it "orders the refusal drains by file position, a re-analysed file's in its place, then each residue" do
      expect(described_class.refusal_drains(%w[a.rb b.rb d.rb c.rb], entries))
        .to eq([[:ra], [:rb], [:rd], [:rc], [:residue0], [:residue1], [:residue_parent]])
    end

    it "orders the run-scoped registrations by the file that first made them, then each whole table" do
      expect(described_class.registration_drains(%w[a.rb b.rb d.rb c.rb], entries))
        .to eq([[], [:k_from_b], [:k_from_d], [:k_from_c], [:table0], [:table1], [:table_parent]])
    end

    it "keys the path tables in file order, with any other key after them" do
      merged = described_class.in_file_order(%w[a.rb b.rb c.rb],
                                             [{ "c.rb" => 3, "a.rb" => 1 }, { "b.rb" => 2, "x" => 0 }, nil])

      expect(merged.to_a).to eq([["a.rb", 1], ["b.rb", 2], ["c.rb", 3], ["x", 0]])
    end
  end

  describe ".analyze" do
    it "marks each file's reporter lengths and drains its refusals and new registrations right after it" do
      snapshots = [{ boundary_cross: [] }, { boundary_cross: [:x] }, { boundary_cross: %i[x y] }]
      pre = { plugin_id: "p", key: "pre" }
      first = { plugin_id: "p", key: "k" }
      second = { plugin_id: "q", key: "k" }
      session = instance_double(Rigor::Analysis::WorkerSession, analyze: [])
      allow(session).to receive(:reporter_snapshot).and_return(*snapshots)
      allow(session).to receive(:drain_trust_refusals).and_return([:ra], [])
      allow(session).to receive(:drain_run_disclosures).and_return([pre], [pre, first], [pre, first, second])

      results, recorded = described_class.analyze(session, %w[a.rb c.rb])

      expect(results).to eq("a.rb" => [], "c.rb" => [])
      expect(recorded.start).to eq(boundary_cross: 0)
      expect(recorded.files).to eq("a.rb" => [{ boundary_cross: 1 }, [:ra], [first]],
                                   "c.rb" => [{ boundary_cross: 2 }, [], [second]])
    end
  end
end
