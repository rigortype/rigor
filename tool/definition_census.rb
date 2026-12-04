#!/usr/bin/env ruby
# frozen_string_literal: true

# The definition census (#143 S3 and S4, issues #3563 and #3564): what `textDocument/definition`'s syntactic and
# typed lanes answer over a whole project, and how long a warm request takes.
#
#   ruby tool/definition_census.rb [--config FILE] [--json FILE] [--latency FILE]... [--requests N] [--only-latency]
#
# Run it from the project's root: configuration discovery and the fold read the working directory. It changes
# nothing; it reads the tree and prints Markdown.
#
# ## What it asks
#
# Every target of every configured file: each constant reference, each `class` / `module` header name and
# class-creating constant write, each `def` name, each implicit-self call written in a `def` and outside every
# block, and (the typed lane's) every other call's name. One `LanguageServer::DefinitionProvider::SyntacticLane`
# per file answers all of that file's syntactic targets, so a file is folded once and not once per target, and one
# `TypedLane` per file answers the rest, through the position-index cache, so a file is typed once; the answers are
# the ones a request at that position gets from an open buffer holding the file's bytes on disk.
#
# ## What it reports
#
# - Per kind of target: how many, how many answered (one location, or a list), and the answer rate.
# - The refusals, by reason and kind.
# - Per taint of the candidate sets, how many answered calls it touched, how many answered calls read only closed
#   sets, and how many tainted ones answer a list or one location, for the self calls in a `def` and for the
#   typed lane's calls.
#
# It has no oracle: an answer counted here is not checked against Ruby. The position-level witness
# (`spec/integration/definition_position_witness_spec.rb`) is what holds answers to Ruby's locations.
#
# ## Latency
#
# `--latency FILE` (repeatable) times whole requests through `DefinitionProvider#provide` inside a request scope,
# as the server runs them: one discarded request, then `--requests` (default 20) on the implicit-self call nearest
# the middle of the file, with the buffer open and unchanged. It prints p50 and p95 in milliseconds. Wall time on a
# loaded machine is noise; check `sysctl -n vm.loadavg` first.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "json"
require "optparse"
require "rigor"
require "rigor/language_server"

