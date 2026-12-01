# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require_relative "../../tool/adr_status"

RSpec.describe AdrStatus do
  let(:dir) { Dir.mktmpdir }
  let(:converted_text) do
    <<~MD
      # ADR-7 — Converted

      Status: **Accepted, 2026-09-26.**

      Tracked in: WD1 #1366; #1426.

      Grounding: the probes.

      ## Context

      Body.
    MD
  end

  after { FileUtils.remove_entry(dir) }

  def adr(name, text)
    path = File.join(dir, name)
    File.write(path, text)
    described_class.load(path)
  end

  describe ".shape_errors" do
    it "accepts the WD1 shape" do
      expect(described_class.shape_errors(adr("7-a.md", converted_text))).to be_empty
    end

    it "rejects progress in the status line" do
      text = converted_text.sub("Accepted, 2026-09-26.**", "Accepted, 2026-09-26.** WD2 landed.")
      expect(described_class.shape_errors(adr("7-a.md", text))).not_to be_empty
    end

    it "rejects a state word in Tracked in" do
      text = converted_text.sub("Tracked in: WD1 #1366; #1426.", "Tracked in: #1366 (open).")
      expect(described_class.shape_errors(adr("7-a.md", text)).join).to include("Tracked in")
    end

    it "rejects a status paragraph that is neither Tracked in nor Grounding" do
      text = converted_text.sub("Grounding: the probes.", "The rest is open: #1366.")
      expect(described_class.shape_errors(adr("7-a.md", text)).join).to include("neither")
    end
  end

  describe ".render_cell" do
    it "names supersession on both sides, joined as in prose" do
      a = adr("7-a.md", converted_text.sub("Body.", "> **Partially superseded by [ADR-9](9-c.md) (WD1).** X."))
      b = adr("8-b.md",
              "# ADR-8 — B\n\nStatus: Accepted.\n\n## C\n\n> **Partially superseded by [ADR-7](7-a.md).** Y.\n")
      c = adr("9-c.md", "# ADR-9 — C\n\nStatus: Accepted.\n\n## C\n\nNames ADR-7.\n")
      all = { 7 => a, 8 => b, 9 => c }
      expect(described_class.render_cell(a, all))
        .to eq("Accepted, 2026-09-26; partially superseded by ADR-9; partially supersedes ADR-8")
    end

    it "joins two targets with and" do
      expect(described_class.join_names([49, 97])).to eq("ADR-49 and ADR-97")
      expect(described_class.join_names([1, 2, 3])).to eq("ADR-1, ADR-2 and ADR-3")
    end
  end

  describe ".lint_hits" do
    it "flags a Rigor issue stated as open outside a dated section" do
      text = converted_text.sub("Body.", "Body. The rest, #1366, stays open until WD1 lands.")
      expect(described_class.lint_hits(adr("7-a.md", text)).size).to eq(1)
    end

    it "ignores another tracker's number, code spans and dated sections" do
      text = converted_text.sub("Body.", <<~MD.chomp)
        Fixed upstream as Bug #22260, not yet released. The phrase `#12 stays open` is quoted.

        ## Amendment 2026-10-01

        #1366 stays open.

        ## Status as of 2026-12-02

        #1426 is next.
      MD
      expect(described_class.lint_hits(adr("7-a.md", text))).to be_empty
    end
  end

  describe ".symmetry_errors" do
    it "fails a mark the superseding ADR never names, when one side is converted" do
      a = adr("7-a.md", converted_text.sub("Body.", "> **Partially superseded by [ADR-9](9-c.md).** X."))
      c = adr("9-c.md", "# ADR-9 — C\n\nStatus: Accepted.\n\n## C\n\nNothing.\n")
      expect(described_class.symmetry_errors({ 7 => a, 9 => c }, [9]).size).to eq(1)
      expect(described_class.symmetry_errors({ 7 => a, 9 => c }, [7, 9])).to be_empty
    end

    it "fails a converted ADR that claims to supersede one carrying no mark" do
      a = adr("7-a.md", converted_text.sub("Body.", "This partially supersedes ADR-9 WD2."))
      c = adr("9-c.md", "# ADR-9 — C\n\nStatus: Accepted.\n\n## C\n\nNames ADR-7.\n")
      expect(described_class.symmetry_errors({ 7 => a, 9 => c }, [9]).join).to include("carries no mark")
    end
  end

  describe "conversion" do
    let(:legacy_text) do
      <<~MD
        # ADR-5 — Legacy

        Status: **Accepted, 2026-06-01.** WD1 landed (PR #77); WD2 is open in #1366, and #1426 is next.

        | Decision | Tracked in |
        | --- | --- |
        | WD3 | #1427 |

        Grounding: the note.

        ## Context

        Body.
      MD
    end

    it "moves the whole status block verbatim, keeps Grounding, and lands in WD1 shape" do
      legacy = adr("5-legacy.md", legacy_text)
      plan = described_class.plan_conversion(legacy, { 5 => legacy }, offline: true)
      expect(plan.word).to eq("Accepted")
      expect(plan.date).to eq("2026-06-01")
      expect(plan.tracked).to eq(%w[1366 1426 1427])
      described_class.apply_conversion(legacy, plan, { 5 => legacy }, "2026-12-02")
      converted = described_class.load(legacy.path)
      expect(described_class.shape_errors(converted)).to be_empty
      expect(described_class.lint_hits(converted)).to be_empty
      text = File.read(legacy.path)
      expect(text).to include("Grounding: the note.\n\n## Context")
      expect(text).to include("## Status as of 2026-12-02")
      expect(text).to include("| WD3 | #1427 |")
      expect(text).to include("WD2 is open in #1366, and #1426 is next.")
    end

    it "reads the word the header opens with, and its successor" do
      text = "# ADR-11 — S\n\nStatus: **Superseded** (by ADR-12; it was a Proposed recommendation).\n\n## C\n"
      old = adr("11-s.md", text)
      successor = adr("12-t.md", "# ADR-12 — T\n\nStatus: Accepted.\n\n## C\n")
      plan = described_class.plan_conversion(old, {}, date_override: "2026-09-26", offline: true)
      expect([plan.word, plan.superseded_by]).to eq(["Superseded", 12])
      described_class.apply_conversion(old, plan, { 11 => old, 12 => successor }, "2026-12-02")
      expect(File.read(old.path)).to include("Status: **Superseded, 2026-09-26.** Superseded by [ADR-12](12-t.md).")
    end

    it "removes converted numbers from the legacy list and keeps its comments" do
      path = File.join(dir, "legacy.txt")
      File.write(path, "# comment\n5\n11\n12\n")
      described_class.remove_from_legacy([5, 12], path)
      expect(File.read(path)).to eq("# comment\n11\n")
      expect(described_class.legacy_numbers(path)).to eq([11])
    end
  end
end
