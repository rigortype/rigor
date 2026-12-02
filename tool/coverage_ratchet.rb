# frozen_string_literal: true

# `make coverage` (#3315): runs `rigor coverage --format json` in-process over Rigor's own `lib/` and holds three
# of its figures to the pins in `tool/coverage_ratchet.yml` — the precision ratio, the share of Dynamic call sites, and
# the shaped share (#3556): the expressions in the `shaped` tier over every expression counted, which `precision`
# cannot see because it counts a shaped type and its nominal erasure alike.
# The ratchet is one-sided: a figure worse than its pin by more than the slack fails; a figure better than its pin by
# more than the slack passes with a notice that prints the tighter pin lines. `--tighten` writes every figure that is
# better than its pin into the pins file, and never moves a pin the worse way.
#
# It refuses a vacuous pass: a run under another configuration than the pinned one, a summary without the fields it
# reads, a parse error, a scan below the floors, or a move in either direction so large it can only be an instrument
# change.
#
#   bundle exec ruby tool/coverage_ratchet.rb --config .rigor.gates.yml [--pins FILE] [--tighten] PATH...
#
# docs/agents/measurement.md § "The self-typing ratchet" says how to read and refresh the figures.

require "json"
require "stringio"
require "yaml"

module CoverageRatchet
  PINS = File.expand_path("coverage_ratchet.yml", __dir__)
  ROOT = File.expand_path("..", __dir__)

  # The keys the judge reads: `rigor coverage --format json`'s `summary` fields, plus `shaped_count`, which {reading}
  # lifts from `by_tier.shaped.count`.
  FIELDS = %w[expressions_typed precise_count shaped_count call_sites dynamic_call_count parse_errors].freeze

  # Ratios are compared with this tolerance, so a figure exactly on the edge of its slack does not fail on float noise.
  EPSILON = 1e-9

  # This change's own delta, as against the distance from the pin: the same scan at the merge base (its own engine,
  # from an archive) and at HEAD. Spelled out in docs/agents/measurement.md § "The self-typing ratchet".
  DELTA_COMMAND =
    "base=$(git merge-base HEAD origin/master) && rm -rf tmp/ratchet-base && mkdir -p tmp/ratchet-base && " \
    'git archive "$base" exe lib sig data plugins .rigor.dist.yml .rigor.gates.yml | tar -x -C tmp/ratchet-base && ' \
    '(cd tmp/ratchet-base && BUNDLE_GEMFILE="$OLDPWD/Gemfile" bundle exec exe/rigor coverage --config ' \
    ".rigor.gates.yml --format json lib) > tmp/ratchet-base.json && " \
    "bundle exec exe/rigor coverage --config .rigor.gates.yml --format json lib > tmp/ratchet-head.json"

  module_function

  # The judge's input from a whole `rigor coverage --format json` document: its `summary`, with the shaped tier's
  # count from `by_tier` added as `shaped_count` (left out when the document has no such tier).
  def reading(document)
    summary = document.fetch("summary", {})
    shaped = document.dig("by_tier", "shaped", "count")
    shaped.nil? ? summary : summary.merge("shaped_count" => shaped)
  end

  # @param summary — {reading} of `rigor coverage --format json` (string keys).
  # @param config — `{ "path" => <config file, relative to the repository root>, "parameter_inference" => <value> }`.
  # @param pins — the parsed pins file.
  # @return `[ok, lines, better]`: whether the run passes, what to print, and the figures better than their pins
  #   (`name => [new pin, numerator, denominator]`).
  def judge(summary:, config:, pins:)
    failures = config_failures(config, pins)
    missing = FIELDS.reject { |field| summary[field].is_a?(Integer) }
    if missing.any?
      return [false, failure_lines(failures + ["the coverage summary lacks #{missing.join(', ')}: the instrument " \
                                               "changed"]), {}]
    end

    failures.concat(vacuity_failures(summary, pins))
    return [false, failure_lines(failures), {}] unless failures.empty?

    lines = []
    notices = []
    better = {}
    metrics(summary).each do |name, (numerator, denominator, worse)|
      figure = numerator.fdiv(denominator)
      lines << "#{name}: #{percent(figure)} (#{numerator} / #{denominator}); pin #{pin_text(pins, name)}"
      verdict, text = metric_verdict(name, figure, numerator, denominator, worse, pins)
      failures << text if verdict == :fail
      notices << text if verdict == :notice
      better[name] = [pin_value(figure, worse), numerator, denominator] if %i[notice better].include?(verdict)
    end
    return [false, lines + failure_lines(failures), better] unless failures.empty?

    [true, lines + notices.map { |notice| "  notice: #{notice}" } + ["rigor: coverage ratchet OK"], better]
  end

  def failure_lines(failures)
    ["rigor: coverage ratchet FAILED", *failures.map { |failure| "  - #{failure}" }]
  end

  # name => [numerator, denominator, the direction that is a regression]
  def metrics(summary)
    {
      "precision" => [summary["precise_count"], summary["expressions_typed"], :down],
      "shaped_share" => [summary["shaped_count"], summary["expressions_typed"], :down],
      "dynamic_call_share" => [summary["dynamic_call_count"], summary["call_sites"], :up]
    }
  end

  def config_failures(config, pins)
    failures = []
    if config["path"] != pins.fetch("config")
      failures << "ran under #{config['path'].inspect}, but the pins are measured under #{pins.fetch('config')}: " \
                  "pass `--config #{pins.fetch('config')}`"
    end
    if config["parameter_inference"] != pins.fetch("parameter_inference")
      failures << "parameter_inference is #{config['parameter_inference'].inspect} in #{config['path']}, but the " \
                  "pins are measured with #{pins.fetch('parameter_inference').inspect}"
    end
    failures
  end

  def vacuity_failures(summary, pins)
    floors = pins.fetch("floors")
    failures = []
    failures << "#{summary['parse_errors']} file(s) did not parse" if summary["parse_errors"].positive?
    if summary["expressions_typed"] < floors.fetch("expressions")
      failures << "the scan counted #{summary['expressions_typed']} expressions, under the floor of " \
                  "#{floors.fetch('expressions')}: it visited the wrong tree or lost files"
    end
    if summary["call_sites"] < floors.fetch("call_sites")
      failures << "the scan counted #{summary['call_sites']} call sites, under the floor of " \
                  "#{floors.fetch('call_sites')}: it visited the wrong tree or the tally broke"
    end
    failures
  end

  # @return `[verdict, text]`: `:fail`, `:notice` (better past the slack), `:better` (better within it) or `:ok`.
  def metric_verdict(name, figure, numerator, denominator, worse, pins)
    entry = pins.fetch(name)
    slack = entry.fetch("slack")
    delta = figure - entry.fetch("pin")
    pin_line = "#{name}.pin: #{pin_value(figure, worse)} # #{numerator} / #{denominator}"
    worse_by = worse == :up ? delta : -delta

    if delta.abs > pins.fetch("max_step") + EPSILON
      return [:fail, "#{name} moved #{points(delta)} from its pin, more than max_step " \
                     "(#{points(pins.fetch('max_step'))}): the scan's classification or the tally changed, not the " \
                     "types. Fix the instrument; a deliberate instrument change re-pins (#{pin_line}) and says so"]
    end
    if worse_by > slack + EPSILON
      past = ((worse_by - slack) * denominator - EPSILON).ceil
      return [:fail, worse_text(name, worse_by, slack, past, pin_line, pins)]
    end
    if -worse_by > slack + EPSILON
      return [:notice, "#{name} is #{points(worse_by)} better than its pin, past the #{points(slack)} slack. " \
                       "Tighten it in tool/coverage_ratchet.yml (or run `make coverage-tighten`): #{pin_line}"]
    end

    [worse_by.negative? ? :better : :ok, nil]
  end

  def worse_text(name, worse_by, slack, past, pin_line, pins)
    unit = name == "dynamic_call_share" ? "call site(s)" : "expression(s)"
    "#{name} is #{points(worse_by)} worse than its pin, past the #{points(slack)} slack by #{past} #{unit}. The " \
      "distance is measured against the pin, not against this change's base, so part of it may be earlier changes' " \
      "drift. This change's own delta is the `summary` and `by_tier` of tmp/ratchet-head.json against " \
      "tmp/ratchet-base.json after: #{DELTA_COMMAND}. #{remedy(name, pin_line, pins)} The new pin would be " \
      "#{pin_line} (config #{pins.fetch('config')})"
  end

  # What to do about a figure worse than its pin. A shaped type that becomes refined, constant or bot is a gain the
  # shaped share counts as a loss, so its first step is the tier the shapes went to.
  def remedy(name, pin_line, pins)
    gate_row = "moving the pin the worse way is a `gate-row` decision: an approval-queue.d/ entry of class gate-row " \
               "(docs/agents/contribution-flow.md § \"Decisions and the approval queue\"). With no earlier such move " \
               "in #{File.basename(PINS)} as precedent it is serious: ask the maintainer first."
    if name == "shaped_share"
      return "(1) Compare `by_tier` base to head. If the shapes lost went to `refined`, `constant` or `bot`, the " \
             "types got more precise, not less: re-pin (#{pin_line}) and put the `by_tier` deltas in the PR as the " \
             "evidence. (2) If they went to `nominal` or a Dynamic tier, the change erased shapes: find the erasure " \
             "(the `by_file` rows of the two files show where) and keep the shape. (3) If the erasure is deliberate, " \
             "#{gate_row}"
    end

    "(1) If the delta is this change's, declare in sig/ what it left untyped (`rigor sig-gen --print PATH` " \
      "proposes it; the `by_file` rows of the two files show where). (2) Otherwise, or if the loss is deliberate, " \
      "#{gate_row}"
  end

  # Rewrites the `pin:` line of each figure in `better` (from {judge}) in the pins file at `path`.
  def tighten(path, better)
    text = File.read(path)
    better.each do |name, (pin, numerator, denominator)|
      pattern = /^(#{Regexp.escape(name)}:\n(?:[ \t]+.*\n)*?[ \t]+pin: )\S+( #.*)?$/
      text = text.sub(pattern) { "#{Regexp.last_match(1)}#{pin} # #{numerator} / #{denominator}" }
    end
    File.write(path, text)
  end

  # A pin to four decimals, rounded toward the worse side so the pin never claims more than was measured.
  def pin_value(figure, worse)
    scaled = figure * 10_000
    (worse == :down ? (scaled + EPSILON).floor : (scaled - EPSILON).ceil) / 10_000.0
  end

  def pin_text(pins, name)
    entry = pins.fetch(name)
    "#{percent(entry.fetch('pin'))} ± #{points(entry.fetch('slack'))}"
  end

  def repo_relative(path)
    Pathname.new(File.expand_path(path)).relative_path_from(Pathname.new(ROOT)).to_s
  end

  def percent(ratio) = "#{(ratio * 100).round(2)}%"

  def points(ratio) = "#{format('%.3f', (ratio * 100).abs)} points"

  def parse_argv(argv)
    options = { pins: PINS, config: nil, tighten: false, paths: [] }
    until argv.empty?
      argument = argv.shift
      case argument
      when "--pins" then options[:pins] = argv.shift
      when "--config" then options[:config] = argv.shift
      when /\A--config=(.+)\z/ then options[:config] = Regexp.last_match(1)
      when "--tighten" then options[:tighten] = true
      else options[:paths] << argument
      end
    end
    options
  end

  # Runs the scan and judges it. @return the exit status.
  def run(argv, out: $stdout)
    options = parse_argv(argv.dup)
    if options[:config].nil? || options[:paths].empty?
      out.puts("usage: tool/coverage_ratchet.rb --config FILE [--pins FILE] [--tighten] PATH...")
      return 64
    end

    require_relative "../lib/rigor"
    require_relative "../lib/rigor/cli"
    pins = YAML.safe_load_file(options[:pins])
    configuration = Rigor::Configuration.load(options[:config])
    config = { "path" => repo_relative(options[:config]), "parameter_inference" => configuration.parameter_inference }
    # Refused before the scan: under the wrong config its figures prove nothing, and the key-on scan takes minutes.
    refused = config_failures(config, pins)
    unless refused.empty?
      failure_lines(refused).each { |line| out.puts(line) }
      return 1
    end

    json = StringIO.new
    status = Rigor::CLI.start(["coverage", "--config", options[:config], "--format", "json", *options[:paths]],
                              out: json)
    ok, lines, better = judge(summary: reading(JSON.parse(json.string)), config: config, pins: pins)
    lines.each { |line| out.puts(line) }
    if ok && options[:tighten] && !better.empty?
      tighten(options[:pins], better)
      out.puts("rigor: tightened #{better.keys.join(', ')} in #{options[:pins]}")
    end
    ok && status.zero? ? 0 : 1
  end
end

exit(CoverageRatchet.run(ARGV)) if $PROGRAM_NAME == __FILE__
