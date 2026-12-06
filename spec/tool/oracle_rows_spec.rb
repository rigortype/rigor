# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"
require_relative "../../tool/oracle_rows"

# H-F0 (#3554): the row-state convention every CRuby-oracle harness reports in (spec/support/oracle_rows.rb), and the
# count `tool/oracle_rows.rb` prints from the pinned states.
RSpec.describe "tool/oracle_rows.rb" do
  let(:registry) do
    { "open_issues" => { 601 => "umbrella" }, "withheld_rules" => { "callee-write-census" => "ADR-57" } }
  end

  def write_dir(dir, rows, open_issues: { 601 => "umbrella" })
    File.write(File.join(dir, "registry.yml"), YAML.dump(
                                                 "open_issues" => open_issues,
                                                 "withheld_rules" => { "callee-write-census" => "ADR-57" }
                                               ))
    File.write(File.join(dir, "alpha.yml"), YAML.dump("harness" => "alpha", "rows" => rows))
  end

  describe "the three states" do
    it "reads each spelling" do
      expect(OracleRows.parse("sound")).to eq(OracleRows::State.sound)
      expect(OracleRows.parse("stale(#601)")).to eq(OracleRows::State.stale(601))
      expect(OracleRows.parse("withheld(callee-write-census)")).to eq(OracleRows::State.withheld("callee-write-census"))
      expect(OracleRows.parse("stale(#601)").to_s).to eq("stale(#601)")
    end

    it "refuses any other spelling" do
      ["stale", "stale(601)", "stale(#)", "withheld()", "withheld(Rule)", "fixed", ""].each do |text|
        expect { OracleRows.parse(text) }.to raise_error(OracleRows::Error), text.inspect
      end
    end

    it "fails a stale row naming an issue the registry does not hold open" do
      expect(OracleRows.state!("stale(#601)", registry: registry).issue).to eq(601)
      expect { OracleRows.state!("stale(#2492)", registry: registry) }
        .to raise_error(OracleRows::Error, /#2492, which .* does not hold open/)
    end

    it "fails a withheld row naming a rule the registry does not list" do
      expect(OracleRows.state!("withheld(callee-write-census)", registry: registry).rule).to eq("callee-write-census")
      expect { OracleRows.state!("withheld(made-up)", registry: registry) }.to raise_error(OracleRows::Error, /rule/)
    end

    it "fails a harness file at load on a bad row, a repeated id or no harness name" do
      Dir.mktmpdir do |dir|
        write_dir(dir, [{ "id" => "a", "state" => "stale(#9999)" }])
        expect { OracleRows.counts(dir) }.to raise_error(OracleRows::Error, /row "a": .*#9999/)

        write_dir(dir, [{ "id" => "a", "state" => "sound" }, { "id" => "a", "state" => "sound" }])
        expect { OracleRows.counts(dir) }.to raise_error(OracleRows::Error, /repeats row ids \["a"\]/)

        File.write(File.join(dir, "alpha.yml"), YAML.dump("rows" => []))
        expect { OracleRows.counts(dir) }.to raise_error(OracleRows::Error, /names no harness/)
      end
    end
  end

  describe "the count" do
    it "prints the pinned states by harness, with a total" do
      Dir.mktmpdir do |dir|
        write_dir(dir, [
                    { "id" => "a", "state" => "sound" }, { "id" => "b", "state" => "stale(#601)" },
                    { "id" => "c", "state" => "withheld(callee-write-census)" }, { "id" => "d", "state" => "sound" }
                  ])
        out = StringIO.new
        expect(OracleRowsTool.main(["--dir", dir], out: out)).to eq(0)
        expect(out.string.lines.map(&:chomp)).to eq([
                                                      "| Harness | sound | stale | withheld | rows |",
                                                      "|---|---:|---:|---:|---:|",
                                                      "| alpha | 2 | 1 | 1 | 4 |",
                                                      "| total | 2 | 1 | 1 | 4 |"
                                                    ])
      end
    end

    it "leaves a harness whose witness is not CRuby out of the total, on its own line" do
      Dir.mktmpdir do |dir|
        write_dir(dir, [{ "id" => "a", "state" => "sound" }, { "id" => "b", "state" => "stale(#601)" }])
        File.write(File.join(dir, "beta.yml"), YAML.dump("harness" => "beta", "witness" => "kernel",
                                                         "rows" => [{ "id" => "s", "state" => "stale(#601)" }]))
        out = StringIO.new
        expect(OracleRowsTool.main(["--dir", dir], out: out)).to eq(0)
        expect(out.string.lines.map(&:chomp).last(3)).to eq([
                                                              "| alpha | 1 | 1 | 0 | 2 |",
                                                              "| total | 1 | 1 | 0 | 2 |",
                                                              "| beta (not in the total) | 0 | 1 | 0 | 1 |"
                                                            ])
      end
    end

    it "keeps the sites table, whose rows are engine sites, out of the repository's total" do
      expect(OracleRows.apart).to eq(["slot-landing-sites"])
    end

    it "names a pinned issue GitHub reports closed, with the rows citing it" do
      closed = OracleRowsTool.closed_issues([601, 602], fetch: ->(n) { n == 601 ? "OPEN" : "CLOSED" })
      expect(closed).to eq(602 => "CLOSED")
    end

    it "fails --check-issues on a closed pinned issue" do
      Dir.mktmpdir do |dir|
        write_dir(dir, [{ "id" => "b", "state" => "stale(#601)" }])
        allow(OracleRowsTool).to receive(:gh_state).and_return("CLOSED")
        out = StringIO.new
        expect(OracleRowsTool.main(["--dir", dir, "--check-issues"], out: out)).to eq(1)
        expect(out.string).to include("#601 is CLOSED: flip or re-point alpha:b")
      end
    end
  end

  # The repository's own registry: every pinned issue is cited by a stale row, so a row flipped to sound takes its
  # issue out with it, and the list `--check-issues` asks GitHub about is exactly what the rows rely on.
  describe "the registry" do
    it "pins only issues a stale row cites" do
      cited = OracleRows.stale_issues.keys
      expect(OracleRows.registry.fetch("open_issues").keys - cited).to eq([])
    end

    it "lists only withheld rules a row names" do
      named = OracleRows.harness_files.flat_map do |path|
        OracleRows.load_harness(path).fetch("rows").filter_map { |row| row["parsed_state"].rule }
      end
      expect(OracleRows.registry.fetch("withheld_rules").keys - named).to eq([])
    end

    it "counts every harness it holds" do
      expect(OracleRows.counts.keys).to include("mut-soundness-matrix", "run-point-matrix")
    end
  end
end
