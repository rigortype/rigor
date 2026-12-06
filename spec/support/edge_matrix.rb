# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "described_type_admission"
require_relative "oracle_rows"
require_relative "ruby_run"

# ADR-139 slice E0 (#3789), gate EG3 — the edge × storage matrix behind spec/integration/edge_matrix_spec.rb.
#
# The cells are not written by hand. spec/fixtures/oracle_rows/edge_matrix.yml lists the storage spellings and the
# edges, and every cell is their cross product: a method that sets one storage location to `"a"`, writes it on the
# far side of one control-flow edge, and reads it with `dump_type` on the near side. A new storage spelling is a
# column and a new construct a row, never a cell someone had to think of. Every cell gets names of its own (`ID` in
# a spelling is the cell's id), so no two cells share an instance variable, a class variable or a global.
#
# All cells are one program, run once under CRuby (the witness: each `dump_type` prints its line and the value it
# saw) and once under the engine. A cell is judged as H-F0 judges a dump (spec/support/oracle_rows.rb):
# `stale` when a value Ruby saw is outside the type the engine printed, `withheld` when the type admits every value
# only through a gradual part, `sound` otherwise.
module EdgeMatrix
  PATH = File.join(OracleRows::DIR, "edge_matrix.yml")
  DUMP = "MATRIX_DUMP"
  DONE = "MATRIX_DONE"
  ENGINE_CONFIG = { "bundler" => { "auto_detect" => false }, "rbs_collection" => { "auto_detect" => false } }.freeze

  # `Rigor::Testing` under Ruby: `dump_type` prints the line it is called from and the value it is handed.
  WITNESS_TESTING = <<~RUBY.freeze
    module Rigor
      module Testing
        def dump_type(value)
          $stdout.puts "#{DUMP} \#{caller_locations(1, 1).first.lineno} \#{value.inspect}"
          value
        end
      end
    end
  RUBY

  HEADER = <<~RUBY
    require "rigor/testing"
    include Rigor::Testing

    class Box
      attr_accessor :r

      def initialize(r) = @r = r
    end

    class Cells
  RUBY

  module_function

  def harness = (@harness ||= OracleRows.load_harness(PATH))
  def rows = harness.fetch("rows")
  def storages = harness.fetch("storages")
  def edges = harness.fetch("edges")
  def memo = (@memo ||= {})

  def cell_id(edge, storage) = "#{edge}/#{storage}"

  # `{ program: String, lines: { cell_id => line of its dump_type } }`, built from the two lists alone.
  def generated
    memo[:generated] ||= begin
      lines = HEADER.lines.map(&:chomp)
      at = {}
      edges.each do |edge, spec|
        storages.each { |storage, forms| append_cell(lines, at, edge, storage, spec.fetch("template"), forms) }
      end
      lines << "end" << "" << "cells = Cells.new"
      edges.each_key { |edge| storages.each_key { |storage| lines << "cells.#{edge}_#{storage}" } }
      lines << "puts #{DONE.inspect}"
      { program: "#{lines.join("\n")}\n", lines: at }
    end
  end

  # Appends one cell's method to `lines`, and records the line of its read in `at`.
  def append_cell(lines, at, edge, storage, template, forms)
    name = "#{edge}_#{storage}"
    lines << "  def #{name}(t = true)"
    template.each_line(chomp: true) do |marker|
      expand(marker, forms, name).each_line(chomp: true) { |piece| lines << "    #{piece}" }
      at[cell_id(edge, storage)] = lines.size if marker == "R" || marker.include?("<R>")
    end
    lines << "  end" << ""
  end

  # One template line: `I` initialises the location to "a", `W` writes it, `R` reads it; any other line is Ruby, in
  # which `<W>` and `<R>` stand for the write and the read (a rescue modifier holds both on one line).
  def expand(marker, forms, name)
    write = forms.fetch("write").include?("%s") ? format(forms.fetch("write"), "2") : forms.fetch("write")
    read = "dump_type(#{forms.fetch('read')})"
    text = case marker
           when "I" then format(forms.fetch("init"), '"a"')
           when "W" then write
           when "R" then read
           else marker.gsub("<W>", write).gsub("<R>", read)
           end
    text.gsub("ID", name)
  end

  # `{ ok:, stdout:, stderr:, seen: { line => [inspect, ...] } }`.
  def witness
    memo[:witness] ||= Dir.mktmpdir("rigor-edge-matrix-") do |dir|
      File.write(File.join(dir, "fixture.rb"), generated[:program])
      FileUtils.mkdir_p(File.join(dir, "stub", "rigor"))
      File.write(File.join(dir, "stub", "rigor", "testing.rb"), WITNESS_TESTING)
      out, err, status = RubyRun.capture("-I", File.join(dir, "stub"), File.join(dir, "fixture.rb"))
      { ok: status.success? && out.lines.map(&:chomp).include?(DONE), stdout: out, stderr: err, seen: seen_values(out) }
    end
  end

  # `{ line => [inspect, ...] }`: every distinct value the witness's `dump_type` printed on a line.
  def seen_values(out)
    seen = Hash.new { |hash, key| hash[key] = [] }
    out.each_line(chomp: true).grep(/\A#{DUMP} /).each do |text|
      line, value = text.delete_prefix("#{DUMP} ").split(" ", 2)
      seen[Integer(line)] |= [value]
    end
    seen
  end

  # `{ line => [answer, ...] }`: every distinct answer the engine's `dump_type` gave on a line.
  def engine_answers(diagnostics)
    diagnostics.select { |d| d.qualified_rule == "dump.type" }.sort_by { |d| [d.line, d.column] }
               .each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |d, acc|
      acc[d.line] |= [d.message.delete_prefix("dump_type: ")]
    end
  end

  # The cell's kind: `:stale` when an answer rejects a value Ruby saw, `:withheld` when an answer admits them only
  # through a gradual part, `:sound` otherwise; `:unread` when the admission reader cannot spell a side.
  def kind(answers, values)
    verdicts = answers.product(values).map do |answer, value|
      case DescribedTypeAdmission.admits(answer, value)
      when false then :refuted
      when nil then :unread
      else DescribedTypeAdmission.gradual?(answer) ? :withheld : :sound
      end
    end
    return :unread if verdicts.empty? || verdicts.include?(:unread)
    return :stale if verdicts.include?(:refuted)

    verdicts.include?(:withheld) ? :withheld : :sound
  end
end
