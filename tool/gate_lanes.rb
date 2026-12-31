#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs several CI gates of one job at the same time, and lets a step of its own judge each.
#
# Every gate that analyses the whole of `lib/` is one sequential process, so a job per gate left three of a runner's
# four vCPUs idle while the workflow queued for some 20 runners. GitHub runs the steps of a job one after another, so
# one `run` step starts the gates here, and each gate keeps a named step that prints its output and fails with it:
#
#   bundle exec ruby tool/gate_lanes.rb run DIR JOBS NAME=COMMAND...
#   ruby tool/gate_lanes.rb result DIR NAME
#
# `run` starts the gates in the order given, each under `bash -e` as a `run:` step is, JOBS at a time, the next one
# when any ends, and records each gate's output and exit status under DIR. It exits 0 once every gate has ended,
# whatever they answered: the verdict is `result`'s, which exits with the gate's own status, and with 1 when `run`
# recorded none. A gate with no `result` step would fail in silence, so spec/rigor/self_check_gates_config_spec.rb
# holds ci.yml to one step for each.

require "fileutils"

module GateLanes
  GATE = /\A([a-z][a-z-]*)=(.+)\z/m

  module_function

  def main(argv, out: $stdout)
    command, dir, *rest = argv
    case command
    when "run" then run(dir, rest.shift, rest, out)
    when "result" then rest.size == 1 ? result(dir, rest.first, out) : usage("result takes DIR NAME")
    else usage("the command is run or result")
    end
  end

  def run(dir, jobs, specs, out)
    gates = specs.map { |spec| spec.match(GATE)&.captures }
    return usage("JOBS must be a positive integer") unless jobs.to_s.match?(/\A[1-9]\d*\z/)
    return usage("each gate is NAME=COMMAND") if gates.empty? || gates.include?(nil)
    return usage("a gate name is given twice") unless gates.map(&:first).uniq.size == gates.size

    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    drain(dir, Integer(jobs), gates, out)
    0
  end

  def drain(dir, jobs, waiting, out)
    running = {}
    until waiting.empty? && running.empty?
      running.merge!(start(dir, *waiting.shift)) while running.size < jobs && !waiting.empty?
      pid, status = Process.wait2(-1)
      name, began = running.delete(pid)
      next unless name

      File.write(File.join(dir, "#{name}.status"), (status.exitstatus || 1).to_s)
      ended = status.signaled? ? "killed by #{Signal.signame(status.termsig)}" : "exit #{status.exitstatus}"
      out.puts format("== %<name>s: %<seconds>.0fs, %<ended>s", name:, seconds: now - began, ended:)
      out.flush
    end
  end

  def start(dir, name, command)
    log = File.join(dir, "#{name}.log")
    { Process.spawn("bash", "-e", "-c", command, in: File::NULL, out: log, err: %i[child out]) => [name, now] }
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def result(dir, name, out)
    log = File.join(dir, "#{name}.log")
    out.print File.read(log) if File.exist?(log)
    status = File.join(dir, "#{name}.status")
    return Integer(File.read(status)) if File.exist?(status)

    out.puts "gate_lanes: no result recorded for #{name}"
    1
  end

  def usage(message)
    warn "gate_lanes: #{message}"
    warn "usage: gate_lanes.rb run DIR JOBS NAME=COMMAND... | result DIR NAME"
    2
  end
end

exit GateLanes.main(ARGV) if $PROGRAM_NAME == __FILE__
