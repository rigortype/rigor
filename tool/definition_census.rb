#!/usr/bin/env ruby
# frozen_string_literal: true

# The definition census (#143 S3, issue #3563): what `textDocument/definition`'s syntactic lane answers over a
# whole project, and how long a warm request takes.
#
#   ruby tool/definition_census.rb [--config FILE] [--json FILE] [--latency FILE]... [--requests N] [--only-latency]
#
# Run it from the project's root: configuration discovery and the fold read the working directory. It changes
# nothing; it reads the tree and prints Markdown.
#
# ## What it asks
#
# Every syntactic target of every configured file: each constant reference, each `class` / `module` header name and
# class-creating constant write, each `def` name, and each implicit-self call written in a `def` and outside every
# block. One `LanguageServer::DefinitionProvider::SyntacticLane` per file answers all of that file's targets, so a
# file is folded once and not once per target; the answers are the ones a request at that position gets from an
# open buffer holding the file's bytes on disk.
#
# ## What it reports
#
# - Per kind of target: how many, how many answered (one location, or a list), and the answer rate.
# - The refusals, by reason and kind.
# - Per taint of the candidate sets, how many answered self calls it touched, how many answered self calls read
#   only closed sets, and how many tainted ones answer a list or one location.
# - The calls it did not ask, which are the typed lane's: a call with a receiver, and an implicit-self call in a
#   block or outside a `def`.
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
  KINDS = { Target::SelfCall => :self_call, Target::Constant => :constant, Target::Declaration => :declaration,
            Target::DefName => :def_name }.freeze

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
    tally = { files: 0, unparsed: 0, kinds: {}, refusals: {}, taints: Hash.new(0), closed_self_calls: 0,
              tainted_self_calls: Hash.new(0),
              typed_lane: Hash.new(0) }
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
    lane = Lane.new(path: path, entry: entry, root: root, buffer_table: Rigor::LanguageServer::BufferTable.new,
                    project_context: context)
    each_target(root, tally[:typed_lane]) { |target| count(tally, KINDS.fetch(target.class), lane.answer(target)) }
  end

  # Yields each syntactic target of the tree once, and counts the calls that are the typed lane's.
  def each_target(root, typed_lane)
    seen = {}
    Rigor::Source::NodeWalker.each(root) do |node|
      location = name_location(node)
      next if location.nil?

      target = Target.at(root, location.start_offset)
      if target.nil?
        typed_lane[node.receiver ? :explicit_receiver : :self_call_outside_a_def] += 1 if node.is_a?(Prism::CallNode)
        next
      end
      next if seen[[target.class, target.origin]]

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
    return unless kind == :self_call

    result.tainted.each { |taint| tally[:taints][taint] += 1 }
    tally[:tainted_self_calls][result.sites.size == 1 ? :single : :list] += 1 unless result.tainted.empty?
    tally[:closed_self_calls] += 1 if result.closed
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
    lines.concat(refusal_lines(tally), taint_lines(tally), typed_lane_lines(tally)).join("\n")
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

  def taint_lines(tally)
    row = tally[:kinds][:self_call] || { single: 0, list: 0 }
    answered = row[:single] + row[:list]
    closed = tally[:closed_self_calls]
    tainted = tally[:tainted_self_calls]
    taints = Rigor::Inference::DefinerCandidates::TAINTS.map { |taint| "| `#{taint}` | #{tally[:taints][taint]} |" }
    ["", "### Answered self calls by taint", "",
     "#{answered} answered; #{closed} of them read only closed sets (#{rate(closed, answered)}).",
     "#{tainted[:single] + tainted[:list]} read a tainted set: #{tainted[:list]} answer a list, " \
     "#{tainted[:single]} one location (the only candidate the project holds).",
     "", "| Taint | Answered self calls it touched |", "| --- | ---: |", *taints]
  end

  def typed_lane_lines(tally)
    ["", "### Not asked (the typed lane's)", "", "| Call | Count |", "| --- | ---: |",
     "| with a receiver | #{tally[:typed_lane][:explicit_receiver]} |",
     "| implicit self, in a block or outside a `def` | #{tally[:typed_lane][:self_call_outside_a_def]} |", ""]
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
    each_target(root, Hash.new(0)) { |target| calls << target if target.is_a?(Target::SelfCall) }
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
