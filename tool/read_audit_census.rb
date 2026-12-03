#!/usr/bin/env ruby
# frozen_string_literal: true

# The read-audit census (ADR-134 slice S2, measurements O3 and O5): one sequential, cache-less `check` with
# dependency recording and the read audit on, and a Markdown report of what the views saw beside what the ADR-46
# recorder filed.
#
#   ruby tool/read_audit_census.rb [--config FILE] [--no-leave-one-out] [--top N] [--json FILE] TARGET...
#
# The header says how to read the lenient name match, the rows that explain no edge and the rows filed outside every
# window. Sections: the keyed rows by member and coverage; the rows no edge covers, by reader site; the whole-table
# reads by site with their fan-out; the positive edges no row explains, by filing site; the memo misses that read a
# row; the members no view covers yet. `Rigor::ReadAudit::Report` defines each term.
#
# `--no-leave-one-out` skips the one fold per file that finds the entries a file moves without naming their key
# (`Rigor::ReadAudit::Contributors`); the report then under-counts the uncovered rows. Run it from the project's
# root: configuration discovery and the paths in the report are relative to the working directory. Changes no
# answer; it reads the tree and prints.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "json"
require "optparse"
require "rigor"
require "rigor/read_audit/report"

module ReadAuditCensus
  module_function

  ROOT = "#{File.expand_path('..', __dir__)}/".freeze

  def run(argv)
    options = { leave_one_out: true, top: 25 }
    targets = parser(options).parse(argv)
    abort "usage: read_audit_census.rb [options] TARGET..." if targets.empty?

    configuration = Rigor::Configuration.load(options[:config])
    runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, record_dependencies: true,
                                         workers: 0, collect_stats: false, collect_seed_bundles: true)
    log = Rigor::ReadAudit.audit { runner.run(targets) }
    # The bundles the run's own discovery folded: it spans the configured project, which may be wider than TARGET.
    bundles = runner.seed_bundles
    contributors = Rigor::ReadAudit::Contributors.from_bundles(bundles, leave_one_out: options[:leave_one_out])
    report = Rigor::ReadAudit::Report.new(log, contributors)
    File.write(options[:json], JSON.pretty_generate(json(report))) if options[:json]
    puts markdown(report, bundles.size, options)
  end

  def parser(options)
    OptionParser.new do |opts|
      opts.on("--config FILE") { |file| options[:config] = file }
      opts.on("--no-leave-one-out") { options[:leave_one_out] = false }
      opts.on("--top N", Integer) { |count| options[:top] = count }
      opts.on("--json FILE") { |file| options[:json] = file }
    end
  end

  def short(site) = site.is_a?(String) ? site.delete_prefix(ROOT).delete_prefix("#{Dir.pwd}/") : "(no site)"

  def markdown(report, files, options)
    top = options[:top]
    [header(report, files, options), coverage_table(report), site_table("Rows no edge covers", report.uncovered, top),
     site_table("Absent entries no name edge names", report.absent_unnamed, top), scan_table(report, top),
     edge_table(report, top), memo_table(report), handoff_table].join("\n\n")
  end

  def header(report, files, options)
    rows = report.rows
    <<~TEXT.strip
      ## Read-audit census

      #{files} files folded, #{rows.size} rows in #{rows.map(&:consumer).uniq.size} windows; leave-one-out contributors
      #{options[:leave_one_out] ? 'on' : 'off'}. Uncovered keyed rows: #{report.uncovered.size}; absent entries no
      name edge names: #{report.absent_unnamed.size}; unexplained edges: #{report.unexplained_edges.size}
      (#{report.unexplained_edges.count(&:replayed)} replayed from a memo hit).

      How to read it:

      - `name` and `absent_named` are the **lenient** match: a name-keyed edge of the window spells the row's key,
        its last segment, its inner key or `key#inner`, whatever the edge's kind. It says an edge mentions the
        entry, not that every change of the entry fires it, so the uncovered and unnamed counts are lower bounds.
      - An edge is explained by a keyed row with the edge's file among its contributors. A row every folded file
        contributes to explains none, as a whole-table read explains none: #{universal(report)}.
      - Rows filed outside every window (no consumer's record can cover them): #{outside(report)}.
    TEXT
  end

  def universal(report)
    rows = report.universal_rows
    return "no window filed such a row" if rows.empty?

    top = rows.sort_by { |_, windows| -windows }.first(3).map do |(member, key, inner), windows|
      "`#{member}` `#{key.inspect[0, 40]}`#{" `#{inner.inspect[0, 30]}`" unless inner.nil?} in #{windows} windows"
    end
    "#{rows.size} such rows were filed (#{top.join('; ')})"
  end

  def outside(report)
    rows = report.outside_rows
    return "none" if rows.empty?

    top = rows.sort_by { |_, count| -count }.first(4).map { |member, count| "`#{member}` #{count}" }
    "#{rows.values.sum} (#{top.join(', ')})"
  end

  COVERAGES = %i[own path name none absent_named absent_unnamed unmodelled].freeze

  def coverage_table(report)
    lines = ["### Keyed rows by member", "", "| Member | #{COVERAGES.join(' | ')} | whole-table reads |",
             "| --- | #{COVERAGES.map { '---:' }.join(' | ')} | ---: |"]
    report.tally.sort_by { |member, _| member.to_s }.each do |member, by_kind|
      keyed = Hash.new(0)
      scans = 0
      by_kind.each do |kind, by_coverage|
        if Rigor::ReadAudit::Report::SCAN_KINDS.include?(kind) then scans += by_coverage.values.sum
        else by_coverage.each { |coverage, count| keyed[coverage] += count }
        end
      end
      lines << "| `#{member}` | #{COVERAGES.map { |coverage| keyed[coverage] }.join(' | ')} | #{scans} |"
    end
    lines.join("\n")
  end

  def site_table(title, rows, top)
    lines = ["### #{title}", "", "#{rows.size} rows in #{rows.map(&:consumer).uniq.size} files.", "",
             "| Reader site | Member | Row kinds | Rows | Files | Example |", "| --- | --- | --- | ---: | ---: | --- |"]
    groups = rows.group_by { |row| [short(row.site), row.member] }.sort_by { |_, group| -group.size }
    groups.first(top).each { |(site, member), group| lines << site_line(site, member, group) }
    lines.join("\n")
  end

  def site_line(site, member, group)
    example = group.first
    "| `#{site}` | `#{member}` | #{group.map(&:kind).uniq.join(', ')} | #{group.size} | " \
      "#{group.map(&:consumer).uniq.size} | `#{example.key.inspect[0, 40]}`, `#{example.inner.inspect[0, 30]}` " \
      "in `#{example.consumer}` |"
  end

  def scan_table(report, top)
    sites = report.scan_sites
    lines = ["### Whole-table reads by site", "",
             "#{sites.size} sites. Fan-out is the number of files that contribute to the member.", "",
             "| Site | Member | Message | Phase | Files | Calls | Fan-out | Files no path edge covers |",
             "| --- | --- | --- | --- | ---: | ---: | ---: | ---: |"]
    sites.sort_by { |_, entry| [-entry[0], -entry[1]] }.first(top * 3).each do |(member, method, site), entry|
      phase = Rigor::ReadAudit::Report.build_site?(site) ? "per-file build" : "typing"
      lines << "| `#{short(site)}` | `#{member}` | `#{method}` | #{phase} | #{entry.join(' | ')} |"
    end
    lines.join("\n")
  end

  def edge_table(report, top)
    edges = report.unexplained_edges
    lines = ["### Positive edges no row explains", "",
             "#{edges.size} edges, #{edges.count(&:replayed)} of them replayed from a memo hit.", "",
             "| Filing site | Edges | Replayed | Files |", "| --- | ---: | ---: | ---: |"]
    edges.group_by { |edge| short(edge.site) }.sort_by { |_, group| -group.size }.first(top).each do |site, group|
      lines << "| `#{site}` | #{group.size} | #{group.count(&:replayed)} | #{group.map(&:consumer).uniq.size} |"
    end
    lines.join("\n")
  end

  def memo_table(report)
    lines = ["### Memo misses that read a row", "",
             "| Memo (its `MemoAudit.key_audit` label) | Misses | Misses that read a row | Rows read | Members |",
             "| --- | ---: | ---: | ---: | --- |"]
    report.memo_misses.sort_by { |_, stats| -stats[1] }.each do |label, (misses, reading, rows, members)|
      names = members.sort_by { |_, count| -count }.first(4).map { |member, _| "`#{member}`" }.join(", ")
      lines << "| #{label} | #{misses} | #{reading} | #{rows} | #{names} |"
    end
    lines.join("\n")
  end

  def handoff_table
    lines = ["### Members no view covers yet", "", "| Member | Consumer that takes only the table |", "| --- | --- |"]
    Rigor::Scope::DiscoveryIndex::WorldRegistry::RAW_HANDOFFS.each { |member, reason| lines << "| `#{member}` | #{reason} |" }
    lines.join("\n")
  end

  def json_rows(rows) = rows.map { |row| row.to_h.merge(site: short(row.site), key: row.key.inspect) }

  def json(report)
    { tally: report.tally, uncovered: json_rows(report.uncovered), absent_unnamed: json_rows(report.absent_unnamed),
      scan_sites: report.scan_sites.map { |(member, method, site), entry| [member, method, short(site), *entry] },
      unexplained_edges: report.unexplained_edges.map { |edge| edge.to_h.merge(site: short(edge.site)) },
      universal_rows: report.universal_rows.map { |(member, *key), windows| [member, *key.map(&:inspect), windows] },
      outside_rows: report.outside_rows,
      memo_misses: report.memo_misses.transform_values { |stats| stats.first(3) + [stats[3]] } }
  end
end

ReadAuditCensus.run(ARGV) if $PROGRAM_NAME == __FILE__
