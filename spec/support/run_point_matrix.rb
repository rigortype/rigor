# frozen_string_literal: true

require "prism"
require_relative "mut_soundness_matrix"

# ADR-138 slice R0 (#3779) — the rows behind spec/integration/run_point_matrix_spec.rb, and how one of its findings
# is judged against CRuby. The two runs are 135-M0's ({MutSoundnessMatrix#witness}, {MutSoundnessMatrix#engine});
# this module adds what that matrix does not need:
#
# - a shared `prelude` (project classes the engine analyses too), named by a row and put before its program;
# - a verdict per finding, so a row may report and still be `sound`: a positive control, whose finding Ruby
#   confirms. 135-M0 holds correct programs the engine must stay silent on, so there every finding is a disagreement.
module RunPointMatrix
  PATH = File.join(OracleRows::DIR, "run_point_matrix.yml")
  CONDITION_RULE = "flow.always-truthy-condition"
  RAISED = "MATRIX_RAISED"

  def self.harness = (@harness ||= load_harness)
  def self.rows = harness.fetch("rows")

  # Each row with its prelude in front of its program; `prelude_lines` is what a finding's line is counted past.
  def self.load_harness
    data = OracleRows.load_harness(PATH)
    preludes = data.fetch("preludes")
    rows = data.fetch("rows").map do |row|
      prelude = row.key?("prelude") ? preludes.fetch(row["prelude"]) : ""
      row.merge("id" => "run-point:#{row['id']}", "row" => row["id"], "program" => "#{prelude}#{row['program']}",
                "prelude_lines" => prelude.lines.size)
    end
    data.merge("rows" => rows)
  end

  # Each finding as `rule@line`, the line counted in the row's own `program` (a line of the prelude is negative
  # or zero, and no row pins one).
  def reported_at(row)
    offset = MutSoundnessMatrix::HEADER.lines.size + row.fetch("prelude_lines")
    engine(row)[:fires].map { |line, rule, _| "#{rule}@#{line - offset}" }.uniq.sort
  end

  # Per finding, what Ruby says about it:
  #
  # - a constant-condition finding is `:refuted` when Ruby took the arm it says never runs, `:confirmed` when the
  #   line ran and Ruby never took that arm, and `:unjudged` when the witness holds no branch counts for the line
  #   (`&&`, `||`, a `case` arm) or never ran it;
  # - any other finding says the line raises. It is `:confirmed` when the row names the error (`raises`) and the
  #   program printed it from its own rescue, `:refuted` when the line ran in a program that rescues nothing, and
  #   `:unjudged` otherwise. A line a block or lambda opens on is counted when the closure is made, whether or not
  #   its body ever runs, so a finding there is `:unjudged`: a row spells such a body on lines of its own.
  def finding_verdicts(row)
    coverage = witness(row)[:coverage]
    engine(row)[:fires].map do |line, rule, message|
      next :unjudged if coverage.nil? || !coverage.fetch("lines")[line - 1]&.positive?

      rule == CONDITION_RULE ? condition_verdict(coverage, line, message) : raise_verdict(row, line)
    end
  end

  def condition_verdict(coverage, line, message)
    branch = coverage.fetch("branches").find { |b| b["line"] == line && %w[if unless].include?(b["type"]) }
    return :unjudged if branch.nil?

    untaken_arm(coverage, line, message.include?("always truthy")) ? :confirmed : :refuted
  end

  def raise_verdict(row, line)
    return :unjudged if closure_opens_on?(program_of(row), line)
    return raised_errors(row) == [row["raises"]] ? :confirmed : :unjudged if row.key?("raises")

    row.fetch("program").match?(/\brescue\b/) ? :unjudged : :refuted
  end

  # Whether a block or a lambda literal of `source` opens on `line`.
  def closure_opens_on?(source, line)
    pending = [Prism.parse(source).value]
    until pending.empty?
      node = pending.pop
      closure = node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
      return true if closure && node.location.start_line == line

      pending.concat(node.compact_child_nodes)
    end
    false
  end

  # The error classes the program printed from its own rescue, as `MATRIX_RAISED <class>` lines.
  def raised_errors(row)
    witness(row)[:stdout].lines.map(&:chomp).grep(/\A#{RAISED} /).map { |text| text.delete_prefix("#{RAISED} ") }
  end

  # H-F0's cell: `stale` when Ruby refutes a finding or a dump, `withheld` when a dump admits Ruby's value only
  # through a gradual part, `sound` otherwise, a row whose every finding Ruby confirms included.
  def cell(row)
    verdicts = dump_verdicts(row)
    return :stale if finding_verdicts(row).include?(:refuted) || verdicts.include?(:refuted)
    return :withheld if verdicts.include?(:withheld)

    :sound
  end
end
