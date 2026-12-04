#!/usr/bin/env ruby
# frozen_string_literal: true

# The definition oracle (#143 S4, issue #3564; falsifier F-11 of docs/notes/20261202-v050-design-definition.md):
# what `textDocument/definition` answers at every call a project's tests made, against the method Ruby entered
# from that call.
#
# ## Procedure
#
# 1. Take a private copy of the project (docs/agents/measurement.md: a target under measurement is exclusive
#    state), install its test gems and a test database, and turn its compile cache off (bootsnap), so node ids come
#    from a fresh compile.
# 2. From the copy, run a test subset under the trace hook:
#
#      DEFINITION_ORACLE_ROOT=$PWD DEFINITION_ORACLE_OUT=trace.tsv \
#        bundle exec ruby -r <rigor>/tool/definition_oracle/trace.rb -Itest \
#        -e 'ARGV.each { |file| require File.expand_path(file) }' test/unit/issue_test.rb ...
#
# 3. With the same Ruby, outside any bundle, map the node ids to call sites:
#
#      ruby <rigor>/tool/definition_oracle/map.rb trace.tsv sites.jsonl
#
# 4. From the copy, under this repository's bundle, ask the provider's lanes at every site:
#
#      BUNDLE_GEMFILE=<rigor>/Gemfile bundle exec ruby <rigor>/tool/definition_oracle.rb ask sites.jsonl rows.jsonl
#
# 5. Print the tables: `ruby <rigor>/tool/definition_oracle.rb report rows.jsonl <copy>`.
#
# The ask runs each site as a request the server dispatches: inside a `RequestScope`, the syntactic lane for its
# targets and the typed lane for the rest, as `DefinitionProvider` routes them, with the file open and unchanged. It
# reads the copy's configuration (`--config FILE` names another).
#
# ## Verdicts
#
# The expected set is every callee recorded at the site, less a callee in mocha's `stubbed_method.rb` (a test's
# stub replaces the method for that test alone) and, at a `new` whose `initialize` was recorded, the C `new` that
# allocated (the specification answers `Foo.new` with `initialize`).
#
# - `single_right`: one location, and every expected callee is it. `wrong`: one location, and one is not.
# - `list_holds` / `list_omits`: several locations, holding every expected callee or not.
# - `class_sites`: `Foo.new` answered with the class's own sites; `wrong` instead where a project `initialize` was
#   entered.
# - `refused` (with the reason), `stubbed` (only a stub was entered), `other_target` (a cursor on the name's first
#   byte addresses another node: the receiver of `a[1]`), `no_target_node` (no target there).
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "json"

