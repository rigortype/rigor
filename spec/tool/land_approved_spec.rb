# frozen_string_literal: true

# Gates `agents/pi-harness/scripts/land-approved.sh` and the `check-approvals.rb` it runs first: which review
# records on a PR let a Muse Spark orchestrator land it.
#
# A stand-in `gh` first on PATH answers the comment read with a JSON file, in the shape `--paginate --slurp`
# gives (one array per page). The scripts run from a copy beside a stand-in land-when-green.sh, which logs its
# arguments and exits with a status of its own, so a run that reaches it is a run that would land.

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

  # A record as the orchestrator posts it. `without` drops the lines starting with it, `extra` adds one.
  def report(reviewer, head: sha, severe: 0, remaining: "no", verdict: "Approved", by: "MEMBER", **edits)
    lines = ["This comment was written by an AI agent.", "", "Review report 1 (head #{head})", "Reviewer: #{reviewer}",
             "Severe #{severe} | Moderate 1 | Minor 0 | Nit 2", "Severe remaining: #{remaining}", "Verdict: #{verdict}"]
    lines.reject! { |line| line.start_with?(edits[:without]) } if edits[:without]
    { "body" => [*lines, *edits[:extra]].join("\r\n"), "author_association" => by, "html_url" => "https://example.test/#{reviewer}" }
  end

  def grok(**) = report("xai/grok-4.6", **)
  def wonder(**) = report("acp/muse-wonder", **)
  def spark(**) = report("acp/muse-spark", **)
  def opus(**) = report("claude-bridge/claude-opus-5-6", **)

  # Runs the landing command; returns [output, exit status, the arguments land-when-green.sh got or nil].
  def land(*pages, args: ["42", sha], gh_status: 0)
    File.write(File.join(root, "comments.json"), JSON.generate(pages))
    executable("bin/gh", %(echo "$*" >> "#{root}/calls"\ncat "#{root}/comments.json"\nexit #{gh_status}))
    env = { "PATH" => "#{root}/bin:#{ENV.fetch('PATH')}" }
    out, status = Open3.capture2e(env, File.join(root, "land-approved.sh"), *args, stdin_data: "")
    landed = File.join(root, "landed")
    [out, status.exitstatus, File.exist?(landed) ? File.read(landed).strip : nil]
  end

  it "hands over to land-when-green.sh, with its exit status, when Grok and Muse Wonder approved the head" do
    out, status, landed = land([grok, wonder])

    expect([status, landed]).to eq([42, "42 #{sha}"])
    expect(out).to include("approved at #{sha} by xai/grok-4.6, acp/muse-wonder")
  end

  it "takes Muse Spark as the Muse pass, and reads records past the first page of comments" do
    chatter = { "body" => "Thanks", "author_association" => "NONE", "html_url" => "https://example.test/c" }

    expect(land([chatter, grok], [spark])[1, 2]).to eq([42, "42 #{sha}"])
  end

  it "lets new approvals of a fixed head follow a Needs fix on the earlier one" do
    earlier = [grok(head: old_sha, severe: 1, remaining: "yes", verdict: "Needs fix"), wonder(head: old_sha)]

    expect(land([*earlier, grok, wonder])[1]).to eq(42)
  end

  it "lets Muse Wonder on this head replace Muse Spark on an earlier one" do
    expect(land([spark(head: old_sha), grok, wonder])[1]).to eq(42)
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
    "a report with no reviewer" => [-> { [grok, wonder, opus(without: "Reviewer")] }, "cannot read reviewer"],
    "a report with two verdicts" =>
      [-> { [grok, wonder(extra: "Verdict: Needs fix")] }, "cannot read verdict"],
    "a report with a short head" => [-> { [grok, wonder, opus(head: "a" * 9)] }, "cannot read head"],
    "an approval by someone outside the repository" =>
      [-> { [grok, wonder(by: "NONE")] }, "no record by acp/muse-wonder or acp/muse-spark"]
  }.each do |name, (records, reason)|
    it "refuses, without reaching land-when-green.sh, on #{name}" do
      out, status, landed = land(instance_exec(&records))

      expect([status, landed]).to eq([7, nil])
      expect(out).to include(reason)
    end
  end

  it "refuses when GitHub cannot be read, whatever it printed" do
    out, status, landed = land([grok, wonder], gh_status: 1)

    expect([status, landed]).to eq([7, nil])
    expect(out).to include("cannot read the comments of #42")
  end

  it "refuses an abbreviated SHA" do
    expect(land([grok, wonder], args: ["42", "a" * 9])[1, 2]).to eq([7, nil])
  end

  it "asks for the comments of the PR it was given" do
    land([grok, wonder])

    expect(File.read(File.join(root, "calls"))).to include("repos/rigortype/rigor/issues/42/comments")
  end

  it "names the models the co-primary agents are pinned to" do
    agents = File.expand_path("../../.pi/agents", __dir__)
    pinned = %w[grok muse].map { |name| File.read(File.join(agents, "rigor-reviewer-#{name}.md"))[/^model: (\S+)$/, 1] }
    checker = File.read(File.join(scripts, "check-approvals.rb"))

    expect([checker[/^GROK = "(.+)"$/, 1], checker[/^WONDER = "(.+)"$/, 1]]).to eq(pinned)
  end
end
