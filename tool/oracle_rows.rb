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

  # The Markdown table release prep publishes: one row per harness and a total. The total counts Ruby programs
  # only; a harness named in `apart` (`OracleRows.apart`) follows it on its own line.
  def table(counts, apart: [])
    kinds = OracleRows::KINDS
    row = ->(name, tally) { "| #{name} | #{kinds.map { |kind| tally[kind] }.join(' | ')} | #{tally.values.sum} |" }
    lines = ["| Harness | #{kinds.join(' | ')} | rows |", "|---|#{'---:|' * (kinds.size + 1)}"]
    outside, inside = counts.sort.partition { |harness, _| apart.include?(harness) }
    totals = kinds.to_h { |kind| [kind, inside.sum { |_, tally| tally[kind] }] }
    lines.concat(inside.map { |harness, tally| row.call(harness, tally) })
    lines << row.call("total", totals)
    lines.concat(outside.map { |harness, tally| row.call("#{harness} (not in the total)", tally) })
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
    out.puts table(OracleRows.counts(dir, registry: registry), apart: OracleRows.apart(dir))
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
