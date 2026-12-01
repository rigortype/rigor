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
  let(:plain) { "# ADR-9 — C\n\nStatus: Accepted.\n\n## C\n\nNothing.\n" }

  after { FileUtils.remove_entry(dir) }

  def adr(name, text)
    path = File.join(dir, name)
    File.write(path, text)
    described_class.load(path)
  end

  def with_block(block)
    converted_text.sub("Status: **Accepted, 2026-09-26.**\n\nTracked in: WD1 #1366; #1426.\n\nGrounding: the probes.",
                       block)
  end

  describe ".shape_errors" do
    it "accepts the WD1 shape" do
      expect(described_class.shape_errors(adr("7-a.md", converted_text))).to be_empty
    end

    it "accepts a plain or linked successor on a Superseded ADR" do
      %w[ADR-12 [ADR-12](12-t.md)].each do |successor|
        text = with_block("Status: **Superseded, 2026-09-19.** Superseded by #{successor}.")
        expect(described_class.shape_errors(adr("7-a.md", text))).to be_empty
      end
    end

    it "accepts grounding spellings, ADR-49 tags, a loose grounding list, slice keys and milestones" do
      text = with_block(<<~MD.chomp)
        Status: **Accepted, 2026-09-26.**

        Tracked in: slice 3b #12, [v0.5.0](https://github.com/rigortype/rigor/milestone/9).

        Grounding survey: the notes.

        - one

        - two

        - Archetype: deliberative
      MD
      expect(described_class.shape_errors(adr("7-a.md", text))).to be_empty
    end

    it "rejects progress in the status line" do
      text = converted_text.sub("Accepted, 2026-09-26.**", "Accepted, 2026-09-26.** WD2 landed.")
      expect(described_class.shape_errors(adr("7-a.md", text))).not_to be_empty
    end

    it "rejects a successor on a status that is not Superseded, a mismatched link, and an impossible date" do
      [
        "Status: **Accepted, 2026-09-19.** Superseded by ADR-12.",
        "Status: **Superseded, 2026-09-19.** Superseded by [ADR-12](13-t.md).",
        "Status: **Accepted, 2026-19-99.**"
      ].each do |status|
        expect(described_class.shape_errors(adr("7-a.md", with_block(status)))).not_to be_empty, status
      end
    end

    it "rejects a state word in Tracked in" do
      text = converted_text.sub("Tracked in: WD1 #1366; #1426.", "Tracked in: #1366 (open).")
      expect(described_class.shape_errors(adr("7-a.md", text)).join).to include("Tracked in")
    end

    it "rejects a status paragraph that is neither Tracked in nor grounding" do
      text = converted_text.sub("Grounding: the probes.", "The rest is open: #1366.")
      expect(described_class.shape_errors(adr("7-a.md", text)).join).to include("neither")
    end
  end

  describe ".render_cell" do
    it "names the successor and supersession on both sides, sorted and joined as in prose" do
      a = adr("7-a.md", converted_text.sub("Body.", <<~MD.chomp))
        > **Partially superseded by [ADR-52](52-x.md) (WD1).** X.

        > **Partially superseded by ADR-9 (WD2).** Y.
      MD
      b = adr("8-b.md",
              "# ADR-8 — B\n\nStatus: Accepted.\n\n## C\n\n> **Partially superseded by [ADR-7](7-a.md).** Y.\n")
      all = { 7 => a, 8 => b }
      expect(described_class.render_cell(a, all))
        .to eq("Accepted, 2026-09-26; partially superseded by ADR-9 and ADR-52; partially supersedes ADR-8")
      s = adr("7-a.md", with_block("Status: **Superseded, 2026-09-19.** Superseded by ADR-12."))
      expect(described_class.render_cell(s, { 7 => s })).to eq("Superseded, 2026-09-19; superseded by ADR-12")
    end

    it "keeps a non-ADR mark's target to its own line" do
      a = adr("7-a.md", converted_text.sub("Body.", <<~MD.chomp))
        > **Partially superseded by `AGENTS.md` § "Commit and PR Etiquette"
        > (amended by [#814](https://example)).** Z.
      MD
      expect(described_class.render_cell(a, { 7 => a }))
        .to eq('Accepted, 2026-09-26; partially superseded by `AGENTS.md` § "Commit and PR Etiquette"')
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

    it "ignores another tracker's number, code spans and dated sections at either level" do
      text = converted_text.sub("Body.", <<~MD.chomp)
        Fixed upstream as Bug #22260, not yet released. The phrase `#12 stays open` is quoted.

        ### Amendment 2026-09-26

        #1413 not yet built.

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
      c = adr("9-c.md", plain)
      expect(described_class.symmetry_errors({ 7 => a, 9 => c }, [9]).size).to eq(1)
      expect(described_class.symmetry_errors({ 7 => a, 9 => c }, [7, 9])).to be_empty
    end

    it "fails a claim of partial supersession, in any case, against a converted ADR that carries no mark" do
      claimant = adr("9-c.md",
                     "# ADR-9 — C\n\nStatus: Accepted.\n\n## C\n\n**Partially supersedes [ADR-7](7-a.md)**.\n")
      target = adr("7-a.md", converted_text)
      expect(described_class.symmetry_errors({ 7 => target, 9 => claimant }, [9]).join).to include("carries no mark")
      expect(described_class.symmetry_errors({ 7 => target, 9 => claimant }, [7, 9])).to be_empty
    end
  end

  describe ".premise_errors" do
    it "fails a converted premise that is not Accepted, and skips a legacy one" do
      agents = File.join(dir, "AGENTS.md")
      File.write(agents, "- [ADR-7](docs/adr/7-a.md) — topic\n")
      accepted = adr("7-a.md", converted_text)
      proposed = adr("7-a.md", converted_text.sub("Accepted, 2026-09-26", "Proposed, 2026-09-26"))
      expect(described_class.premise_errors({ 7 => accepted }, [], agents)).to be_empty
      expect(described_class.premise_errors({ 7 => proposed }, [], agents).size).to eq(1)
      expect(described_class.premise_errors({ 7 => proposed }, [7], agents)).to be_empty
    end
  end

  describe ".write_index" do
    it "fills an empty cell and reports a converted ADR with no row" do
      readme = File.join(dir, "README.md")
      File.write(readme, "| ADR-7 | [A](7-a.md) | |\n")
      a = adr("7-a.md", converted_text)
      b = adr("8-b.md", converted_text.sub("ADR-7", "ADR-8"))
      expect(described_class.write_index({ 7 => a, 8 => b }, [], readme)).to eq([8])
      expect(File.read(readme)).to eq("| ADR-7 | [A](7-a.md) | Accepted, 2026-09-26 |\n")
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
      plan = described_class.plan_conversion(legacy, { 5 => legacy }, legacy: [5], offline: true)
      expect([plan.word, plan.date, plan.date_confirmed]).to eq(["Accepted", "2026-06-01", true])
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

    it "keeps only open issues online, and treats a number GitHub does not know as not open" do
      legacy = adr("5-legacy.md", legacy_text)
      states = { "1366" => true, "1426" => false, "1427" => false }
      plan = described_class.plan_conversion(legacy, { 5 => legacy }, legacy: [5], issue_state: states.method(:fetch))
      expect(plan.tracked).to eq(%w[1366])
    end

    it "flags a header date that is not next to the status word, and asks git instead" do
      text = legacy_text.sub("Accepted, 2026-06-01.**", "Accepted; implemented. Amended 2026-09-26.**")
      legacy = adr("5-legacy.md", text)
      allow(described_class).to receive(:git_status_date).and_return("2026-04-27")
      plan = described_class.plan_conversion(legacy, { 5 => legacy }, legacy: [5], offline: true)
      expect([plan.date, plan.date_confirmed]).to eq(["2026-04-27", false])
    end

    it "reads the word the header opens with, and its successor" do
      text = "# ADR-11 — S\n\nStatus: **Superseded** (by ADR-12; it was a Proposed recommendation).\n\n## C\n"
      old = adr("11-s.md", text)
      successor = adr("12-t.md", "# ADR-12 — T\n\nStatus: Accepted.\n\n## C\n")
      plan = described_class.plan_conversion(old, {}, legacy: [11], date_override: "2026-09-26", offline: true)
      expect([plan.word, plan.superseded_by]).to eq(["Superseded", 12])
      described_class.apply_conversion(old, plan, { 11 => old, 12 => successor }, "2026-12-02")
      expect(File.read(old.path)).to include("Status: **Superseded, 2026-09-26.** Superseded by [ADR-12](12-t.md).")
    end

    it "refuses an ADR that is not on the legacy list or is already converted" do
      done = adr("7-a.md", converted_text)
      expect { described_class.plan_conversion(done, {}, legacy: [], offline: true) }.to raise_error(ArgumentError)
      expect { described_class.plan_conversion(done, {}, legacy: [7], offline: true) }.to raise_error(ArgumentError)
    end

    it "reads the status word in the older `## Status` form" do
      text = "# ADR-0 — X\n\n## Status\n\nAccepted\n\n## Context\n"
      expect(described_class.legacy_status_word(text)).to eq("Accepted")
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
