# frozen_string_literal: true

# Guard for the `required` job ("CI required") in `.github/workflows/ci.yml`, the one check the merge queue waits for.
# It learns each gate's result through three hand-written places: its `needs` list, a `*_RESULT` variable in the
# step's `env`, and the lines of the step that read those variables. A job missing from any of them can fail while
# "CI required" passes (#4482).
#
# The step is run, not read: its own `run:` text goes through bash with its own `env`, once per job in `needs`, with
# that job alone failing. A variable nothing reads then shows up as a failing job the step accepts. What bash cannot
# show is checked by name: the keys that decide whether the step runs and whether a failure counts.
require "spec_helper"
require "open3"
require "yaml"

CI_REQUIRED_WORKFLOW = File.expand_path("../../.github/workflows/ci.yml", __dir__)

# The jobs "CI required" does not wait for, each with its reason. Any other job of ci.yml has to be in `needs`.
CI_REQUIRED_NOT_GATES = {
  "required" => "the job itself",
  "tested-tree" => "runs after `required`, and attests only what it passed",
  "save-timings" => "stores the shard timings for later runs; it checks nothing",
  "engine-allocations" => "advisory",
  "mastodon-diagnostics" => "advisory"
}.freeze

RSpec.describe "CI required (ci.yml `required`)" do
  let(:jobs) { YAML.safe_load_file(CI_REQUIRED_WORKFLOW, aliases: true).fetch("jobs") }
  let(:needs) { jobs.fetch("required").fetch("needs") }
  let(:step) do
    steps = jobs.fetch("required").fetch("steps")
    raise "`required` has #{steps.size} steps; this spec runs exactly one" unless steps.one?

    steps.first
  end

  # The variable of the step's `env` that holds each job's result, by job.
  def result_variables
    step.fetch("env").filter_map do |name, value|
      job = value[/\A\$\{\{\s*needs\.([\w-]+)\.result\s*\}\}\z/, 1]
      [job, name] if job
    end.to_h
  end

  # The step's `env` as GitHub fills it for a full run of a code change in which each job ended as `results` says.
  def environment(results)
    jobs_by_variable = result_variables.invert
    step.fetch("env").to_h do |name, value|
      next [name, results.fetch(jobs_by_variable[name])] if jobs_by_variable.key?(name)
      next [name, "true"] if value.match?(/\A\$\{\{\s*needs\.changes\.outputs\.(?:code|full)\s*\}\}\z/)

      raise "this spec does not know how to fill #{name}: #{value.inspect}"
    end
  end

  # Whether the step passes when every job succeeded except as `overrides` says. `bash -e` is how Actions runs it.
  def passes?(overrides = {})
    unknown = overrides.keys - needs
    raise "`required` does not wait for #{unknown.join(', ')}" if unknown.any?

    results = needs.to_h { |job| [job, "success"] }.merge(overrides)
    _, status = Open3.capture2e(environment(results), "bash", "-e", "-c", step.fetch("run"), stdin_data: "")
    status.success?
  end

  it "waits for every job of the workflow but the listed ones" do
    missing = jobs.keys - needs - CI_REQUIRED_NOT_GATES.keys
    expect(missing).to be_empty, <<~MESSAGE
      These jobs of ci.yml can fail without failing "CI required": #{missing.join(', ')}.
      Add each to `needs`, `env` and the loop of the `required` job, or, if it is advisory or no gate, to
      CI_REQUIRED_NOT_GATES in #{__FILE__} with its reason.
    MESSAGE
  end

  it "lists as no gate only jobs that exist and that `required` does not wait for" do
    stale = CI_REQUIRED_NOT_GATES.keys.reject { |job| jobs.key?(job) && !needs.include?(job) }
    expect(stale).to be_empty, "remove from CI_REQUIRED_NOT_GATES: #{stale.join(', ')}"
  end

  it "has a variable for the result of every job it waits for" do
    missing = needs - result_variables.keys
    expect(missing).to be_empty, "no variable of the `required` step's `env` holds the result of: #{missing.join(', ')}"
  end

  it "passes when every job succeeded, and when a gate was skipped" do
    expect(passes?).to be(true)
    expect(passes?("docs-check" => "skipped", "nix-package" => "skipped")).to be(true)
  end

  it "fails when the tests were skipped on a code change" do
    expect(passes?("test" => "skipped")).to be(false)
  end

  # Without `always()` a failed gate skips this job, and GitHub's merge box counts a skipped required check as passing.
  it "runs whatever its gates answered, on everything but a draft" do
    expect(jobs.fetch("required")["if"])
      .to eq("always() && !(github.event_name == 'pull_request' && github.event.pull_request.draft)")
    expect(step).not_to have_key("if")
  end

  # `continue-on-error` on a job reports success to the jobs that need it, whatever happened.
  it "lets no failure through `continue-on-error`" do
    lenient = ["required", *needs].select { |job| jobs.fetch(job).key?("continue-on-error") }
    expect(lenient).to be_empty, "these jobs report success when they fail: #{lenient.join(', ')}"
    expect(step).not_to have_key("continue-on-error")
  end

  %w[failure cancelled].each do |result|
    it "fails when any one job it waits for ends as #{result}" do
      ignored = needs.select { |job| passes?(job => result) }
      expect(ignored).to be_empty, <<~MESSAGE
        "CI required" passes although one of these jobs ended as #{result}: #{ignored.join(', ')}.
        Each needs a variable set to `${{ needs.<job>.result }}` in the step's `env`, read by the loop in its `run`.
      MESSAGE
    end
  end
end
