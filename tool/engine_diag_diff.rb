#!/usr/bin/env ruby
# frozen_string_literal: true

# Cross-commit diagnostic differential (ADR-119 WD2, "The `SourceArity` differential"): the base engine and the
# head engine each run `rigor check` over the SAME corpus, and the diagnostic rows the head adds or drops are
# printed, filtered to one rule when asked. The `call.wrong-arity` use: after a change to `SourceArity`'s decision
# point the head's firings must be a subset of the base's, and each firing the change removes is adjudicated.
#
# ## Why two commits, not a flag
#
# An in-tree oracle would freeze the old decision code but still read the live scope, resolution chain and discovery
# tables, which the same change moves; its answers would drift with the change and the comparison would pass
# against itself. Two engines, each archived whole from its own revision (`lib data plugins`), share nothing.
#
# ## Method
#
# As `tool/engine_alloc_ab.rb`: `git archive` each engine revision into its own directory and the corpus (a revision,
# default the head's, or `--corpus-dir DIR` in place, for a survey checkout) into another, and run each engine in a
# FRESH child process (`--measure`) that puts the engine's `lib` first on the load path, changes into the corpus and
# runs one in-process `rigor check --no-cache --no-baseline --format json`. Afterwards it proves no Rigor file
# loaded from this checkout instead of the engine. Rows are keyed by [path, line, column, rule, message], the normalisation
# `rigor check --verify-incremental` compares by.
#
# ## Verdict
#
# Prints the rows only the base has (removed) and only the head has (added). Every difference of the filtered rule
# must be adjudicated in the `--adjudication` file, a YAML list of {base, path, line, column, message, verdict,
# reason} (no file means an empty list), where `base` is the merge-base sha the entry was written against (the run
# prints it); an entry for another base is reported as ignored and neither adjudicates nor fails, so a landed
# change's entries go dormant for every later PR and any later PR may empty the file: a removed row as `fp-silenced` or `tp-lost`, an added row as `named-mechanism`
# (ADR-119 WD2 allows a head firing outside the base's only for a mechanism the change names and a fixture
# witnesses; the reason names it). The run exits non-zero for an unadjudicated difference, for an entry that matches
# no difference (a stale one, among the entries for the current base), for an engine failure, and for a floor not
# met: `--require-base-rows N` counts all filtered base rows and each `--require-rows-in PATH:N` those under PATH,
# in the base AND the head, so a corpus that stopped firing cannot pass by reporting nothing and a floor can be held
# by the shapes a change must NOT silence. An adjudication entry under a floored PATH is itself a failure: what a
# floor protects cannot be adjudicated away.
#
# Both engines run under THIS checkout's bundle (the head's `Gemfile.lock`) and in the corpus's configuration, so a
# dependency or configuration change in the head can make the base engine fail loudly; the run then fails rather
# than compare.
#
# ## Advisory mode
#
# `--advisory` is what CI's "Mastodon diagnostics (advisory)" job runs, and its heading and warning name Mastodon
# whatever the corpus. A changed row there is something to read and not a failure: it lists the added and removed rows
# (the summary at most ADVISORY_ROW_LIMIT of each, stdout all of them), prints a `::warning` annotation when there are
# any, and exits 0. An engine failure and an unmet floor still exit non-zero. It takes no adjudication file. When the
# two revisions have identical engine trees it says so and runs neither, so a gem update alone is not compared.
#
# `--require-files N` holds the number of files each engine found to analyse, in either mode. A row floor cannot show that
# a real project was reached: a missing target and a `Gemfile.lock` without RBS each report a row of their own.
#
# Usage:
#   ruby tool/engine_diag_diff.rb --base REV --head REV [--corpus REV | --corpus-dir DIR] [--target PATH]...
#                                 [--rule RULE] [--adjudication FILE] [--require-base-rows N]
#                                 [--require-rows-in PATH:N]... [--require-files N] [--summary FILE] [--advisory]
#   ruby tool/engine_diag_diff.rb --measure ENGINE_DIR CORPUS_DIR TARGET...   # internal: one fresh-process run
#   ruby tool/engine_diag_diff.rb --corpus-paths ENGINE_DIR CORPUS_DIR        # internal: the corpus config's paths:
#
# Targets: each `--target` as given. With none, the corpus configuration's `paths:`, read by the head engine's own
# loader and resolved as `rigor check` resolves them. `lib` only when the configuration names no `paths:`; a null or
# empty `paths:` also falls back to `lib`, a deliberate difference from `rigor check`, which scans nothing for them.
# The first output line names the targets and where they came from.