module DefinitionCensus
  Target = Rigor::LanguageServer::DefinitionProvider::Target
  Lane = Rigor::LanguageServer::DefinitionProvider::SyntacticLane
  TypedLane = Rigor::LanguageServer::DefinitionProvider::TypedLane
  Files = Rigor::LanguageServer::DefinitionProvider::Files
  KINDS = { Target::SelfCall => :self_call, Target::Constant => :constant, Target::Declaration => :declaration,
            Target::DefName => :def_name }.freeze
  # The kinds whose answers read a method's candidate set, whose taints the report counts.
  CALL_KINDS = %i[self_call receiver_call typed_self_call].freeze

  module_function

  def run(argv)
    options = { latency: [], requests: 20 }
    parser(options).parse!(argv)
    configuration = Rigor::Configuration.load(options[:config])
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    unless options[:only_latency]
      tally = census(context, configuration)
      File.write(options[:json], JSON.pretty_generate(tally)) if options[:json]
      puts report(tally)
    end
    puts latency_report(context, configuration, options) unless options[:latency].empty?
  end

  def parser(options)
    OptionParser.new do |opts|
      opts.on("--config FILE") { |file| options[:config] = file }
      opts.on("--json FILE") { |file| options[:json] = file }
      opts.on("--latency FILE") { |file| options[:latency] << file }
      opts.on("--requests N", Integer) { |count| options[:requests] = count }
      opts.on("--only-latency") { options[:only_latency] = true }
    end
  end

  def census(context, configuration)
    tally = { files: 0, unparsed: 0, kinds: {}, refusals: {}, taints: {}, closed: Hash.new(0), tainted: {} }
    Rigor::Analysis::PathExpansion.configured_files(configuration).each do |file|
      path = File.expand_path(file)
      bytes = File.read(path)
      parsed = Prism.parse(bytes, filepath: path, version: configuration.target_ruby)
      next tally[:unparsed] += 1 unless parsed.errors.empty?

      tally[:files] += 1
      Rigor::LanguageServer::RequestScope.run(configuration) { file_census(tally, context, path, bytes, parsed.value) }
    end
    tally
  end

  def file_census(tally, context, path, bytes, root)
    entry = Rigor::LanguageServer::BufferTable::Entry.new(uri: "file://#{path}", bytes: bytes, version: 1)
    files = Files.new(path: path, entry: entry, buffer_table: Rigor::LanguageServer::BufferTable.new)
    lane = Lane.new(path: path, entry: entry, root: root, files: files, project_context: context)
    typed = TypedLane.new(path: path, entry: entry, files: files, project_context: context)
    each_target(root) do |target|
      result = lane.answer(target) unless target.is_a?(Target::Call)
      next count(tally, KINDS.fetch(target.class), result) if result

      count(tally, typed_kind(target), typed.answer(target.origin.fetch(0)))
    end
  end

  # A call with a receiver, or an implicit-self call the typed lane reads `self` for: in a block, outside a `def`,
  # or in a `def` discovery files under no owner.
  def typed_kind(target) = target.is_a?(Target::Call) && target.node.receiver ? :receiver_call : :typed_self_call

  # Yields each target of the tree once.
  def each_target(root)
    seen = {}
    Rigor::Source::NodeWalker.each(root) do |node|
      location = name_location(node)
      next if location.nil?

      target = Target.at(root, location.start_offset)
      next if target.nil? || seen[[target.class, target.origin]]

      seen[[target.class, target.origin]] = true
      yield target
    end
  end

  NAMED = [Prism::ConstantReadNode, Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
           Prism::ConstantOperatorWriteNode, Prism::ConstantTargetNode].freeze

  # Where the name a target would be read from stands in `node`, or nil for a node that names none.
  def name_location(node)
    case node
    when Prism::ConstantPathNode, Prism::ConstantPathTargetNode, Prism::DefNode then node.name_loc
    when Prism::CallNode then node.message_loc
    when *NAMED then node.respond_to?(:name_loc) ? node.name_loc : node.location
    end
  end

  def count(tally, kind, result)
    row = (tally[:kinds][kind] ||= { targets: 0, single: 0, list: 0 })
    row[:targets] += 1
    if result.reason
      reasons = (tally[:refusals][result.reason] ||= Hash.new(0))
      return reasons[kind] += 1
    end

    row[result.sites.size == 1 ? :single : :list] += 1
    count_taints(tally, kind, result) if CALL_KINDS.include?(kind)
  end

  def count_taints(tally, kind, result)
    taints = (tally[:taints][kind] ||= Hash.new(0))
    result.tainted.each { |taint| taints[taint] += 1 }
    tainted = (tally[:tainted][kind] ||= Hash.new(0))
    tainted[result.sites.size == 1 ? :single : :list] += 1 unless result.tainted.empty?
    tally[:closed][kind] += 1 if result.closed
  end

  def report(tally)
    lines = ["## Definition census: #{Dir.pwd}", "",
             "#{tally[:files]} files asked, #{tally[:unparsed]} skipped for a syntax error.", "",
             "| Target | Targets | Answered | One location | A list | Answer rate |",
             "| --- | ---: | ---: | ---: | ---: | ---: |"]
    tally[:kinds].each do |kind, row|
      answered = row[:single] + row[:list]
      lines << "| #{kind} | #{row[:targets]} | #{answered} | #{row[:single]} | #{row[:list]} | #{rate(answered,
                                                                                                      row[:targets])} |"
    end
    lines.concat(refusal_lines(tally), *CALL_KINDS.map { |kind| taint_lines(tally, kind) }).join("\n")
  end

  def rate(part, whole) = whole.zero? ? "n/a" : format("%.1f%%", 100.0 * part / whole)

  def refusal_lines(tally)
    kinds = tally[:kinds].keys
    rows = tally[:refusals].sort_by { |_reason, counts| -counts.values.sum }.map do |reason, counts|
      "| `#{reason}` | #{counts.values.sum} | #{kinds.map { |kind| counts[kind] || 0 }.join(' | ')} |"
    end
    ["", "### Refusals", "", "| Reason | Total | #{kinds.join(' | ')} |", "| --- | ---: |#{' ---: |' * kinds.size}",
     *rows]
  end

  def taint_lines(tally, kind)
    row = tally[:kinds][kind] || { single: 0, list: 0 }
    answered = row[:single] + row[:list]
    closed = tally[:closed][kind]
    tainted = tally[:tainted][kind] || Hash.new(0)
    touched = tally[:taints][kind] || Hash.new(0)
    taints = Rigor::Inference::DefinerCandidates::TAINTS.map { |taint| "| `#{taint}` | #{touched[taint]} |" }
    ["", "### Answered #{kind} targets by taint", "",
     "#{answered} answered; #{closed} of them read only closed sets (#{rate(closed, answered)}).",
     "#{tainted[:single] + tainted[:list]} read a tainted set: #{tainted[:list]} answer a list, " \
     "#{tainted[:single]} one location (the only candidate the project holds).",
     "", "| Taint | Answered targets it touched |", "| --- | ---: |", *taints, ""]
  end

  def latency_report(context, configuration, options)
    rows = options[:latency].map do |file|
      path = File.expand_path(file)
      times, answer = time_requests(context, configuration, path, options[:requests])
      next "| `#{file}` | no self call in a `def` | | |" if times.nil?

      "| `#{file}` | #{answer} | #{percentile(times, 0.5)} | #{percentile(times, 0.95)} |"
    end
    ["", "### Warm request latency (#{options[:requests]} requests, load #{`sysctl -n vm.loadavg`.strip})", "",
     "| File | Answer | p50 ms | p95 ms |", "| --- | --- | ---: | ---: |", *rows, ""].join("\n")
  end

  def time_requests(context, configuration, path, requests)
    bytes = File.read(path)
    root = Prism.parse(bytes, filepath: path, version: configuration.target_ruby).value
    calls = []
    each_target(root) { |target| calls << target if target.is_a?(Target::SelfCall) }
    return nil if calls.empty?

    log = []
    request = request_at(context, configuration, path, bytes, calls[calls.size / 2].origin.fetch(0), log)
    answer = request.call
    times = Array.new(requests) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      request.call
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
    end
    [times, answer ? "#{answer.size} location(s)" : log.fetch(0)[/\((\w+)\)/, 1]]
  end

  # One request at byte `offset` of `path`, open and unchanged, as the server dispatches it.
  def request_at(context, configuration, path, bytes, offset, log)
    table = Rigor::LanguageServer::BufferTable.new
    uri = "file://#{path}"
    table.open(uri: uri, bytes: bytes, version: 1)
    provider = Rigor::LanguageServer::DefinitionProvider.new(buffer_table: table, project_context: context,
                                                             log: ->(line) { log << line })
    position = Rigor::LanguageServer::LineIndex.new(bytes).position(offset)
    -> { Rigor::LanguageServer::RequestScope.run(configuration) { provider.provide(uri: uri, **position) } }
  end

  def percentile(times, fraction)
    sorted = times.sort
    format("%.1f", sorted[[(fraction * sorted.size).ceil - 1, 0].max])
  end
end

DefinitionCensus.run(ARGV) if $PROGRAM_NAME == __FILE__
