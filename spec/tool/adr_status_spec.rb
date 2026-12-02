# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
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

        Grounding survey, in two parts:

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

    it "lets a Proposed ADR through only where nothing can land, and counts it as converted regardless" do
      a = adr("7-a.md", converted_text.sub("Accepted, 2026-09-26", "Proposed, 2026-09-26"))
      expect(described_class.shape_errors(a, allow_proposed: true)).to be_empty
      expect(described_class.shape_errors(a, allow_proposed: false).join).to include("Proposed ADR outside a Draft PR")
      allow(described_class).to receive(:proposed_allowed?).and_return(false)
      expect(described_class.converted?(a)).to be(true)
      # The gate calls shape_errors without the keyword; its default must read proposed_allowed?.
      expect(described_class.shape_errors(a).join).to include("Proposed ADR outside a Draft PR")
      allow(described_class).to receive(:proposed_allowed?).and_return(true)
      expect(described_class.shape_errors(a)).to be_empty
    end

    it "allows Proposed in a local run and on a draft pull_request run, and on no other CI run" do
      event = File.join(dir, "event.json")
      env = lambda do |actions, name, draft|
        File.write(event, JSON.generate({ "pull_request" => { "draft" => draft } })) unless draft.nil?
        File.delete(event) if draft.nil? && File.exist?(event)
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with("GITHUB_ACTIONS", nil).and_return(actions)
        allow(ENV).to receive(:fetch).with("GITHUB_EVENT_NAME", nil).and_return(name)
        allow(ENV).to receive(:fetch).with("GITHUB_EVENT_PATH", nil).and_return(event)
        described_class.proposed_allowed?
      end
      expect(env.call(nil, nil, nil)).to be(true)
      expect(env.call("true", "pull_request", true)).to be(true)
      expect(env.call("true", "pull_request", false)).to be(false)
      expect(env.call("true", "pull_request", nil)).to be(false)
      %w[merge_group push schedule].each { |name| expect(env.call("true", name, true)).to be(false), name }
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

    it "ignores another tracker's number, code spans and Amendment sections at any level" do
      text = converted_text.sub("Body.", <<~MD.chomp)
        Fixed upstream as Bug #22260, not yet released. The phrase `#12 stays open` is quoted.

        ### Amendment 2026-09-26

        #1413 not yet built.

        ## Amendment 2026-10-01

        #1366 stays open.
      MD
      expect(described_class.lint_hits(adr("7-a.md", text))).to be_empty
    end

    it "rejects a `Status as of` heading at any level, but not one quoted in a fence" do
      deeper = adr("7-a.md", converted_text.sub("Body.", "Body.\n\n### Status as of 2026-12-02\n\nWD2 landed."))
      expect(described_class.shape_errors(deeper).join).to include("Status as of")
      quoted = adr("7-a.md", converted_text.sub("Body.", "Body.\n\n```markdown\n## Status as of 2026-12-02\n```"))
      expect(described_class.shape_errors(quoted)).to be_empty
    end

    it "no longer exempts a `## Status as of` section, which the shape rejects outright" do
      a = adr("7-a.md", converted_text.sub("Body.", "Body.\n\n## Status as of 2026-12-02\n\n#1426 is next."))
      expect(described_class.lint_hits(a)).to eq(["#1426 is next."])
      expect(described_class.shape_errors(a).join).to include("Status as of")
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

    it "removes the old status block, keeps Grounding, and lands in WD1 shape with no history section" do
      legacy = adr("5-legacy.md", legacy_text)
      plan = described_class.plan_conversion(legacy, { 5 => legacy }, legacy: [5], offline: true)
      expect([plan.word, plan.date, plan.date_confirmed]).to eq(["Accepted", "2026-06-01", true])
      expect(plan.tracked).to eq(%w[1366 1426 1427])
      described_class.apply_conversion(legacy, plan, { 5 => legacy })
      converted = described_class.load(legacy.path)
      expect(described_class.shape_errors(converted)).to be_empty
      expect(described_class.lint_hits(converted)).to be_empty
      text = File.read(legacy.path)
      expect(text).to include("Grounding: the note.\n\n## Context")
      expect(text).not_to include("Status as of")
      expect(text).not_to include("WD2 is open in #1366")
      expect(plan.moved.flatten).to include("| WD3 | #1427 |")
      expect { described_class.report(plan, converted) }
        .to output(/removed status block.*WD2 is open in #1366.*\| \| WD3 \| #1427 \|/m).to_stdout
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
      all = { 11 => old, 12 => successor }
      plan = described_class.plan_conversion(old, all, legacy: [11], date_override: "2026-09-26", offline: true)
      expect([plan.word, plan.superseded_by]).to eq(["Superseded", 12])
      described_class.apply_conversion(old, plan, all)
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

  describe "the status block's own content" do
    it "keeps a list only after a grounding paragraph that opens it, and lints the status block" do
      text = with_block(<<~MD.chomp)
        Status: **Accepted, 2026-09-26.**

        Grounding: the probes.

        - WD2 landed in v0.4.9.

        - #1366 stays open.
      MD
      a = adr("7-a.md", text)
      expect(described_class.shape_errors(a).join).to include("neither")
      expect(described_class.lint_hits(a)).to eq(["- #1366 stays open."])
      introduced = adr("7-a.md", text.sub("Grounding: the probes.", "Grounding, in two parts:"))
      expect(described_class.shape_errors(introduced)).to be_empty
      expect(described_class.lint_hits(introduced)).to eq(["- #1366 stays open."])
    end

    it "keeps an ADR-49 tag paragraph that follows the status line directly" do
      text = with_block("Status: **Accepted, 2026-09-26.**\n\nADR-49 archetype: deliberative.")
      expect(described_class.shape_errors(adr("7-a.md", text))).to be_empty
    end

    it "lints the body after a fence inside the status block, and exempts dated sections at any level" do
      text = with_block("Status: **Accepted, 2026-09-26.**\n\nGrounding: the command\n\n```\nrigor check\n```")
             .sub("Body.", "#1366 stays open.\n\n#### Amendment 2026-10-01\n\n#1426 stays open.")
      expect(described_class.lint_hits(adr("7-a.md", text))).to eq(["#1366 stays open."])
    end
  end

  describe "non-ADR supersession targets" do
    it "cuts a named document at its parenthetical and drops an in-document pointer" do
      a = adr("7-a.md", converted_text.sub("Body.", <<~MD.chomp))
        > **Partially superseded by `AGENTS.md` (amended by [#814](https://example)).** Z.

        > **Partially superseded by the "Corpus" bullet below (amended by #1515).** Q.
      MD
      expect(described_class.partial_marks(a)).to eq(["`AGENTS.md`"])
    end
  end

  describe "wrapped mark targets" do
    it "reads a target from the mark's next line, for the cell and the symmetry check" do
      a = adr("7-a.md", converted_text.sub("Body.", "> **Partially superseded by\n> [ADR-8](8-b.md) (WD2).** X."))
      b = adr("8-b.md", plain.sub("ADR-9", "ADR-8"))
      expect(described_class.partial_marks(a)).to eq([8])
      cell = described_class.render_cell(a, { 7 => a, 8 => b })
      expect(cell).to eq("Accepted, 2026-09-26; partially superseded by ADR-8")
      expect(described_class.symmetry_errors({ 7 => a, 8 => b }, []).size).to eq(1)
    end

    it "reports a mark that names neither an ADR nor a document" do
      a = adr("7-a.md", converted_text.sub("Body.", "> **Partially superseded by the bullet below.** X."))
      expect(described_class.unreadable_marks(a)).to eq(["the bullet below.** X."])
    end
  end

  describe ".open_issue?" do
    def status(success) = instance_double(Process::Status, success?: success)

    it "reads a 404 as not open and raises on any other failure" do
      allow(Open3).to receive(:capture3).and_return(["", "gh: Not Found (HTTP 404)", status(false)])
      expect(described_class.open_issue?("1")).to be(false)
      allow(Open3).to receive(:capture3).and_return(["", "gh: rate limited (HTTP 403)", status(false)])
      expect { described_class.open_issue?("1") }.to raise_error(RuntimeError, /gh failed/)
      allow(Open3).to receive(:capture3).and_return(["false\topen\n", "", status(true)])
      expect(described_class.open_issue?("1")).to be(true)
      allow(Open3).to receive(:capture3).and_return(["true\topen\n", "", status(true)])
      expect(described_class.open_issue?("1")).to be(false)
    end
  end

  describe "conversion guards" do
    let(:legacy_text) { "# ADR-5 — L\n\nStatus: **Accepted, 2026-06-01.** Open: #1366.\n\n## C\n" }

    it "refuses a legacy-shaped ADR that is not on the legacy list" do
      legacy = adr("5-l.md", legacy_text)
      expect { described_class.plan_conversion(legacy, { 5 => legacy }, legacy: [], offline: true) }
        .to raise_error(ArgumentError, /not on the legacy list/)
    end

    it "refuses a successor that does not exist before writing anything" do
      old = adr("11-s.md", "# ADR-11 — S\n\nStatus: Superseded by ADR-99, 2026-09-19.\n\n## C\n")
      # The header's date is not next to the word, so a later check would first run the git walk.
      allow(described_class).to receive(:git_status_date).and_return("2026-09-19")
      expect { described_class.plan_conversion(old, { 11 => old }, legacy: [11], offline: true) }
        .to raise_error(ArgumentError, /does not exist/)
      expect(described_class).not_to have_received(:git_status_date)
    end

    it "keeps ADR-49 tags written as items of a tight status list" do
      status_list = "- Status: Accepted (2026-06-13)\n- Archetype: x\n- Stakes: y, but\n  wrapped"
      tight = adr("60-t.md", "# ADR-60: T\n\n#{status_list}\n\n## C\n")
      plan = described_class.plan_conversion(tight, { 60 => tight }, legacy: [60], offline: true)
      described_class.apply_conversion(tight, plan, { 60 => tight })
      converted = described_class.load(tight.path)
      expect(described_class.shape_errors(converted)).to be_empty
      expect(converted.block.join("\n")).to include("- Archetype: x\n- Stakes: y, but\n  wrapped")
    end

    it "takes a header date next to a parenthetical as the decision's" do
      text = legacy_text.sub("Accepted, 2026-06-01.**", "Accepted (evaluation), 2026-05-19.**")
      plan = described_class.plan_conversion(adr("5-l.md", text), {}, legacy: [5], offline: true)
      expect([plan.word, plan.date, plan.date_confirmed]).to eq(["Accepted", "2026-05-19", true])
    end

    it "refuses a Proposed legacy ADR until the maintainer decides it" do
      text = legacy_text.sub("Accepted, 2026-06-01.**", "Proposed, 2026-06-01.**")
      expect { described_class.plan_conversion(adr("5-l.md", text), {}, legacy: [5], offline: true) }
        .to raise_error(ArgumentError, /Proposed/)
    end
  end

  describe ".git_status_date" do
    # A throwaway fixture repository: its own identity, and no signing or hooks from the host's config.
    def git(*args)
      config = ["-c", "user.name=adr-status spec", "-c", "user.email=spec@example.invalid",
                "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]
      system("git", "-C", dir, *config, *args, out: File::NULL, err: File::NULL) || raise("git #{args.first}")
    end

    def commit(path, text, date)
      File.write(File.join(dir, path), text)
      git("add", "-A")
      git("commit", "-q", "-m", "c", "--date=#{date}T12:00:00")
    end

    it "dates the commit that set the current word, case-insensitively, across a reset and a rename" do
      git("init", "-q")
      commit("5-a.md", "Status: Accepted\n", "2026-05-01")
      commit("5-a.md", "Status: Proposed\n", "2026-05-10")
      commit("5-a.md", "Status: accepted, 2026-05-15\n", "2026-05-15")
      git("mv", "5-a.md", "5-b.md")
      git("commit", "-q", "-m", "rename", "--date=2026-05-20T12:00:00")
      commit("5-b.md", "Status: **Accepted**\n", "2026-06-01")
      found = described_class.git_status_date(described_class.load(File.join(dir, "5-b.md")), "Accepted", root: dir)
      expect(found).to eq("2026-05-15")
    end
  end
end
