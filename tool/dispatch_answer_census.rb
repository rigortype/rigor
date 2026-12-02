#!/usr/bin/env ruby
# frozen_string_literal: true

# The RBS tier's answer census, gate C of ADR-116 WD14 (#3570): every answer `RbsDispatch` gives and every side-table
# row it writes, under a base engine and a head engine, over the same corpora. A neutral slice of the WD14 chain
# changes none of them, raises no `NameError` in the tier, and reproduces every pinned mutant signature.
#
# ## Why an answer census, not the diagnostics JSON
#
# The design record (`docs/notes/20261202-v050-design-rbs-dispatch.md` § "What the corpora see", Ev5 and Ev15)
# measured it: of eleven one-line selection mutants the fixtures corpus's diagnostics see four, and a move that loses
# a constant leaves `rigor check --format json` byte-identical on `lib/rigor/inference` while 1,143 answer lines
# change and 83 `NameError`s are swallowed by the tier's three `rescue StandardError`. The census is the breadth
# check; the parity fixture (`spec/integration/fixtures/dispatch_parity/`) is the gate that sees every rule.
#
# ## Method
#
# As `tool/typing_census.rb`: each engine revision is archived whole (`lib data plugins`) and run in its own fresh
# child process (`--measure`), `rigor check --no-cache --workers 0`. The child prepends an instrument that logs, for
# the outermost call only:
#
# - `try_dispatch`, `block_param_types` and `block_signature` on `RbsDispatch`;
# - `def_declaration` and `array_conversion_free?`, wherever the engine keeps them (`RbsDispatch`, then
#   `RbsDispatch::MethodLookup` and `Inference::ArrayConversion` after slices M1 and M3), so a move keeps its rows;
# - the two side-table writers the tier feeds, `Scope#record_void_origin` and `Scope#record_optimistic_origin`.
#
# A row is `entry  path:line:column  value`, keyed by the call node; a call with no node (a `for` loop's
# `block_signature`, `def_declaration`) is keyed by its path and its ordinal among that entry's node-less rows. The path
# is the file being analysed, or the file a node's parse named; a node typed outside any file's analysis from a parse
# that named none (a project-wide pre-pass, a parsed snippet) keys under `-`. The comparison is a multiset, so such
# rows still count; only their attribution is coarse.
# Values are written field by field by {.census_dump}, never `inspect`, which prints the class paths a move changes;
# a carrier it does not know aborts the run. A `TracePoint(:raise)` counts every `NameError` raised under
# `inference/method_dispatcher/` or in the WD15 `Inference::` files ({NAME_ERROR_PATHS}), rescued or not.
#
# ## Verdict
#
# Identical when, on every corpus, the two engines log the same rows (a multiset, answers and writer rows alike),
# analyse the same positive number of files, and the head raises no `NameError`. Otherwise the run prints the first
# differing rows and exits 1.
#
# ## Self-test
#
# `--self-test` applies each mutant of `tool/dispatch_answer_census/mutants.rb` to the head engine and runs the parity
# fixture in both its configurations. The rows the mutant changes (each fixture diagnostic by its `# row:` label, and
# the number of census rows and `NameError`s) must equal its signature in `tool/dispatch_answer_census/signatures.yml`,
# recorded on the base engine with `--record-signatures`. A slice runs `--self-test` and never `--record-signatures`.
#
# Usage:
#   ruby tool/dispatch_answer_census.rb --base REV --head REV [--corpus NAME]... [--corpus-dir DIR]... [--self-test]
#   ruby tool/dispatch_answer_census.rb --head REV --self-test            # the self-test alone
#   ruby tool/dispatch_answer_census.rb --head REV --record-signatures    # base engine only; writes signatures.yml
#   ruby tool/dispatch_answer_census.rb --measure ENGINE_DIR CORPUS_DIR CENSUS_FILE CONFIG TARGET...  # internal
#
# Corpora (`--corpus`, default all three): `parity` (the fixture, both configurations), `fixtures`
# (`spec/integration/fixtures`) and `inference` (`lib/rigor/inference` under `.rigor.gates.yml`), each from the head
# revision's tree; `--corpus-dir DIR` adds a survey checkout, checked in place under its own configuration. `REV` may be
# `WORKTREE` for the head.

