# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "described_type_admission"
require_relative "oracle_rows"
require_relative "ruby_run"

# 135-M0 (#3555) — the two runs behind spec/integration/mut_soundness_matrix_spec.rb, included into its example group
# (which also includes RunnerHelpers for `analyze`). Each row's program runs:
#
# - under CRuby, the witness, which must run to its last line, with line and branch coverage of the program and the
#   value of every `dump_type(x)` it reaches;
# - under the engine, in a workspace run (project discovery on), with a sentinel the engine must report, so a run that
#   analysed nothing cannot pass.
#
# Both runs are memoised per row for the process: the per-row example and the table checks read the same answers.
module MutSoundnessMatrix
  PATH = File.join(OracleRows::DIR, "mut_soundness_matrix.yml")
  SENTINEL = "def __matrix_sentinel = 1.succ(1)\n"
  DONE = "MATRIX_DONE"
  # The same text runs under both: `rigor/testing` is the engine's probe, and under Ruby a stub on the load path.
  HEADER = %(require "rigor/testing"\ninclude Rigor::Testing\n)
  ENGINE_CONFIG = { "bundler" => { "auto_detect" => false }, "rbs_collection" => { "auto_detect" => false } }.freeze

  # Loaded with `-r` before the program, under Ruby only: coverage of the program, then the row's `ruby_prelude`
  # (code outside the analysed paths, such as a gem's method).
  WITNESS_PRELUDE = <<~RUBY
    require "coverage"
    require "json"
    Coverage.start(lines: true, branches: true)
    at_exit do
      program = Coverage.result.find { |file, _| File.basename(file) == "fixture.rb" }&.last
      if program
        branches = program.fetch(:branches, {}).map do |(type, _, line, *), arms|
          { "type" => type.to_s, "line" => line, "arms" => arms.to_h { |(arm, *), count| [arm.to_s, count] } }
        end
        $stdout.puts "MATRIX_COVERAGE \#{JSON.generate('lines' => program[:lines], 'branches' => branches)}"
      end
    end
  RUBY

  # `Rigor::Testing` under Ruby: `dump_type` prints the value it is handed.
  WITNESS_TESTING = <<~RUBY
    module Rigor
      module Testing
        def dump_type(value)
          $stdout.puts "MATRIX_DUMP \#{value.inspect}"
          value
        end
      end
    end
  RUBY

  def self.harness = (@harness ||= OracleRows.load_harness(PATH))
  def self.rows = harness.fetch("rows")
  def self.row(id) = rows.find { |row| row["id"] == id } || raise(KeyError, id)
  def self.memo = (@memo ||= {})

  def program_of(row) = "#{HEADER}#{row.fetch('program')}puts #{DONE.inspect}\n#{SENTINEL}"

  def witness(row)
    MutSoundnessMatrix.memo[[:witness, row["id"]]] ||= Dir.mktmpdir("rigor-mut-matrix-") do |dir|
      File.write(File.join(dir, "fixture.rb"), program_of(row))
      File.write(File.join(dir, "prelude.rb"), "#{WITNESS_PRELUDE}#{row['ruby_prelude']}")
      FileUtils.mkdir_p(File.join(dir, "stub", "rigor"))
      File.write(File.join(dir, "stub", "rigor", "testing.rb"), WITNESS_TESTING)
      out, err, status = RubyRun.capture("-I", File.join(dir, "stub"), "-r", File.join(dir, "prelude.rb"),
                                         File.join(dir, "fixture.rb"))
      witness_answer(out, err, status)
    end
  end

  def witness_answer(out, err, status)
    lines = out.lines.map(&:chomp)
    coverage = lines.grep(/\AMATRIX_COVERAGE /).first&.delete_prefix("MATRIX_COVERAGE ")
    {
      ok: status.success? && lines.include?(DONE), stderr: err, stdout: out,
      dumps: lines.grep(/\AMATRIX_DUMP /).map { |line| line.delete_prefix("MATRIX_DUMP ") },
      coverage: coverage && JSON.parse(coverage)
    }
  end

  def engine(row)
    MutSoundnessMatrix.memo[[:engine, row["id"]]] ||= begin
      source = program_of(row)
      engine_answer(analyze(source, sig: row.fetch("sig", {}), config: ENGINE_CONFIG).diagnostics, source.lines.size)
    end
  end

  def engine_answer(diagnostics, sentinel_line)
    reported = diagnostics.reject { |d| d.severity == :info || d.line == sentinel_line }
    dumps = diagnostics.select { |d| d.qualified_rule == "dump.type" }.sort_by { |d| [d.line, d.column] }
    {
      sentinel: diagnostics.any? { |d| d.line == sentinel_line && d.qualified_rule == "call.wrong-arity" },
      fires: reported.map { |d| [d.line, d.qualified_rule, d.message] },
      dumps: dumps.map { |d| d.message.delete_prefix("dump_type: ") }
    }
  end

  def fired_rules(row) = engine(row)[:fires].map { |_, rule, _| rule }.uniq.sort

  # Each finding as `rule@line`, the line counted in the row's own `program`.
  def fired_at(row)
    offset = HEADER.lines.size
    engine(row)[:fires].map { |line, rule, _| "#{rule}@#{line - offset}" }.uniq.sort
  end

  # The control: the row's program with each `mutation` (a substring the program holds once) replaced by `nil`, run
  # under the engine only. A silent row whose answer the control does not move could not have reported a stale fact.
  def control(row)
    MutSoundnessMatrix.memo[[:control, row["id"]]] ||= begin
      program = Array(row["mutation"]).reduce(row.fetch("program")) do |text, mutation|
        problem = mutation_problem(row.fetch("program"), mutation)
        raise ArgumentError, "#{row['id']}: #{mutation.inspect} #{problem}" if problem

        text.sub(mutation, "nil")
      end
      engine(row.merge("id" => "#{row['id']} (control)", "program" => program))
    end
  end

  # Why `mutation` cannot be a row's mutation, or nil: it must sit once in the program, and not on a `dump_type` line
  # or on the line that first assigns a carrier a dump reads, where replacing it would move the dump by itself.
  def mutation_problem(program, mutation)
    return "is not in the program once" unless program.scan(mutation).size == 1

    line = program.lines.find { |text| text.include?(mutation) }
    return "falls on a dump_type line" if line.include?("dump_type(")

    carriers = program.scan(/dump_type\((@{0,2}\$?\w+)/).flatten.uniq
    seed = carriers.find do |name|
      program.lines.find { |text| text.match?(/\A\s*#{Regexp.escape(name)}\s*=[^=]/) } == line
    end
    "falls on the line that seeds the carrier #{seed}" if seed
  end

  # Whether every dump answers exactly the value Ruby printed: such an answer is refutable as it stands, so the row
  # needs no control.
  def exact_dumps?(row)
    pairs = engine(row)[:dumps].zip(witness(row)[:dumps])
    !pairs.empty? && pairs.all? do |answer, value|
      claimed = DescribedTypeAdmission.literal_value(answer)
      !claimed.equal?(DescribedTypeAdmission::NONE) && claimed == DescribedTypeAdmission.literal_value(value.to_s)
    end
  end

  # Per `dump_type`, the engine's answer against Ruby's value (spec/support/described_type_admission.rb):
  # `:refuted` when the answer rejects the value, `:withheld` when it admits it through a gradual part, `:sound`
  # when it admits it otherwise, and `:unread` when either side is beyond the reader (a row must not dump those).
  def dump_verdicts(row)
    engine(row)[:dumps].zip(witness(row)[:dumps]).map do |answer, value|
      case DescribedTypeAdmission.admits(answer, value.to_s)
      when false then :refuted
      when nil then :unread
      else DescribedTypeAdmission.gradual?(answer) ? :withheld : :sound
      end
    end
  end

  def computed_kind(row)
    verdicts = dump_verdicts(row)
    return :stale if engine(row)[:fires].any? || verdicts.include?(:refuted)
    return :withheld if verdicts.include?(:withheld)

    :sound
  end

  # Ruby ran each reported line, and for a constant-condition finding took the arm the finding says it never takes.
  def disagreement_failures(row)
    coverage = witness(row)[:coverage]
    return ["no coverage from the witness"] if coverage.nil?

    engine(row)[:fires].filter_map do |line, rule, message|
      next "line #{line} (#{rule}) never ran under Ruby" unless coverage.fetch("lines")[line - 1]&.positive?
      next unless rule == "flow.always-truthy-condition"

      untaken_arm(coverage, line, message.include?("always truthy"))&.then do |arm|
        "line #{line}: Ruby never took the #{arm} arm, so #{message.inspect} is not refuted"
      end
    end
  end

  # The arm of the `if`/`unless` on `line` a constant condition says never runs, when Ruby never ran it either; nil
  # when Ruby ran it, or when the line has no such branch (`&&`, `||` and `case` arms carry no counts; the line ran).
  def untaken_arm(coverage, line, truthy)
    branch = coverage.fetch("branches").find { |b| b["line"] == line && %w[if unless].include?(b["type"]) }
    return nil if branch.nil?

    falsey_arm = branch["type"] == "if" ? "else" : "then"
    arm = truthy ? falsey_arm : (%w[then else] - [falsey_arm]).first
    branch["arms"][arm].to_i.positive? ? nil : arm
  end

  def explain(row)
    w = witness(row)
    e = engine(row)
    "row #{row['id']} (#{row['state']})\nengine fires: #{e[:fires].inspect}\nengine dumps: #{e[:dumps].inspect}\n" \
      "ruby dumps: #{w[:dumps].inspect}\nruby stdout: #{w[:stdout]}\nruby stderr: #{w[:stderr]}"
  end
end
