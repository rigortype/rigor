# frozen_string_literal: true

# Gates `agents/pi-harness/scripts/land-approved.sh` and the `check-approvals.rb` it runs first: which review
# records on a PR let a Muse Spark orchestrator land it.
#
# A stand-in `gh` first on PATH answers the comment read with a JSON file, in the shape `--paginate --slurp`
# gives (one array per page), and only when asked for all pages of PR 42. The scripts run from a copy beside a
# stand-in land-when-green.sh, which logs its arguments and exits with a status of its own, so a run that
# reaches it is a run that would land.

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

RSpec.describe "agents/pi-harness/scripts/land-approved.sh" do
  let(:scripts) { File.expand_path("../../agents/pi-harness/scripts", __dir__) }
  let(:root) { Dir.mktmpdir("land-approved") }
  let(:sha) { "a" * 40 }
  let(:old_sha) { "b" * 40 }

  before do
    %w[land-approved.sh check-approvals.rb].each { |name| FileUtils.cp(File.join(scripts, name), root) }
    executable("land-when-green.sh", %(echo "$*" > "#{root}/landed"\nexit 42))
  end

  after { FileUtils.rm_rf(root) }

  def executable(path, body)
    file = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "#!/usr/bin/env bash\n#{body}\n")
    FileUtils.chmod(0o755, file)
  end

  # A comment as GitHub returns it.
  def comment(text, by: "MEMBER", url: "https://example.test/c")
    { "body" => text.gsub("\n", "\r\n"), "author_association" => by, "html_url" => url }
  end

  # A record in the contract's form: the heading, the reviewer, then the report verbatim and the verdict.
  # `edit` changes the text before it is posted.
  def report(reviewer, head: sha, severe: 0, remaining: "no", verdict: "Approved", by: "MEMBER", edit: nil)
    text = <<~MARKDOWN
      This comment was written by an AI agent.

      Review report 1 (head #{head})
      Reviewer: #{reviewer}

      Severe #{severe} | Moderate 1 | Minor 0 | Nit 2
      Verdict (head #{head}): the parser is sound.
      Severe remaining: #{remaining}
      Findings:
      1. Moderate, introduced: a severe wording — 「日本語」.
      Not reproduced: none

      - Verdict: #{verdict}
      - PR comment drafts: []
    MARKDOWN
    comment(edit ? edit.call(text) : text, by: by, url: "https://example.test/#{reviewer}")
  end

  def grok(**) = report("xai/grok-4.6", **)
  def wonder(**) = report("acp/muse-wonder", **)
  def spark(**) = report("acp/muse-spark", **)
  def opus(**) = report("claude-bridge/claude-opus-5-6", **)

  # Replaces one piece of a record's text, which has to be there.
  def swap(from, to)
    ->(text) { text.include?(from) ? text.sub(from, to) : raise("no #{from.inspect} in the record") }
  end

  # Runs the landing command; returns [output, exit status, the arguments land-when-green.sh got or nil].
  def land(*pages, args: ["42", sha], gh_status: 0, env: {})
    File.write(File.join(root, "comments.json"), JSON.generate(pages))
    executable("bin/gh", <<~SH)
      [[ "$*" == "api --paginate --slurp repos/rigortype/rigor/issues/42/comments?per_page=100" ]] || exit 9
      cat "#{root}/comments.json"
      exit #{gh_status}
    SH
    env = { "PATH" => "#{root}/bin:#{ENV.fetch('PATH')}" }.merge(env)
    out, status = Open3.capture2e(env, File.join(root, "land-approved.sh"), *args, stdin_data: "")
    landed = File.join(root, "landed")
    [out, status.exitstatus, File.exist?(landed) ? File.read(landed).strip : nil]
  end

  it "hands over to land-when-green.sh, with its exit status, when Grok and Muse Wonder approved the head" do
    out, status, landed = land([grok, wonder])

    expect([status, landed]).to eq([42, "42 #{sha}"])
    expect(out).to include("approved at #{sha} by xai/grok-4.6, acp/muse-wonder")
  end

  # Each case: comments that must let the landing through.
  {
    "Muse Spark as the Muse pass, on a later page of comments" => -> { [[comment("Thanks"), grok], [spark]] },
    "an effort suffix on the reviewer" => -> { [[grok(edit: swap("grok-4.6", "grok-4.6:xhigh")), wonder]] },
    "a record in Markdown emphasis" =>
      lambda {
        [[grok(edit: swap("Review report 1", "## **Review report 1**")),
          wonder(edit: swap("Severe remaining:", "**Severe remaining:**"))]]
      },
    "approvals by an owner and a collaborator" => -> { [[grok(by: "OWNER"), wonder(by: "COLLABORATOR")]] },
    "new approvals of a fixed head after a Needs fix on the earlier one" =>
      lambda {
        [[grok(head: old_sha, severe: 1, remaining: "yes", verdict: "Needs fix"), wonder(head: old_sha), grok, wonder]]
      },
    "Muse Wonder on this head after Muse Spark on an earlier one" => -> { [[spark(head: old_sha), grok, wonder]] },
    "a comment that talks about a review without reporting one" =>
      -> { [[comment("The severe finding of the last review is fixed; its verdict stands."), grok, wonder]] },
    "a Needs fix by someone outside the repository" =>
      -> { [[grok, wonder, opus(verdict: "Needs fix", by: "CONTRIBUTOR")]] }
  }.each do |name, pages|
    it "lands on #{name}" do
      expect(land(*instance_exec(&pages))[1, 2]).to eq([42, "42 #{sha}"])
    end
  end

  it "reads non-ASCII comments in a locale that is not UTF-8" do
    expect(land([grok, wonder], env: { "LC_ALL" => "C", "LANG" => nil, "RUBYOPT" => nil })[1]).to eq(42)
  end

  # Each case: what the records are, and the reason the refusal has to name.
  {
    "no record at all" => [-> { [] }, "no record by xai/grok-4.6"],
    "Grok alone" => [-> { [grok] }, "no record by acp/muse-wonder or acp/muse-spark"],
    "Muse alone" => [-> { [wonder] }, "no record by xai/grok-4.6"],
    "an Opus stand-in for Muse" => [-> { [grok, opus] }, "no record by acp/muse-wonder or acp/muse-spark"],
    "approvals of an earlier head only" =>
      [-> { [grok(head: old_sha), wonder(head: old_sha)] }, "xai/grok-4.6 reviewed an earlier head but not this one"],
    "a Needs fix on this head" =>
      [-> { [grok, wonder(verdict: "Needs fix")] }, "acp/muse-wonder did not approve this head"],
    "a Needs fix that the same reviewer approved on a second look" =>
      [-> { [grok, wonder(verdict: "Needs fix"), wonder] }, "acp/muse-wonder did not approve this head"],
    "a severe finding under an Approved" => [-> { [grok(severe: 1), wonder] }, "xai/grok-4.6 did not approve"],
    "a severe finding remaining under an Approved" =>
      [-> { [grok(remaining: "yes"), wonder] }, "xai/grok-4.6 did not approve"],
    "an Opus review left on an earlier head" =>
      [-> { [opus(head: old_sha), grok, wonder] }, "claude-opus-5-6 reviewed an earlier head but not this one"],
    "Muse Spark after Muse Wonder on an earlier head" =>
      [-> { [wonder(head: old_sha), grok, spark] }, "acp/muse-wonder reviewed an earlier head but not this one"],
    "an approval by a contributor" =>
      [-> { [grok, wonder(by: "CONTRIBUTOR")] }, "no record by acp/muse-wonder or acp/muse-spark"],
    "an approval by someone unknown" =>
      [-> { [grok, wonder(by: "NONE")] }, "no record by acp/muse-wonder or acp/muse-spark"]
  }.each do |name, (records, reason)|
    it "refuses, without reaching land-when-green.sh, on #{name}" do
      out, status, landed = land(instance_exec(&records))

      expect([status, landed]).to eq([7, nil])
      expect(out).to include(reason)
    end
  end

  # A third comment beside two good approvals, each of which must hold the landing by itself.
  {
    "a severe report under another heading (the shape of one on #4460)" =>
      "> AI-generated review (independent reviewer agent), report 3.\n\nSevere 2 | Moderate 1 | Minor 1 | Nit 1\n" \
      "Severe remaining: yes",
    "counts alone" => "Delta review 2\n\n**Severe 1** | Moderate 0 | Minor 0 | Nit 0",
    "counts in words" => "Second look: 2 severe, 0 moderate, 2 minor.",
    "counts without the moderate one" => "Second look: 2 severe, 1 minor.",
    "counts with slashes" => "Third look: Severe 1 / Minor 2 / Nit 2",
    "a severe count alone" => "- Severe: 2",
    "a remaining line alone" => "**Severe remaining:** yes",
    "a remaining line that lists findings" => "Severe remaining: S1 and S2",
    "a remaining line in other words" => "Severe findings remaining: yes",
    "a remaining line within a sentence" => "Done. Severe remaining: yes",
    "a verdict alone" => "### Verdict\n\nsee below",
    "a verdict within a sentence" => "Looked at it again. Verdict: needs a fix.",
    "a bare Needs fix" => "**Needs fix**",
    "a Needs fix with its reason" => "**Needs fix** — S1 is open: the gate still passes.",
    "a Needs fix behind an emoji" => "❌ Needs fix (see S1)",
    "a Needs fix behind a label" => "Result: Needs fix",
    "a verdict in words" => "Overall verdict needs a fix",
    "a refusal" => "Not approved",
    "a verdict in a table" => "| Verdict | Needs fix |",
    "a verdict in HTML" => "<b>Verdict:</b> Needs fix",
    "a verdict in an HTML table" => "<td>Verdict</td><td>Needs fix</td>",
    "a verdict between code marks that read as a tag" => "Checked `a <b`. Verdict: Needs fix -> S1 open",
    "a remaining line between code marks that read as a tag" => "for i <n: Severe remaining: yes, see x -> y",
    "a Needs fix in a numbered list" => "2. Needs fix",
    "a report titled after an earlier one" => "### Review report 3's findings\n\n1. [Severe] the gate passes",
    "the report's own verdict line" => "Verdict (head #{'a' * 40}): broken",
    "a heading with no report" => "> Review report (to follow)"
  }.each do |name, text|
    it "refuses, beside two approvals, on #{name}" do
      out, status, landed = land([grok, wonder, comment(text)])

      expect([status, landed]).to eq([7, nil])
      expect(out).to include("not a clear review record").and include("https://example.test/c")
    end
  end

  # An approving record edited so that one field is absent, in another form, or given with two values.
  {
    "heading" => [["Review report 1 (head #{'a' * 40})", "Review report 1"],
                  ["Review report 1 (head", "Review report 123 (head"],
                  ["Review report 1 (head", "> Review report 1 (head"],
                  ["Review report 1", "1\n2\n3\n4\nReview report 1"],
                  ["(head #{'a' * 40})\nReviewer", "(head #{'a' * 9})\nReviewer"]],
    "reviewer" => [["Reviewer: acp/muse-wonder\n", ""],
                   ["Reviewer: acp/muse-wonder", "Reviewer: acp/muse-wonder or so"],
                   ["Findings:", "Reviewer: xai/grok-4.6"]],
    "severe" => [["Severe 0 | Moderate 1 | Minor 0 | Nit 2\n", ""], ["Severe 0 |", "Found Severe 0 |"],
                 ["Findings:", "Severe 1 | Moderate 0 | Minor 0 | Nit 0 (1 pre-existing)"]],
    "remaining" => [["Severe remaining: no\n", ""], ["Severe remaining: no", "Severe remaining: none"],
                    ["Findings:", "**Severe remaining:** yes"]],
    "report head" => [["Verdict (head #{'a' * 40}): the parser is sound.\n", ""],
                      ["Verdict (head #{'a' * 40})", "Verdict (head #{'b' * 40})"],
                      ["Verdict (head #{'a' * 40})", "Verdict (head #{'a' * 9})"]],
    "verdict" => [["- Verdict: Approved\n", ""], ["- Verdict: Approved", "- Verdict: Approved with changes"],
                  ["- Verdict: Approved", "- [ ] Verdict: Approved"], ["- Verdict: Approved", "❌ Verdict: Approved"],
                  ["Findings:", "**Verdict:** Needs fix"], ["Findings:", "Verdict: Needs fix (body)"],
                  ["Findings:", "Needs fix: S1 is open"], ["the parser is sound", "needs a fix"],
                  ["the parser is sound", "not approved"]]
  }.each do |field, edits|
    edits.each do |from, to|
      it "refuses an unclear #{field}: #{to.empty? ? 'absent' : to.inspect} for #{from.inspect}" do
        out, status, landed = land([grok, wonder(edit: swap(from, to))])

        expect([status, landed]).to eq([7, nil])
        expect(out[/not a clear review record \((.*?)\)/, 1].to_s.split(", ")).to include(field)
      end
    end
  end

  it "tells a check that could not run from a missing approval" do
    out, status, landed = land([grok, wonder], gh_status: 1)
    expect([status, landed]).to eq([8, nil])
    expect(out).to include("cannot read the comments of #42")

    executable("bin/ruby", "exit 127")
    expect(land([grok, wonder])[1, 2]).to eq([8, nil])
  end

  it "refuses an abbreviated SHA as a usage error" do
    expect(land([grok, wonder], args: ["42", "a" * 9])[1, 2]).to eq([2, nil])
  end

  it "names the models the co-primary agents are pinned to" do
    agents = File.expand_path("../../.pi/agents", __dir__)
    pinned = %w[grok muse].map { |name| File.read(File.join(agents, "rigor-reviewer-#{name}.md"))[/^model: (\S+)$/, 1] }
    checker = File.read(File.join(scripts, "check-approvals.rb"))

    expect([checker[/^GROK = "(.+)"$/, 1], checker[/^WONDER = "(.+)"$/, 1]]).to eq(pinned)
  end
end