module DefinitionOracle
  KINDS = { "other" => "explicit receiver", "self" => "self.", nil => "implicit self" }.freeze
  VERDICTS = %w[single_right list_holds class_sites wrong list_omits refused stubbed other_target
                no_target_node].freeze
  HEADER_MECHANISMS = %i[header superclass_header constant_write].freeze

  module_function

  def run(argv)
    command = argv.shift
    case command
    when "ask" then ask(*argv)
    when "report"
      require "rigor"
      puts report(argv.fetch(0), File.realpath(argv.fetch(1)))
    else abort "usage: definition_oracle.rb ask SITES ROWS [--config FILE] | report ROWS ROOT"
    end
  end

  def ask(sites_file, out, *options)
    require "rigor"
    require "rigor/language_server"
    config = options[options.index("--config") + 1] if options.include?("--config")
    configuration = Rigor::Configuration.load(config)
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    root = File.realpath(Dir.pwd)
    File.open(out, "w") do |io|
      sites_by_path(sites_file).each do |path, sites|
        ask_file(context, configuration, path, sites, root) { |row| io.puts(JSON.generate(row)) }
      end
    end
  end

  def sites_by_path(sites_file)
    grouped = Hash.new { |hash, key| hash[key] = [] }
    File.foreach(sites_file) { |line| (site = JSON.parse(line)) && (grouped[site["path"]] << site) }
    grouped
  end

  def ask_file(context, configuration, path, sites, root)
    bytes = File.read(path)
    parsed = Prism.parse(bytes, filepath: path, version: configuration.target_ruby)
    return unless parsed.errors.empty?

    entry = Rigor::LanguageServer::BufferTable::Entry.new(uri: "file://#{path}", bytes: bytes, version: 1)
    sites.each do |site|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      lane, result, files = Rigor::LanguageServer::RequestScope.run(configuration) do
        answer(context, path, entry, parsed.value, site.fetch("offset"))
      end
      elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
      yield site.merge("lane" => lane, "ms" => elapsed.round(1)).merge(verdict(site, result, files, lane, root))
    end
  end

  # `[lane, result, files]` for one site, routed as `DefinitionProvider` routes it.
  def answer(context, path, entry, root, offset)
    provider = Rigor::LanguageServer::DefinitionProvider
    target = provider::Target.at(root, offset)
    return ["none", nil, nil] if target.nil?
    return ["other_target", nil, nil] if target.origin.fetch(0) != offset

    files = provider::Files.new(path: path, entry: entry, buffer_table: Rigor::LanguageServer::BufferTable.new)
    unless target.is_a?(provider::Target::Call)
      found = provider::SyntacticLane.new(path: path, entry: entry, root: root, files: files,
                                          project_context: context).answer(target)
      return ["syntactic", found, files] if found
    end
    ["typed", provider::TypedLane.new(path: path, entry: entry, files: files, project_context: context).answer(offset),
     files]
  end

  def verdict(site, result, files, lane, root)
    return { "verdict" => lane == "other_target" ? "other_target" : "no_target_node" } if result.nil?

    row = { "tainted" => result.tainted, "closed" => result.closed }
    return row.merge("verdict" => "refused", "reason" => result.reason) if result.reason

    located = result.sites.map do |each|
      [File.realpath(each.path), files.position_range(each.path, each.selection)[:start][:line] + 1, each.mechanism]
    end
    row.merge("answer" => located.map { |path, line, mechanism| "#{path}:#{line}:#{mechanism}" },
              "verdict" => classify(site, located, root))
  end

  def classify(site, located, root)
    expected = expected_callees(site)
    return "stubbed" if expected.empty?
    return class_sites(expected, root) if site["name"] == "new" && class_sites?(located)

    spelled = located.map { |path, line, _mechanism| "#{path}:#{line}" }
    holds = expected.all? { |callee| spelled.include?(callee) }
    return holds ? "single_right" : "wrong" if spelled.one?

    holds ? "list_holds" : "list_omits"
  end

  def class_sites?(located) = located.all? { |_path, _line, mechanism| HEADER_MECHANISMS.include?(mechanism) }

  # `Foo.new` answered with the class: right unless a project `initialize` was entered.
  def class_sites(expected, root)
    project = expected.any? { |callee| callee.start_with?(root) && !callee.include?("/vendor/") }
    project ? "wrong" : "class_sites"
  end

  def expected_callees(site)
    callees = site["callees"]
    if site["name"] == "new" && callees.any? { |id, _callee| id == "initialize" }
      callees = callees.reject { |id, callee| id == "new" && callee.start_with?("C:") }
    end
    callees.map(&:last).uniq.reject { |callee| callee.include?("/gems/mocha-") }
  end

  # The Markdown tables of a rows file: verdicts and refusals per kind of site (an implicit-self call split by the
  # lane that answered it), the taints of the answered sites, and every wrong or omitting answer.
  def report(rows_file, root)
    rows = File.foreach(rows_file).map { |line| JSON.parse(line) }
    columns = rows.map { |row| column(row) }.uniq.sort
    lines = table("Verdict", VERDICTS, columns) { |verdict, col| count(rows, col) { |row| row["verdict"] == verdict } }
    reasons = rows.filter_map { |row| row["reason"] }.tally.sort_by { |_reason, n| -n }.map(&:first)
    lines += table("Refusal", reasons, columns) { |reason, col| count(rows, col) { |row| row["reason"] == reason } }
    lines += taint_table(rows, columns)
    lines + misses(rows, root)
  end

  def column(row) = row["receiver"] ? KINDS.fetch(row["receiver"]) : "implicit self (#{row['lane']})"

  def count(rows, col) = rows.count { |row| column(row) == col && yield(row) }

  def table(title, keys, columns)
    ["", "| #{title} | #{columns.join(' | ')} |", "| --- |#{' ---: |' * columns.size}",
     *keys.map { |key| "| `#{key}` | #{columns.map { |col| yield(key, col) }.join(' | ')} |" }]
  end

  def taint_table(rows, columns)
    answered = %w[single_right list_holds class_sites wrong list_omits stubbed]
    keys = ["answered", "read a tainted set", "read only closed sets"] + Rigor::Inference::DefinerCandidates::TAINTS
    table("Answered", keys, columns) do |key, col|
      count(rows, col) do |row|
        next false unless answered.include?(row["verdict"])

        taint_holds?(row, key)
      end
    end
  end

  def taint_holds?(row, key)
    case key
    when "answered" then true
    when "read a tainted set" then !row["tainted"].to_a.empty?
    when "read only closed sets" then row["closed"]
    else row["tainted"].to_a.include?(key.to_s)
    end
  end

  def misses(rows, root)
    found = rows.select { |row| %w[wrong list_omits].include?(row["verdict"]) }
    ["", "#{found.size} wrong or omitting answers", *found.map do |row|
      where = "#{row['path'].delete_prefix("#{root}/")}:#{row['line']}"
      "- #{column(row)} `#{row['name']}` at #{where}: answered #{row['answer'].join(', ')}; " \
        "Ruby entered #{expected_callees(row).join(', ')}"
    end]
  end
end

DefinitionOracle.run(ARGV) if $PROGRAM_NAME == __FILE__
