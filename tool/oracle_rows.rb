# frozen_string_literal: true

# H-F0 (#3554): prints the pinned row states of every CRuby-oracle harness, by state and by harness, from
# `spec/fixtures/oracle_rows/*.yml`. It runs nothing; the counts are true because each harness's spec holds its pins
# in CI. `--check-issues` also asks GitHub (`gh`) whether every issue the registry pins as open still is, and exits 1
# naming any that closed, with the rows that cite it.
#
#   ruby tool/oracle_rows.rb [--check-issues] [--dir DIR]
#
# docs/agents/measurement.md § "CRuby-oracle row states" holds the convention and when this runs.

require "json"
require "open3"
require_relative "../spec/support/oracle_rows"

module OracleRowsTool
  module_function

  # The Markdown table release prep publishes: one row per harness and a total.
  def table(counts)
    kinds = OracleRows::KINDS
    lines = ["| Harness | #{kinds.join(' | ')} | rows |", "|---|#{'---:|' * (kinds.size + 1)}"]
    totals = Hash.new(0)
    counts.sort.each do |harness, tally|
      kinds.each { |kind| totals[kind] += tally[kind] }
      lines << "| #{harness} | #{kinds.map { |kind| tally[kind] }.join(' | ')} | #{tally.values.sum} |"
    end
    lines << "| total | #{kinds.map { |kind| totals[kind] }.join(' | ')} | #{totals.values.sum} |"
    lines
  end

  # Issues the registry pins as open that GitHub reports otherwise: `{ number => state }`. `fetch` answers one
  # issue's state, so a spec can stand in for `gh`.
  def closed_issues(numbers, fetch: method(:gh_state))
    numbers.each_with_object({}) do |number, acc|
      state = fetch.call(number)
      acc[number] = state unless state == "OPEN"
    end
  end

  def gh_state(number)
    out, status = Open3.capture2("gh", "issue", "view", number.to_s, "--json", "state", "-q", ".state")
    status.success? ? out.strip : "UNKNOWN"
  end

  def main(argv, out: $stdout)
    dir = OracleRows::DIR
    check = false
    until argv.empty?
      case (arg = argv.shift)
      when "--check-issues" then check = true
      when "--dir" then dir = argv.shift
      else
        out.puts "unknown argument #{arg}"
        return 2
      end
    end
    registry = OracleRows.registry(File.join(dir, "registry.yml"))
    out.puts table(OracleRows.counts(dir, registry: registry))
    return 0 unless check

    closed = closed_issues(registry.fetch("open_issues").keys.sort)
    return 0 if closed.empty?

    cited = OracleRows.stale_issues(dir, registry: registry)
    closed.each do |number, state|
      rows = cited.fetch(number, [])
      out.puts "##{number} is #{state}: flip or re-point #{rows.empty? ? 'no row' : rows.join(', ')}, " \
               "then drop it from the registry"
    end
    1
  end
end

exit OracleRowsTool.main(ARGV.dup) if $PROGRAM_NAME == __FILE__
