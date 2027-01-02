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
# analyse the same positive number of files, both log at least one row (and, on the parity fixture, at least one row
# for every entry in {ENTRIES}), log the same set of entries, and the head raises no `NameError`. Otherwise the run
# prints the first differing rows and exits 1.
#
# ## Coverage: what "identical" rests on, enforced
#
# Under `--self-test`, `--coverage` or `--coverage-target`, the head engine's runs record line and branch coverage of
# `rbs_dispatch.rb`, every file under `rbs_dispatch/`, `array_conversion.rb` and `block_signature.rb`
# ({DEFAULT_COVERAGE_GLOBS}) and of each `--coverage-target PATH`, and the run prints the executable lines and branch
# arms no corpus reached: code no corpus runs cannot differ between the engines, so "identical" says nothing about it.
#
# The rule is enforced when the run asks for it (`--self-test` or `--coverage-target`) and its head covered every
# built-in corpus (`--base`, with `parity`, `fixtures` and `inference`, the default): the run fails (a problem line, exit
# 1) on every unreached line OR branch arm of a target that no entry of `tool/dispatch_answer_census/coverage_allow.yml`
# names, and on every entry that names nothing unreached. With fewer corpora (`--self-test` alone, or `--corpus parity`)
# the same lines print as advisory and the run says the rule was not enforced. An entry is anchored by method,
# expression or pattern, never by line number, and carries its reason (the file's header). A move slice into a file
# the defaults do not hold passes `--coverage-target` for it; where its moved code has an unreached arm, it adds
# parity rows until the arm runs, or an allow-list entry with the reason no fixture can reach it.
#
# ## Self-test
#
# `--self-test` applies each mutant of `tool/dispatch_answer_census/mutants.rb` to the head engine and runs the parity
# fixture in both its configurations. What the mutant changes (each fixture row by its `# row:` label: a dump by its
# type, any other diagnostic by its rule's presence; the census keys whose set of answers changed; the distinct
# `NameError` sites) must equal its signature in `tool/dispatch_answer_census/signatures.yml`, recorded on the base
# engine with `--record-signatures`. A WD14 slice runs `--self-test` and never `--record-signatures`; a slice that
# re-anchors a mutant runs `--self-test` in the same pull request. The self-test is not in CI (it runs about fifty
# engines); `spec/tool/dispatch_answer_census_spec.rb` checks in CI only that every anchor still matches.
#
# Re-recording. The signatures were recorded on `master`'s engine by #3590. After it, a change that is not a WD14 slice
# and moves a signature (a behaviour fix that changes a fixture row's answer) re-records with `--record-signatures` on
# its own base, in its own pull request, with the self-test's mismatch output and the reason for each moved row in the
# PR body, for the coordinator to review.
#
# Usage:
#   ruby tool/dispatch_answer_census.rb --base REV --head REV [--corpus NAME]... [--corpus-dir DIR]... [--load-paths]
#                                       [--self-test] [--coverage] [--coverage-target PATH]...
#   ruby tool/dispatch_answer_census.rb --base REV --head REV --classify [--adjudications FILE] ...  # ADR-140 slices
#   ruby tool/dispatch_answer_census.rb --head REV --self-test            # the self-test alone; coverage advisory
#   ruby tool/dispatch_answer_census.rb --head REV --record-signatures    # base engine only; writes signatures.yml
#   ruby tool/dispatch_answer_census.rb --measure ENGINE_DIR CORPUS_DIR CENSUS_FILE CONFIG TARGET...  # internal
#
# ## Classify: the gate of a slice that changes answers (ADR-140)
#
# A WD14 slice must leave the census identical; an ADR-140 slice (S2-S7, #3790) changes answers on purpose. With
# `--classify` the children also log each answer's site and cell, a census difference is not a problem, and each
# changed site is printed in one class (FIX, LOSS, SHIFT, GAIN) and one receiver/argument cell, with per-cell counts,
# the multi-overload `try_dispatch` LOSS rate, and the unadjudicated SHIFT and GAIN count of the `core` cells, so
# ADR-140's two census falsifiers read off the summary. The run still fails on files, entries and `NameError`s, and
# also on a stale adjudication, on a precise cell's rate above the limit, and on a row with no site that resolves to a
# core multi-overload method. Sites, cells, classes, adjudications and the rate are defined in
# `tool/dispatch_answer_census/classify.rb`.
#
# Corpora (`--corpus`, default all three): `parity` (the fixture, both configurations), `fixtures`
# (`spec/integration/fixtures`) and `inference` (`lib/rigor/inference` under `.rigor.gates.yml`), each from the head
# revision's tree; `--corpus-dir DIR` adds a survey checkout, checked in place under its own configuration. `REV` may be
# `WORKTREE` for the head.