require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "stringio"
require "tmpdir"
require "yaml"

require_relative "engine_alloc_ab"

module EngineDiagDiff
  ROOT = EngineAllocAB::ROOT
  KEY_FIELDS = %w[path line column rule message].freeze
  VERDICTS = %w[fp-silenced tp-lost named-mechanism].freeze
  ADJUDICATION_KEY = %w[path line column message].freeze
  REMOVED_VERDICTS = %w[fp-silenced tp-lost].freeze
  ADDED_VERDICT = "named-mechanism"
  ADVISORY_HEADING = "### Mastodon diagnostics (advisory)"
  # Rows listed per section in advisory mode: a job summary past 1 MiB is dropped whole.
  ADVISORY_ROW_LIMIT = 200

  module_function

  # One engine over one corpus, in THIS process: its rows, and how many files it found to analyse. Only ever called in a
  # `--measure` child.
  def measure(engine_dir, corpus_dir, targets)
    $LOAD_PATH.unshift(File.join(engine_dir, "lib"))
    require "rigor/cli"

    out = StringIO.new
    err = StringIO.new
    Dir.chdir(corpus_dir) do
      status = run_check(targets, out, err)
      document = parse(out.string)
      unless EngineAllocAB::COMPLETED_EXITS.include?(status) && document
        abort("rigor check exited #{status.inspect} with #{document ? 'parseable' : 'unparseable'} output " \
              "under #{engine_dir}:\n#{err.string}")
      end
      EngineAllocAB.assert_engine_loads(engine_dir)
      { "rows" => rows(document, engine_dir), "files" => document.dig("stats", "target_files").to_i }
    end
  end

  def run_check(targets, out, err)
    argv = ["check", "--no-cache", "--no-baseline", "--format", "json", *targets]
    Rigor::CLI.new(argv, out: out, err: err).run
  rescue SystemExit => e
    e.status
  end

  def parse(json)
    JSON.parse(json)
  rescue StandardError
    nil
  end

  # The token a `--measure` child writes in place of its own engine directory (issue #3342).
  ENGINE_TOKEN = "<engine>".freeze

  # The diagnostics of a `--format json` document, as keyed rows in a total order. A `.`-rooted target makes
  # `rigor check` print `./`-prefixed paths; the prefix is dropped so the rows key like any other
  # corpus-relative spelling (`app/foo.rb`), which is what floors and adjudication entries name. Issue #3342:
  # a stood-down plugin signature's message names its file under the engine checkout, so each `--measure`
  # child also rewrites its own engine directory to ENGINE_TOKEN: the same row reads `…/base/plugins/…`
  # on one side and `…/head/plugins/…` on the other, and would otherwise diff as removed plus added.
  def rows(document, engine_dir = nil)
    document.fetch("diagnostics").map do |hash|
      KEY_FIELDS.map do |field|
        value = field == "path" ? hash[field].to_s.delete_prefix("./") : hash[field]
        field == "message" && engine_dir ? value.to_s.gsub(engine_dir, ENGINE_TOKEN) : value
      end
    end.sort_by do |path, line, column, rule, message|
      [path.to_s, line.to_i, column.to_i, rule.to_s, message.to_s]
    end
  end

  def filter(rows, rule)
    rule.nil? ? rows : rows.select { |row| row[3] == rule }
  end

  # `{ added:, removed: }`: the rows only the head has, and only the base has. Multiset-exact, so two identical
  # rows on one side and one on the other is one difference.
  def diff(base_rows, head_rows)
    { added: subtract(head_rows, base_rows), removed: subtract(base_rows, head_rows) }
  end

  def subtract(rows, others)
    remaining = others.tally
    rows.reject do |row|
      next false unless remaining.fetch(row, 0).positive?

      remaining[row] -= 1
      true
    end
  end

  # The adjudication entries, validated: a verdict outside {VERDICTS} or a missing reason is an error, because an
  # entry that says nothing adjudicates nothing.
  def load_adjudication(path)
    return [] if path.nil?

    entries = YAML.safe_load_file(path) || []
    raise ArgumentError, "#{path}: expected a YAML list" unless entries.is_a?(Array)

    entries.each_with_index.map { |entry, index| validate_entry(entry, index, path) }
  end

  # Whether an entry was written against `base_sha`: equal, or a prefix of at least seven characters.
  def current_base?(entry, base_sha)
    written = entry["base"].to_s
    written.length >= 7 && base_sha.to_s.start_with?(written)
  end

  def validate_entry(entry, index, path)
    label = "#{path}[#{index}]"
    raise ArgumentError, "#{label}: expected a mapping" unless entry.is_a?(Hash)

    missing = (ADJUDICATION_KEY + %w[base]).reject { |key| entry.key?(key) }
    raise ArgumentError, "#{label}: missing #{missing.join(', ')}" unless missing.empty?
    raise ArgumentError, "#{label}: verdict must be one of #{VERDICTS.join(' | ')}" unless VERDICTS.include?(entry["verdict"])
    raise ArgumentError, "#{label}: a reason is required" if entry["reason"].to_s.strip.empty?

    entry
  end

  # Pairs each difference with the entry that adjudicates it. A removed row is adjudicated by `fp-silenced` or
  # `tp-lost`, an added one by `named-mechanism` only; a row whose entry carries the other kind's verdict is
  # unadjudicated. Entries matching no row are `stale`.
  def adjudicate(removed, added, entries)
    index = entries.to_h { |entry| [ADJUDICATION_KEY.map { |key| entry[key] }, entry] }
    removed_pairs, removed_open = pair(removed, index, REMOVED_VERDICTS)
    added_pairs, added_open = pair(added, index, [ADDED_VERDICT])
    used = (removed + added).map { |row| row_key(row) }
    { removed: removed_pairs, added: added_pairs, unadjudicated_removed: removed_open,
      unadjudicated_added: added_open, stale: entries.reject { |entry| used.include?(ADJUDICATION_KEY.map { |key| entry[key] }) } }
  end

  def pair(rows, index, verdicts)
    adjudicated, open = rows.partition { |row| verdicts.include?(index[row_key(row)]&.fetch("verdict")) }
    [adjudicated.map { |row| [row, index.fetch(row_key(row))] }, open]
  end

  def row_key(row)
    path, line, column, _rule, message = row
    [path, line, column, message]
  end

  def format_row(row)
    path, line, column, rule, message = row
    "#{path}:#{line}:#{column} [#{rule}] #{message}"
  end

  # `"PATH:N"` as `[PATH, N]`.
  def parse_floor(text)
    path, count = text.split(/:(?=\d+\z)/, 2)
    raise ArgumentError, "--require-rows-in expects PATH:N, got #{text.inspect}" if count.nil?

    [path, Integer(count)]
  end

  # The report and the exit status. Pure: takes both engines' rows.
  def report(base_rows:, head_rows:, rule:, entries:, base_sha:, require_base_rows: 0, floors: [])
    base = filter(base_rows, rule)
    head = filter(head_rows, rule)
    changes = diff(base, head)
    current, ignored = entries.partition { |entry| current_base?(entry, base_sha) }
    verdicts = adjudicate(changes[:removed], changes[:added], current)
    problems = problems_for(base, head, verdicts, rule, require_base_rows, floors)
    floored = entries.select { |entry| floors.any? { |path, _| entry["path"].to_s.start_with?(path) } }
    problems << "#{floored.size} adjudication entr(ies) under a floored path, which cannot be adjudicated away" unless floored.empty?
    { text: render(base, head, changes, verdicts, rule, problems, base_sha: base_sha, ignored: ignored,
                   reach: { base: base_rows.size, head: head_rows.size }),
      ok: problems.empty? }
  end

  def problems_for(base, head, verdicts, rule, require_base_rows, floors)
    name = rule || "diagnostic"
    problems = floor_problems(base, head, name, require_base_rows, floors)
    unless verdicts[:unadjudicated_removed].empty?
      problems << "#{verdicts[:unadjudicated_removed].size} removed row(s) without an fp-silenced or tp-lost adjudication"
    end
    unless verdicts[:unadjudicated_added].empty?
      problems << "#{verdicts[:unadjudicated_added].size} added row(s) without a named-mechanism adjudication"
    end
    problems << "#{verdicts[:stale].size} adjudication entr(ies) match no removed or added row" unless verdicts[:stale].empty?
    problems
  end

  def floor_problems(base, head, name, require_base_rows, floors)
    problems = []
    problems << "the base has #{base.size} #{name} row(s), fewer than the required #{require_base_rows}" if base.size < require_base_rows
    floors.each do |path, count|
      { "base" => base, "head" => head }.each do |side, rows|
        held = rows.count { |row| row[0].to_s.start_with?(path) }
        problems << "the #{side} has #{held} #{name} row(s) under #{path}, fewer than the required #{count}" if held < count
      end
    end
    problems
  end

  # The files floor, held in both engines.
  def file_problems(base_files, head_files, required)
    { "base" => base_files, "head" => head_files }.filter_map do |side, files|
      "the #{side} found #{files} file(s) to analyse, fewer than the required #{required}" if files < required
    end
  end

  def render(base, head, changes, verdicts, rule, problems, base_sha:, ignored:, reach:)
    lines = ["### Diagnostic differential#{" (`#{rule}`)" if rule}", "",
             "Base #{base.size} row(s), head #{head.size}: #{changes[:removed].size} removed, " \
             "#{changes[:added].size} added.", "Merge base (the `base:` of an adjudication entry): `#{base_sha}`.", ""]
    lines << "Reach before --rule filtering: base #{reach.fetch(:base)} row(s), head #{reach.fetch(:head)}." << "" if rule
    reach.each do |side, count|
      next unless count.zero?

      lines << "**WARNING:** the #{side} yielded no diagnostic rows before --rule filtering; check corpus reach."
    end
    adjudicated = lambda { |pairs| pairs.map { |row, e| "#{format_row(row)} — #{e['verdict']}: #{e['reason']}" } }
    section(lines, "Removed, adjudicated", adjudicated.call(verdicts[:removed]))
    section(lines, "Removed, NOT adjudicated", verdicts[:unadjudicated_removed].map { |row| format_row(row) })
    section(lines, "Added, adjudicated", adjudicated.call(verdicts[:added]))
    section(lines, "Added, NOT adjudicated (a head firing outside the base's needs a named mechanism)",
            verdicts[:unadjudicated_added].map { |row| format_row(row) })
    section(lines, "Adjudication entries ignored (other base)", ignored.map { |entry| entry.slice("base", *ADJUDICATION_KEY).to_s })
    section(lines, "Stale adjudication entries", verdicts[:stale].map { |entry| entry.slice(*ADJUDICATION_KEY).to_s })
    counts = verdicts[:removed].map { |_, entry| entry["verdict"] }.tally
    lines << "Adjudicated: #{REMOVED_VERDICTS.map { |verdict| "#{counts.fetch(verdict, 0)} #{verdict}" }.join(', ')}, " \
             "#{verdicts[:added].size} #{ADDED_VERDICT}." << ""
    problems.each { |problem| lines << "**FAILED:** #{problem}." }
    lines.join("\n")
  end

  # The advisory report: every difference listed, none a failure. `ok` is false only for an unmet floor. `text` is
  # capped for the job summary and `full_text` is not. Pure.
  def advisory_report(base_rows:, head_rows:, rule:, base_sha:, require_base_rows: 0, floors: [])
    base = filter(base_rows, rule)
    head = filter(head_rows, rule)
    changes = diff(base, head)
    problems = floor_problems(base, head, rule || "diagnostic", require_base_rows, floors)
    text, full_text = [ADVISORY_ROW_LIMIT, nil].map do |limit|
      lines = [ADVISORY_HEADING, "",
               "Base #{base.size} row(s), head #{head.size}: #{changes[:removed].size} removed, " \
               "#{changes[:added].size} added. Merge base `#{base_sha}`.", ""]
      section(lines, "Added: is each one right about the code it names?", listed(changes[:added], limit))
      section(lines, "Removed: was each one a false positive?", listed(changes[:removed], limit))
      problems.each { |problem| lines << "**FAILED:** #{problem}." }
      lines.join("\n")
    end
    { text: text, full_text: full_text, ok: problems.empty?, warning: advisory_warning(changes) }
  end

  def listed(rows, limit)
    return rows.map { |row| format_row(row) } if limit.nil? || rows.size <= limit

    rows.first(limit).map { |row| format_row(row) } << "… and #{rows.size - limit} more, in the job log"
  end

  # The annotation `land-when-green.sh` holds on, or nil. Counts only: a row carries corpus text.
  def advisory_warning(changes)
    return if changes.values.all?(&:empty?)

    "::warning title=Mastodon diagnostics::This PR adds #{changes[:added].size} and removes " \
      "#{changes[:removed].size} diagnostic row(s) on Mastodon. See the job summary."
  end

  def section(lines, title, items)
    return if items.empty?

    lines << "**#{title}**" << ""
    items.each { |item| lines << "- #{item}" }
    lines << ""
  end

  def run_child(engine_dir, corpus_dir, targets)
    raw, status = Open3.capture2(RbConfig.ruby, File.expand_path(__FILE__), "--measure", engine_dir, corpus_dir, *targets,
                                 chdir: ROOT)
    abort("engine run for #{engine_dir} failed (#{status.inspect})") unless status.success?
    JSON.parse(raw.lines.last)
  end

  # The corpus configuration's `paths:` as the engine's own loader resolves them, in a fresh process. `paths` is []
  # when the configuration names no `paths:` (or names it null or empty), and an entry inside the corpus is
  # corpus-relative, as `rigor check` prints it. Only ever called in a `--corpus-paths` child.
  def corpus_paths(engine_dir, corpus_dir)
    $LOAD_PATH.unshift(File.join(engine_dir, "lib"))
    require "rigor/configuration"
    loaded = $LOADED_FEATURES.grep(%r{/rigor/configuration\.rb\z}).first.to_s
    abort("rigor/configuration loaded from #{loaded}, not #{engine_dir}") unless loaded.start_with?("#{engine_dir}/")
    Dir.chdir(corpus_dir) do
      config = Rigor::Configuration.discover
      declared = config && Rigor::Configuration.load_with_includes(config).fetch("paths", nil)
      paths = declared.nil? ? [] : Rigor::Configuration.load(config).paths
      root = Dir.pwd
      { "config" => config, "paths" => paths.map { |path| corpus_relative(path, root) } }
    end
  end

  # An entry inside the corpus, spelled as the entry is written (a symlink inside the corpus keeps its own name, and
  # one pointing outside it is still `app`, as `rigor check` prints it). Inside is decided lexically under `root`, or
  # by realpath matching the corpus root — an ancestor's, or the entry's own, which makes the root itself `.` — so a
  # corpus reached through a symlink still matches. Otherwise the entry itself is never resolved. Anything outside the corpus
  # is its real absolute path.
  def corpus_relative(path, root)
    return "." if path == root
    return path.delete_prefix("#{root}/") if path.start_with?("#{root}/")

    real_root = File.realpath(root)
    ancestor = File.dirname(path)
    until ancestor == File.dirname(ancestor)
      return path.delete_prefix("#{ancestor}/") if File.exist?(ancestor) && File.realpath(ancestor) == real_root

      ancestor = File.dirname(ancestor)
    end
    return "." if File.exist?(path) && File.realpath(path) == real_root

    File.exist?(path) ? File.realpath(path) : File.expand_path(path)
  end

  def run_corpus_paths(engine_dir, corpus_dir)
    raw, status = Open3.capture2(RbConfig.ruby, File.expand_path(__FILE__), "--corpus-paths", engine_dir, corpus_dir,
                                 chdir: ROOT)
    abort("corpus configuration read for #{engine_dir} failed (#{status.inspect})") unless status.success?
    JSON.parse(raw.lines.last)
  end

  # The targets a run measures and where they came from. Pure: `corpus` is {corpus_paths}' answer, read only when no
  # `--target` is given.
  def resolve_targets(explicit, corpus)
    return { targets: explicit, source: :explicit } unless explicit.empty?

    paths = corpus.fetch("paths")
    return { targets: paths, source: corpus.fetch("config") } unless paths.empty?

    { targets: ["lib"], source: :fallback }
  end

  def describe_targets(resolved)
    targets = resolved.fetch(:targets).join(", ")
    case resolved.fetch(:source)
    when :explicit then "Measuring targets: #{targets} (--target)"
    when :fallback
      "Measuring targets: #{targets} (no --target, and the corpus configuration names no paths:; falling back to lib)"
    else "Measuring targets: #{targets} (no --target; the corpus configuration #{resolved.fetch(:source)} paths:)"
    end
  end

  # The command line as a run's options. An empty `--target` list is kept, not defaulted: {resolve_targets} decides.
  def parse_options(argv)
    options = { targets: [], require_base_rows: 0, require_files: 0, floors: [] }
    OptionParser.new do |parser|
      parser.on("--base REV") { |v| options[:base] = v }
      parser.on("--head REV") { |v| options[:head] = v }
      parser.on("--corpus REV") { |v| options[:corpus] = v }
      parser.on("--corpus-dir DIR") { |v| options[:corpus_dir] = v }
      parser.on("--target PATH") { |v| options[:targets] << v }
      parser.on("--rule RULE") { |v| options[:rule] = v }
      parser.on("--adjudication FILE") { |v| options[:adjudication] = v }
      parser.on("--require-base-rows N", Integer) { |v| options[:require_base_rows] = v }
      parser.on("--require-rows-in PATH:N") { |v| options[:floors] << EngineDiagDiff.parse_floor(v) }
      parser.on("--require-files N", Integer) { |v| options[:require_files] = v }
      parser.on("--summary PATH") { |v| options[:summary] = v }
      parser.on("--advisory") { options[:advisory] = true }
    end.parse!(argv)
    abort("--base and --head are required") unless options[:base] && options[:head]
    abort("--corpus and --corpus-dir are exclusive") if options[:corpus] && options[:corpus_dir]
    abort("--advisory takes no --adjudication") if options[:advisory] && options[:adjudication]
    options
  end

  def run(options)
    return report_unchanged(options) if options[:advisory] && same_engine?(options.fetch(:base), options.fetch(:head))

    entries = load_adjudication(options[:adjudication])
    Dir.mktmpdir("rigor-diag-diff") do |scratch|
      tmp = File.realpath(scratch)
      corpus = options[:corpus_dir] ? File.realpath(options[:corpus_dir]) : File.join(tmp, "corpus")
      EngineAllocAB.materialise(options[:corpus] || options.fetch(:head), corpus) unless options[:corpus_dir]
      base_dir = File.join(tmp, "base")
      head_dir = File.join(tmp, "head")
      EngineAllocAB.materialise(options.fetch(:base), base_dir, EngineAllocAB::ENGINE_PATHS)
      EngineAllocAB.materialise(options.fetch(:head), head_dir, EngineAllocAB::ENGINE_PATHS)
      config = options.fetch(:targets).empty? ? run_corpus_paths(head_dir, corpus) : nil
      resolved = resolve_targets(options.fetch(:targets), config)
      targets_line = describe_targets(resolved)
      puts targets_line
      targets = resolved.fetch(:targets)
      base_sha = EngineAllocAB.git("rev-parse", options.fetch(:base)).strip
      base = run_child(base_dir, corpus, targets)
      head = run_child(head_dir, corpus, targets)
      common = { base_sha: base_sha, base_rows: base.fetch("rows"), head_rows: head.fetch("rows"), rule: options[:rule],
                 require_base_rows: options.fetch(:require_base_rows), floors: options.fetch(:floors) }
      result = options[:advisory] ? advisory_report(**common) : report(entries: entries, **common)
      unreached = file_problems(base.fetch("files"), head.fetch("files"), options.fetch(:require_files))
                  .map { |problem| "\n**FAILED:** #{problem}." }.join
      puts "#{result[:full_text] || result[:text]}#{unreached}"
      puts result[:warning] if result[:warning]
      File.write(options[:summary], "#{targets_line}\n#{result[:text]}#{unreached}\n", mode: "a") if options[:summary]
      result[:ok] && unreached.empty? ? 0 : 1
    end
  end

  # Whether both arms would unpack the same engine. All of `plugins/` counts, unlike `EngineAllocAB.engine_changed?`,
  # because the corpus configuration may load any of them. A git failure reads as different, so both arms run.
  def same_engine?(base, head)
    _, status = Open3.capture2("git", "-C", ROOT, "diff", "--quiet", base, head, "--", *EngineAllocAB::ENGINE_PATHS)
    status.success?
  end

  def report_unchanged(options)
    text = "#{ADVISORY_HEADING}\n\nThe engine is unchanged between the two revisions, so nothing ran. " \
           "A gem update in `Gemfile.lock` is not compared here.\n"
    puts text
    File.write(options[:summary], text, mode: "a") if options[:summary]
    0
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.first == "--measure"
    _, engine_dir, corpus_dir, *targets = ARGV
    puts JSON.generate(EngineDiagDiff.measure(engine_dir, corpus_dir, targets))
    exit 0
  end
  if ARGV.first == "--corpus-paths"
    _, engine_dir, corpus_dir = ARGV
    puts JSON.generate(EngineDiagDiff.corpus_paths(engine_dir, corpus_dir))
    exit 0
  end

  exit EngineDiagDiff.run(EngineDiagDiff.parse_options(ARGV))
end
