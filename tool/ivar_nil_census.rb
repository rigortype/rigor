#!/usr/bin/env ruby
# frozen_string_literal: true

# Ivar nil census (#4011): what decides the read-before-write `nil` of each class ivar the engine's own class-ivar
# pre-pass sees, and which construction paths each class defines, over one corpus.
#
# ## Why an instrument, not a Prism script alone
#
# Whether a census entry carries the read-before-write `nil` is decided inside `ClassIvarIndex` after its guarded
# and falsey skips, its dead-transient elision, the plugin initializers and the WD3 summary have run. A script that
# re-implemented those would answer "how common is this spelling", not "what does Rigor answer"
# (`docs/agents/measurement.md`). So the gate half is measured by prepending a module over the pre-pass in the
# engine this checkout holds, and only the construction-path half, which is a question about the source, parses
# the files with Prism.
#
# ## Method
#
# `rigor check --no-cache --no-baseline --no-stats --workers 0 --format json TARGET...` runs in this process with
# the working directory at the corpus (the counters are process-local and would not cross a `fork`). The instrument
# wraps `ClassIvarIndex.contribute_read_before_write_nil!` and `CtorCallCredit.credit!`. For each (class, ivar)
# whose read came before any write in some method and which has a census entry, the gate's outcome is one of:
#
# - `nil_added` — no constructor write was credited, so the entry gained `nil`;
# - `ctor_call` — `initialize` assigns the ivar only through a same-class call WD3 proves (the #4011 credit), on
#   every run that saw the entry;
# - `ctor_write` — `initialize`, a plugin initializer or the class body writes it, the gate before #4011.
#
# The pre-pass runs more than once per file (the scope index is rebuilt for each pass), so an outcome is keyed by
# class and ivar and counted once: `nil_added` if any run added `nil`, `ctor_call` if every run credited it. A class
# that two files reopen counts once too.
#
# The construction-path half counts, per class or module that writes an ivar in a `def`, whether it defines
# `initialize`, `initialize_copy`, and a singleton method (`def self.x` or one in `class << self`) that calls
# `allocate` or `new` on the implicit or `self` receiver.
# Classes are named by their lexical nesting; a constant resolves to nothing, so `class A::B` is `A::B`.
#
# ## Output
#
# The gate's outcome totals, the `ctor_call` entries by name, and the construction-path totals. `--json FILE` writes
# everything. The load path is printed so a run that loaded another engine is visible; one that read no file
# aborts.
#
# Usage (inside `nix develop`, one corpus at a time):
#   bundle exec ruby tool/ivar_nil_census.rb [--json FILE] CORPUS_DIR TARGET...

require "json"
require "optparse"
require "prism"
require "stringio"

