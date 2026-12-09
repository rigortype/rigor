# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/protection/discovery_seed"
require "rigor/references/ledger"

# A project on disk for the references ledger specs (ADR-136 R3, #3567): its corpus, the fold over its analysed
# files, and a {Rigor::References::Ledger::Context} over both. `fold` lists the files the analysis reads (`paths:`);
# by default every `.rb` file the corpus holds. `tables` merges extra discovery tables into the fold's (a
# `param_inferred_types` seed), and `environment` replaces the one built for the project.
class ReferencesLedgerProject
  attr_reader :dir, :scope

  def self.at(dir, **) = new(nil, dir: dir, **)

  # Files come as a Hash or as String-keyed keywords (`new("a.rb" => source)`); the Symbol-keyed ones are the
  # context's `unsaved` (paths), `typing_deadline`, `typing_started_at`, `cursor_rel` and `untimed`.
  def initialize(files = nil, dir: nil, fold: nil, tables: {}, environment: nil, **named)
    @dir = dir || File.realpath(Dir.mktmpdir("rigor-references-ledger-"))
    @owned = dir.nil?
    settings, named = named.partition { |key, _| key.is_a?(Symbol) }.map(&:to_h)
    (files || {}).merge(named).each do |name, source|
      FileUtils.mkdir_p(File.dirname(path(name)))
      File.write(path(name), source)
    end
    @scanner = Rigor::References::OccurrenceScan.new(@dir)
    @ruby = []
    @scanner.each_ruby_file { |rel, bytes| @ruby << [rel, bytes] }
    @fold_rels = fold || @ruby.map(&:first).select { |rel| rel.end_with?(".rb") }
    build_fold(tables, environment)
    @unsaved = settings.fetch(:unsaved, []).to_set
    @typing = settings.slice(:typing_deadline, :typing_started_at, :cursor_rel, :untimed)
  end

  def path(name) = File.join(dir, name)

  def remove = (FileUtils.rm_rf(dir) if @owned)

  def context
    Rigor::References::Ledger::Context.new(
      scope: @scope, sites: @sites, fold_path: ->(rel) { @fold_rels.include?(rel) ? path(rel) : nil },
      bytes_of: ->(rel) { File.binread(path(rel)) }, ruby_version: nil,
      mixins: @ruby.map { |_rel, bytes| Rigor::References::MixinScan.scan(bytes) }, unsaved: @unsaved,
      **@typing
    )
  end

  # The ledger of `name` for the definer `target` (`"Owner#name"` or `"Owner.name"`), computed in a request scope.
  def ledger(name, target)
    owner = target[/\A(.*?)[#.][^#.]*\z/, 1]
    side = target.delete_prefix(owner).start_with?("#") ? :instance : :singleton
    run { Rigor::References::Ledger.new(scan: @scanner.scan(name), context: context).build([[owner, side]]) }
  end

  # `"path:line" => [[shape, verdict, reason], ...]` for every row of the ledger.
  def rows(name, target) = lines(ledger(name, target).rows)

  # The cursor read at the row of `name` on 1-based `line` of `rel`: `[seeds, reason]`.
  def cursor(name, rel, line)
    run do
      scan = @scanner.scan(name)
      row = scan.rows.find { |candidate| candidate.path == rel && line_of(rel, candidate.range.begin) == line }
      found = Rigor::References::Ledger.new(scan: scan, context: context).cursor(row)
      [found.seeds, found.reason]
    end
  end

  def lines(rows)
    rows.group_by { |row| "#{row.path}:#{line_of(row.path, row.range.begin)}" }.transform_values do |group|
      group.map { |row| [row.shape, row.verdict, row.reason] }
    end
  end

  def line_of(rel, offset) = File.binread(path(rel)).byteslice(0, offset).count("\n") + 1

  def run(&)
    Rigor::Cache::FileDigest.with_run(strict: false) { Rigor::Inference::DefNodeResolver.with_run(&) }
  end

  private

  def build_fold(tables, environment)
    paths = @fold_rels.map { |rel| path(rel) }
    bundles = Rigor::Protection::DiscoverySeed.bundles(paths: paths)
    fold = Rigor::Protection::DiscoverySeed.fold_for_buffer(paths: paths, bundles: bundles, buffer: nil)
    environment ||= Rigor::Environment.for_project(root: dir, source_files: paths)
    base = Rigor::Scope.empty(environment: environment)
    @scope = base.with_discovery(base.discovery.with(**fold.tables, **tables))
    @sites = Rigor::Reflection::DefinitionSites.for_fold(fold)
  end
end
