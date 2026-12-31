#!/usr/bin/env ruby
# frozen_string_literal: true

# CI's callee-floor memo audit (ADR-127 WD3, `acceptance-memo-audit`): `rigor check` over `lib/` with
# `RIGOR_MEMO_AUDIT=1`, in several sequential processes at once.
#
# The audit recomputes every memo hit, so it ran 6.6x as long as the same check without it (609 s
# against 92 s locally, 2026-12-10). It ran as one `--workers 0` process, which left three of the
# runner's four vCPUs idle, and at 15-22 minutes it was the CI run's floor beside the Tests shards. Each
# part here is still one sequential process (`--workers 0`), over a share of the files.
#
# Splitting does not narrow what a file is checked against. `rigor check FILE` widens discovery to the
# configured `paths:`, so each part analyses its files against the whole project, as the single run did.
# Splitting barely narrows the audit. The callee floor's memos are keyed per file's `DiscoveryIndex`
# (ADR-127), so most hits never crossed a file. Measured over `lib/` (2026-12-10), four parts audited
# more hits than one run, because each part rebuilds the run-level memos it shares. All 52 labels were
# hit in both. Seven labels lost a few hits that crossed into another part's files: at most 0.2% of
# their hits, except `definers index seed alt` (129 to 121, 6%) and `method definers index alt` (3 to 2).
# Such a hit becomes a miss in the other part. The key audit (ADR-129 WD1) checks a miss's Frame reads
# against its key, but it does not recompute and compare a stored value, so those hits are a real,
# small loss of coverage.
#
# The parts are dealt largest file first to the part with the fewest bytes so far. A file's size stands
# in for its cost. Each part's output is printed whole, in part order, after every part has finished,
# so the log reads like the single run's. The exit status is 1 when any part exited non-zero, which
# keeps the step's exit status the gate.
#
# `--share I/N` runs every Nth part starting at the Ith, so N jobs cover the parts between them. The parts are cut the
# same whatever the share, so spreading them over jobs audits exactly what one job does.
#
# Usage: bundle exec ruby tool/memo_audit_split.rb --config PATH [--parts N] [--share I/N] [DIR...]
#   PATH is the configuration each part checks with: CI passes `.rigor.gates.yml`, and
#   spec/rigor/self_check_gates_config_spec.rb holds the step to it. DIR defaults to `lib`. N defaults to
#   the processor count.

require "etc"
require "optparse"
require "rbconfig"
require "tempfile"

module MemoAuditSplit
  # One part's outcome: its files, exit status (1 for a part a signal ended), how it ended, wall seconds
  # and combined output.
  Result = Data.define(:files, :status, :ended, :seconds, :output)

  # What turns a check into the audit. Every part runs under it.
  AUDIT_ENV = { "RIGOR_MEMO_AUDIT" => "1" }.freeze

  CHECK = ["exe/rigor", "check", "--no-cache", "--workers", "0"].freeze

  module_function

  # The `.rb` files under `dirs`, sorted.
  def files(dirs) = dirs.flat_map { |dir| Dir.glob(File.join(dir, "**", "*.rb")) }.sort

  # `files` dealt into at most `count` non-empty parts, each file to the part with the fewest bytes so
  # far, largest file first. `size` answers a file's bytes.
  def parts(files, count, size: ->(path) { File.size(path) })
    sized = files.map { |path| [path, size.call(path)] }.sort_by { |path, bytes| [-bytes, path] }
    bins = Array.new([count, files.size].min) { [0, []] }
    sized.each do |path, bytes|
      bin = bins.min_by.with_index { |(total, _), index| [total, index] }
      bin[0] += bytes
      bin[1] << path
    end
    bins.map { |_, paths| paths.sort }
  end

  # `part number => files` for the parts share `index` of `count` runs.
  def shared(parts, index, count)
    parts.each.with_index(1).select { |_, number| number % count == index % count }.to_h(&:reverse)
  end

  # The audit over `files` with `config` as an argv for `Process.spawn`. Run under `bundle exec`, so the
  # bundle the tool loaded is the one each part inherits.
  def audit_command(files, config) = [RbConfig.ruby, *CHECK, "--config", config, *files]

  # Starts every part at once and waits for them all, timing each to its own exit.
  def run(parts, config)
    logs = parts.map { Tempfile.new("memo-audit-part") }
    pids = parts.zip(logs).to_h do |files, log|
      [Process.spawn(AUDIT_ENV, *audit_command(files, config), in: File::NULL, out: log.path, err: %i[child out]),
       files]
    end
    finished = wait_all(pids.keys)
    pids.keys.zip(logs).map do |pid, log|
      status, seconds = finished.fetch(pid)
      Result.new(files: pids.fetch(pid), status: status.exitstatus || 1, ended: ended(status), seconds:,
                 output: File.read(log.path))
    end
  ensure
    logs&.each(&:close!)
  end

  # `pid => [Process::Status, seconds from now to its exit]` for each of `pids`.
  def wait_all(pids)
    at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    finished = {}
    until finished.size == pids.size
      pid, status = Process.wait2(-1)
      finished[pid] = [status, Process.clock_gettime(Process::CLOCK_MONOTONIC) - at] if pids.include?(pid)
    end
    finished
  end

  # "exit N", or the signal that ended the part (the OOM killer's SIGKILL, say).
  def ended(status) = status.signaled? ? "killed by #{Signal.signame(status.termsig)}" : "exit #{status.exitstatus}"

  # `results` by part number, out of `total` parts.
  def report(results, total, out)
    results.each do |index, result|
      out.puts format("== memo audit part %<i>d/%<n>d: %<f>d files, %<s>.0fs, %<e>s",
                      i: index, n: total, f: result.files.size, s: result.seconds, e: result.ended)
      out.print result.output
    end
  end

  # `[config, part count, [share index, share count], directories]`.
  def options(argv)
    config = nil
    count = Etc.nprocessors
    share = [1, 1]
    dirs = OptionParser.new do |o|
      o.on("--config PATH") { |path| config = path }
      o.on("--parts N", Integer) { |n| count = n }
      o.on("--share I/N", %r{\A\d+/\d+\z}) { |text| share = text.split("/").map(&:to_i) }
    end.parse(argv)
    [config, count, share, dirs.empty? ? ["lib"] : dirs]
  end

  def option_problem(config, count, share)
    return "--config is required" unless config
    return "--parts must be at least 1" if count < 1

    "--share must be I/N with I from 1 to N" unless share.first.between?(1, share.last)
  end

  def empty_problem(dirs)
    empty = dirs.select { |dir| files([dir]).empty? }
    "no .rb files under #{empty.join(', ')}" unless empty.empty?
  end

  def main(argv, out: $stdout)
    config, count, share, dirs = options(argv)
    problem = option_problem(config, count, share) || empty_problem(dirs)
    return usage(problem) if problem

    found = files(dirs)
    all = parts(found, count)
    mine = shared(all, *share)
    return usage("share #{share.join('/')} of #{all.size} part(s) is empty") if mine.empty?

    results = mine.keys.zip(run(mine.values, config)).to_h
    report(results, all.size, out)
    results.values.all? { |result| result.status.zero? } ? 0 : 1
  rescue OptionParser::ParseError => e
    usage(e.message)
  end

  def usage(message)
    warn "#{$PROGRAM_NAME}: #{message}"
    warn "usage: #{$PROGRAM_NAME} --config PATH [--parts N] [--share I/N] [DIR...]"
    2
  end
end

exit MemoAuditSplit.main(ARGV) if $PROGRAM_NAME == __FILE__