module IvarNilCensus
  ROOT = File.expand_path("..", __dir__)
  COMPLETED_EXITS = [0, 1].freeze

  # Prepended over the singleton classes of `ClassIvarIndex` (the gate) and `CtorCallCredit` (the #4011 credit).
  # One `build_class_ivar_index` call runs the credit and then the gate, so `credited` holds the credit of the call
  # whose gate is being read. `OUTCOMES` keeps every outcome a (class, ivar) got, over every call and file.
  module Instrument
    OUTCOMES = Hash.new { |hash, key| hash[key] = Set.new }
    private_constant :OUTCOMES

    def self.outcomes = OUTCOMES

    def self.credited = (@credited ||= {})

    # A key whose every outcome was the credit is `ctor_call`; one that ever gained `nil` is `nil_added`.
    def self.outcome_of(seen)
      return "nil_added" if seen.include?("nil_added")

      seen == Set["ctor_call"] ? "ctor_call" : "ctor_write"
    end

    def self.record(accumulator, read_before_write, init_writes)
      read_before_write.each do |class_name, ivars|
        per_class = accumulator[class_name] or next
        init_set = init_writes[class_name] || Set.new
        ivars.each do |ivar|
          next unless per_class.key?(ivar)

          OUTCOMES[[class_name, ivar.to_s]] << outcome(class_name, ivar, init_set)
        end
      end
    end

    def self.outcome(class_name, ivar, init_set)
      return "nil_added" unless init_set.include?(ivar)

      credited.fetch(class_name, Set.new).include?(ivar) ? "ctor_call" : "ctor_write"
    end

    # Over `CtorCallCredit.credit!`: what it added to each class's set, which held every direct write already.
    module Credit
      def credit!(init_writes, *rest)
        before = init_writes.transform_values(&:dup)
        result = super
        Instrument.credited.clear
        init_writes.each { |name, set| Instrument.credited[name] = set - before.fetch(name, Set.new) }
        result
      end
    end

    # Over `ClassIvarIndex.contribute_read_before_write_nil!`.
    module Gate
      private

      def contribute_read_before_write_nil!(accumulator, read_before_write, init_writes)
        Instrument.record(accumulator, read_before_write, init_writes)
        super
      end
    end
  end

  # Walks one parsed file for the construction paths of each class that writes an ivar in a `def`.
  class PathWalker
    attr_reader :classes

    def initialize
      @classes = {}
    end

    # `singleton` is true below a `class << self`, whose defs are singleton methods of the enclosing class.
    def walk(node, prefix = [], singleton: false)
      case node
      when Prism::ClassNode, Prism::ModuleNode
        node.body && walk(node.body, prefix + [node.constant_path.slice])
        return
      when Prism::SingletonClassNode
        # `class << obj` opens another object's singleton class: none of the enclosing class's paths.
        node.body && node.expression.is_a?(Prism::SelfNode) && walk(node.body, prefix, singleton: true)
        return
      when Prism::DefNode
        record_def(node, prefix.join("::"), singleton) unless prefix.empty?
        return
      end
      node.compact_child_nodes.each { |child| walk(child, prefix, singleton: singleton) }
    end

    private

    # A singleton method's `allocate` or `new` counts only on the implicit or `self` receiver: the class's own.
    def record_def(node, class_name, singleton)
      return if node.receiver && !node.receiver.is_a?(Prism::SelfNode)

      entry = (@classes[class_name] ||= { "ivars" => false, "paths" => Set.new })
      entry["ivars"] ||= writes_ivar?(node) unless singleton
      if singleton || node.receiver
        entry["paths"] << "allocate" if calls?(node, :allocate)
        entry["paths"] << "factory_new" if calls?(node, :new)
      elsif %i[initialize initialize_copy].include?(node.name)
        entry["paths"] << node.name.to_s
      end
    end

    def writes_ivar?(node)
      return true if node.is_a?(Prism::InstanceVariableWriteNode)

      node.compact_child_nodes.any? { |child| !child.is_a?(Prism::DefNode) && writes_ivar?(child) }
    end

    def calls?(node, name)
      return true if node.is_a?(Prism::CallNode) && node.name == name &&
                     (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))

      node.compact_child_nodes.any? { |child| !child.is_a?(Prism::DefNode) && calls?(child, name) }
    end
  end

  module_function

  def construction_paths(files)
    walker = PathWalker.new
    files.each { |file| walker.walk(Prism.parse_file(file).value) }
    classes = walker.classes.select { |_, entry| entry["ivars"] }
    counts = Hash.new(0)
    classes.each_value { |entry| entry["paths"].each { |path| counts[path] += 1 } }
    { "ivar_classes" => classes.size, "by_path" => counts.sort.to_h,
      "more_than_initialize" => classes.count { |_, entry| (entry["paths"] - ["initialize"]).any? } }
  end

  def corpus_files(targets)
    targets.flat_map { |t| File.directory?(t) ? Dir.glob(File.join(t, "**", "*.rb")) : [t] }.sort
  end

  def measure(corpus_dir, targets)
    $LOAD_PATH.unshift(File.join(ROOT, "lib"))
    require "rigor/cli"
    require "rigor/inference/scope_indexer"
    Rigor::Inference::ScopeIndexer::ClassIvarIndex.singleton_class.prepend(Instrument::Gate)
    Rigor::Inference::ScopeIndexer::CtorCallCredit.singleton_class.prepend(Instrument::Credit)

    Dir.chdir(corpus_dir) do
      files = corpus_files(targets)
      abort("no .rb file under #{targets.join(' ')} in #{corpus_dir}") if files.empty?
      status = run_check(targets)
      abort("rigor check exited #{status.inspect}") unless COMPLETED_EXITS.include?(status)

      report(files)
    end
  end

  def run_check(targets)
    Rigor::CLI.new(["check", "--no-cache", "--no-baseline", "--no-stats", "--workers", "0", "--format", "json",
                    *targets], out: StringIO.new, err: StringIO.new).run
  rescue SystemExit => e
    e.status
  end

  def report(files)
    outcomes = Instrument.outcomes.transform_values { |seen| Instrument.outcome_of(seen) }
    totals = Hash.new(0)
    outcomes.each_value { |outcome| totals[outcome] += 1 }
    ctor_call = outcomes.select { |_, outcome| outcome == "ctor_call" }.keys.sort.map { |k| k.join("#") }
    { "files" => files.size, "engine" => $LOADED_FEATURES.grep(%r{/rigor/cli\.rb\z}).first,
      "gate" => totals.sort.to_h, "ctor_call" => ctor_call, "construction_paths" => construction_paths(files) }
  end

  def render(result)
    lines = ["files: #{result['files']}", "engine: #{result['engine']}", "read-before-write gate:"]
    result["gate"].each { |outcome, count| lines << "  #{outcome}: #{count}" }
    lines << "ctor_call entries:"
    result["ctor_call"].each { |entry| lines << "  #{entry}" }
    paths = result["construction_paths"]
    lines << "classes writing an ivar in a def: #{paths['ivar_classes']}"
    paths["by_path"].each { |path, count| lines << "  #{path}: #{count}" }
    lines << "  more than initialize: #{paths['more_than_initialize']}"
    lines.join("\n")
  end

  def run(argv)
    json = nil
    args = OptionParser.new { |o| o.on("--json FILE") { |f| json = f } }.parse(argv)
    abort("usage: ivar_nil_census.rb [--json FILE] CORPUS_DIR TARGET...") if args.size < 2

    result = measure(File.expand_path(args.first), args.drop(1))
    File.write(json, JSON.pretty_generate(result)) if json
    puts render(result)
  end
end

IvarNilCensus.run(ARGV) if $PROGRAM_NAME == __FILE__