require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "stringio"
require "tmpdir"
require "yaml"

require_relative "engine_alloc_ab"
require_relative "dispatch_answer_census/mutants"

module DispatchAnswerCensus
  ROOT = EngineAllocAB::ROOT
  FIXTURE = "spec/integration/fixtures/dispatch_parity"
  FIXTURE_SOURCE = "lib/parity.rb"
  # The parity fixture's two configurations, by the name its signatures use.
  FIXTURE_CONFIGS = { "default" => ".rigor.yml", "bleeding_edge" => "bleeding_edge.rigor.yml" }.freeze
  SIGNATURES = File.join(__dir__, "dispatch_answer_census", "signatures.yml")
  MUTATION_ROOT = "lib/rigor/inference"
  ROW_LABEL = /# row: (\w+)/
  # Where a `NameError` counts: the tier and its WD14 modules, and the WD15 `Inference::` files.
  NAME_ERROR_PATHS = [
    %r{/lib/rigor/inference/method_dispatcher/},
    %r{/lib/rigor/inference/(?:slot_landing|slot_demand|array_conversion|block_signature)\.rb\z}
  ].freeze
  # The built-in corpora: [directory under the corpus tree, configuration or nil, targets].
  CORPORA = {
    "fixtures" => [".", nil, ["spec/integration/fixtures"]],
    "inference" => [".", EngineAllocAB::GATES_CONFIG, ["lib/rigor/inference"]]
  }.freeze
  CONFIG_NONE = "-"
  TREE_PATHS = ["spec/integration/fixtures", "lib", "sig", ".rigor.dist.yml", EngineAllocAB::GATES_CONFIG].freeze

  # The child's log. One per process.
  module Log
    @rows = []
    @nodeless = Hash.new(0)
    @depth = 0
    @path = "-"
    @unknown = Set.new
    @name_errors = Hash.new(0)
    @files = Set.new
    @sources = ObjectSpace::WeakMap.new

    class << self
      attr_reader :rows, :unknown, :name_errors, :files
      attr_accessor :path

      # Runs the block as `entry`; logs its answer only for the outermost entry on the stack.
      def entry(name, node, key = nil)
        @depth += 1
        answer = yield
        record(name, node, key, answer) if @depth == 1
        answer
      ensure
        @depth -= 1
      end

      # A writer row, logged at any depth: the tier writes from inside its own entries.
      def writer(name, node, value)
        record(name, node, nil, value)
      end

      def record(name, node, key, value)
        @rows << "#{name}\t#{location(name, node, key)}\t#{DispatchAnswerCensus.census_dump(value, @unknown)}"
      end

      def location(name, node, key)
        if node.respond_to?(:location) && node.location
          "#{path_of(node)}:#{node.location.start_line}:#{node.location.start_column}"
        else
          ordinal = (@nodeless[[name, @path]] += 1)
          "#{@path}##{ordinal}#{" #{key}" if key}"
        end
      end

      # The file a parse came from, for a node typed outside {PathInstrument}'s file (a project-wide pre-pass).
      def parsed(result, filepath)
        @sources[result.source] = relative(filepath) if filepath && result.respond_to?(:source)
        result
      end

      def relative(filepath)
        path = filepath.to_s.delete_prefix("./")
        path.start_with?("#{Dir.pwd}/") ? path.delete_prefix("#{Dir.pwd}/") : path
      end

      def path_of(node)
        source = node.location.respond_to?(:source) ? node.location.source : nil
        (source && @sources[source]) || @path
      end

      def name_error(path)
        @name_errors[path] += 1
      end
    end
  end

  # Prepended over `RbsDispatch`'s singleton class: the tier's public entries.
  module EntryInstrument
    def try_dispatch(context) = Log.entry("try_dispatch", context.call_node) { super }

    def block_param_types(context, signature: false)
      Log.entry(signature ? "block_param_types(signature)" : "block_param_types", context.call_node) { super }
    end

    def block_signature(context) = Log.entry("block_signature", context.call_node) { super }
  end

  # Prepended over whichever module defines `def_declaration`.
  module DeclarationInstrument
    def def_declaration(environment, class_name, kind, method_name, scope)
      Log.entry("def_declaration", nil, "#{class_name} #{kind} #{method_name}") { super }
    end
  end

  # Prepended over whichever module defines `array_conversion_free?`.
  module ArrayConversionInstrument
    def array_conversion_free?(class_name, scope)
      Log.entry("array_conversion_free?", nil, class_name.to_s) { super }
    end
  end

  # Prepended over `Prism`'s singleton class: which file each parse came from.
  module ParseInstrument
    def parse(source, **options) = Log.parsed(super, options[:filepath])

    def parse_file(filepath, **options) = Log.parsed(super, filepath)
  end

  # Prepended over `Rigor::Scope`: the two side tables the tier writes.
  module WriterInstrument
    def record_void_origin(node, origin)
      Log.writer("record_void_origin", node, origin)
      super
    end

    def record_optimistic_origin(node, cause)
      Log.writer("record_optimistic_origin", node, cause)
      super
    end
  end

  # Prepended over `Rigor::Analysis::Runner`: the file each row belongs to.
  module PathInstrument
    private

    def analyze_file(path, environment)
      previous = Log.path
      Log.path = path.to_s.delete_prefix("./")
      Log.files << Log.path
      super
    ensure
      Log.path = previous
    end
  end

  module_function

  # One value, field by field, with no class path: a `Rigor::Type` by its verbose description, a `Data` (a
  # `BlockSignature`, a `VoidOrigin`) by its members, an RBS method declaration by its owner and overloads. A carrier
  # it does not know is added to `unknown` and the run aborts at its end.
  def census_dump(value, unknown = Set.new)
    case value
    when nil, true, false, Integer, Symbol, String then value.inspect
    when Array then "[#{value.map { |v| census_dump(v, unknown) }.join(', ')}]"
    when Data then "{#{value.to_h.map { |k, v| "#{k}: #{census_dump(v, unknown)}" }.join(', ')}}"
    else carrier_dump(value, unknown)
    end
  end

  def carrier_dump(value, unknown)
    if defined?(Rigor::Type) && value.class.name.to_s.start_with?("Rigor::Type::") && value.respond_to?(:describe)
      "T(#{value.describe(:verbose)})"
    elsif defined?(::RBS::Definition::Method) && value.is_a?(::RBS::Definition::Method)
      "def(#{value.defined_in}: #{value.method_types.map(&:to_s).join(' | ')})"
    else
      unknown << value.class.name.to_s
      "?"
    end
  end

  # ---- the child ----

  def measure(engine_dir, corpus_dir, census_file, config, targets)
    $LOAD_PATH.unshift(File.join(engine_dir, "lib"))
    require "rigor/cli"
    require "rigor/inference/method_dispatcher"
    require "rigor/scope"
    require "rigor/analysis/runner"
    instrument
    tracer = name_error_tracer(engine_dir)
    out = StringIO.new
    err = StringIO.new
    status = Dir.chdir(corpus_dir) do
      tracer.enable { run_check(targets, config, out, err) }
    end
    document = parse(out.string)
    unless EngineAllocAB::COMPLETED_EXITS.include?(status) && document
      abort("rigor check exited #{status.inspect} under #{engine_dir}:\n#{err.string}")
    end
    EngineAllocAB.assert_engine_loads(engine_dir)
    abort("census_dump knows no carrier for #{Log.unknown.to_a.sort.join(', ')}") unless Log.unknown.empty?

    File.write(census_file, Log.rows.join("\n"))
    { "diagnostics" => diagnostic_rows(document), "census_rows" => Log.rows.size, "files" => Log.files.size,
      "name_errors" => Log.name_errors }
  end

  def instrument
    dispatch = Rigor::Inference::MethodDispatcher::RbsDispatch
    dispatch.singleton_class.prepend(EntryInstrument)
    owner_of(:def_declaration, dispatch, "MethodLookup").each { |owner| owner.prepend(DeclarationInstrument) }
    owner_of(:array_conversion_free?, dispatch, nil).each { |owner| owner.prepend(ArrayConversionInstrument) }
    Rigor::Scope.prepend(WriterInstrument)
    Rigor::Analysis::Runner.prepend(PathInstrument)
    Prism.singleton_class.prepend(ParseInstrument)
  end

  # The singleton classes that define `name`: the tier, its nested `nested` module after a move, and
  # `Inference::ArrayConversion` for `array_conversion_free?`. Every definer is instrumented; the depth guard keeps a
  # delegator from logging twice.
  def owner_of(name, dispatch, nested)
    candidates = [dispatch]
    candidates << dispatch.const_get(nested, false) if nested && dispatch.const_defined?(nested, false)
    candidates << Rigor::Inference::ArrayConversion if defined?(Rigor::Inference::ArrayConversion)
    owners = candidates.map(&:singleton_class).select { |klass| klass.method_defined?(name, false) }
    abort("no engine module defines #{name}") if owners.empty?
    owners
  end

  def name_error_tracer(engine_dir)
    prefix = File.join(File.realpath(engine_dir), "")
    TracePoint.new(:raise) do |tp|
      next unless tp.raised_exception.is_a?(NameError)

      path = File.expand_path(tp.path.to_s)
      next unless path.start_with?(prefix) || path.start_with?(engine_dir)
      next unless NAME_ERROR_PATHS.any? { |pattern| pattern.match?(path) }

      Log.name_error("#{path.sub(%r{\A.*/lib/rigor/}, 'lib/rigor/')}:#{tp.lineno} #{tp.raised_exception.class}")
    end
  end

  def run_check(targets, config, out, err)
    args = ["check", "--no-cache", "--no-stats", "--workers", "0", "--format", "json"]
    args += ["--config", config] unless config.nil? || config == CONFIG_NONE
    Rigor::CLI.new([*args, *targets], out: out, err: err).run
  rescue SystemExit => e
    e.status
  end

  def parse(json)
    JSON.parse(json)
  rescue StandardError
    nil
  end

  def diagnostic_rows(document)
    document.fetch("diagnostics").map do |row|
      [row["path"].to_s.delete_prefix("./"), row["line"], row["column"], row["rule"], row["message"]]
    end
  end

  # ---- I9: `TypingState.slots` per load path ----

  # The five ways Rigor is loaded, as the Ruby a fresh process runs before printing the slot names; `%<project>s` is
  # the project a check run checks.
  LOAD_PATHS = {
    "rigor" => 'require "rigor"',
    "check" => <<~RUBY,
      require "rigor/cli"
      require "stringio"
      Dir.chdir(%<project>p) do
        Rigor::CLI.new(%%w[check --no-cache --no-stats --workers 0 --format json], out: StringIO.new, err: StringIO.new).run
      rescue SystemExit
        nil
      end
    RUBY
    "file" => 'require "rigor/inference/method_dispatcher/rbs_dispatch"',
    "language_server" => 'require "rigor/language_server"',
    "plugin" => 'require "rigor/plugin"'
  }.freeze

  # The slot names, in declaration order, of a fresh process that loads `lib` by `load_path`.
  def slot_names(lib, load_path, project)
    script = "#{format(LOAD_PATHS.fetch(load_path), project: project)}\nrequire \"json\"\n" \
             "require \"rigor/typing_state\"\nputs JSON.generate(Rigor::TypingState.slots.map { |slot| slot.name.to_s })"
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)
    raise "load path #{load_path} under #{lib} failed (#{status.inspect}):\n#{err}" unless status.success?

    JSON.parse(out.lines.last)
  end

  # Gate N's I9 check: each load path declares the same slots in the same order under both engines.
  def load_path_problems(base_dir, head_dir, project)
    LOAD_PATHS.keys.filter_map do |path|
      base = slot_names(File.join(base_dir, "lib"), path, project)
      head = slot_names(File.join(head_dir, "lib"), path, project)
      warn "  load path #{path}: #{base.size} slots at base, #{head.size} at head"
      "load path #{path}: TypingState.slots differ (base #{base.size}, head #{head.size}; first difference at " \
        "#{base.zip(head).index { |a, b| a != b }})" unless base == head
    end
  end

  # ---- the parent ----

  # One child run; `{ "diagnostics", "census_rows", "files", "name_errors", "census" }` with the census lines read back.
  def run_child(engine_dir, corpus_dir, config, targets, scratch)
    census_file = File.join(scratch, "census-#{Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)}.tsv")
    command = [RbConfig.ruby, File.expand_path(__FILE__), "--measure", engine_dir, corpus_dir, census_file,
               config || CONFIG_NONE, *targets]
    raw, stderr, status = Open3.capture3(*command, chdir: ROOT)
    abort("engine run for #{engine_dir} over #{corpus_dir} failed (#{status.inspect}):\n#{stderr}") unless status.success?
    result = JSON.parse(raw.lines.last)
    result["census"] = File.read(census_file).split("\n")
    File.delete(census_file)
    result
  end

  # The rows only one side has, multiset-exact: `{ added:, removed: }`.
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

  # `[path, line, column, rule, message]` rows of the fixture keyed by `config:label:rule:ordinal` (the ordinal by
  # column among the line's rows of one rule) => message. `labels` maps a fixture line to its `# row:` label; a row on
  # an unlabelled line keys by its line number, so the fixture spec can refuse it.
  def fixture_keys(config, rows, labels)
    rows.group_by do |_path, line, _column, rule, _message|
      [line, rule]
    end.each_with_object({}) do |((line, rule), group), keys|
      group.sort_by { |row| row[2] }.each_with_index do |row, index|
        keys["#{config}:#{labels.fetch(line, "line#{line}")}:#{rule}:#{index}"] = message_of(row[4])
      end
    end
  end

  def message_of(message) = message.to_s.delete_prefix("dump_type: ")

  # Line => label, from the fixture's source.
  def fixture_labels(fixture_dir)
    File.readlines(File.join(fixture_dir, FIXTURE_SOURCE)).each_with_index.filter_map do |line, index|
      match = ROW_LABEL.match(line)
      [index + 1, match[1]] if match
    end.to_h
  end

  # What a mutant changed against the unmutated engine: `{ "rows" => { key => [before, after] }, "census_rows" =>
  # changed census lines, "name_errors" => count }`. Pure, so the spec drives it.
  def signature(clean, mutant)
    keys = (clean[:keys].keys | mutant[:keys].keys).sort
    rows = keys.filter_map do |key|
      before = clean[:keys][key]
      after = mutant[:keys][key]
      [key, [before, after]] unless before == after
    end.to_h
    census = diff(clean[:census], mutant[:census])
    { "rows" => rows, "census_rows" => census[:added].size + census[:removed].size,
      "name_errors" => mutant[:name_errors] }
  end

  # `text` with `mutant` applied, or raises with why its anchor does not hold. `files` maps a path to its text.
  def apply_mutant(mutant, files)
    hits = mutant.fetch(:find).flat_map do |pattern, replacement, count|
      files.filter_map do |path, text|
        found = text.scan(pattern).size
        [path, pattern, replacement, count || 1, found] if found.positive?
      end
    end
    unless hits.size == 1 && hits.first[4] == hits.first[3]
      found = hits.map { |path, _, _, count, n| "#{path} (#{n} of #{count})" }
      raise ArgumentError, "mutant #{mutant[:id]}: anchor must match in exactly one file, the stated number of times; " \
                           "found #{found.empty? ? 'nothing' : found.join(', ')}"
    end

    path, pattern, replacement = hits.first
    mutated = files.fetch(path).gsub(pattern, replacement)
    raise ArgumentError, "mutant #{mutant[:id]}: the edit changes nothing" if mutated == files.fetch(path)

    [path, mutated]
  end

  def mutation_files(engine_dir)
    Dir.glob("#{MUTATION_ROOT}/**/*.rb", base: engine_dir).sort.to_h do |path|
      [path, File.read(File.join(engine_dir, path))]
    end
  end

  # The parity fixture under one engine, both configurations: `{ keys:, census:, name_errors: }`.
  def fixture_run(engine_dir, fixture_dir, scratch)
    labels = fixture_labels(fixture_dir)
    keys = {}
    census = []
    name_errors = 0
    FIXTURE_CONFIGS.each do |name, config|
      result = run_child(engine_dir, fixture_dir, config, [], scratch)
      keys.merge!(fixture_keys(name, result["diagnostics"], labels))
      census.concat(result["census"].map { |line| "#{name}\t#{line}" })
      name_errors += result["name_errors"].values.sum
    end
    { keys: keys, census: census, name_errors: name_errors }
  end

  # Each mutant's signature on `engine_dir`.
  def signatures(engine_dir, fixture_dir, scratch)
    clean = fixture_run(engine_dir, fixture_dir, scratch)
    files = mutation_files(engine_dir)
    MUTANTS.to_h do |mutant|
      path, mutated = apply_mutant(mutant, files)
      mutant_dir = File.join(scratch, "mutant-#{mutant[:id]}")
      FileUtils.cp_r(engine_dir, mutant_dir)
      File.write(File.join(mutant_dir, path), mutated)
      result = signature(clean, fixture_run(mutant_dir, fixture_dir, scratch))
      FileUtils.rm_rf(mutant_dir)
      warn "  #{mutant[:id]}: #{result['rows'].size} fixture rows, #{result['census_rows']} census rows, " \
           "#{result['name_errors']} NameErrors"
      [mutant[:id], result]
    end
  end

  def load_signatures
    YAML.safe_load_file(SIGNATURES).fetch("signatures")
  end

  # The self-test's verdict lines: one per mutant whose signature on the head differs from the pinned one.
  def compare_signatures(pinned, observed)
    (pinned.keys | observed.keys).filter_map do |id|
      next if pinned[id] == observed[id]

      "mutant #{id}: pinned #{pinned[id].inspect}\n  observed #{observed[id].inspect}"
    end
  end

  def compare_corpus(name, base, head)
    problems = []
    census = diff(base["census"], head["census"])
    unless census[:added].empty? && census[:removed].empty?
      problems << "#{name}: census differs (#{census[:removed].size} rows only at base, #{census[:added].size} only " \
                  "at head)"
      census[:removed].first(5).each { |row| problems << "  - #{row}" }
      census[:added].first(5).each { |row| problems << "  + #{row}" }
    end
    unless base["files"].positive? && base["files"] == head["files"]
      problems << "#{name}: files analysed differ or are zero (base #{base['files']}, head #{head['files']})"
    end
    head["name_errors"].each { |site, count| problems << "#{name}: head NameError x#{count} at #{site}" }
    problems
  end

  # `[[name, corpus_dir, config, targets]]` for the requested corpora, the corpus tree materialised at `tree`.
  def corpus_runs(options, tree)
    runs = []
    if options[:corpora].include?("parity")
      FIXTURE_CONFIGS.each { |name, config| runs << ["parity/#{name}", File.join(tree, FIXTURE), config, []] }
    end
    CORPORA.each do |name, (dir, config, targets)|
      next unless options[:corpora].include?(name)

      config = nil unless config && File.file?(File.join(tree, config))
      runs << [name, File.join(tree, dir), config, targets]
    end
    options[:corpus_dirs].each { |dir| runs << [File.basename(dir), File.realpath(dir), nil, []] }
    runs
  end

  def run(options)
    Dir.mktmpdir("rigor-dispatch-census") do |scratch_dir|
      scratch = File.realpath(scratch_dir)
      head_dir = File.join(scratch, "head")
      EngineAllocAB.materialise(options.fetch(:head), head_dir, EngineAllocAB::ENGINE_PATHS)
      tree = File.join(scratch, "tree")
      materialise_tree(options.fetch(:head), tree)
      return record(head_dir, File.join(tree, FIXTURE), scratch, options) if options[:record]

      problems = []
      problems.concat(census_problems(options, head_dir, tree, scratch)) if options[:base]
      problems.concat(load_path_problems(File.join(scratch, "base"), head_dir, File.join(tree, FIXTURE))) if
        options[:base] && options[:load_paths]
      problems.concat(self_test_problems(head_dir, File.join(tree, FIXTURE), scratch)) if options[:self_test]
      puts(problems.empty? ? verdict(options) : problems)
      problems.empty? ? 0 : 1
    end
  end

  def verdict(options)
    passed = []
    passed << "census identical" if options[:base]
    passed << "TypingState.slots identical per load path" if options[:base] && options[:load_paths]
    passed << "all #{MUTANTS.size} pinned signatures reproduced" if options[:self_test]
    "dispatch answer census: #{passed.join('; ')}"
  end

  # The corpus tree: what the built-in corpora read, at `rev` (or the working tree's copy, nested paths kept).
  def materialise_tree(rev, tree)
    paths = TREE_PATHS.select { |path| File.exist?(File.join(ROOT, path)) }
    return EngineAllocAB.materialise(rev, tree, paths) unless rev == EngineAllocAB::WORKTREE

    paths.each do |path|
      FileUtils.mkdir_p(File.dirname(File.join(tree, path)))
      FileUtils.cp_r(File.join(ROOT, path), File.join(tree, path))
    end
  end

  def census_problems(options, head_dir, tree, scratch)
    base_dir = File.join(scratch, "base")
    EngineAllocAB.materialise(options.fetch(:base), base_dir, EngineAllocAB::ENGINE_PATHS)
    corpus_runs(options, tree).flat_map do |name, dir, config, targets|
      base = run_child(base_dir, dir, config, targets, scratch)
      head = run_child(head_dir, dir, config, targets, scratch)
      warn "  #{name}: #{base['census_rows']} census rows at base, #{head['census_rows']} at head; " \
           "#{base['files']} files; NameErrors base #{base['name_errors'].values.sum}, head " \
           "#{head['name_errors'].values.sum}"
      compare_corpus(name, base, head)
    end
  end

  def self_test_problems(head_dir, fixture_dir, scratch)
    compare_signatures(load_signatures, signatures(head_dir, fixture_dir, scratch))
  end

  # The revision a recording names: a commit, or the working tree on top of its `HEAD`.
  def recorded_on(rev)
    return EngineAllocAB.git("rev-parse", rev).strip unless rev == EngineAllocAB::WORKTREE

    "#{EngineAllocAB.git('rev-parse', 'HEAD').strip} (working tree)"
  end

  def record(head_dir, fixture_dir, scratch, options)
    observed = signatures(head_dir, fixture_dir, scratch)
    document = { "recorded_on" => recorded_on(options.fetch(:head)),
                 "signatures" => observed }
    File.write(SIGNATURES, "# Pinned by `tool/dispatch_answer_census.rb --record-signatures` on the base engine (#3570).\n" \
                           "# A slice never edits this file; see tool/dispatch_answer_census/mutants.rb.\n" \
                           "#{YAML.dump(document).delete_prefix("---\n")}")
    puts "recorded #{observed.size} signatures"
    0
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.first == "--measure"
    _, engine_dir, corpus_dir, census_file, config, *targets = ARGV
    puts JSON.generate(DispatchAnswerCensus.measure(engine_dir, corpus_dir, census_file, config, targets))
    exit 0
  end

  options = { corpora: [], corpus_dirs: [] }
  OptionParser.new do |parser|
    parser.on("--base REV") { |v| options[:base] = v }
    parser.on("--head REV") { |v| options[:head] = v }
    parser.on("--corpus NAME", %w[parity fixtures inference]) { |v| options[:corpora] << v }
    parser.on("--corpus-dir DIR") { |v| options[:corpus_dirs] << v }
    parser.on("--self-test") { options[:self_test] = true }
    parser.on("--load-paths") { options[:load_paths] = true }
    parser.on("--record-signatures") { options[:record] = true }
  end.parse!
  abort("--head is required") unless options[:head]
  abort("--base, --self-test or --record-signatures is required") unless options[:base] || options[:self_test] ||
                                                                         options[:record]
  options[:corpora] = %w[parity fixtures inference] if options[:corpora].empty? && options[:corpus_dirs].empty?
  exit DispatchAnswerCensus.run(options)
end
