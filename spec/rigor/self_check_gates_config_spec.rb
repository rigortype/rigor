# frozen_string_literal: true

require "rigor"
require "shellwords"
require "yaml"

# #3324 (variant B on #3353): the self-check proper reads `.rigor.dist.yml` with `parameter_inference: true`, and the
# consistency and precision gates read `.rigor.gates.yml`, which is the same configuration with the key off. This
# spec keeps the split from drifting:
#
# - the gates file differs from the dist file in that one key alone;
# - every command of the key-off targets and steps passes `--config .rigor.gates.yml` (`--config=` too, and on a
#   continuation line of the same command), and no command of the key-on targets passes `--config` at all;
# - the lists below are fixed and named, so every step of ci.yml's `acceptance-*` jobs that runs rigor (a `run:`
#   naming `exe/rigor`, `make check*`, `make coverage`, or a `tool/*.rb` that drives the CLI or the runner) must be
#   in `ci_steps`, and every gate the step named by `lanes_step` starts must be in `ci_lanes`. A NEW heavy step or
#   gate fails here, naming itself, until it is added on the side it belongs on.
#
# It also holds each of those gates to one step that judges it: `tool/gate_lanes.rb run` exits 0 whatever they answer.
RSpec.describe "The self-check's gates configuration" do
  def self.makefile_key_off = { "coverage" => 1, "coverage-tighten" => 1, "check-incremental" => 2 }
  def self.makefile_key_on = %w[check check-json check-plugins check-mutation-cache]

  # Each acceptance-* job step that runs rigor: the Makefile target it delegates to (whose side the lists above
  # assert), or `[:off, <number of rigor commands>]` for a step that runs rigor itself with the key off.
  def self.ci_steps
    {
      "Run mutation-cache gate" => "make check-mutation-cache",
      "Run the callee-floor memo audit" => [:off, 1]
    }
  end

  def self.lanes_step = "Run the analysis gates, two at a time"

  # Each gate that step starts side by side, by name: the Makefile target it runs, or the variable of the step's `env:`
  # that holds its script, with the number of rigor commands there, all with the key off.
  def self.ci_lanes
    {
      "bleeding-edge" => "make check-bleeding-edge",
      "incremental" => "make check-incremental",
      "coverage" => "make coverage",
      "shadow" => ["SHADOW", 2],
      "plugin-contract" => "make check-plugins"
    }
  end

  def repo_root
    File.expand_path("../..", __dir__)
  end

  def gates_flag = /--config[= ]\.rigor\.gates\.yml(\s|\z)/

  # Shell text split into commands, with backslash continuations joined, keeping those that run rigor.
  def rigor_commands(text)
    text.gsub(/\\\n\s*/, " ").lines.map(&:strip).select { |command| runs_rigor_command?(command) }
  end

  def runs_rigor_command?(command)
    return true if command.match?(%r{exe/rigor (check|coverage)})

    command.scan(%r{tool/\S+\.rb}).any? { |path| tool_runs_rigor?(path) }
  end

  def makefile_recipe(target)
    lines = File.readlines(File.join(repo_root, "Makefile"))
    start = lines.index { |line| line.start_with?("#{target}:") }
    raise "Makefile has no `#{target}:` target" if start.nil?

    lines[(start + 1)..].take_while { |line| line.start_with?("\t") }.map { |line| line.delete_prefix("\t") }.join
  end

  def acceptance_steps
    ci = YAML.safe_load_file(File.join(repo_root, ".github/workflows/ci.yml"))
    jobs = ci["jobs"].select { |id, _| id.start_with?("acceptance-") }
    raise "ci.yml has no acceptance-* job" if jobs.empty?

    jobs.values.flat_map { |job| job["steps"] }.select { |step| step["run"] }
  end

  def lanes_step
    acceptance_steps.find { |step| step["name"] == self.class.lanes_step } ||
      raise("ci.yml's acceptance-* jobs have no step named #{self.class.lanes_step.inspect}")
  end

  # `gate name => command` as the step passes them to `tool/gate_lanes.rb run DIR JOBS`.
  def lanes
    words = Shellwords.split(lanes_step["run"].gsub(/\\\n\s*/, " "))
    unless words[0, 7] == %w[bundle exec ruby tool/gate_lanes.rb run $RUNNER_TEMP/gates 2]
      raise "not a gate_lanes run of two at a time: #{words}"
    end

    words.drop(7).to_h { |word| word.split("=", 2) }
  end

  def self.shadow_verdict(command)
    <<~BASH.strip
      if ! #{command}; then
        echo "::warning title=type_of shadow (ADR-129 G1)::The advisory type_of shadow failed. See the job summary."
        exit 1
      fi
    BASH
  end

  def tool_runs_rigor?(path)
    full = File.join(repo_root, path)
    File.exist?(full) && File.read(full).match?(%r{exe/rigor|Rigor::CLI|Analysis::Runner})
  end

  def runs_rigor?(run)
    run.match?(%r{exe/rigor|\bmake (check\S*|coverage)\b}) ||
      run.scan(%r{tool/\S+\.rb}).any? { |path| tool_runs_rigor?(path) }
  end

  it "differs from .rigor.dist.yml only in parameter_inference, which it turns off" do
    raw = YAML.safe_load_file(File.join(repo_root, ".rigor.gates.yml"))
    expect(raw).to eq("includes" => [".rigor.dist.yml"], "parameter_inference" => false)

    dist = Rigor::Configuration.load(File.join(repo_root, ".rigor.dist.yml")).to_h
    gates = Rigor::Configuration.load(File.join(repo_root, ".rigor.gates.yml")).to_h
    expect(dist["parameter_inference"]).to be(true)
    # `config_path` names the file loaded, so it is the one other key that may differ.
    expect(gates.except("config_path")).to eq(dist.except("config_path").merge("parameter_inference" => false))
  end

  # #409 — the self-check opts out of effect collection (`effects: false` in `.rigor.dist.yml`), and
  # `.rigor.effects.yml` is the same configuration on the shipped default, read by CI's "Self-check
  # (bleeding-edge)" gate so one per-PR gate still collects over Rigor's own code.
  it "keeps .rigor.effects.yml the dist configuration with effects on, and `make check-bleeding-edge` on it" do
    raw = YAML.safe_load_file(File.join(repo_root, ".rigor.effects.yml"))
    expect(raw).to eq("includes" => [".rigor.dist.yml"], "effects" => {},
                      "cache" => { "path" => "tmp/bleeding-edge-cache" })

    dist = Rigor::Configuration.load(File.join(repo_root, ".rigor.dist.yml"))
    on = Rigor::Configuration.load(File.join(repo_root, ".rigor.effects.yml"))
    expect([dist.effects_enabled?, on.effects_enabled?]).to eq([false, true])

    commands = rigor_commands(makefile_recipe("check-bleeding-edge"))
    expect(commands.size).to eq(1)
    expect(commands).to all(include("--config .rigor.effects.yml", "--bleeding-edge", "--fail-on=warning"))
    expect(commands.grep(/--no-cache/)).to be_empty
    paths = [".rigor.effects.yml", ".rigor.gates.yml"].map do |file|
      Rigor::Configuration.load(File.join(repo_root, file)).cache_path
    end
    expect(paths.uniq.size).to eq(2)
  end

  makefile_key_off.each do |target, count|
    it "passes the gates config on every rigor command of `make #{target}`" do
      commands = rigor_commands(makefile_recipe(target))
      expect(commands.size).to eq(count)
      expect(commands).to all(match(gates_flag)),
                          "`make #{target}` lost `--config .rigor.gates.yml`: #{commands.join(' | ')}"
    end
  end

  makefile_key_on.each do |target|
    it "leaves `make #{target}` on .rigor.dist.yml, where the key is on" do
      commands = rigor_commands(makefile_recipe(target))
      expect(commands).not_to be_empty
      expect(commands.grep(/--config/)).to be_empty, "`make #{target}` passes --config: #{commands.join(' | ')}"
    end
  end

  ci_steps.each do |name, side|
    it "keeps CI's #{name.inspect} step on its side of the split" do
      step = acceptance_steps.find { |s| s["name"] == name }
      expect(step).not_to be_nil, "ci.yml's acceptance-* jobs have no step named #{name.inspect}"

      if side.is_a?(String)
        expect(step["run"].strip).to eq(side), "ci.yml step #{name.inspect} no longer runs only `#{side}`"
      else
        commands = rigor_commands(step["run"])
        expect(commands.size).to eq(side.last)
        expect(commands).to all(match(gates_flag)),
                            "ci.yml step #{name.inspect} lost `--config .rigor.gates.yml`: #{commands.join(' | ')}"
      end
    end
  end

  it "starts the listed gates side by side, each on its side of the split" do
    script, count = self.class.ci_lanes.fetch("shadow")
    expected = self.class.ci_lanes.transform_values { |side| side.is_a?(String) ? side : "$#{side.first}" }
    expect(lanes).to eq(expected)

    commands = rigor_commands(lanes_step.dig("env", script)).grep(%r{exe/rigor})
    expect(commands.size).to eq(count)
    expect(commands).to all(match(gates_flag))
  end

  it "judges each of those gates in one step that runs whatever the others answered, the shadow alone advisory" do
    judging = acceptance_steps.select { |step| step["run"].include?("tool/gate_lanes.rb result") }
    expected = lanes.keys.map do |name|
      command = %(ruby tool/gate_lanes.rb result "$RUNNER_TEMP/gates" #{name})
      command = self.class.shadow_verdict(command) if name == "shadow"
      [command, "!cancelled()", name == "shadow"]
    end
    expect(judging.map { |step| [step["run"].strip, step["if"], step.fetch("continue-on-error", false)] })
      .to match_array(expected)
  end

  it "lists every acceptance-* job step that runs rigor" do
    unlisted = acceptance_steps.select { |step| runs_rigor?(step["run"]) }.map { |step| step["name"] } -
               self.class.ci_steps.keys - [self.class.lanes_step]
    expect(unlisted).to be_empty,
                        "ci.yml's acceptance-* jobs run rigor in #{unlisted.inspect}, which " \
                        "spec/rigor/self_check_gates_config_spec.rb does not list: add each to `ci_steps` on the " \
                        "side it belongs on (key off through `--config .rigor.gates.yml`, or a key-on Makefile target)"
  end
end
