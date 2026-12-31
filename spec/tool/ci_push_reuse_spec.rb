# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "tmpdir"
require "yaml"

# The push-to-master half of ci.yml's "Detect code changes" step (ADR-123, amended 2026-11-15): a push reuses the
# result of the `merge_group` run that tested the same commit, once that run's attestation can be read. The job that
# writes it can wait minutes for a runner, so the step waits while that job is unfinished. Runs the workflow's own
# script through bash, with `gh`, `git` and `sleep` replaced; `sleep` moves the clock
# instead of waiting, and `unset` stops bash from moving `SECONDS` itself, which would shift it on a busy machine.
RSpec.describe "CI push reuse (ci.yml `Detect code changes`)" do
  let(:sha) { "a" * 40 }

  before { skip "jq is not installed" unless system("command -v jq", out: File::NULL) }

  def script
    ci = YAML.safe_load_file(File.expand_path("../../.github/workflows/ci.yml", __dir__))
    run = ci.dig("jobs", "changes", "steps").find { |step| step["id"] == "detect" }.fetch("run")
    run.gsub("${{ github.event_name }}", "push").gsub("${{ github.ref }}", "refs/heads/master")
  end

  def attestation(commit, trigger: "merge_group")
    uri = "https://github.com/o/r/.github/workflows/ci.yml@refs/heads/gh-readonly-queue/master/pr-1-x"
    certificate = { buildTrigger: trigger, buildConfigURI: uri, buildSignerURI: uri, buildConfigDigest: commit,
                    sourceRepositoryDigest: commit, buildSignerDigest: commit }
    JSON.generate([{ verificationResult: { signature: { certificate: certificate } } }])
  end

  # `job_done_at` and `attested_at` are seconds on the fake clock; nil means never.
  def run_step(job_done_at:, attested_at:, signed: attestation(sha), lookup: true)
    stubs = <<~BASH
      unset SECONDS; SECONDS=0
      git() { echo tree; }
      sleep() { SECONDS=$((SECONDS + $1)); echo "$SECONDS" > "$RUNNER_TEMP/clock"; }
      now() { cat "$RUNNER_TEMP/clock" 2>/dev/null || echo 0; }
      gh() {
        case "$*" in
          "attestation verify"*) [ "$(now)" -ge #{attested_at || 999_999} ] && printf '%s' "$SIGNED" ;;
          *event=merge_group*) #{lookup ? 'echo 7' : 'return 1'} ;;
          *actions/runs/7/jobs*) [ "$(now)" -ge #{job_done_at || 999_999} ] || echo 70 ;;
          *) return 1 ;;
        esac
      }
    BASH
    Dir.mktmpdir("ci-push-reuse-") do |dir|
      output = File.join(dir, "output")
      env = { "RUNNER_TEMP" => dir, "GITHUB_OUTPUT" => output, "GITHUB_SHA" => sha, "REPO" => "o/r",
              "SIGNED" => signed }
      out, err, status = Open3.capture3(env, "bash", "-e", "-c", "#{stubs}\n#{script}", stdin_data: "")
      raise "the step failed: #{out}#{err}" unless status.success?

      clock = File.exist?(File.join(dir, "clock")) ? Integer(File.read(File.join(dir, "clock"))) : 0
      { reused: File.read(output).include?("reused=true"), full: File.read(output).include?("code=true"), clock: clock }
    end
  end

  it "reuses an attestation that is already there without waiting" do
    expect(run_step(job_done_at: 0, attested_at: 0)).to eq(reused: true, full: false, clock: 0)
  end

  it "waits for an attesting job that starts long after 100 seconds" do
    result = run_step(job_done_at: 430, attested_at: 430)

    expect(result).to include(reused: true, full: false)
    expect(result[:clock]).to be_between(430, 460)
  end

  it "finds an attestation that becomes readable shortly after its job ended" do
    expect(run_step(job_done_at: 300, attested_at: 360)).to include(reused: true, full: false)
  end

  it "runs in full after about 100 seconds when no job is attesting" do
    expect(run_step(job_done_at: 0, attested_at: nil)).to eq(reused: false, full: true, clock: 100)
  end

  it "waits no longer than that when the run cannot be looked up" do
    expect(run_step(job_done_at: nil, attested_at: nil, lookup: false)).to eq(reused: false, full: true, clock: 100)
  end

  it "gives up on a job that never finishes" do
    result = run_step(job_done_at: nil, attested_at: nil)

    expect(result).to include(reused: false, full: true)
    expect(result[:clock]).to be_between(2700, 2900)
  end

  it "runs in full when the attestation names another commit or a pull_request run" do
    [attestation("b" * 40), attestation(sha, trigger: "pull_request")].each do |signed|
      expect(run_step(job_done_at: 0, attested_at: 0, signed: signed)).to include(reused: false, full: true)
    end
  end
end