require "fileutils"
require "json"
require "open3"
require "prism"
require "optparse"
require "rbconfig"
require "stringio"
require "tmpdir"
require "yaml"

require_relative "engine_alloc_ab"
require_relative "dispatch_answer_census/mutants"
require_relative "dispatch_answer_census/classify"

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
  # Every entry the instrument logs; the parity fixture reaches each of them.
  ENTRIES = %w[try_dispatch block_param_types block_signature declared_singleton_return def_declaration
               array_conversion_free? record_void_origin record_optimistic_origin].freeze
  # Set in a `--measure` child's environment to the comma-separated files whose coverage it reports.
  COVERAGE_ENV = "RIGOR_DISPATCH_CENSUS_COVERAGE"
  # The files the coverage rule reads with no `--coverage-target`: the tier, every module under `rbs_dispatch/`, and
  # the WD14 `Inference::` files the chain moved code into. Globbed in the head engine ({.default_coverage_targets}),
  # so a slice that adds a module there is covered, and the allow-list is checked against every file its entries
  # were written for.
  DEFAULT_COVERAGE_GLOBS = %w[
    lib/rigor/inference/method_dispatcher/rbs_dispatch.rb
    lib/rigor/inference/method_dispatcher/rbs_dispatch/*.rb
    lib/rigor/inference/{array_conversion,block_signature}.rb
  ].freeze
  COVERAGE_ALLOW = File.join(__dir__, "dispatch_answer_census", "coverage_allow.yml")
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
    @classified = []
    @outer = []

    class << self
      attr_reader :rows, :unknown, :name_errors, :files, :classified
      attr_accessor :path

      # Runs the block as `entry`; logs its answer only for the outermost entry on the stack, and under `--classify`
      # the cell of its call `context`.
      def entry(name, node, key = nil, context = nil)
        @depth += 1
        answer = yield
        record(name, node, key, answer, context) if @depth == 1
        answer
      ensure
        @depth -= 1
      end

      # A writer row, logged at any depth: the tier writes from inside its own entries.
      def writer(name, node, value)
        record(name, node, nil, value)
      end

      # Rows logged per entry name.
      def entries = @rows.each_with_object(Hash.new(0)) { |row, counts| counts[row[0, row.index("\t")]] += 1 }

      # Rows are tab-separated and the census file joins them on newlines, so a description carrying a raw
      # newline or tab (issue #3995: a multi-line string literal's type description, as in the marcel survey
      # target) would split one row into two and crash `--classify`'s read-back. Escape both where the rows
      # are built; every reader compares the escaped form on both sides, so nothing else changes.
      def record(name, node, key, value, context = nil)
        location = location(name, node, key)
        dump = DispatchAnswerCensus.census_dump(value, @unknown).gsub("\n", "\\n").gsub("\t", "\\t")
        @rows << "#{name}\t#{location}\t#{dump}"
        classify_row(name, location, dump, context) if ENV.key?(Classify::ENV_KEY)
      end

      # `--classify`'s rows: one per cell of the context; a node-less context reads the location of the node the
      # engine dispatches it for ({.outer}), and with none is cell `unanchored/` and its reading.
      def classify_row(name, location, dump, context)
        return @classified << "#{name}\t#{location}\t-\tnone\t#{dump}" if context.nil?

        node = context.call_node || @outer.last
        cells = Classify.cells_of(context)
        if node.nil?
          site = "#{name}\t#{@path}#unanchored\t#{context.method_name}"
          cells = cells.map { |cell| "unanchored/#{cell}" }
        elsif node.is_a?(String)
          site = "#{name}\t#{@path}##{node}\t#{context.method_name}"
        else
          site = "#{name}\t#{path_of(node)}:#{node.location.start_line}:#{node.location.start_column}\t" \
                 "#{context.method_name}"
        end
        cells.each { |cell| @classified << "#{site}\t#{cell}\t#{dump}" }
      end

      # Runs the block with `anchor` as the site a node-less dispatch inside it is logged at: a node with a
      # location, or a label (a pre-pass's class and ivar). Anything else anchors nothing.
      def outer(anchor)
        pushed = anchor.is_a?(String) || (anchor.respond_to?(:location) && anchor.location)
        @outer.push(anchor) if pushed
        yield
      ensure
        @outer.pop if pushed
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
    def try_dispatch(context) = Log.entry("try_dispatch", context.call_node, nil, context) { super }

    def block_param_types(context, signature: false)
      Log.entry(signature ? "block_param_types(signature)" : "block_param_types", context.call_node, nil, context) do
        super
      end
    end

    def block_signature(context) = Log.entry("block_signature", context.call_node, nil, context) { super }

    def declared_singleton_return(context, method_definition, class_name)
      Log.entry("declared_singleton_return", context.call_node, nil, context) { super }
    end
  end

  # Prepended over `UserClassFallback`'s singleton class: the call its node-less RBS re-dispatch stands for.
  module FallbackInstrument
    def try_dispatch(context) = Log.outer(context.call_node) { super }
  end

  # Under `--classify`, prepended over `ExpressionTyper` and `StatementEvaluator`: the node being typed, innermost
  # last, so a dispatch the engine makes with no call node is anchored at the node it was typing. An operator write
  # (`x += y`, `@a *= y`, `h[k] += y`) dispatches its operator so, as do `map(&:sym)`'s per-element call,
  # `inject(:+)`'s fold and a pattern's `deconstruct`.
  module TypingInstrument
    def type_of(node) = Log.outer(node) { super }
  end

  module EvaluateInstrument
    def evaluate(node) = Log.outer(node) { super }
  end

  # Under `--classify`, prepended over `ScopeIndexer::ClassIvarIndex`'s singleton class: the class-wide ivar pre-pass
  # dispatches each held `@x op= v` write with no node and outside any typing, so it is anchored at its class and ivar.
  module IvarSeedInstrument
    private

    def merge_ivar_operator_writes!(accumulator, operator_writes)
      operator_writes.each do |class_name, ivars|
        ivars.each do |ivar_name, writes|
          Log.outer("ivar-seed #{class_name} #{ivar_name}") do
            super(accumulator, { class_name => { ivar_name => writes } })
          end
        end
      end
    end
  end

  # Prepended over whichever module defines `def_declaration`.
  module DeclarationInstrument
    def def_declaration(environment, class_name, kind, method_name, scope)
      Log.entry("def_declaration", nil, "#{class_name} #{kind} #{method_name}") { super }
    end
  end

  # Prepended over whichever module defines `array_conversion_free?`.
  module ArrayConversionInstrument
    def array_conversion_free?(class_name, scope, **)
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
      Log.path = Log.relative(path)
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
    coverage_targets = ENV.fetch(COVERAGE_ENV, nil)&.split(",")
    if coverage_targets
      require "coverage"
      Coverage.start(lines: true, branches: true)
    end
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
    result = { "diagnostics" => diagnostic_rows(document, File.realpath(corpus_dir)), "census_rows" => Log.rows.size,
               "files" => Log.files.size, "name_errors" => Log.name_errors, "entries" => Log.entries }
    result["coverage"] = coverage_of(Coverage.result, coverage_targets) if coverage_targets
    File.write("#{census_file}.classified", Log.classified.join("\n")) if ENV.key?(Classify::ENV_KEY)
    result
  end

  # `{ path => { "lines" => [count or nil], "branches" => { arm => count } } }` for each target (a path relative to
  # the engine), from `Coverage.result`. An arm is `line:type/arm@line:column`.
  def coverage_of(raw, targets)
    targets.to_h do |target|
      _, entry = raw.find { |path, _| path.end_with?("/#{target}") }
      next [target, nil] if entry.nil?

      branches = {}
      (entry[:branches] || {}).each do |(type, _, line, *), arms|
        arms.each do |(arm, _, arm_line, arm_column, *), count|
          branches["#{line}:#{type}/#{arm}@#{arm_line}:#{arm_column}"] = count
        end
      end
      [target, { "lines" => entry[:lines], "branches" => branches }]
    end
  end

  def instrument
    dispatch = Rigor::Inference::MethodDispatcher::RbsDispatch
    dispatch.singleton_class.prepend(EntryInstrument)
    owner_of(:def_declaration, dispatch, "MethodLookup").each { |owner| owner.prepend(DeclarationInstrument) }
    owner_of(:array_conversion_free?, dispatch, nil).each { |owner| owner.prepend(ArrayConversionInstrument) }
    Rigor::Inference::MethodDispatcher::UserClassFallback.singleton_class.prepend(FallbackInstrument)
    Rigor::Scope.prepend(WriterInstrument)
    Rigor::Analysis::Runner.prepend(PathInstrument)
    Prism.singleton_class.prepend(ParseInstrument)
    instrument_anchors if ENV.key?(Classify::ENV_KEY)
  end

  # The engine methods {TypingInstrument}, {EvaluateInstrument} and {IvarSeedInstrument} wrap; a run whose engine lost
  # one aborts, for the dispatches under it would read as unanchored.
  def instrument_anchors
    inference = Rigor::Inference
    index = inference::ScopeIndexer::ClassIvarIndex.singleton_class
    missing = []
    missing << "ExpressionTyper#type_of" unless inference::ExpressionTyper.method_defined?(:type_of)
    missing << "StatementEvaluator#evaluate" unless inference::StatementEvaluator.method_defined?(:evaluate)
    unless index.private_method_defined?(:merge_ivar_operator_writes!)
      missing << "ClassIvarIndex.merge_ivar_operator_writes!"
    end
    abort("no engine method #{missing.join(', ')} to anchor node-less dispatches at") unless missing.empty?
    inference::ExpressionTyper.prepend(TypingInstrument)
    inference::StatementEvaluator.prepend(EvaluateInstrument)
    index.prepend(IvarSeedInstrument)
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

  # A row's path is made relative to the corpus: a configuration with `pre_eval:` makes `rigor check` print absolute
  # paths.
  def diagnostic_rows(document, corpus_dir)
    document.fetch("diagnostics").map do |row|
      path = row["path"].to_s.delete_prefix("./").delete_prefix("#{corpus_dir}/")
      [path, row["line"], row["column"], row["rule"], row["message"]]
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
  def run_child(engine_dir, corpus_dir, config, targets, scratch, coverage: nil, cells: false)
    census_file = File.join(scratch, "census-#{Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)}.tsv")
    command = [RbConfig.ruby, File.expand_path(__FILE__), "--measure", engine_dir, corpus_dir, census_file,
               config || CONFIG_NONE, *targets]
    env = Classify.child_env(coverage&.targets, cells)
    raw, stderr, status = Open3.capture3(env, *command, chdir: ROOT)
    abort("engine run for #{engine_dir} over #{corpus_dir} failed (#{status.inspect}):\n#{stderr}") unless status.success?
    result = JSON.parse(raw.lines.last)
    result["census"] = File.read(census_file).split("\n")
    File.delete(census_file)
    if cells
      result["classified"] = File.read("#{census_file}.classified").split("\n")
      File.delete("#{census_file}.classified")
    end
    coverage&.add(result["coverage"])
    result
  end

  # What the head engine's runs covered of the target files, summed over every run that reported it.
  class CoverageTally
    attr_reader :targets

    def initialize(targets)
      @targets = targets
      @tally = {}
    end

    def add(report)
      report&.each do |target, entry|
        next if entry.nil?

        into = (@tally[target] ||= { "lines" => entry["lines"].map { |count| count && 0 }, "branches" => Hash.new(0) })
        entry["lines"].each_with_index { |count, index| into["lines"][index] += count if count }
        entry["branches"].each { |arm, count| into["branches"][arm] += count }
      end
    end

    # `{ target => [[line, item], ...] }`: each unreached line (`item` "line") and branch arm (`item` the arm key), with
    # the source line it sits on.
    def unreached
      @targets.to_h do |target|
        entry = @tally[target]
        next [target, nil] if entry.nil?

        lines = entry["lines"]
        items = lines.each_index.select { |index| lines[index]&.zero? }.map { |index| [index + 1, "line"] }
        entry["branches"].each { |arm, count| items << [arm[/@(\d+):/, 1].to_i, arm] if count.zero? }
        [target, items.sort_by { |line, item| [line, item] }]
      end
    end

    # One line per target: the executable lines and branch arms no run reached.
    def report
      @targets.map do |target|
        entry = @tally[target]
        next "coverage #{target}: not loaded by any run" if entry.nil?

        lines = entry["lines"]
        missed = lines.each_index.select { |index| lines[index]&.zero? }.map { |index| index + 1 }
        executable = lines.count { |count| !count.nil? }
        arms = entry["branches"].select { |_, count| count.zero? }.keys
        "coverage #{target}: #{missed.size} of #{executable} lines and #{arms.size} of " \
          "#{entry['branches'].size} branch arms never ran\n  lines: #{DispatchAnswerCensus.ranges(missed)}\n" \
          "  arms: #{arms.sort_by { |arm| arm.to_i }.join(' ')}"
      end
    end
  end

  # The coverage rule, enforced: every unreached line and branch arm of a target must match an allow-list entry, and
  # (when `stale` is true, the run having covered every built-in corpus) every entry must match something. An entry
  # names a `method` (the innermost `def` holding the line), an `expression` (a substring of the source line) or a
  # `pattern` (a regexp over it), and may add `file` and `rescue: true` (the line is in the method's `rescue` clause);
  # one that names none of the first three is refused, so the list holds no blanket allow.
  def coverage_problems(tally, allow, engine_dir, stale: false)
    problems = []
    used = Array.new(allow.size, false)
    tally.unreached.each do |target, items|
      next problems << "coverage #{target}: not loaded by any run" if items.nil?

      source = File.readlines(File.join(engine_dir, target))
      shape = SourceShape.new(source.join)
      items.each do |line, item|
        hits = allow.each_index.select { |index| allow_matches?(allow[index], target, line, source, shape) }
        hits.each { |index| used[index] = true }
        next unless hits.empty?

        problems << "coverage #{target}:#{line} #{item == 'line' ? 'line' : "arm #{item}"} never ran and no " \
                    "allow-list entry names it (in #{shape.method_at(line) || 'no method'}): #{source[line - 1].strip}"
      end
    end
    if stale
      allow.each_with_index do |entry, index|
        problems << "coverage allow-list entry matches nothing unreached: #{entry.inspect}" unless used[index]
      end
    end
    problems
  end

  def allow_matches?(entry, target, line, source, shape)
    return false if entry["file"] && entry["file"] != target
    return false if entry["method"] && shape.method_at(line) != entry["method"]
    return false if entry["expression"] && !source[line - 1].to_s.include?(entry["expression"])
    return false if entry["pattern"] && !Regexp.new(entry["pattern"]).match?(source[line - 1].to_s)
    return false if entry["rescue"] && !shape.in_rescue?(line)

    true
  end

  # The allow-list, validated: each entry names a reason and at least one of `method`, `expression`, `pattern`.
  def load_allow(path = COVERAGE_ALLOW)
    entries = YAML.safe_load_file(path) || []
    entries.each do |entry|
      raise ArgumentError, "coverage allow-list entry without a reason: #{entry.inspect}" if entry["reason"].to_s.strip.empty?
      next if entry.values_at("method", "expression", "pattern").any?

      raise ArgumentError, "coverage allow-list entry names no method, expression or pattern: #{entry.inspect}"
    end
    entries
  end

  # Where each line of a source file sits: its innermost `def`, and whether it is in a `rescue` clause.
  class SourceShape
    def initialize(text)
      @defs = []
      @rescues = []
      walk(Prism.parse(text).value)
    end

    def method_at(line)
      @defs.select { |_, first, last| first <= line && line <= last }.min_by { |_, first, last| last - first }&.first&.to_s
    end

    def in_rescue?(line) = @rescues.any? { |first, last| first <= line && line <= last }

    private

    def walk(node)
      case node
      when Prism::DefNode then @defs << [node.name, node.location.start_line, node.location.end_line]
      when Prism::RescueNode then @rescues << [node.location.start_line, node.location.end_line]
      end
      node.compact_child_nodes.each { |child| walk(child) }
    end
  end

  # `[1, 2, 3, 7]` as `1-3, 7`.
  def ranges(numbers)
    numbers.slice_when { |a, b| b != a + 1 }.map { |run| run.size == 1 ? run.first.to_s : "#{run.first}-#{run.last}" }
           .join(", ")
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
    rows = rows.select { |path, *| path.to_s.delete_prefix("./") == FIXTURE_SOURCE }
    rows.group_by do |_path, line, _column, rule, _message|
      [line, rule]
    end.each_with_object({}) do |((line, rule), group), keys|
      group.sort_by { |row| row[2] }.each_with_index do |row, index|
        keys["#{config}:#{labels.fetch(line, "line#{line}")}:#{rule}:#{index}"] = rule == "dump.type" ? message_of(row[4]) : "present"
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
  # census keys whose answers changed, "name_errors" => raise sites }`. Pure, so the spec drives it.
  #
  # Kept to what a neutral slice holds still and an unrelated change to `master` rarely moves: a `dump.type` row by
  # its type, any other diagnostic by its rule alone (present or absent, never its message), a census key (entry and
  # location) by the SET of answers it logged (not how many times), and `NameError`s by distinct raise site.
  def signature(clean, mutant)
    keys = (clean[:keys].keys | mutant[:keys].keys).sort
    rows = keys.filter_map do |key|
      before = clean[:keys][key]
      after = mutant[:keys][key]
      [key, [before, after]] unless before == after
    end.to_h
    { "rows" => rows, "census_rows" => changed_census_keys(clean[:census], mutant[:census]),
      "name_errors" => mutant[:name_errors] }
  end

  # The number of census keys (entry and location) whose set of logged answers differs between the two logs.
  def changed_census_keys(clean, mutant)
    a = answer_sets(clean)
    b = answer_sets(mutant)
    (a.keys | b.keys).count { |key| a[key] != b[key] }
  end

  def answer_sets(lines)
    lines.each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) do |line, sets|
      key, _, value = line.rpartition("\t")
      sets[key] << value
    end
  end

  # `{ path => mutated text }` with every edit of `mutant` applied (one `find:`, or several under `edits:`), or raises
  # with why an anchor does not hold. `files` maps a path to its text.
  def apply_mutant(mutant, files)
    edits = mutant[:edits] || [{ find: mutant.fetch(:find) }]
    edits.each_with_object({}) do |edit, mutated|
      path, text = apply_edit(mutant[:id], edit.fetch(:find), files.merge(mutated))
      mutated[path] = text
    end
  end

  def apply_edit(id, alternatives, files)
    hits = alternatives.flat_map do |pattern, replacement, count|
      files.filter_map do |path, text|
        found = text.scan(pattern).size
        [path, pattern, replacement, count || 1, found] if found.positive?
      end
    end
    unless hits.size == 1 && hits.first[4] == hits.first[3]
      found = hits.map { |path, _, _, count, n| "#{path} (#{n} of #{count})" }
      raise ArgumentError, "mutant #{id}: anchor must match in exactly one file, the stated number of times; " \
                           "found #{found.empty? ? 'nothing' : found.join(', ')}"
    end

    path, pattern, replacement = hits.first
    mutated = files.fetch(path).gsub(pattern, replacement)
    raise ArgumentError, "mutant #{id}: the edit changes nothing" if mutated == files.fetch(path)

    [path, mutated]
  end

  def mutation_files(engine_dir)
    Dir.glob("#{MUTATION_ROOT}/**/*.rb", base: engine_dir).sort.to_h do |path|
      [path, File.read(File.join(engine_dir, path))]
    end
  end

  # The parity fixture under one engine, both configurations: `{ keys:, census:, name_errors: }`.
  def fixture_run(engine_dir, fixture_dir, scratch, coverage: nil)
    labels = fixture_labels(fixture_dir)
    keys = {}
    census = []
    name_errors = 0
    FIXTURE_CONFIGS.each do |name, config|
      result = run_child(engine_dir, fixture_dir, config, [], scratch, coverage: coverage)
      keys.merge!(fixture_keys(name, result["diagnostics"], labels))
      census.concat(result["census"].map { |line| "#{name}\t#{line}" })
      name_errors += result["name_errors"].size
    end
    { keys: keys, census: census, name_errors: name_errors }
  end

  # Each mutant's signature on `engine_dir`.
  def signatures(engine_dir, fixture_dir, scratch, coverage: nil)
    clean = fixture_run(engine_dir, fixture_dir, scratch, coverage: coverage)
    files = mutation_files(engine_dir)
    MUTANTS.to_h do |mutant|
      mutated = apply_mutant(mutant, files)
      mutant_dir = File.join(scratch, "mutant-#{mutant[:id]}")
      FileUtils.cp_r(engine_dir, mutant_dir)
      mutated.each { |path, text| File.write(File.join(mutant_dir, path), text) }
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

  # `required`: the entries each side must have logged at least once (every entry, on the parity fixture).
  # `census: false` (under `--classify`) leaves the census difference to {.classify}.
  def compare_corpus(name, base, head, required: [], census: true)
    problems = []
    [["base", base], ["head", head]].each do |side, run|
      problems << "#{name}: #{side} logged no census row" unless run["census"].size.positive?
      missing = required.reject { |entry| run.fetch("entries", {}).fetch(entry, 0).positive? }
      problems << "#{name}: #{side} logged nothing for #{missing.join(', ')}" unless missing.empty?
    end
    logged = base.fetch("entries", {}).keys | head.fetch("entries", {}).keys
    one_sided = logged.reject { |entry| base.fetch("entries", {}).key?(entry) && head.fetch("entries", {}).key?(entry) }
    problems << "#{name}: only one side logged #{one_sided.join(', ')}" unless one_sided.empty?
    census = census ? diff(base["census"], head["census"]) : { added: [], removed: [] }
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
      options = options.merge(coverage_targets: (default_coverage_targets(head_dir) + options[:coverage_targets]).uniq)
      tree = File.join(scratch, "tree")
      materialise_tree(options.fetch(:head), tree)
      return record(head_dir, File.join(tree, FIXTURE), scratch, options) if options[:record]

      problems = []
      coverage = CoverageTally.new(options[:coverage_targets]) if options[:coverage] || options[:self_test]
      problems.concat(census_problems(options, head_dir, tree, scratch, coverage)) if options[:base]
      problems.concat(load_path_problems(File.join(scratch, "base"), head_dir, File.join(tree, FIXTURE))) if
        options[:base] && options[:load_paths]
      problems.concat(self_test_problems(head_dir, File.join(tree, FIXTURE), scratch, coverage)) if options[:self_test]
      if coverage
        puts coverage.report
        if coverage_enforced?(options)
          problems.concat(coverage_problems(coverage, load_allow, head_dir, stale: true))
        else
          advisory = coverage_problems(coverage, load_allow, head_dir)
          puts "coverage rule: advisory, not enforced (enforced only with --base over all three built-in corpora); " \
               "#{advisory.size} unreached lines or arms the allow-list does not name"
          puts advisory.map { |line| "  #{line}" }
        end
      end
      puts(problems.empty? ? verdict(options) : problems)
      problems.empty? ? 0 : 1
    end
  end

  # {DEFAULT_COVERAGE_GLOBS} as the paths, relative to `engine_dir`, of the files it holds.
  def default_coverage_targets(engine_dir)
    DEFAULT_COVERAGE_GLOBS.flat_map { |glob| Dir.glob(glob, base: engine_dir).sort }
  end

  # The coverage rule binds only a run whose head covered every built-in corpus: an arm the parity fixture alone
  # leaves unreached may be reached by `spec/integration/fixtures` or `lib/rigor/inference`.
  def coverage_enforced?(options)
    (options[:self_test] || options[:explicit_coverage_targets]) && options[:base] &&
      (%w[parity fixtures inference] - options[:corpora]).empty?
  end

  def verdict(options)
    passed = []
    passed << (options[:classify] ? "census classified" : "census identical") if options[:base]
    passed << "TypingState.slots identical per load path" if options[:base] && options[:load_paths]
    passed << "all #{MUTANTS.size} pinned signatures reproduced" if options[:self_test]
    passed << "every unreached line and arm allow-listed" if coverage_enforced?(options)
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

  def census_problems(options, head_dir, tree, scratch, coverage)
    base_dir = File.join(scratch, "base")
    EngineAllocAB.materialise(options.fetch(:base), base_dir, EngineAllocAB::ENGINE_PATHS)
    adjudications = Classify.load_adjudications(options[:adjudications])
    changes = []
    problems = corpus_runs(options, tree).flat_map do |name, dir, config, targets|
      base = run_child(base_dir, dir, config, targets, scratch, cells: options[:classify])
      head = run_child(head_dir, dir, config, targets, scratch, coverage: coverage, cells: options[:classify])
      warn "  #{name}: #{base['census_rows']} census rows at base, #{head['census_rows']} at head; " \
           "#{base['files']} files; NameErrors base #{base['name_errors'].values.sum}, head " \
           "#{head['name_errors'].values.sum}"
      classified = []
      if options[:classify]
        corpus, lines, classified = Classify.corpus(name, base, head, adjudications)
        changes.concat(corpus)
        puts lines
      end
      classified + compare_corpus(name, base, head, required: name.start_with?("parity/") ? ENTRIES : [],
                                                    census: !options[:classify])
    end
    problems + Classify.stale_adjudications(adjudications, changes)
  end

  def self_test_problems(head_dir, fixture_dir, scratch, coverage)
    compare_signatures(load_signatures, signatures(head_dir, fixture_dir, scratch, coverage: coverage))
  end

  # The revision a recording names: a commit, or the working tree on top of its `HEAD`.
  def recorded_on(rev)
    return EngineAllocAB.git("rev-parse", rev).strip unless rev == EngineAllocAB::WORKTREE

    "#{EngineAllocAB.git('rev-parse', 'HEAD').strip} (working tree)"
  end

  def record(head_dir, fixture_dir, scratch, options)
    coverage = CoverageTally.new(options[:coverage_targets])
    observed = signatures(head_dir, fixture_dir, scratch, coverage: coverage)
    puts coverage.report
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

  options = { corpora: [], corpus_dirs: [], coverage_targets: [] }
  OptionParser.new do |parser|
    parser.on("--base REV") { |v| options[:base] = v }
    parser.on("--head REV") { |v| options[:head] = v }
    parser.on("--corpus NAME", %w[parity fixtures inference]) { |v| options[:corpora] << v }
    parser.on("--corpus-dir DIR") { |v| options[:corpus_dirs] << v }
    parser.on("--self-test") { options[:self_test] = true }
    parser.on("--load-paths") { options[:load_paths] = true }
    parser.on("--coverage") { options[:coverage] = true }
    parser.on("--coverage-target PATH") { |v| options[:coverage_targets] << v }
    parser.on("--record-signatures") { options[:record] = true }
    parser.on("--classify") { options[:classify] = true }
    parser.on("--adjudications FILE") { |v| options[:adjudications] = v }
  end.parse!
  abort("--head is required") unless options[:head]
  abort("--classify needs --base") if options[:classify] && !options[:base]
  options[:explicit_coverage_targets] = !options[:coverage_targets].empty?
  options[:coverage] ||= options[:explicit_coverage_targets]
  abort("--base, --self-test or --record-signatures is required") unless options[:base] || options[:self_test] ||
                                                                         options[:record]
  options[:corpora] = %w[parity fixtures inference] if options[:corpora].empty? && options[:corpus_dirs].empty?
  exit DispatchAnswerCensus.run(options)
end
