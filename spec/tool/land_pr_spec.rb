# frozen_string_literal: true

# Gates `bin/land-pr`, the one way a PR enters master's merge queue (ADR-123, contribution-flow.md).
#
# Each example runs the shipped script with a stand-in `gh` first on PATH. The stand-in answers each call
# with the next scripted reply (already in the `--jq` output shape the script asks for) and logs its
# arguments, so an example can assert that a refusal never reached the enqueue mutation: a refusal that
# still queued is the defect. LAND_PR_INTERVAL=0 makes the polling loop run without sleeping.

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

RSpec.describe "bin/land-pr" do
  let(:script) { File.expand_path("../../bin/land-pr", __dir__) }
  let(:root) { Dir.mktmpdir("land-pr") }
  let(:sha) { "a" * 40 }

  after { FileUtils.rm_rf(root) }

  # The PR as the first query reads it: id, draft, state, queue on master, queued, base, head, head branch, then
  # `reviews`: the count of `Review report k` comments, and how many of them are the escalated review.
  def info(draft: false, state: "OPEN", queue: true, queued: false, head: sha, branch: "topic", reviews: [1, 0])
    ["PR_id", draft, state, queue, queued, "master", head, branch, *reviews].join("\t")
  end

  # The head's "CI required" check runs as bin/ci-required lists them: <id> <conclusion> <check suite>, one per
  # line, conclusions lower-case as the REST API spells them and null while pending.
  def checks(*runs)
    runs = ["7 success 1"] if runs.empty?
    runs.join("\n")
  end

  # The two reads of a PR that may be queued: its fields, then a passing CI required.
  def green
    [[info, 0], [checks, 0]]
  end

  def poll(state, queued: false, oid: "")
    [state, queued, oid].join("\t")
  end

  # Each reply is [stdout, exit status]; calls past the last reply fail.
  def write_gh_stub(bin, replies)
    FileUtils.mkdir_p(bin)
    replies.each_with_index do |(out, status), i|
      File.write(File.join(root, "reply-#{i}"), "#{out}\n")
      File.write(File.join(root, "status-#{i}"), status.to_s)
    end
    File.write(File.join(bin, "gh"), <<~SH)
      #!/usr/bin/env bash
      n=$(cat "#{root}/count" 2>/dev/null || echo 0)
      echo $((n + 1)) > "#{root}/count"
      printf '%s\\n' "$*" >> "#{root}/calls"
      prev=""; for a in "$@"; do [[ "$prev" == --jq ]] && printf '%s' "$a" > "#{root}/jq-$n"; prev="$a"; done
      [[ -f "#{root}/reply-$n" ]] || exit 1
      if [[ "$(cat "#{root}/status-$n")" == 0 ]]; then cat "#{root}/reply-$n"; else cat "#{root}/reply-$n" >&2; fi
      exit "$(cat "#{root}/status-$n")"
    SH
    FileUtils.chmod(0o755, File.join(bin, "gh"))
  end

  def run_land_pr_streams(*, replies:, env: {})
    bin = File.join(root, "bin")
    write_gh_stub(bin, replies)
    env = { "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "LAND_PR_INTERVAL" => "0" }.merge(env)
    out, err, status = Open3.capture3(env, script, *, stdin_data: "")
    [out, err, status.exitstatus]
  end

  def run_land_pr(*, replies:, env: {})
    out, err, code = run_land_pr_streams(*, replies:, env:)
    ["#{out}#{err}", code]
  end

  def calls
    File.exist?(File.join(root, "calls")) ? File.read(File.join(root, "calls")) : ""
  end

  def enqueued?
    calls.include?("enqueuePullRequest") || calls.include?("merge-async")
  end

  def stacked_refusal
    "This pull request is part of a stack and must be enqueued using the asynchronous merge REST API."
  end

  # The merge-async reply is the raw JSON body; a 409 is the same body after its "HTTP 409" line.
  def async_body(status, uuid: "u-1", action: "merge_queue")
    %({"status":"#{status}","details":{"message":"ok","uuid":"#{uuid}","merge_action":"#{action}"}})
  end

  def conflict_body(action: "merge_queue", uuid: "u-9")
    "gh: merge already pending (HTTP 409)\n#{async_body('pending', uuid: uuid, action: action)}"
  end

  it "requests a native-stack PR through the merge-async REST endpoint once GraphQL refuses it" do
    out, code = run_land_pr("42", sha, "--no-wait",
                            replies: [*green, [stacked_refusal, 1], [async_body("pending"), 0]])
    expect(code).to eq(0)
    expect(out).to include("native stack", "merge requested (pending)", "request u-1")
    expect(out).not_to include("queued")
    rest_call = calls.lines.grep(/merge-async/).first.to_s
    expect(rest_call).to include("-X PUT repos/rigortype/rigor/pulls/42/merge-async", "-f sha=#{sha}",
                                 "-f merge_action=merge_queue")
  end

  it "waits for a native-stack PR requested through merge-async until it merges" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [async_body("pending"), 0],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("merged as #{'b' * 40}")
  end

  it "reports a merge-async request that is already in the queue as such" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1],
                                                 [async_body("enqueued", uuid: "u-2"), 0],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("already in the merge queue", "u-2")
  end

  it "reports a merge-async request that is already merged as such" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1],
                                                 [async_body("merged", uuid: "u-3"), 0],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("already merged", "u-3")
  end

  it "waits for a 409 whose pending request is for the merge queue" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [conflict_body, 1],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("already has a merge request pending at #{sha}, request u-9; waiting")
  end

  it "refuses a 409 whose pending request uses another merge action, without waiting" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1],
                                                 [conflict_body(action: "direct_merge"), 1]])
    expect(code).to eq(1)
    expect(out).to include("uses direct_merge, not the merge queue; refusing to endorse it")
    expect(out).not_to include("waiting")
  end

  it "reports a refusal from merge-async with GitHub's reply, without waiting" do
    out, code = run_land_pr("42", sha, "--no-wait", replies: [*green, [stacked_refusal, 1], ["draft", 1]])
    expect(code).to eq(1)
    expect(out).to include("through the merge-async API: draft")
  end

  it "dies when merge-async accepts the request and reports it failed" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [async_body("failed"), 0]])
    expect([code, enqueued?]).to eq([1, true])
    expect(out).to include("failed the merge-async request")
    expect(out).not_to include("unreadable")
  end

  it "keeps polling while the merge-async request is pending, then waits for the merge" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [async_body("pending"), 0],
                                                 [poll("OPEN"), 0], [poll("OPEN"), 0],
                                                 ["pending waiting for checks", 0],
                                                 [poll("OPEN", queued: true), 0],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("merged as #{'b' * 40}")
    expect(calls).to include('"\(.status) \(.details.message // "")"')
  end

  it "gives up with the request's status once a pending request passes the bound" do
    replies = [*green, [stacked_refusal, 1], [async_body("pending"), 0],
               [poll("OPEN"), 0], [poll("OPEN"), 0], ["pending waiting for checks", 0]]
    out, code = run_land_pr("42", sha, env: { "LAND_PR_PENDING_LIMIT" => "0" }, replies: replies)
    expect(code).to eq(1)
    expect(out).to include("merge-async request u-1 is still pending after 0 minutes", "waiting for checks")
  end

  # A stub `date` ticks one second per call (100, 101, ...), so the bound is crossed between two
  # pending reads. A watch that restarted the clock on every read would never reach it.
  def stub_clock
    bin = File.join(root, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "date"), <<~SH)
      #!/usr/bin/env bash
      n=$(cat "#{root}/clock" 2>/dev/null || echo 0)
      echo $((n + 1)) > "#{root}/clock"
      echo $((100 + n))
    SH
    FileUtils.chmod(0o755, File.join(bin, "date"))
  end

  it "stops polling once the pending clock, started at the first pending read, passes the bound" do
    stub_clock
    replies = [*green, [stacked_refusal, 1], [async_body("pending"), 0],
               [poll("OPEN"), 0], [poll("OPEN"), 0], ["pending waiting for checks", 0],
               [poll("OPEN"), 0], [poll("OPEN"), 0], ["pending waiting for checks", 0]]
    out, code = run_land_pr("42", sha, env: { "LAND_PR_PENDING_LIMIT" => "1" }, replies: replies)
    expect(code).to eq(1)
    expect(out).to include("merge-async request u-1 is still pending after 0 minutes")
    expect(File.read(File.join(root, "count")).to_i).to eq(10)
  end

  it "keeps polling while the request reads merged until the PR merges" do
    replies = [*green, [stacked_refusal, 1], [async_body("pending"), 0],
               [poll("OPEN"), 0], [poll("OPEN"), 0], ["merged", 0],
               [poll("OPEN", queued: true), 0], [poll("MERGED", oid: "b" * 40), 0]]
    out, code = run_land_pr("42", sha, replies: replies)
    expect(code).to eq(0)
    expect(out).to include("merged as #{'b' * 40}")
  end

  it "refuses a 2xx reply whose status it cannot parse, and says the request may still be accepted" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], ["{}", 0]])
    expect(code).to eq(1)
    expect(out).to include("could not read the merge-async reply", "may still have been accepted")
  end

  it "refuses when the request reads enqueued but the PR is not in the queue" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [async_body("pending"), 0],
                                                 [poll("OPEN"), 0], [poll("OPEN"), 0], ["enqueued ", 0]])
    expect(code).to eq(1)
    expect(out).to include("is not in the queue, but merge-async request u-1 reads enqueued")
  end

  it "names the merge-async request when a requested PR never reaches the queue" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [async_body("pending"), 0],
                                                 [poll("OPEN"), 0], [poll("OPEN"), 0],
                                                 ["failed Merge conflict", 0]])
    expect(code).to eq(1)
    expect(out).to include("is not queued or merged", "merge-async request u-1 is failed",
                           "(Merge conflict)")
    expect(calls).to include("merge-async/u-1")
  end

  it "dies when the merge-async request cannot be read" do
    out, code = run_land_pr("42", sha, replies: [*green, [stacked_refusal, 1], [async_body("pending"), 0],
                                                 [poll("OPEN"), 0], [poll("OPEN"), 0], ["HTTP 500", 1]])
    expect(code).to eq(1)
    expect(out).to include("cannot be read")
  end

  it "prints the queue position GraphQL reports for an ordinary queue" do
    out, code = run_land_pr("42", sha, "--no-wait",
                            replies: [*green, ["land-pr: #42 queued at #{sha}, position 3", 0]])
    expect(code).to eq(0)
    expect(out).to include("queued at #{sha}, position 3")
    expect(calls).to include('position \(.data.enqueuePullRequest.mergeQueueEntry.position)')
  end

  it "does not fall back to merge-async for a GraphQL refusal that is not the stacked one" do
    out, code = run_land_pr("42", sha, "--no-wait", replies: [*green, ["Resource not accessible", 1]])
    expect(code).to eq(1)
    expect(out).to include("GitHub refused to queue #42", "Resource not accessible")
    expect(calls).not_to include("merge-async")
  end

  it "queues the reviewed head, passing it as the expected head, and reports the merge commit" do
    out, code = run_land_pr("42", sha, replies: [*green, ["queued", 0], [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("merged as #{'b' * 40}")
    expect(calls).to match(/enqueuePullRequest.*expectedHeadOid/)
    expect(calls).to include("sha=#{sha}")
  end

  it "reads CI required from the reviewed head's own check runs, every page, and the PR's fields by name" do
    run_land_pr("42", sha, "--no-wait", replies: [*green, ["queued", 0]])
    expect(calls).to include("headRefOid", "isMergeQueueEnabled", "--paginate",
                             "repos/rigortype/rigor/commits/#{sha}/check-runs?check_name=CI%20required&filter=all")
  end

  it "refuses when CI required cannot be read, before queueing" do
    out, code = run_land_pr("42", sha, replies: [[info, 0], ["HTTP 502", 1]])
    expect([code, enqueued?]).to eq([1, false])
    expect(out).to include("cannot read")
  end

  it "refuses a head other than the reviewed one, before queueing" do
    out, code = run_land_pr("42", sha, replies: [[info(head: "c" * 40), 0]])
    expect([code, enqueued?]).to eq([1, false])
    expect(out).to include("not the reviewed")
  end

  it "refuses a PR whose base is not master, before queueing, so the bottom PR lands first" do
    reply = ["PR_id", false, "OPEN", true, false, "parent-branch", sha, "topic"].join("\t")
    out, code = run_land_pr("42", sha, replies: [[reply, 0]])
    expect([code, enqueued?]).to eq([1, false])
    expect(out).to include("land the bottom PR of its stack first")
  end

  it "refuses when CI required on the head has not passed, before queueing" do
    ["7 failure 1", "", "7 null 1", "7 skipped 1", "7 cancelled 1"].each do |ci|
      FileUtils.rm_f(Dir.glob(File.join(root, "*")))
      _, code = run_land_pr("42", sha, replies: [[info, 0], [ci, 0]])
      expect([ci, code, enqueued?]).to eq([ci, 1, false])
    end
  end

  # After `gh pr ready` the head carries the draft's light run (SKIPPED) and the full run's check; a
  # re-run adds another. Only the newest, by check-run id, is the verdict.
  it "reads only the newest CI required check run on the head" do
    { %w[7:skipped 12:success] => 0, %w[12:success 7:skipped] => 0, %w[7:skipped 12:null] => 1,
      %w[7:success 12:failure] => 1, %w[12:failure 7:success] => 1, %w[9:success 12:null] => 1,
      %w[7:failure 12:success] => 0 }.each do |runs, want|
      FileUtils.rm_f(Dir.glob(File.join(root, "*")))
      lines = runs.map { |run| "#{run.tr(':', ' ')} 1" }
      out, code = run_land_pr("42", sha, "--no-wait", replies: [[info, 0], [checks(*lines), 0], ["queued", 0]])
      expect([runs, code, enqueued?]).to eq([runs, want, want.zero?])
      expect(out).to include("not SUCCESS") unless want.zero?
    end
  end

  it "refuses a release PR without RIGOR_RELEASE_APPROVED=1, before queueing, and queues it with it" do
    out, code = run_land_pr("42", sha, replies: [[info(branch: "release/0.5.0"), 0]])
    expect([code, enqueued?]).to eq([1, false])
    expect(out).to include("RIGOR_RELEASE_APPROVED=1")
    FileUtils.rm_f(Dir.glob(File.join(root, "*")))
    replies = [[info(branch: "release/0.5.0"), 0], [checks, 0], ["queued", 0]]
    _, code = run_land_pr("42", sha, "--no-wait", env: { "RIGOR_RELEASE_APPROVED" => "1" }, replies: replies)
    expect([code, enqueued?]).to eq([0, true])
  end

  it "queues up to four review reports, and more than four only with an escalated review among them" do
    [[0, 0, 0], [4, 0, 0], [5, 0, 1], [5, 1, 0], [6, 1, 0]].each do |reports, escalated, want|
      FileUtils.rm_f(Dir.glob(File.join(root, "*")))
      replies = [[info(reviews: [reports, escalated]), 0], [checks, 0], ["queued", 0]]
      out, code = run_land_pr("42", sha, "--no-wait", replies:)
      expect([reports, escalated, code, enqueued?]).to eq([reports, escalated, want, want.zero?])
      expect(out).to include("no escalated review") unless want.zero?
    end
  end

  # The stand-in `gh` returns replies already in the `--jq` shape, so the filter that counts the reports is run
  # here on its own, through `jq`, over comment bodies in the shapes coordinators post. CI's runner image ships jq;
  # a local run without it skips, and CI fails rather than skips.
  def report_counts_json(bodies, release_nodes: [{ "number" => 4592, "headRefName" => "release/0.5.2" },
                                                 { "number" => 4593, "headRefName" => "topic" }])
    nodes = bodies.map { |body| { "body" => body } }
    repo = { "pullRequest" => { "comments" => { "nodes" => nodes } } }
    repo["releasePrs"] = release_nodes.is_a?(Array) ? { "nodes" => release_nodes } : release_nodes
    JSON.generate("data" => { "repository" => repo })
  end

  def jq_path
    ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |d| File.join(d, "jq") }.find { |p| File.executable?(p) }
  end

  it "counts review reports past the disclosure line, by the highest k, and only `(escalated` as escalated" do
    jq = jq_path
    raise "jq is not on PATH" if jq.nil? && ENV["CI"]

    skip "jq is not on PATH" if jq.nil?

    run_land_pr("42", sha, replies: [[info(state: "CLOSED"), 0]])
    filter = File.read(File.join(root, "jq-0"))
    count = lambda do |*bodies|
      out, status = Open3.capture2(jq, "-r", filter, stdin_data: report_counts_json(bodies))
      raise "jq failed: #{out}" unless status.success?

      fields = out.chomp.split("\t", -1)
      expect(fields.last).to eq("#4592 release/0.5.2")
      fields[-3, 2].map(&:to_i)
    end
    disclosure = "_An AI agent (Claude Code) wrote this comment._\n\n"
    expect(count.call(*(1..5).map { |k| "#{disclosure}Review report #{k} (head abc)\nSevere 0" })).to eq([5, 0])
    expect(count.call("## Review report 1\r\nSevere 0", "#{disclosure}Review report 5 (delta, head a)")).to eq([5, 0])
    expect(count.call("#{disclosure}**Review report 4 (escalated, head a)**", "Review report 5 (not escalated)"))
      .to eq([5, 1])
    expect(count.call("Two reports so far.\n\n**Review report 1**\nSevere 1\n\n**Review report 2**")).to eq([1, 0])
    expect(count.call("Review report 2026 notes", "LGTM", "> Review report 3")).to eq([0, 0])
    expect(count.call("#{disclosure}Review report 12 (head a)")).to eq([12, 0])
  end

  it "does not count review reports on a release PR, which the user reviews" do
    replies = [[info(branch: "release/0.5.0", reviews: [6, 0]), 0], [checks, 0], ["queued", 0]]
    _, code = run_land_pr("42", sha, "--no-wait", env: { "RIGOR_RELEASE_APPROVED" => "1" }, replies: replies)
    expect([code, enqueued?]).to eq([0, true])
  end

  it "extracts empty, null, and multiple open release PRs in the GraphQL jq filter" do
    jq = jq_path
    raise "jq is not on PATH" if jq.nil? && ENV["CI"]

    skip "jq is not on PATH" if jq.nil?

    run_land_pr("42", sha, replies: [[info(state: "CLOSED"), 0]])
    filter = File.read(File.join(root, "jq-0"))
    extract = lambda do |nodes|
      out, status = Open3.capture2(jq, "-r", filter, stdin_data: report_counts_json([], release_nodes: nodes))
      raise "jq failed: #{out}" unless status.success?

      out.chomp.split("\t", -1).last
    end

    expect(extract.call([])).to eq("")
    expect(extract.call(nil)).to eq("")
    expect(extract.call([{ "number" => 4592, "headRefName" => "release/0.5.2" },
                         { "number" => 4600, "headRefName" => "release/0.5.3" }]))
      .to eq("#4592 release/0.5.2, #4600 release/0.5.3")
  end

  it "warns on stderr without blocking when an open release PR targets master" do
    replies = [["#{info}\t#4592 release/0.5.2", 0], [checks, 0], ["queued", 0]]
    out, err, code = run_land_pr_streams("42", sha, "--no-wait", replies: replies)
    expect([code, enqueued?]).to eq([0, true])
    expect(out).not_to include("open release PR")
    expect(err).to include("warning: open release PR (#4592 release/0.5.2) targets master")
  end

  it "does not warn when no open release PR exists (10-field or empty 11th field)" do
    [info, "#{info}\t"].each do |reply|
      FileUtils.rm_f(Dir.glob(File.join(root, "*")))
      out, err, code = run_land_pr_streams("42", sha, "--no-wait", replies: [[reply, 0], [checks, 0], ["queued", 0]])
      expect([code, enqueued?]).to eq([0, true])
      expect("#{out}#{err}").not_to include("open release PR")
    end
  end

  it "does not warn about open release PRs when landing a release PR or waiting on a queued PR" do
    rel = [["#{info(branch: 'release/0.5.2')}\t#4592 release/0.5.2", 0], [checks, 0], ["queued", 0]]
    out, code = run_land_pr("4592", sha, "--no-wait", env: { "RIGOR_RELEASE_APPROVED" => "1" }, replies: rel)
    expect(code).to eq(0)
    expect(out).not_to include("open release PR")

    FileUtils.rm_f(Dir.glob(File.join(root, "*")))
    queued = [["#{info(queued: true)}\t#4592 release/0.5.2", 0], [poll("MERGED", oid: "b" * 40), 0]]
    out, code = run_land_pr("42", sha, replies: queued)
    expect(code).to eq(0)
    expect(out).not_to include("open release PR")
  end

  it "refuses when master has no merge queue, a draft, or a closed PR, before queueing" do
    [{ queue: false }, { draft: true }, { state: "CLOSED" }].each do |shape|
      FileUtils.rm_f(Dir.glob(File.join(root, "*")))
      _, code = run_land_pr("42", sha, replies: [[info(**shape), 0]])
      expect([shape, code, enqueued?]).to eq([shape, 1, false])
    end
  end

  it "only waits when the PR is already queued, whatever its review reports" do
    out, code = run_land_pr("42", sha, replies: [[info(queued: true, reviews: [6, 0]), 0],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect([code, enqueued?]).to eq([0, false])
    expect(out).to include("already queued")
  end

  it "re-reads once before calling a PR dropped, so a lagging merge still reports merged" do
    _, code = run_land_pr("42", sha, replies: [*green, ["queued", 0], [poll("OPEN"), 0],
                                               [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
  end

  it "reports a PR that stays out of the queue as dropped" do
    out, code = run_land_pr("42", sha, replies: [*green, ["queued", 0], [poll("OPEN"), 0], [poll("OPEN"), 0]])
    expect(code).to eq(1)
    expect(out).to include("left the queue unmerged")
  end

  it "waits for the merge commit when the state reads MERGED before it" do
    out, code = run_land_pr("42", sha, replies: [*green, ["queued", 0], [poll("MERGED"), 0],
                                                 [poll("MERGED", oid: "b" * 40), 0]])
    expect(code).to eq(0)
    expect(out).to include("merged as #{'b' * 40}")
  end

  it "gives up after ten unreadable polls in a row" do
    out, code = run_land_pr("42", sha, replies: [*green, ["queued", 0]])
    expect(code).to eq(1)
    expect(out).to include("unreadable for 10 polls")
    expect(File.read(File.join(root, "count")).to_i).to eq(13) # two reads, the enqueue, then ten failed polls
  end

  it "returns once queued with --no-wait" do
    _, code = run_land_pr("42", sha, "--no-wait", replies: [*green, ["queued", 0]])
    expect([code, enqueued?]).to eq([0, true])
  end

  it "rejects a missing SHA and a second number as usage errors" do
    expect(run_land_pr("42", replies: []).last).to eq(2)
    expect(run_land_pr("42", "43", replies: []).last).to eq(2)
    expect(calls).to be_empty
  end
end
