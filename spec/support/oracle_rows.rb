# frozen_string_literal: true

require "yaml"

# H-F0 (#3554) — the one row-state convention every CRuby-oracle harness reports in. A harness runs a Ruby program
# under CRuby (the witness) and under the engine, and each row's cell is one of three states:
#
# - `sound` — the engine's answer admits what Ruby computed, at the precision the row asks for;
# - `stale(#N)` — the engine's answer rejects what Ruby computed (a finding on correct code, or a precise type Ruby
#   refutes), and open issue #N tracks the mechanism;
# - `withheld(rule)` — the engine's answer admits Ruby's value only because a named rule gave up the precise fact.
#
# The harnesses stay separate; what they share is this file. Each one keeps its rows, with their pinned states, in
# `spec/fixtures/oracle_rows/<harness>.yml`, and its spec proves the pins against both runs. `tool/oracle_rows.rb`
# counts the pinned states by harness without running anything, which is sound because CI holds every pin.
#
# A `stale` row must name an issue that is open, and the spec must not need the network to know it, so the open
# issues are pinned in `registry.yml` beside the rows, with the `withheld` rules a row may name. A pinned issue that
# has since closed is caught by `tool/oracle_rows.rb --check-issues`, which asks GitHub; the convention and when to
# run it are in docs/agents/measurement.md § "CRuby-oracle row states".
module OracleRows
  DIR = File.expand_path("../fixtures/oracle_rows", __dir__)
  REGISTRY = File.join(DIR, "registry.yml")

  class Error < StandardError; end

  # One cell. `issue` is set for `stale` only, `rule` for `withheld` only.
  State = Data.define(:kind, :issue, :rule) do
    def self.sound = new(kind: :sound, issue: nil, rule: nil)
    def self.stale(issue) = new(kind: :stale, issue: issue, rule: nil)
    def self.withheld(rule) = new(kind: :withheld, issue: nil, rule: rule)

    def to_s
      case kind
      when :sound then "sound"
      when :stale then "stale(##{issue})"
      else "withheld(#{rule})"
      end
    end
  end

  KINDS = %i[sound stale withheld].freeze
  FORM = /\A(?:(?<sound>sound)|stale\(#(?<issue>[1-9]\d*)\)|withheld\((?<rule>[a-z][a-z0-9-]*)\))\z/

  module_function

  # @raise Error — on anything but the three spellings.
  def parse(text)
    match = FORM.match(text.to_s.strip)
    raise Error, "#{text.inspect} is not sound, stale(#N) or withheld(rule)" if match.nil?
    return State.sound if match[:sound]
    return State.stale(Integer(match[:issue])) if match[:issue]

    State.withheld(match[:rule])
  end

  # `{ "open_issues" => { Integer => title }, "withheld_rules" => { name => meaning } }`.
  def registry(path = REGISTRY)
    data = YAML.safe_load_file(path)
    {
      "open_issues" => data.fetch("open_issues").transform_keys { |key| Integer(key) },
      "withheld_rules" => data.fetch("withheld_rules")
    }
  end

  # The state `text` spells, after checking it against the registry: a `stale` row names a pinned open issue, a
  # `withheld` row a pinned rule.
  # @raise Error
  def state!(text, registry: self.registry)
    state = parse(text)
    case state.kind
    when :stale
      unless registry.fetch("open_issues").key?(state.issue)
        raise Error, "#{state} names ##{state.issue}, which #{rel(REGISTRY)} does not hold open"
      end
    when :withheld
      unless registry.fetch("withheld_rules").key?(state.rule)
        raise Error, "#{state} names a rule #{rel(REGISTRY)} does not list"
      end
    end
    state
  end

  # Every harness file in `dir`: `{ "harness" => name, "rows" => [{ "id" => ..., "state" => ..., ... }] }`.
  def harness_files(dir = DIR)
    Dir[File.join(dir, "*.yml")].reject { |path| path == File.join(dir, "registry.yml") }
  end

  # @raise Error — on a file without a harness name, a duplicate row id, or a state the registry refuses.
  def load_harness(path, registry: self.registry)
    data = YAML.safe_load_file(path)
    harness = data["harness"]
    raise Error, "#{rel(path)} names no harness" unless harness.is_a?(String) && !harness.empty?

    rows = Array(data["rows"])
    duplicates = rows.map { |row| row["id"] }.tally.select { |_, count| count > 1 }.keys
    raise Error, "#{rel(path)} repeats row ids #{duplicates.inspect}" unless duplicates.empty?

    rows.each { |row| row["parsed_state"] = row_state!(path, row, registry) }
    data.merge("rows" => rows)
  end

  def row_state!(path, row, registry)
    state!(row["state"], registry: registry)
  rescue Error => e
    raise Error, "#{rel(path)} row #{row['id'].inspect}: #{e.message}"
  end

  # `{ harness => { sound: n, stale: n, withheld: n } }` over the pinned states.
  def counts(dir = DIR, registry: self.registry(File.join(dir, "registry.yml")))
    harness_files(dir).to_h do |path|
      data = load_harness(path, registry: registry)
      tally = KINDS.to_h { |kind| [kind, 0] }
      data["rows"].each { |row| tally[row["parsed_state"].kind] += 1 }
      [data["harness"], tally]
    end
  end

  # The harnesses whose rows are not Ruby programs run under CRuby and under the engine: a file that names a
  # `witness` other than `cruby` (the default). Their states follow the convention, but a `stale` row there is not a
  # program the engine rejects, so the published total leaves them out and prints them on their own lines.
  def apart(dir = DIR)
    harness_files(dir).filter_map do |path|
      data = YAML.safe_load_file(path)
      data["harness"] unless data.fetch("witness", "cruby") == "cruby"
    end
  end

  # Every issue a `stale` row names, with the rows naming it.
  def stale_issues(dir = DIR, registry: self.registry(File.join(dir, "registry.yml")))
    harness_files(dir).each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |path, acc|
      data = load_harness(path, registry: registry)
      data["rows"].each do |row|
        state = row["parsed_state"]
        acc[state.issue] << "#{data['harness']}:#{row['id']}" if state.kind == :stale
      end
    end
  end

  def rel(path)
    path.delete_prefix("#{File.expand_path('../..', __dir__)}/")
  end
end
