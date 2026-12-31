# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "tmpdir"
require "yaml"

# The push-to-master half of ci.yml's "Detect code changes" step (ADR-123, amended 2026-12-31): a push reuses the
# result of the `merge_group` run that tested the same commit, once that run's attestation can be read. The job that
# writes it can wait minutes for a runner, so the step waits while that job is unfinished.
#
# Runs the workflow's own script through bash with `gh`, `git` and `sleep` replaced. The stand-in `gh` applies the
# script's `--jq` filters to API replies, with the job's name taken from ci.yml. `sleep` moves the clock instead of
# waiting, and `unset` stops bash from moving `SECONDS` itself, which would shift it on a busy machine.
RSpec.describe "CI push reuse (ci.yml `Detect code changes`)" do
  let(:sha) { "a" * 40 }
  let(:ci) { YAML.safe_load_file(File.expand_path("../../.github/workflows/ci.yml", __dir__)) }
  let(:tested_tree) { ci.dig("jobs", "tested-tree", "name").sub(/\$\{\{.*?\}\}/, "0123abc") }
  let(:queue_run) { { id: 7, path: ".github/workflows/ci.yml" } }

  before do
    next if ENV.fetch("PATH").split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, "jq")) }
    raise "jq is not on PATH" if ENV["CI"]

    skip "jq is not on PATH"
  end

  def script
    run = ci.dig("jobs", "changes", "steps").find { |step| step["id"] == "detect" }.fetch("run")
    run.gsub("${{ github.event_name }}", "push").gsub("${{ github.ref }}", "refs/heads/master")
  end

  def attestation(commit, trigger: "merge_group")
    uri = "https://github.com/o/r/.github/workflows/ci.yml@refs/heads/gh-readonly-queue/master/pr-1-x"
    certificate = { buildTrigger: trigger, buildConfigURI: uri, buildSignerURI: uri, buildConfigDigest: commit,
                    sourceRepositoryDigest: commit, buildSignerDigest: commit }
    JSON.generate([{ verificationResult: { signature: { certificate: certificate } } }])
  end

  # The reply to a run's job list: the attesting job, beside one that is never finished.
  def jobs(status)
    JSON.generate(jobs: [{ id: 69, name: "CI required", status: "in_progress" },
                         { id: 70, name: tested_tree, status: status }])
  end

  # `job_done_at` and `attested_at` are seconds on the fake clock; nil means never. `failing` names the lookups that
  # fail the way `gh api` does: the error's body on stdout, and exit 1.
  def stubs(job_done_at, attested_at, failing)
    <<~BASH
      unset SECONDS; SECONDS=0
      git() { echo tree; }
      sleep() {
        SECONDS=$((SECONDS + $1)); echo "$SECONDS" > "$RUNNER_TEMP/clock"
        [ "$SECONDS" -lt 9000 ] || { echo "still waiting after 9000s"; exit 99; }
      }
      now() { cat "$RUNNER_TEMP/clock" 2>/dev/null || echo 0; }
      refuse() { printf '{"message":"Not Found","status":"404"}'; return 1; }
      gh() {
        if [ "$1" = attestation ]; then
          [ "$(now)" -ge #{attested_at || 999_999} ] && printf '%s' "$SIGNED"
          return
        fi
        local url="" filter="" reply
        shift
        while [ $# -gt 0 ]; do
          case "$1" in --jq) filter=$2; shift ;; --*) ;; *) url=$1 ;; esac
          shift
        done
        case "$url" in
          "repos/o/r/actions/runs?head_sha=$GITHUB_SHA&event=merge_group")
            #{'refuse; return 1' if failing.include?(:runs)}
            reply=$RUNS ;;
          "repos/o/r/actions/runs/7/jobs?per_page=100")
            #{'refuse; return 1' if failing.include?(:jobs)}
            #{'[ $(($(now) % 60)) -ne 40 ] || { refuse; return 1; }' if failing.include?(:some_jobs)}
            reply=$JOBS_WAITING
            [ "$(now)" -lt #{job_done_at || 999_999} ] || reply=$JOBS_DONE ;;
          "repos/o/r/actions/runs/8/jobs?per_page=100") reply=$JOBS_WAITING ;;
          *) refuse; return 1 ;;
        esac
        jq -r "$filter" <<<"$reply"
      }
    BASH
  end

  def run_step(job_done_at:, attested_at:, signed: attestation(sha), runs: [queue_run], failing: [])
    Dir.mktmpdir("ci-push-reuse-") do |dir|
      output = File.join(dir, "output")
      env = { "RUNNER_TEMP" => dir, "GITHUB_OUTPUT" => output, "GITHUB_SHA" => sha, "REPO" => "o/r",
              "SIGNED" => signed, "RUNS" => JSON.generate(workflow_runs: runs),
              "JOBS_WAITING" => jobs("queued"), "JOBS_DONE" => jobs("completed") }
      out, err, status = Open3.capture3(env, "bash", "-e", "-c",
                                        "#{stubs(job_done_at, attested_at, failing)}\n#{script}", stdin_data: "")
      raise "the step failed: #{out}#{err}" unless status.success?

      clock = File.exist?(File.join(dir, "clock")) ? Integer(File.read(File.join(dir, "clock"))) : 0
      { reused: File.read(output).include?("reused=true"), full: File.read(output).include?("code=true"),
        clock: clock, said: out.include?("Waiting:") }
    end
  end

  it "reuses an attestation that is already there without waiting" do
    expect(run_step(job_done_at: 0, attested_at: 0)).to eq(reused: true, full: false, clock: 0, said: false)
  end

  it "waits, and says so, for an attesting job that starts long after 100 seconds" do
    expect(run_step(job_done_at: 430, attested_at: 430)).to eq(reused: true, full: false, clock: 440, said: true)
  end

  it "gives an attestation about 100 seconds from the end of its job" do
    expect(run_step(job_done_at: 300, attested_at: 390)).to include(reused: true, clock: 400)
  end

  it "runs in full after about 100 seconds when no job is attesting" do
    full = { reused: false, full: true, clock: 100, said: false }

    expect(run_step(job_done_at: 0, attested_at: nil)).to eq(full)
    expect(run_step(job_done_at: nil, attested_at: nil, runs: [])).to eq(full)
  end

  it "does not wait for another workflow's run" do
    other = { id: 8, path: ".github/workflows/other.yml" }

    expect(run_step(job_done_at: 0, attested_at: nil, runs: [queue_run, other])).to include(full: true, clock: 100)
  end

  it "waits no longer than that when either lookup fails" do
    %i[runs jobs].each do |lookup|
      expect(run_step(job_done_at: nil, attested_at: nil, failing: [lookup])).to include(full: true, clock: 100)
    end
  end

  it "keeps waiting through a lookup that fails now and then" do
    expect(run_step(job_done_at: 600, attested_at: 600, failing: [:some_jobs])).to include(reused: true, clock: 600)
  end

  it "gives up on a job that never finishes" do
    expect(run_step(job_done_at: nil, attested_at: nil)).to include(reused: false, full: true, clock: 2800)
  end

  it "runs in full when the attestation names another commit or a pull_request run" do
    [attestation("b" * 40), attestation(sha, trigger: "pull_request")].each do |signed|
      expect(run_step(job_done_at: 0, attested_at: 0, signed: signed)).to include(reused: false, full: true)
    end
  end
end
