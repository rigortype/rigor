# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "yaml"

require "rigor/references/boundary_scan"
require_relative "ruby_run"
require_relative "references_ledger_project"

# ADR-136 WD9 gate 1: the must-not-break corpus under `spec/fixtures/references/`. Each fixture is a directory
# holding a small Ruby program, the project root a references or rename run reads, and a sidecar `<id>.yml` beside
# it, outside the root so the scan never reads its own expectations. The sidecar's keys:
#
# - `source`, `shape` — where the shape comes from (the red-team rows of `docs/notes/20261202-v050-design-rename.md`
#   and `docs/notes/20261202-v050-design-definition.md`, or a v1 witness ADR-136 names), and what it is.
# - `name`, `target` — the method name the run is about, and the definer under the cursor, as ADR-46 spells it.
# - `run`, `stdout` — the program's entry file, relative to the root, and what Ruby prints when it runs.
# - `edit` — the edit an incomplete predicate emits: every match of the name's stem on each listed line becomes
#   the stem of `to`. Gate 1(a) holds when Ruby's output or exit status differs under it.
# - `tier1` — every row `OccurrenceScan` returns, per file: `[line, shape, verdict, reason]`, tiers 0 and 1.
# - `tier2` — what R3 (#3567) and R5b (#3568) compute: `rename` is `refuse` (with at least one of `reasons`),
#   `complete_edit` (the edit reaches every site), `annotate` (offered with the annotation in `reasons`),
#   `known_limit` (offered; the output change is the stated limit) or `residual` (a stated residual: offered, and
#   wrong); `rows` names the tier-2 verdict or reason of the rows the break turns on, by `path:line`; `note` says
#   why where the ADR leaves the reading open.
module MustNotBreakCorpus
  ROOT = File.expand_path("../fixtures/references", __dir__)

  Fixture = Data.define(:id, :dir, :spec)

  # The rows ADR-136 WD9 names for the corpus at R0. A6's five protocol names are five fixtures of one row.
  RED_TEAM_ROWS = %w[A1 A1b A2 A2b A3 A3b A4 A5 A5b A5c A6 A7 A8 A9 A9b A10 A11 A11b A12 A13].freeze
  V1_WITNESSES = %w[keyword_label_reader own_name_read string_outside_sink string_to_inject vcall_parens_involution
                    concat_built_name method_table_enumeration registry_default_name].freeze
  # `ty2` is two fixtures, one per shape; `WD2` is the singleton-extender shape.
  DEFINITION_ROWS = %w[h1 h3 h5 h6 ty2 ty2 D8 es g1 WD2 r3b mp].freeze
  # The shapes R3's review (#3697) found and folded in: a module a constant alias names, extended onto an object
  # (`g3`) and prepended by a block parameter (`g7`).
  REVIEW_ROWS = %w[g3 g7].freeze

  # The WD4 codes the ledger's tier 2 (R3, #3567) computes: the `site.*` rows, the surface and ownership reasons of a
  # lookup the tables do not close, the `def` rows' ownership, an unsaved buffer, and tier 1's mentions. The rest
  # (computed names and code, the protocol table, `mention.reflective`, `pattern.constructs-name` over an
  # interpolation's skeleton, the new-name and external codes) are R5a's and R5b's.
  R3_CODES = /\A(?:site\.|surface\.|definer\.(?:unowned|outside-analysis)\z|world\.unsaved\z|mention\.(?!reflective\z))/

  # Fixtures whose listed reason has an R3 code that R3 does not compute for that fixture's shape, with the slice
  # that does.
  R5B_SHAPES = {
    "a3_constant_code_string" => "the code is a constant's value: WD5's code ladder reads a constant-string set (R5b)"
  }.freeze

  module_function

  # The ledger's rows of a fixture's name for its target, `"path:line" => [[shape, verdict, reason], ...]`, read as a
  # project whose `paths:` are its `.rb` files.
  def tier2_rows(fixture)
    ReferencesLedgerProject.at(fixture.dir).rows(fixture.spec.fetch("name"), fixture.spec.fetch("target"))
  end

  # The reasons of a fixture's `tier2` that R3 computes for its shape; empty when R3 computes none of them.
  def r3_reasons(fixture)
    return [] if R5B_SHAPES.key?(fixture.id)

    fixture.spec.fetch("tier2").fetch("reasons").grep(R3_CODES)
  end

  # Every fixture. A fixture directory without its sidecar, or a sidecar without its directory, raises: either
  # would drop a fixture from the corpus without a failing example.
  def all
    sidecars = Dir.glob("*.yml", base: ROOT).map { |name| File.basename(name, ".yml") }
    dirs = Dir.glob("*/", base: ROOT).map { |name| name.delete_suffix("/") }
    unpaired = (sidecars - dirs) + (dirs - sidecars)
    raise "must-not-break corpus: no sidecar or no directory for #{unpaired.sort.join(', ')}" unless unpaired.empty?

    sidecars.sort.map do |id|
      Fixture.new(id: id, dir: File.join(ROOT, id), spec: YAML.safe_load_file(File.join(ROOT, "#{id}.yml")))
    end
  end

  # The rows a scan returned, in the sidecar's form and order (see {sorted}).
  def tier1_rows(result, dir)
    sorted(result.rows.group_by(&:path).to_h do |path, rows|
      bytes = File.binread(File.join(dir, path))
      [path, rows.map { |row| [line_of(bytes, row.range.begin), row.shape.to_s, row.verdict&.to_s, row.reason] }]
    end)
  end

  # Rows per file in one order, so neither the scan's row order nor the sidecar's is part of the comparison.
  def sorted(rows_by_path) = rows_by_path.to_h { |path, rows| [path, rows.sort_by { |row| row.map(&:to_s) }] }

  def line_of(bytes, offset) = bytes.byteslice(0, offset).count("\n") + 1

  # Runs the fixture's entry file in a copy of its root, after applying `edit` when given, and returns what Ruby
  # printed and whether it exited 0. The child runs in that copy's directory with core dumps off: A9's edit crashes
  # CRuby, and a core file must not land in the checkout.
  def outcome(fixture, edit: nil)
    Dir.mktmpdir("rigor-must-not-break-") do |tmp|
      root = File.join(tmp, fixture.id)
      FileUtils.cp_r(fixture.dir, root)
      apply(root, fixture.spec.fetch("name"), edit) if edit
      out, _err, status = RubyRun.capture(File.join(root, fixture.spec.fetch("run")), chdir: root, rlimit_core: 0)
      [out, status.success?]
    end
  end

  # Renames every stem match on each listed line. A listed line with no match is a broken sidecar, not an edit.
  def apply(root, name, edit)
    stem = Rigor::References::BoundaryScan.stem(name)
    to = Rigor::References::BoundaryScan.stem(edit.fetch("to"))
    edit.fetch("lines").each do |path, lines|
      full = File.join(root, path)
      bytes = File.binread(full)
      matches = Rigor::References::BoundaryScan.matches(bytes, stem)
      lines.each do |line|
        raise "#{path}:#{line} spells no #{name}" if matches.none? { |from, _to| line_of(bytes, from) == line }
      end
      matches.select { |from, _to| lines.include?(line_of(bytes, from)) }.reverse_each do |from, upto|
        bytes[from...upto] = to
      end
      File.binwrite(full, bytes)
    end
  end
end
